//! Native Linux / KDE Plasma 6 Wayland Virtual Display manager via `org.freedesktop.portal.ScreenCast`
//! (`SourceType::Virtual`).
//!
//! On KDE Plasma 6 (`AvailableSourceTypes = 7`, supporting `Virtual`), opening a `Screencast`
//! portal session with `SourceType::Virtual` creates a REAL hardware-accelerated virtual display
//! inside KWin (visible in KDE Display Configuration, draggable/arrangable via `kscreen-doctor`,
//! and capturable via PipeWire `node_id`) without any kernel modules or dummy HDMI plugs!

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{Context, Result};
use ashpd::desktop::{CreateSessionOptions, Session};
use ashpd::desktop::screencast::{
    CursorMode, Screencast, SelectSourcesOptions, SourceType, StartCastOptions,
};
use tokio::sync::Mutex;
use tracing::{info, warn};

use crate::proto::ps_rpc::pico_connect::{DisplayInfo, DisplayType, Resolution};

pub struct ActiveVirtualDisplay {
    pub display_id: String,
    pub pipewire_node_id: u32,
    pub info: DisplayInfo,
    // Holding the portal session keeps the KWin virtual display alive until dropped/closed!
    session: Option<Session<Screencast>>,
}

#[derive(Clone)]
pub struct VirtualDisplayManager {
    inner: Arc<Mutex<HashMap<String, ActiveVirtualDisplay>>>,
    next_id: Arc<AtomicU64>,
}

impl Default for VirtualDisplayManager {
    fn default() -> Self {
        Self {
            inner: Arc::new(Mutex::new(HashMap::new())),
            next_id: Arc::new(AtomicU64::new(1)),
        }
    }
}

impl VirtualDisplayManager {
    pub fn new() -> Self {
        Self::default()
    }

    /// Create a real KWin/Wayland virtual monitor via `org.freedesktop.portal.ScreenCast` (`SourceType::Virtual`).
    /// Falls back gracefully to a software placeholder descriptor if no Wayland portal is reachable.
    pub async fn create_virtual_display(
        &self,
        width: u32,
        height: u32,
        fps: u32,
    ) -> Result<(DisplayInfo, Option<u32>)> {
        let idx = self.next_id.fetch_add(1, Ordering::Relaxed);
        let display_id = format!("virtual-{idx}");

        match self.try_create_portal_virtual(&display_id, width, height, fps).await {
            Ok((info, node_id, session)) => {
                info!(
                    id = %display_id,
                    node_id,
                    w = info.current_resolution.as_ref().map(|r| r.width).unwrap_or(width as f32),
                    h = info.current_resolution.as_ref().map(|r| r.height).unwrap_or(height as f32),
                    "created native Wayland/KDE virtual display via ScreenCast portal"
                );
                self.inner.lock().await.insert(
                    display_id.clone(),
                    ActiveVirtualDisplay {
                        display_id,
                        pipewire_node_id: node_id,
                        info: info.clone(),
                        session: Some(session),
                    },
                );
                Ok((info, Some(node_id)))
            }
            Err(e) => {
                warn!("ScreenCast virtual display portal unavailable ({e}); creating fallback virtual display entry");
                let info = DisplayInfo {
                    display_id: display_id.clone(),
                    display_type: DisplayType::KDisplayTypePicoVirtual as i32,
                    display_name: format!("PICO Virtual Display {idx}"),
                    refresh_rate_khz: fps.max(60) as i32 * 1000,
                    main_display: false,
                    connected: true,
                    capturable: Some(true),
                    origin_x: 1920.0 * idx as f32,
                    origin_y: 0.0,
                    current_resolution: Some(Resolution {
                        width: width as f32,
                        height: height as f32,
                        scale: 1.0,
                    }),
                    resolution_list: vec![Resolution {
                        width: width as f32,
                        height: height as f32,
                        scale: 1.0,
                    }],
                    rotation_clockwise_degree: 0,
                };
                self.inner.lock().await.insert(
                    display_id.clone(),
                    ActiveVirtualDisplay {
                        display_id,
                        pipewire_node_id: 0,
                        info: info.clone(),
                        session: None,
                    },
                );
                Ok((info, None))
            }
        }
    }

    async fn try_create_portal_virtual(
        &self,
        display_id: &str,
        width: u32,
        height: u32,
        fps: u32,
    ) -> Result<(DisplayInfo, u32, Session<Screencast>)> {
        let proxy = Screencast::new()
            .await
            .context("connecting to org.freedesktop.portal.ScreenCast")?;
        let session = proxy
            .create_session(CreateSessionOptions::default())
            .await
            .context("ScreenCast CreateSession")?;

        let select_opts = SelectSourcesOptions::default()
            .set_cursor_mode(CursorMode::EMBEDDED)
            .set_sources(SourceType::VIRTUAL)
            .set_multiple(false);
        proxy
            .select_sources(&session, select_opts)
            .await
            .context("ScreenCast SelectSources(Virtual)")?
            .response()
            .context("ScreenCast SelectSources response")?;

        let streams = proxy
            .start(&session, None, StartCastOptions::default())
            .await
            .context("ScreenCast Start")?
            .response()
            .context("ScreenCast Start response")?;

        let stream = streams
            .streams()
            .first()
            .ok_or_else(|| anyhow::anyhow!("ScreenCast portal returned 0 streams"))?;

        let node_id = stream.pipe_wire_node_id();
        let (sw, sh) = stream.size().unwrap_or((width as i32, height as i32));
        let (ox, oy) = stream.position().unwrap_or((1920, 0));

        let info = DisplayInfo {
            display_id: display_id.to_string(),
            display_type: DisplayType::KDisplayTypePicoVirtual as i32,
            display_name: format!("PICO Virtual (PW#{node_id})"),
            refresh_rate_khz: fps.max(60) as i32 * 1000,
            main_display: false,
            connected: true,
            capturable: Some(true),
            origin_x: ox as f32,
            origin_y: oy as f32,
            current_resolution: Some(Resolution {
                width: sw.max(320) as f32,
                height: sh.max(240) as f32,
                scale: 1.0,
            }),
            resolution_list: vec![Resolution {
                width: sw.max(320) as f32,
                height: sh.max(240) as f32,
                scale: 1.0,
            }],
            rotation_clockwise_degree: 0,
        };
        Ok((info, node_id, session))
    }

    /// Close and destroy an active virtual display (closes KWin's portal session).
    pub async fn close_virtual_display(&self, display_id: &str) -> bool {
        if let Some(mut v) = self.inner.lock().await.remove(display_id) {
            if let Some(sess) = v.session.take() {
                let _ = sess.close().await;
            }
            info!(id = %display_id, "closed virtual display");
            true
        } else {
            false
        }
    }

    /// Look up the PipeWire node ID for an active virtual display (returns `None` if fallback/not found).
    pub async fn pipewire_node_id(&self, display_id: &str) -> Option<u32> {
        self.inner
            .lock()
            .await
            .get(display_id)
            .and_then(|v| (v.pipewire_node_id > 0).then_some(v.pipewire_node_id))
    }

    /// Close all active virtual displays and their Wayland ScreenCast portal sessions.
    pub async fn close_all(&self) {
        let drained: Vec<ActiveVirtualDisplay> = {
            let mut map = self.inner.lock().await;
            map.drain().map(|(_, v)| v).collect()
        };
        for mut v in drained {
            if let Some(sess) = v.session.take() {
                let _ = sess.close().await;
            }
            info!(id = %v.display_id, "closed virtual display on shutdown");
        }
    }

    pub async fn list_virtual_displays(&self) -> Vec<(DisplayInfo, u32)> {
        self.inner
            .lock()
            .await
            .values()
            .map(|v| (v.info.clone(), v.pipewire_node_id))
            .collect()
    }
}
