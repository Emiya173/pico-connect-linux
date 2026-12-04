//! True Wayland / KDE Plasma 6 Seamless Edge-Crossing Mouse & Keyboard Sharing (PCH)
//! using `org.freedesktop.portal.InputCapture` (v2) + `reis` (pure-Rust `libei` / EIS).
//!
//! When enabled:
//! 1. Places an invisible 1-pixel Pointer Barrier along the chosen outer edge of the Linux desktop
//!    (Right / Left / Top / Bottom edge across all KDE monitors).
//! 2. When the user physically slides their mouse across that monitor edge, KDE KWin traps the
//!    desktop cursor, emits `Activated`, and streams real relative mouse deltas, clicks, scroll,
//!    and full Linux evdev keyboard keys over the EIS Unix socket.
//! 3. This module immediately activates PCH on the PICO headset (`PCHActiveEvent` + `PCHRequestEvent`)
//!    and forwards every mouse/keyboard event as `InputDeviceEvent` directly into the headset!
//! 4. Sliding the mouse back across the entry edge OR pressing `ScrollLock` (evdev 70) / `Pause` (119)
//!    releases the InputCapture portal and smoothly returns the cursor to the KDE desktop!

use std::num::NonZeroU32;
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};

use anyhow::{Context, Result};
use ashpd::desktop::input_capture::{
    Barrier, BarrierPosition, Capabilities, ConnectToEISOptions, CreateSession2Options,
    CreateSessionOptions, EnableOptions, GetZonesOptions, InputCapture, ReleaseOptions,
    SetPointerBarriersOptions, StartOptions, Zones,
};
use futures_util::StreamExt;
use reis::ei;
use reis::event::{DeviceCapability, EiEvent};
use tokio::sync::{broadcast, watch};
use tracing::{debug, info, warn};

use crate::proto::ps_rpc::Vector;
use crate::proto::ps_rpc::pico_connect::{InputDeviceEvent, InputDeviceType};
use crate::runtime::{RuntimeState, TrackingControlCmd, push_runtime_log};

/// Which outer edge of the Linux desktop transitions the mouse into the PICO headset.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PchEdge {
    Right,
    Left,
    Top,
    Bottom,
}

impl PchEdge {
    pub fn label_en(self) -> &'static str {
        match self {
            PchEdge::Right => "Right desktop edge -> HMD",
            PchEdge::Left => "Left desktop edge -> HMD",
            PchEdge::Top => "Top desktop edge -> HMD",
            PchEdge::Bottom => "Bottom desktop edge -> HMD",
        }
    }

    pub fn label_zh(self) -> &'static str {
        match self {
            PchEdge::Right => "桌面最右边缘 → 进入头显",
            PchEdge::Left => "桌面最左边缘 → 进入头显",
            PchEdge::Top => "桌面最上边缘 → 进入头显",
            PchEdge::Bottom => "桌面最下边缘 → 进入头显",
        }
    }
}

/// Handle to stop or force-release an active Wayland InputCapture edge barrier session.
pub struct PchPortalHandle {
    stop_tx: watch::Sender<bool>,
    release_tx: tokio::sync::mpsc::Sender<()>,
    alive: Arc<AtomicBool>,
}

impl PchPortalHandle {
    pub fn stop(&self) {
        let _ = self.stop_tx.send(true);
    }

    pub fn release_cursor(&self) {
        let _ = self.release_tx.try_send(());
    }

    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire)
    }
}

impl Drop for PchPortalHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

struct AliveGuard(Arc<AtomicBool>);
impl Drop for AliveGuard {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// Start the native Wayland `org.freedesktop.portal.InputCapture` + `reis` EIS barrier loop.
pub fn spawn_wayland_pch_barrier(
    edge: PchEdge,
    cmd_tx: broadcast::Sender<TrackingControlCmd>,
    pch_input_tx: broadcast::Sender<InputDeviceEvent>,
    status: Arc<RwLock<RuntimeState>>,
) -> PchPortalHandle {
    let (stop_tx, stop_rx) = watch::channel(false);
    let (release_tx, release_rx) = tokio::sync::mpsc::channel::<()>(8);
    let alive = Arc::new(AtomicBool::new(true));
    let alive_thread = Arc::clone(&alive);

    // Run on a dedicated current-thread runtime + LocalSet because `reis::EiConvertEventStream` is `!Send`.
    let spawn_res = std::thread::Builder::new()
        .name("pico-pch-portal".into())
        .spawn(move || {
            let _guard = AliveGuard(alive_thread);
            let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                set_portal_status(&status, "Failed to initialize InputCapture runtime");
                return;
            };
            let local = tokio::task::LocalSet::new();
            local.block_on(&rt, async move {
                set_portal_status(&status, "Requesting Wayland InputCapture portal permission...");
                if let Err(e) = run_input_capture_loop(
                    edge,
                    cmd_tx,
                    pch_input_tx,
                    Arc::clone(&status),
                    stop_rx,
                    release_rx,
                )
                .await
                {
                    warn!("Wayland InputCapture PCH stopped: {e:#}");
                    set_portal_status(&status, format!("Inactive: {e}"));
                    push_runtime_log(
                        &Some(Arc::clone(&status)),
                        format!("PCH edge input capture ended: {e}"),
                    );
                } else {
                    set_portal_status(&status, "Stopped");
                }
            });
        });

    if spawn_res.is_err() {
        alive.store(false, Ordering::Release);
    }

    PchPortalHandle {
        stop_tx,
        release_tx,
        alive,
    }
}

fn set_portal_status(status: &Arc<RwLock<RuntimeState>>, msg: impl Into<String>) {
    if let Ok(mut guard) = status.write() {
        guard.pch_portal_status = msg.into();
    }
}

fn build_edge_barriers(zones: &Zones, edge: PchEdge) -> Vec<Barrier> {
    let regions = zones.regions();
    if regions.is_empty() {
        return Vec::new();
    }

    let min_x = regions.iter().map(|r| r.x_offset()).min().unwrap_or(0);
    let min_y = regions.iter().map(|r| r.y_offset()).min().unwrap_or(0);
    let max_x = regions
        .iter()
        .map(|r| r.x_offset() + r.width() as i32)
        .max()
        .unwrap_or(1920);
    let max_y = regions
        .iter()
        .map(|r| r.y_offset() + r.height() as i32)
        .max()
        .unwrap_or(1080);

    let mut barriers = Vec::new();
    let mut next_id = 1u32;

    for r in regions {
        let rx0 = r.x_offset();
        let ry0 = r.y_offset();
        let rx1 = rx0 + r.width() as i32;
        let ry1 = ry0 + r.height() as i32;

        // Place barrier only on outer segments matching the selected desktop edge
        let pos = match edge {
            PchEdge::Right if rx1 == max_x => Some(BarrierPosition::new(rx1, ry0, rx1, ry1 - 1)),
            PchEdge::Left if rx0 == min_x => Some(BarrierPosition::new(rx0, ry0, rx0, ry1 - 1)),
            PchEdge::Top if ry0 == min_y => Some(BarrierPosition::new(rx0, ry0, rx1 - 1, ry0)),
            PchEdge::Bottom if ry1 == max_y => Some(BarrierPosition::new(rx0, ry1, rx1 - 1, ry1)),
            _ => None,
        };

        if let Some(p) = pos {
            if let Some(id) = NonZeroU32::new(next_id) {
                barriers.push(Barrier::new(id, p));
                next_id += 1;
            }
        }
    }

    barriers
}

async fn run_input_capture_loop(
    edge: PchEdge,
    cmd_tx: broadcast::Sender<TrackingControlCmd>,
    pch_input_tx: broadcast::Sender<InputDeviceEvent>,
    status: Arc<RwLock<RuntimeState>>,
    mut stop_rx: watch::Receiver<bool>,
    mut release_rx: tokio::sync::mpsc::Receiver<()>,
) -> Result<()> {
    let portal = InputCapture::new()
        .await
        .context("Failed to connect to org.freedesktop.portal.InputCapture")?;

    let caps = Capabilities::KEYBOARD | Capabilities::POINTER;
    let session = match portal
        .create_session2(CreateSession2Options::default())
        .await
    {
        Ok(sess) => {
            portal
                .start(&sess, None, StartOptions::default().set_capabilities(caps))
                .await
                .context("InputCapture Start failed")?
                .response()
                .context("InputCapture permission denied or cancelled")?;
            sess
        }
        Err(ashpd::Error::RequiresVersion(_, _)) => {
            let (sess, _) = portal
                .create_session(None, CreateSessionOptions::default().set_capabilities(caps))
                .await
                .context("InputCapture v1 CreateSession failed")?;
            sess
        }
        Err(e) => return Err(e.into()),
    };

    let zones = portal
        .zones(&session, GetZonesOptions::default())
        .await
        .context("GetZones failed")?
        .response()
        .context("GetZones response")?;
    let barriers = build_edge_barriers(&zones, edge);
    if barriers.is_empty() {
        let _ = session.close().await;
        return Err(anyhow::anyhow!(
            "Failed to generate edge pointer barriers from desktop zones"
        ));
    }

    let barrier_resp = portal
        .set_pointer_barriers(
            &session,
            &barriers,
            zones.zone_set(),
            SetPointerBarriersOptions::default(),
        )
        .await
        .context("SetPointerBarriers failed")?
        .response()?;
    if !barrier_resp.failed_barriers().is_empty() {
        warn!(failed = ?barrier_resp.failed_barriers(), "some InputCapture pointer barriers failed");
    }

    // Connect to KWin EIS (Emulated Input Server) socket
    let eis_fd = portal
        .connect_to_eis(&session, ConnectToEISOptions::default())
        .await
        .context("ConnectToEIS failed")?;
    let unix_stream = UnixStream::from(eis_fd);
    unix_stream.set_nonblocking(true)?;
    let ei_ctx = ei::Context::new(unix_stream).context("init reis ei::Context")?;
    let (_ei_conn, mut ei_stream) = ei_ctx
        .handshake_tokio("pico-connect-linux", ei::handshake::ContextType::Receiver)
        .await
        .map_err(|e| anyhow::anyhow!("EIS handshake failed: {e:?}"))?;

    // Arm the edge barrier!
    portal
        .enable(&session, EnableOptions::default())
        .await
        .context("InputCapture Enable failed")?;

    let mut activated_stream = portal.receive_activated().await?;
    let mut deactivated_stream = portal.receive_deactivated().await?;
    let mut disabled_stream = portal.receive_disabled().await?;
    let mut zones_changed_stream = portal.receive_zones_changed().await?;

    let _ = cmd_tx.send(TrackingControlCmd::SetPchEnabled(true));
    set_portal_status(
        &status,
        format!(
            "Armed: {} (slide back or press ScrollLock to return)",
            edge.label_en()
        ),
    );
    push_runtime_log(
        &Some(Arc::clone(&status)),
        format!("Wayland InputCapture PCH armed ({})", edge.label_en()),
    );

    let mut captured = false;
    let mut activation_id: Option<u32> = None;
    // Virtual cursor position inside the HMD space (in virtual pixels, 1920x1080)
    let mut virt_x: f32 = 960.0;
    let mut virt_y: f32 = 540.0;
    const VIRT_W: f32 = 1920.0;
    const VIRT_H: f32 = 1080.0;

    loop {
        tokio::select! {
            res = stop_rx.changed() => {
                if res.is_err() || *stop_rx.borrow() {
                    break;
                }
            }
            Some(()) = release_rx.recv() => {
                if captured {
                    let mut ropts = ReleaseOptions::default();
                    if let Some(aid) = activation_id {
                        ropts = ropts.set_activation_id(aid);
                    }
                    let _ = portal.release(&session, ropts).await;
                    captured = false;
                    let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: false, show_cursor: false });
                    set_portal_status(&status, format!("Armed: {}", edge.label_en()));
                }
            }
            Some(act) = activated_stream.next() => {
                captured = true;
                activation_id = act.activation_id();
                // Place virtual cursor near entry edge so sliding back returns smoothly to PC desktop!
                match edge {
                    PchEdge::Right => { virt_x = 12.0; virt_y = VIRT_H * 0.5; }
                    PchEdge::Left => { virt_x = VIRT_W - 12.0; virt_y = VIRT_H * 0.5; }
                    PchEdge::Top => { virt_x = VIRT_W * 0.5; virt_y = VIRT_H - 12.0; }
                    PchEdge::Bottom => { virt_x = VIRT_W * 0.5; virt_y = 12.0; }
                }
                let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: true, show_cursor: true });
                set_portal_status(&status, "Active: cursor inside PICO HMD (slide back or press ScrollLock to return)");
                info!(aid = ?activation_id, pos = ?act.cursor_position(), "PCH edge barrier triggered -> cursor entered HMD");
            }
            Some(_deact) = deactivated_stream.next() => {
                if captured {
                    captured = false;
                    let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: false, show_cursor: false });
                    set_portal_status(&status, format!("Armed: {}", edge.label_en()));
                }
            }
            Some(_dis) = disabled_stream.next() => {
                if captured {
                    captured = false;
                    let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: false, show_cursor: false });
                }
                warn!("Wayland InputCapture session was disabled by compositor; attempting to re-enable");
                if let Err(e) = portal.enable(&session, EnableOptions::default()).await {
                    warn!("failed to re-enable InputCapture after Disabled signal: {e}");
                    set_portal_status(&status, format!("Disabled by compositor: {e}"));
                    break;
                }
                set_portal_status(&status, format!("Armed: {}", edge.label_en()));
                info!("re-enabled Wayland InputCapture barriers after Disabled signal");
            }
            Some(_zc) = zones_changed_stream.next() => {
                if captured {
                    captured = false;
                    let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: false, show_cursor: false });
                }
                if let Ok(req) = portal.zones(&session, GetZonesOptions::default()).await {
                    if let Ok(new_zones) = req.response() {
                        let new_barriers = build_edge_barriers(&new_zones, edge);
                        if !new_barriers.is_empty() {
                            match portal
                                .set_pointer_barriers(
                                    &session,
                                    &new_barriers,
                                    new_zones.zone_set(),
                                    SetPointerBarriersOptions::default(),
                                )
                                .await
                            {
                                Ok(req) => {
                                    if let Ok(resp) = req.response() {
                                        if !resp.failed_barriers().is_empty() {
                                            warn!(failed = ?resp.failed_barriers(), "some updated InputCapture barriers failed");
                                        }
                                    }
                                    if let Err(e) = portal.enable(&session, EnableOptions::default()).await {
                                        warn!("failed to re-enable InputCapture after ZonesChanged: {e}");
                                        set_portal_status(&status, format!("Failed to re-arm barriers: {e}"));
                                        break;
                                    } else {
                                        set_portal_status(&status, format!("Armed: {}", edge.label_en()));
                                        debug!("updated and re-enabled InputCapture pointer barriers after monitor layout change");
                                    }
                                }
                                Err(e) => warn!("SetPointerBarriers after ZonesChanged failed: {e}"),
                            }
                        }
                    }
                }
            }
            Some(item) = ei_stream.next() => {
                match item {
                    Ok(EiEvent::SeatAdded(ev)) => {
                        ev.seat.bind_capabilities(
                            DeviceCapability::Pointer
                                | DeviceCapability::PointerAbsolute
                                | DeviceCapability::Button
                                | DeviceCapability::Scroll
                                | DeviceCapability::Keyboard,
                        );
                        let _ = ei_ctx.flush();
                    }
                    Ok(EiEvent::PointerMotion(m)) if captured => {
                        virt_x += m.dx;
                        virt_y += m.dy;

                        // Natural edge return back to Linux desktop!
                        let returned = match edge {
                            PchEdge::Right => virt_x < -10.0,
                            PchEdge::Left => virt_x > VIRT_W + 10.0,
                            PchEdge::Top => virt_y > VIRT_H + 10.0,
                            PchEdge::Bottom => virt_y < -10.0,
                        };
                        if returned {
                            let mut ropts = ReleaseOptions::default();
                            if let Some(aid) = activation_id {
                                ropts = ropts.set_activation_id(aid);
                            }
                            let _ = portal.release(&session, ropts).await;
                            captured = false;
                            let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: false, show_cursor: false });
                            set_portal_status(&status, format!("Armed: {}", edge.label_en()));
                            info!("cursor slid back across return edge -> returned to Linux desktop");
                            continue;
                        }

                        virt_x = virt_x.clamp(0.0, VIRT_W);
                        virt_y = virt_y.clamp(0.0, VIRT_H);

                        let _ = pch_input_tx.send(InputDeviceEvent {
                            r#type: InputDeviceType::KInputDeviceMouse as i32,
                            keycode: 0,
                            down: false,
                            relative: Some(Vector { x: m.dx, y: m.dy, z: 0.0 }),
                            absolute: Some(Vector {
                                x: virt_x / VIRT_W,
                                y: virt_y / VIRT_H,
                                z: 0.0,
                            }),
                        });
                    }
                    Ok(EiEvent::Button(b)) if captured => {
                        let down = b.state == ei::button::ButtonState::Press;
                        let _ = pch_input_tx.send(InputDeviceEvent {
                            r#type: InputDeviceType::KInputDeviceMouse as i32,
                            keycode: b.button as i32,
                            down,
                            relative: None,
                            absolute: None,
                        });
                    }
                    Ok(EiEvent::ScrollDelta(s)) if captured => {
                        let _ = pch_input_tx.send(InputDeviceEvent {
                            r#type: InputDeviceType::KInputDeviceMouse as i32,
                            keycode: 0,
                            down: false,
                            relative: Some(Vector { x: s.dx, y: 0.0, z: -s.dy }),
                            absolute: None,
                        });
                    }
                    Ok(EiEvent::ScrollDiscrete(s)) if captured => {
                        let _ = pch_input_tx.send(InputDeviceEvent {
                            r#type: InputDeviceType::KInputDeviceMouse as i32,
                            keycode: 0,
                            down: false,
                            relative: Some(Vector {
                                x: s.discrete_dx as f32,
                                y: 0.0,
                                z: -(s.discrete_dy as f32) / 120.0,
                            }),
                            absolute: None,
                        });
                    }
                    Ok(EiEvent::KeyboardKey(k)) if captured => {
                        let down = k.state == ei::keyboard::KeyState::Press;
                        // ScrollLock (evdev 70) or Pause (119) acts as emergency release hotkey back to PC!
                        if down && (k.key == 70 || k.key == 119) {
                            let mut ropts = ReleaseOptions::default();
                            if let Some(aid) = activation_id {
                                ropts = ropts.set_activation_id(aid);
                            }
                            let _ = portal.release(&session, ropts).await;
                            captured = false;
                            let _ = cmd_tx.send(TrackingControlCmd::SetPchActive { active: false, show_cursor: false });
                            set_portal_status(&status, format!("Armed: {}", edge.label_en()));
                            info!(key = k.key, "release hotkey pressed -> cursor returned to Linux desktop");
                            continue;
                        }
                        let _ = pch_input_tx.send(InputDeviceEvent {
                            r#type: InputDeviceType::KInputDeviceKeyboardUInput as i32,
                            keycode: k.key as i32,
                            down,
                            relative: None,
                            absolute: None,
                        });
                    }
                    Ok(EiEvent::Disconnected(_)) => break,
                    Err(e) => {
                        debug!("EIS stream error: {e:?}");
                        break;
                    }
                    _ => {}
                }
            }
        }
    }

    if captured {
        let mut ropts = ReleaseOptions::default();
        if let Some(aid) = activation_id {
            ropts = ropts.set_activation_id(aid);
        }
        let _ = portal.release(&session, ropts).await;
    }
    let _ = cmd_tx.send(TrackingControlCmd::SetPchActive {
        active: false,
        show_cursor: false,
    });
    let _ = session.close().await;
    Ok(())
}
