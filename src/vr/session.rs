//! VR Streaming engine (SteamVR / OpenXR mode) + real-time 6DoF, Face & Eye Tracking hub.
//!
//! Supports BOTH:
//! - Live SteamVR game frames captured via our ALVR-style Vulkan layer (`vr-frames.shm`)
//! - Procedural 6DoF-reactive 3D stereo test scene (automatic fallback when SteamVR isn't presenting)
//! - PICO Face Tracking (`FacialSimulationDataEvent`) + Eye Tracking (`EyeTrackingDataEvent`)
//!   with built-in VRChat OSC (`127.0.0.1:9000`) forwarder!

use std::net::SocketAddr;
use std::os::unix::fs::MetadataExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bytes::Bytes;
use serde::Serialize;
use tokio::io::AsyncWriteExt;
use tokio::net::UnixListener;
use tokio::sync::{broadcast, mpsc, watch};
use tracing::{debug, info, trace, warn};

use crate::media::dynamic_packet::{
    DynamicExtension, PicoDynamicHeader, PoseHeader, serialize_dynamic_extension_packet,
};
use crate::media::encoder::{VideoEncoderConfig, spawn_raw_rgb_encoder};
use crate::proto::ps_rpc::package_config::PackageType;
use crate::proto::ps_rpc::{
    ControllerButtonEvent, ControllerStateEvent, DeviceBatteryVolumesEvent, DevicePose,
    DevicePoseEvent, DeviceType, EyeTrackingDataEvent, FacialSimulationDataEvent, FovChangedEvent,
    IpdChangedEvent, SideType, ViewLocationsEvent,
};
use crate::transport::tcp::PeerSender;
use crate::vr::face_tracking::{
    EyeTrackingSnapshot, FaceTrackingSnapshot, OscFaceForwarder, VrcftOutputMode,
    spawn_vrcft_oscquery_service,
};
use crate::vr::steamvr_bridge::SteamVrShmReader;

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

fn now_ns() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as i64
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VrFrameSource {
    /// Use live SteamVR Vulkan capture frames whenever available, else render 6DoF test scene.
    Auto,
    /// Only stream SteamVR Vulkan capture frames.
    SteamVrOnly,
    /// Always render built-in 6DoF-reactive 3D test scene.
    TestScene,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct PoseSnapshot {
    pub active: bool,
    pub timestamp_ns: i64,
    pub position: [f32; 3],
    pub orientation: [f32; 4], // x, y, z, w
    pub linear_velocity: [f32; 3],
    pub angular_velocity: [f32; 3],
    pub location_flags: u64,
}

impl From<&DevicePose> for PoseSnapshot {
    fn from(p: &DevicePose) -> Self {
        let pos = p.position.as_ref();
        let rot = p.rotation.as_ref();
        let lin = p.linear.as_ref().and_then(|m| m.velocity.as_ref());
        let ang = p.angular.as_ref().and_then(|m| m.velocity.as_ref());
        Self {
            active: p.active,
            timestamp_ns: p.timestamp_ns,
            position: pos.map(|v| [v.x, v.y, v.z]).unwrap_or([0.0; 3]),
            orientation: rot
                .map(|q| [q.x, q.y, q.z, q.w])
                .unwrap_or([0.0, 0.0, 0.0, 1.0]),
            linear_velocity: lin.map(|v| [v.x, v.y, v.z]).unwrap_or([0.0; 3]),
            angular_velocity: ang.map(|v| [v.x, v.y, v.z]).unwrap_or([0.0; 3]),
            location_flags: p.location_flags,
        }
    }
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct ControllerSnapshot {
    pub active: bool,
    pub state_bitmask: u32,
    pub joystick_x: f32,
    pub joystick_y: f32,
    pub trigger: f32,
    pub grip: f32,
    pub battery_percent: i32,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct FovSnapshot {
    pub left: f32,
    pub right: f32,
    pub up: f32,
    pub down: f32,
}

#[derive(Debug, Clone, Serialize)]
pub struct VrTrackingState {
    pub hmd: PoseSnapshot,
    pub left_controller_pose: PoseSnapshot,
    pub right_controller_pose: PoseSnapshot,
    pub left_controller: ControllerSnapshot,
    pub right_controller: ControllerSnapshot,
    pub left_fov: FovSnapshot,
    pub right_fov: FovSnapshot,
    pub ipd: f32,
    pub refresh_rate: f32,
    pub hmd_battery_percent: i32,
    pub clock_offset_us: i64,
    pub face: FaceTrackingSnapshot,
    pub eye: EyeTrackingSnapshot,
    pub hand_tracking_active: bool,
}

impl Default for VrTrackingState {
    fn default() -> Self {
        Self {
            hmd: PoseSnapshot {
                orientation: [0.0, 0.0, 0.0, 1.0],
                position: [0.0, 1.6, 0.0],
                ..Default::default()
            },
            left_controller_pose: PoseSnapshot::default(),
            right_controller_pose: PoseSnapshot::default(),
            left_controller: ControllerSnapshot::default(),
            right_controller: ControllerSnapshot::default(),
            left_fov: FovSnapshot {
                left: -0.89,
                right: 0.89,
                up: 0.89,
                down: -0.89,
            },
            right_fov: FovSnapshot {
                left: -0.89,
                right: 0.89,
                up: 0.89,
                down: -0.89,
            },
            ipd: 0.064,
            refresh_rate: 90.0,
            hmd_battery_percent: 100,
            clock_offset_us: 0,
            face: FaceTrackingSnapshot::default(),
            eye: EyeTrackingSnapshot::default(),
            hand_tracking_active: false,
        }
    }
}

/// Shared VR tracking hub receiving 6DoF poses, controller inputs, face tracking & eye tracking.
pub struct VrTrackingHub {
    state: RwLock<VrTrackingState>,
    ipc_tx: broadcast::Sender<String>,
    osc_tx: mpsc::Sender<()>,
    osc_stop_tx: watch::Sender<bool>,
    osc_enabled: AtomicBool,
    osc_target: RwLock<SocketAddr>,
    vrcft_mode: RwLock<VrcftOutputMode>,
    pub steamvr_frames_captured: AtomicU64,
}

impl Drop for VrTrackingHub {
    fn drop(&mut self) {
        let _ = self.osc_stop_tx.send(true);
    }
}

impl VrTrackingHub {
    pub fn new() -> Arc<Self> {
        let (ipc_tx, _) = broadcast::channel(128);
        let (osc_tx, mut osc_rx) = mpsc::channel::<()>(16);
        let (osc_stop_tx, osc_stop_rx) = watch::channel(false);
        let default_osc: SocketAddr = "127.0.0.1:9000".parse().unwrap();

        let hub = Arc::new(Self {
            state: RwLock::new(VrTrackingState::default()),
            ipc_tx,
            osc_tx,
            osc_stop_tx,
            osc_enabled: AtomicBool::new(true),
            osc_target: RwLock::new(default_osc),
            vrcft_mode: RwLock::new(VrcftOutputMode::VrcftStandalone),
            steamvr_frames_captured: AtomicU64::new(0),
        });

        // Background VRCFT / OSC forwarder + OSCQuery mDNS discovery
        let hub_weak = Arc::downgrade(&hub);
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            let mut fwd_stop = osc_stop_rx.clone();
            rt.spawn(async move {
                spawn_vrcft_oscquery_service(osc_stop_rx);
                let mut fwd = OscFaceForwarder::new(default_osc, true);
                loop {
                    tokio::select! {
                        res = fwd_stop.changed() => {
                            if res.is_err() || *fwd_stop.borrow() {
                                break;
                            }
                        }
                        msg = osc_rx.recv() => {
                            if msg.is_none() {
                                break;
                            }
                            let Some(h) = hub_weak.upgrade() else {
                                break;
                            };
                            fwd.set_enabled(h.osc_enabled.load(Ordering::Relaxed));
                            fwd.set_target(*h.osc_target.read().unwrap());
                            fwd.set_mode(*h.vrcft_mode.read().unwrap());
                            let (face, eye) = {
                                let st = h.state.read().unwrap();
                                (st.face.clone(), st.eye.clone())
                            };
                            fwd.send_face_and_eye(&face, &eye).await;
                        }
                    }
                }
            });
        }

        hub
    }

    pub fn shutdown(&self) {
        let _ = self.osc_stop_tx.send(true);
    }

    pub fn set_refresh_rate(&self, fps: f32) {
        self.state.write().unwrap().refresh_rate = fps.clamp(60.0, 144.0);
    }

    pub fn set_osc_config(&self, enabled: bool, target: SocketAddr) {
        self.osc_enabled.store(enabled, Ordering::Relaxed);
        *self.osc_target.write().unwrap() = target;
    }

    pub fn set_vrcft_mode(&self, mode: VrcftOutputMode) {
        *self.vrcft_mode.write().unwrap() = mode;
    }

    pub fn snapshot(&self) -> VrTrackingState {
        self.state.read().unwrap().clone()
    }

    pub fn update_clock_offset(&self, offset_us: i64) {
        self.state.write().unwrap().clock_offset_us = offset_us;
    }

    pub fn on_device_pose(&self, ev: &DevicePoseEvent) {
        {
            let mut st = self.state.write().unwrap();
            for p in &ev.pose_arr {
                let dev = DeviceType::try_from(p.device_type).unwrap_or(DeviceType::KDeviceTypeUndef);
                let side = p
                    .hand_side
                    .and_then(|s| SideType::try_from(s).ok())
                    .unwrap_or(SideType::KSideUndef);
                match (dev, side) {
                    (DeviceType::KDeviceTypeHead, _) | (DeviceType::KDeviceTypeHeadBackup, _) => {
                        st.hmd = PoseSnapshot::from(p);
                        trace!(pos = ?st.hmd.position, rot = ?st.hmd.orientation, "HMD 6DoF pose");
                    }
                    (DeviceType::KDeviceTypeHandController, SideType::KSideLeft) => {
                        st.left_controller_pose = PoseSnapshot::from(p);
                    }
                    (DeviceType::KDeviceTypeHandController, SideType::KSideRight) => {
                        st.right_controller_pose = PoseSnapshot::from(p);
                    }
                    _ => {}
                }
            }
        }
        self.broadcast_ipc();
    }

    pub fn on_view_locations(&self, ev: &ViewLocationsEvent) {
        trace!(views = ev.pose_arr.len(), ts = ev.timestamp_ns, "ViewLocationsEvent");
    }

    pub fn on_controller_button(&self, ev: &ControllerButtonEvent) {
        {
            let mut st = self.state.write().unwrap();
            let target = match SideType::try_from(ev.hand_side).ok() {
                Some(SideType::KSideLeft) => &mut st.left_controller,
                Some(SideType::KSideRight) => &mut st.right_controller,
                _ => return,
            };
            target.active = ev.active;
            target.state_bitmask = ev.state;
            target.joystick_x = ev.joystick_x;
            target.joystick_y = ev.joystick_y;
            target.trigger = ev.trigger_value;
            target.grip = ev.grip_value;
        }
        self.broadcast_ipc();
    }

    pub fn on_controller_state(&self, ev: &ControllerStateEvent) {
        let mut st = self.state.write().unwrap();
        for c in &ev.states {
            match SideType::try_from(c.side_type).ok() {
                Some(SideType::KSideLeft) => {
                    st.left_controller.active = c.active;
                    st.left_controller.battery_percent = c.battery_percent;
                }
                Some(SideType::KSideRight) => {
                    st.right_controller.active = c.active;
                    st.right_controller.battery_percent = c.battery_percent;
                }
                _ => {}
            }
        }
    }

    pub fn on_fov_changed(&self, ev: &FovChangedEvent) {
        let mut st = self.state.write().unwrap();
        for f in &ev.fov_infos {
            let snap = FovSnapshot {
                left: f.left,
                right: f.right,
                up: f.up,
                down: f.down,
            };
            match SideType::try_from(f.eye_side).ok() {
                Some(SideType::KSideLeft) => st.left_fov = snap,
                Some(SideType::KSideRight) => st.right_fov = snap,
                Some(SideType::KSideBoth) => {
                    st.left_fov = snap.clone();
                    st.right_fov = snap;
                }
                _ => {}
            }
        }
        info!(left = ?st.left_fov, right = ?st.right_fov, "HMD FOV updated");
    }

    pub fn on_ipd_changed(&self, ev: &IpdChangedEvent) {
        self.state.write().unwrap().ipd = ev.ipd;
        info!(ipd_mm = ev.ipd * 1000.0, "HMD IPD updated");
    }

    pub fn on_battery_volumes(&self, ev: &DeviceBatteryVolumesEvent) {
        let mut st = self.state.write().unwrap();
        for b in &ev.device_battery_volume {
            if b.device_type == DeviceType::KDeviceTypeHead as i32 {
                st.hmd_battery_percent = b.battery_percent;
            }
        }
    }

    pub fn on_face_tracking(&self, ev: &FacialSimulationDataEvent) {
        {
            let mut st = self.state.write().unwrap();
            st.face.update_from_proto(ev);
        }
        let _ = self.osc_tx.try_send(());
        self.broadcast_ipc();
    }

    pub fn on_eye_tracking(&self, ev: &EyeTrackingDataEvent) {
        {
            let mut st = self.state.write().unwrap();
            st.eye.update_from_proto(ev);
        }
        let _ = self.osc_tx.try_send(());
        self.broadcast_ipc();
    }

    pub fn set_hand_tracking_active(&self, active: bool) {
        self.state.write().unwrap().hand_tracking_active = active;
    }

    fn broadcast_ipc(&self) {
        if self.ipc_tx.receiver_count() > 0 {
            if let Ok(line) = serde_json::to_string(&self.snapshot()) {
                let _ = self.ipc_tx.send(line);
            }
        }
    }

    /// Spawn a Unix domain socket server streaming live 6DoF + face/eye tracking JSON lines.
    pub fn spawn_ipc_server(
        self: &Arc<Self>,
        sock_path: PathBuf,
        mut stop_rx: watch::Receiver<bool>,
    ) {
        let hub = Arc::clone(self);
        tokio::spawn(async move {
            let _ = std::fs::remove_file(&sock_path);
            let listener = match UnixListener::bind(&sock_path) {
                Ok(l) => l,
                Err(e) => {
                    warn!(path = %sock_path.display(), "failed to bind VR JSON IPC socket: {e}");
                    return;
                }
            };
            let bound_id = std::fs::metadata(&sock_path)
                .ok()
                .map(|m| (m.dev(), m.ino()));
            info!(path = %sock_path.display(), "VR 6DoF + Face/Eye tracking JSON IPC listening");
            loop {
                tokio::select! {
                    res = stop_rx.changed() => {
                        if res.is_err() || *stop_rx.borrow() {
                            break;
                        }
                    }
                    accept_res = listener.accept() => {
                        match accept_res {
                            Ok((mut stream, _)) => {
                                let mut rx = hub.ipc_tx.subscribe();
                                let mut client_stop = stop_rx.clone();
                                tokio::spawn(async move {
                                    loop {
                                        tokio::select! {
                                            res = client_stop.changed() => {
                                                if res.is_err() || *client_stop.borrow() {
                                                    break;
                                                }
                                            }
                                            msg = rx.recv() => {
                                                match msg {
                                                    Ok(line) => {
                                                        if stream.write_all(line.as_bytes()).await.is_err()
                                                            || stream.write_all(b"\n").await.is_err()
                                                        {
                                                            break;
                                                        }
                                                    }
                                                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                                                    Err(broadcast::error::RecvError::Closed) => break,
                                                }
                                            }
                                        }
                                    }
                                });
                            }
                            Err(e) => {
                                debug!("VR IPC accept error: {e}");
                                break;
                            }
                        }
                    }
                }
            }
            if let Some(id) = bound_id {
                if std::fs::metadata(&sock_path)
                    .ok()
                    .map(|m| (m.dev(), m.ino()))
                    == Some(id)
                {
                    let _ = std::fs::remove_file(&sock_path);
                }
            }
            debug!("VR JSON IPC server stopped");
        });
    }
}

/// Exact render/capture-time pose metadata paired 1:1 with each raw frame sent into the encoder,
/// ensuring accurate HMD Asynchronous TimeWarp (ATW) without pose drift across encode latency!
#[derive(Clone, Copy)]
struct FramePoseMeta {
    pose: PoseHeader,
    pose_ts: i64,
    capture_ns: i64,
    gaze: [f32; 2],
}

/// Spawn synchronized dual-eye VR streaming (`left_eye` + `right_eye`) fed by SteamVR's
/// Direct Mode / Vulkan Capture SHM (`vr-frames.shm`) with automatic 6DoF test-scene fallback!
pub fn spawn_vr_stereo_streamer(
    left_channel: u8,
    right_channel: u8,
    package_type: PackageType,
    frame_source: VrFrameSource,
    mut per_eye_cfg: VideoEncoderConfig,
    hub: Arc<VrTrackingHub>,
    sender: PeerSender,
    left_kf_rx: mpsc::Receiver<()>,
    right_kf_rx: mpsc::Receiver<()>,
    stop_rx: watch::Receiver<bool>,
) {
    per_eye_cfg.width = (per_eye_cfg.width.max(320)) & !1;
    per_eye_cfg.height = (per_eye_cfg.height.max(320)) & !1;
    per_eye_cfg.fps = per_eye_cfg.fps.clamp(30, 144);

    let (left_raw_tx, left_raw_rx) = mpsc::channel::<(Vec<u8>, FramePoseMeta)>(3);
    let (right_raw_tx, right_raw_rx) = mpsc::channel::<(Vec<u8>, FramePoseMeta)>(3);

    // Spawn dedicated NVENC/VAAPI/SW encoder + packetizer for each eye
    spawn_eye_encode_and_send(
        "left_eye",
        true,
        left_channel,
        package_type,
        per_eye_cfg.clone(),
        Arc::clone(&hub),
        sender.clone(),
        left_raw_rx,
        left_kf_rx,
        stop_rx.clone(),
    );
    spawn_eye_encode_and_send(
        "right_eye",
        false,
        right_channel,
        package_type,
        per_eye_cfg.clone(),
        Arc::clone(&hub),
        sender,
        right_raw_rx,
        right_kf_rx,
        stop_rx.clone(),
    );

    // Run CPU-heavy SHM pixel scaling / 6DoF test-scene rendering on a dedicated OS thread
    // so Tokio async network & RPC workers are never starved!
    let w = per_eye_cfg.width as usize;
    let h = per_eye_cfg.height as usize;
    let fps = per_eye_cfg.fps.max(1);
    let stop_prod = stop_rx;

    let _ = std::thread::Builder::new()
        .name("pico-vr-capture".into())
        .spawn(move || {
            let mut shm_reader = if frame_source != VrFrameSource::TestScene {
                match SteamVrShmReader::open_or_create() {
                    Ok(r) => Some(r),
                    Err(e) => {
                        warn!("failed to open SteamVR SHM frame buffer ({e}); falling back to test scene");
                        None
                    }
                }
            } else {
                None
            };

            let frame_interval = Duration::from_nanos(1_000_000_000 / fps as u64);
            let mut next_tick = Instant::now();
            let mut frame_no: u32 = 0;
            let mut last_shm_frame_at = Instant::now() - Duration::from_secs(10);

            while !*stop_prod.borrow() {
                if left_raw_tx.is_closed() && right_raw_tx.is_closed() {
                    break;
                }

                let snap = hub.snapshot();
                let capture_ns = now_ns();
                let pose_hdr = PoseHeader {
                    orientation: snap.hmd.orientation,
                    position: snap.hmd.position,
                };
                let pose_ts = if snap.hmd.timestamp_ns > 0 {
                    snap.hmd.timestamp_ns
                } else {
                    capture_ns
                };

                let mut pushed_real = false;
                if let Some(reader) = shm_reader.as_mut() {
                    if let Some((left_rgb, right_rgb, shm_ts)) = reader.try_read_stereo_rgb(w, h) {
                        let meta_ts = if shm_ts > 0 { shm_ts } else { capture_ns };
                        let _ = left_raw_tx.try_send((
                            left_rgb,
                            FramePoseMeta {
                                pose: pose_hdr,
                                pose_ts,
                                capture_ns: meta_ts,
                                gaze: snap.eye.left_gaze_2d,
                            },
                        ));
                        let _ = right_raw_tx.try_send((
                            right_rgb,
                            FramePoseMeta {
                                pose: pose_hdr,
                                pose_ts,
                                capture_ns: meta_ts,
                                gaze: snap.eye.right_gaze_2d,
                            },
                        ));
                        hub.steamvr_frames_captured.fetch_add(1, Ordering::Relaxed);
                        last_shm_frame_at = Instant::now();
                        pushed_real = true;
                    }
                }

                if !pushed_real
                    && frame_source != VrFrameSource::SteamVrOnly
                    && last_shm_frame_at.elapsed() > Duration::from_millis(500)
                {
                    let left_rgb =
                        render_vr_horizon_frame(w, h, &snap.hmd.orientation, -0.5, frame_no);
                    let right_rgb =
                        render_vr_horizon_frame(w, h, &snap.hmd.orientation, 0.5, frame_no);
                    let _ = left_raw_tx.try_send((
                        left_rgb,
                        FramePoseMeta {
                            pose: pose_hdr,
                            pose_ts,
                            capture_ns,
                            gaze: snap.eye.left_gaze_2d,
                        },
                    ));
                    let _ = right_raw_tx.try_send((
                        right_rgb,
                        FramePoseMeta {
                            pose: pose_hdr,
                            pose_ts,
                            capture_ns,
                            gaze: snap.eye.right_gaze_2d,
                        },
                    ));
                }

                frame_no = frame_no.wrapping_add(1);
                next_tick += frame_interval;
                let now = Instant::now();
                if next_tick > now {
                    std::thread::sleep(next_tick - now);
                } else {
                    next_tick = now;
                }
            }
            debug!("VR stereo frame producer thread exited");
        });
}

#[allow(clippy::too_many_arguments)]
fn spawn_eye_encode_and_send(
    eye_name: &'static str,
    is_left: bool,
    video_channel: u8,
    package_type: PackageType,
    cfg: VideoEncoderConfig,
    hub: Arc<VrTrackingHub>,
    sender: PeerSender,
    raw_rx: mpsc::Receiver<(Vec<u8>, FramePoseMeta)>,
    keyframe_rx: mpsc::Receiver<()>,
    mut stop_rx: watch::Receiver<bool>,
) {
    tokio::spawn(async move {
        let (enc_tx, mut enc_rx) = mpsc::channel::<(Bytes, Option<FramePoseMeta>)>(8);
        spawn_raw_rgb_encoder(cfg.clone(), raw_rx, enc_tx, keyframe_rx, stop_rx.clone());

        info!(
            eye = eye_name,
            channel = video_channel,
            width = cfg.width,
            height = cfg.height,
            fps = cfg.fps,
            bitrate_kbps = cfg.bitrate_kbps,
            "VR eye encoder pipeline active"
        );

        let mut frame_index: u32 = 1;
        loop {
            tokio::select! {
                res = stop_rx.changed() => {
                    if res.is_err() || *stop_rx.borrow() {
                        info!(eye = eye_name, channel = video_channel, "stopping VR eye video stream");
                        break;
                    }
                }
                maybe_au = enc_rx.recv() => {
                    let Some((au, maybe_meta)) = maybe_au else {
                        debug!(eye = eye_name, channel = video_channel, "VR eye encoder channel closed");
                        break;
                    };
                    let t_ms = now_ms();
                    let t_ns = now_ns();
                    let meta = maybe_meta.unwrap_or_else(|| {
                        let snap = hub.snapshot();
                        FramePoseMeta {
                            pose: PoseHeader {
                                orientation: snap.hmd.orientation,
                                position: snap.hmd.position,
                            },
                            pose_ts: if snap.hmd.timestamp_ns > 0 {
                                snap.hmd.timestamp_ns
                            } else {
                                t_ns
                            },
                            capture_ns: t_ns,
                            gaze: if is_left {
                                snap.eye.left_gaze_2d
                            } else {
                                snap.eye.right_gaze_2d
                            },
                        }
                    });

                    let pkt = match package_type {
                        PackageType::KDynamicExtension => {
                            let exts = [
                                DynamicExtension::LayerInfo(meta.pose),
                                DynamicExtension::TimeStatics {
                                    pose_generated_timestamp_ns: meta.pose_ts,
                                    capture_start_timestamp_ns: meta.capture_ns,
                                    present_time_cost_ns: 0,
                                },
                                DynamicExtension::CodecInfo {
                                    start_timestamp_ms: t_ms,
                                    finish_timestamp_ms: t_ms,
                                },
                                DynamicExtension::GazePoint2D {
                                    x: meta.gaze[0],
                                    y: meta.gaze[1],
                                },
                            ];
                            serialize_dynamic_extension_packet(frame_index, &exts, &au)
                        }
                        PackageType::KRaw => au,
                        _ => {
                            let hdr = PicoDynamicHeader {
                                frame_index,
                                pose: meta.pose,
                                gaze_x: meta.gaze[0],
                                gaze_y: meta.gaze[1],
                                timestamp_ns: meta.pose_ts,
                                stat_encode_start: 0,
                                stat_encode_finish: 0,
                                stat_present_cost: 0,
                            };
                            hdr.serialize(&au)
                        }
                    };
                    sender.try_send_video(video_channel, pkt);
                    frame_index = frame_index.wrapping_add(1);
                }
            }
        }
    });
}

/// Fast CPU procedural stereo VR sky/grid renderer reacting to real-time HMD yaw & pitch.
fn render_vr_horizon_frame(
    width: usize,
    height: usize,
    quat: &[f32; 4],
    eye_offset: f32,
    frame_no: u32,
) -> Vec<u8> {
    let [qx, qy, qz, qw] = *quat;
    let sinp = (2.0 * (qw * qx - qy * qz)).clamp(-1.0, 1.0);
    let pitch = sinp.asin();
    let yaw = (2.0 * (qw * qy + qx * qz)).atan2(1.0 - 2.0 * (qx * qx + qy * qy));

    let horizon_y = ((0.5 + pitch * 0.45) * height as f32) as i32;
    let yaw_px = ((yaw * 220.0 + eye_offset * 40.0) as i32).rem_euclid(128);
    let pulse = ((frame_no % 120) as i32 - 60).unsigned_abs() as u8;

    let mut rgb = vec![0u8; width * height * 3];
    for y in 0..height {
        let row_off = y * width * 3;
        let is_sky = (y as i32) < horizon_y;
        let is_horizon = ((y as i32) - horizon_y).abs() <= 2;
        for x in 0..width {
            let px = row_off + x * 3;
            if is_horizon {
                rgb[px] = 255;
                rgb[px + 1] = 210;
                rgb[px + 2] = 60;
            } else if is_sky {
                let g = ((y * 120) / height.max(1)) as u8;
                rgb[px] = 18;
                rgb[px + 1] = 40 + g / 2;
                rgb[px + 2] = 90 + g;
            } else {
                let gx = ((x as i32 + yaw_px) & 63) < 3;
                let gy = (((y as i32 - horizon_y) * 2) & 63) < 3;
                if gx || gy {
                    rgb[px] = 40 + pulse;
                    rgb[px + 1] = 200;
                    rgb[px + 2] = 180;
                } else {
                    rgb[px] = 22;
                    rgb[px + 1] = 28;
                    rgb[px + 2] = 36;
                }
            }
        }
    }
    rgb
}
