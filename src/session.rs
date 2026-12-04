//! Complete PICO Connect v20.6.7 Peer Session state machine.
//!
//! Drives the entire wire protocol over an established TCP or USB multiplexed transport:
//! - Channel 0: `ps_rpc::StreamingServer` (peer handshake, KeepAlive, NTP ClockSync,
//!   `AllocateSwitchChannelEvent` for `"PICOConnect"`)
//! - Switch Channel (e.g. ch 1): `ps_rpc::EventServer` for all PICO Connect Desktop & VR RPCs
//! - Dynamic Media Channels:
//!   - Desktop video channel(s) + HMD keyframe back-channel (`0xBD 0x01`)
//!   - VR dual-eye video channels (`left_eye`, `right_eye`) + HMD keyframe back-channel
//!   - Audio speaker channel (`kSend`, PC -> HMD 48kHz s16le stereo PCM)
//!   - Audio mic channel (`kReceive`, HMD -> PC 48kHz s16le stereo PCM)
//!   - VR `EventStream` channel (`EventServer`, 6DoF poses, controller buttons, FOV/IPD, haptics)

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

use bytes::Bytes;
use prost::Message;
use tokio::sync::{broadcast, mpsc, watch};
use tracing::{debug, info, trace, warn};
use uuid::Uuid;

use crate::desktop::capture::spawn_desktop_video_streamer;
use crate::desktop::display::{apply_os_display_layout, detect_displays};
use crate::desktop::input::VirtualInputDevice;
use crate::desktop::virtual_display::VirtualDisplayManager;
use crate::media::audio::{
    AUDIO_CHANNELS, AUDIO_SAMPLE_DEPTH, AUDIO_SAMPLE_RATE, spawn_audio_receiver, spawn_audio_sender,
};
use crate::media::dynamic_packet::{CONTROL_REQUEST_KEYFRAME, parse_control_packet};
use crate::media::encoder::{CaptureSource, EncoderBackend, VideoEncoderConfig};
use crate::proto::ps_rpc::audio_codec_config::AudioCodecType;
use crate::proto::ps_rpc::package_config::PackageType;
use crate::proto::ps_rpc::pico_connect::{
    AddVirtualDisplayRequest, AddVirtualDisplayResponse, ApplyConnectPermissionRequest,
    ApplyConnectPermissionResponse, ChangeConfigEvent, ChangeDisplayStreamingParamRequest,
    ChangeDisplayStreamingParamResponse, ChangeDisplayWindowLayoutEvent, ChangeFrameRateEvent,
    ChangeHalfFrameRateFlagEvent, ClipboardUpdateEvent, CloseDisplayRequest, CloseDisplayResponse,
    ConnectToExternalDeviceRequest, ConnectToExternalDeviceResponse, DesktopStreamingHmdEvent,
    DisconnectFromPeerDeviceRequest, DisconnectFromPeerDeviceResponse, DisplayInfo,
    DisplayStreamingParam, DynamicCommandEvent, GetSteamVrStateRequest,
    GetSteamVrStateResponse, InitializeSteamVrDriverRequest, InitializeSteamVrDriverResponse,
    InputDeviceEvent, LaunchDisplayRequest, LaunchDisplayResponse, LaunchSteamVrRequest,
    LaunchSteamVrResponse, MotionEvent, MultiMotionEvent, MultipleTouchEvent, PchActiveEvent,
    PchEnableEvent, PchRequestEvent, PchWindowMapEvent, PicoConnectAppInfo, PicoConnectStateType,
    ResetConnectPermissionEvent, Resolution, SetDisplayResolutionRequest,
    SetDisplayResolutionResponse, SetPrivacyModeRequest,
    SetPrivacyModeResponse, SetStreamingSessionParamRequest, SetStreamingSessionParamResponse,
    StartDisplayDetectRequest, StartDisplayDetectResponse, StartDisplayStreamingRequest,
    StartDisplayStreamingResponse, StartSteamVrDriverRequest, StartSteamVrDriverResponse,
    StartSteamVrStreamingRequest, StartSteamVrStreamingResponse, SteamVrState,
    StopDisplayDetectRequest, StopDisplayDetectResponse, StopDisplayStreamingRequest,
    StopDisplayStreamingResponse, StopSteamVrDriverRequest, StopSteamVrDriverResponse,
    StopSteamVrStreamingRequest, StopSteamVrStreamingResponse, StreamingContentType,
    UpdateDesktopStreamingStatisticsEvent, UpdateDisplayLayoutEvent,
    UpdateStreamingStatisticsEvent,
};
use crate::proto::ps_rpc::video_codec_config::{VideoBitDepth, VideoCodecType};
use crate::proto::ps_rpc::{
    AllocateSwitchChannelEvent, AudioCodecConfig, AudioStream, ChangeEyeTrackingStateEvent,
    ChangeFaceTrackingStateEvent, ChangeHandTrackingStateEvent, ClockSyncReq, ClockSyncResp,
    CompatibleConnectPeerServiceReq, CompatibleConnectPeerServiceResp,
    CompatibleServiceEventNotify, ConnectPeerServiceReq, ConnectPeerServiceResp, ConnectionConfig,
    ConnectionType, ControllerButtonEvent, ControllerStateEvent, ControllerVibrationEvent,
    CreateSessionReq, CreateSessionResp, DeviceBatteryVolumesEvent, DeviceInfo, DevicePoseEvent,
    Direction, DisconnectPeerServiceReq, DisconnectPeerServiceResp, EventMessage, EventStream,
    EyeTrackingDataEvent, FacialSimulationDataEvent, FovChangedEvent, HandJointLocationsEvent,
    IpdChangedEvent, KeepAliveReq, KeepAliveResp, PackageConfig, ReleaseSwitchChannelEvent,
    ServiceInfo, SessionParam, StreamingServiceType, UpdateSessionStateReq,
    UpdateSessionStateResp, VideoCodecConfig, VideoStream, ViewLocationsEvent,
};
use crate::proto::{err_result, event_types, make_event_message, ok_result};
use crate::rpc::wire::{
    RpcMessage, decode_rpc, encode_notify_proto, encode_request_proto, encode_response_proto,
    event_cmd, streaming_cmd,
};
use crate::runtime::{ConnectedPeerInfo, RuntimeState, TrackingControlCmd, push_runtime_log};
use crate::transport::{CHANNEL_RPC_MAIN, TransportPacket, tcp::PeerSender};
use crate::vr::face_tracking::{FaceTrackingMode, VrcftOutputMode};
use crate::vr::session::{VrFrameSource, VrTrackingHub, spawn_vr_stereo_streamer};
use crate::vr::steamvr_install::write_driver_full_config;

fn now_us() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_micros() as i64
}

fn now_ms() -> i64 {
    now_us() / 1000
}

#[derive(Debug, Clone)]
pub struct ServerConfig {
    pub service_id: String,
    pub device_id: String,
    pub device_name: String,
    /// Advertised OS type (`"Windows"` enables BOTH Desktop & VR modes on PICO headsets).
    pub device_os_type: String,
    pub codec: VideoCodecType,
    pub encoder_backend: EncoderBackend,
    pub capture_source: CaptureSource,
    pub desktop_fps: u32,
    pub desktop_bitrate_kbps: u32,
    pub vr_width: u32,
    pub vr_height: u32,
    pub vr_fps: u32,
    pub vr_bitrate_kbps: u32,
    /// Official PICO Connect VR resolution preset key (`"smooth"`, `"sd"`, `"hd"`, `"ultra"`,
    /// `"uhd"`, `"uhdplus"`, `"legend"`, `"legendplus"`).
    pub vr_resolution_preset: String,
    /// Enable 10-bit HEVC encoding (`VideoBitDepth::K10Bit`, only active when codec is H.265).
    pub bit_depth_10: bool,
    /// Enable SSW / ASW half-frame-rate interpolation on headset (`game.asw` + `half_frame_rate_flag`).
    pub asw_enabled: bool,
    /// Enable headset-side Super Resolution (`game.superResolution` + `lab.superResolution`).
    pub super_resolution: bool,
    /// VR sharpening intensity `0..=100` (official default: 75).
    pub sharpen_rate: u32,
    /// Desktop sharpening intensity `0..=100` (official default: 0).
    pub desktop_sharpen_rate: u32,
    /// Display gamma `0.5..=1.5` (official default: 1.0).
    pub gamma: f32,
    /// Color mode (`"default"`, `"vivid"`, `"bright"`, `"natural"`).
    pub color_mode: String,
    /// Dynamic / auto bitrate flag (`game.autoBitrate`).
    /// NOTE: Currently forwarded in `config_json` only. Official companion `UdpProbeSession`
    /// (`SessionParam.udp_probe`) + dynamic mid-stream encoder bitrate ABR (`AbrSessionRuntime`)
    /// is not yet implemented; Wi-Fi TCP congestion recovery currently uses Linux `TCP_INFO` +
    /// stale video queue purging + IDR keyframe resync in `transport::tcp`.
    pub auto_bitrate: bool,
    /// Frame buffering for jitter smoothing (`game.frameBuffer`).
    pub frame_buffer: bool,
    /// Show headset performance overlay (`game.performancePanel`).
    pub performance_panel: bool,
    /// Enable PC-to-HMD reverse keyboard/mouse sharing (PCH / 鼠标跨屏联动).
    pub pch_enabled: bool,
    /// When true, layout changes from HMD (`ChangeDisplayWindowLayoutEvent`) or GUI are also
    /// applied to the Linux desktop via `kscreen-doctor` (KDE Wayland) or `xrandr` (X11).
    pub sync_layout_to_os: bool,
    pub package_type: PackageType,
    pub vr_frame_source: VrFrameSource,
    pub enable_face_tracking: bool,
    pub face_tracking_mode: FaceTrackingMode,
    pub vrcft_output_mode: VrcftOutputMode,
    pub enable_eye_tracking: bool,
    pub enable_hand_tracking: bool,
    /// Enable lossless DisplayPort Direct Mode (DP-VR: 5176x2804@90Hz via Vulkan DRM Lease,
    /// zero video channels over USB, 4-row in-frame metadata shader).
    pub dpvr_mode: bool,
    /// Official PICO DP-VR clarity mode: 1 = 2800x2588, 2 = 4200x3882 (AADT), 3 = 5600x5176 (ET-AADT).
    pub dpvr_clarity_mode: u32,
    /// Official PICO DP-VR color mode: `"default"`, `"none"`, `"rec2020"`, `"hsv1_4"`.
    pub dpvr_color_mode: String,
    /// DP-VR display gamma `0.5..=1.5`.
    pub dpvr_gamma: f32,
    /// DP-VR eye panel rotation inside 5176x2800 active frame: 0=90° CW, 1=90° CCW, 2=0°, 3=180°.
    pub dpvr_rotation: u32,
    pub osc_enabled: bool,
    pub osc_target: SocketAddr,
}

impl Default for ServerConfig {
    fn default() -> Self {
        Self {
            service_id: format!("xre_{}", &Uuid::new_v4().to_string()[..8]),
            device_id: Uuid::new_v4().to_string(),
            device_name: "Linux-PICO-Host".to_string(),
            device_os_type: "Windows".to_string(),
            codec: VideoCodecType::KH265,
            encoder_backend: EncoderBackend::Auto,
            capture_source: CaptureSource::Auto,
            desktop_fps: 60,
            desktop_bitrate_kbps: 30_000,
            vr_width: 2592,
            vr_height: 2592,
            vr_fps: 90,
            vr_bitrate_kbps: 150_000,
            vr_resolution_preset: "ultra".to_string(),
            bit_depth_10: false,
            asw_enabled: false,
            super_resolution: false,
            sharpen_rate: 75,
            desktop_sharpen_rate: 0,
            gamma: 1.0,
            color_mode: "default".to_string(),
            auto_bitrate: false,
            frame_buffer: true,
            performance_panel: false,
            pch_enabled: true,
            sync_layout_to_os: false,
            package_type: PackageType::KDynamicExtension,
            vr_frame_source: VrFrameSource::Auto,
            enable_face_tracking: true,
            face_tracking_mode: FaceTrackingMode::HybridFaceAndLips,
            vrcft_output_mode: VrcftOutputMode::VrcftStandalone,
            enable_eye_tracking: true,
            enable_hand_tracking: true,
            dpvr_mode: false,
            dpvr_clarity_mode: 3,
            dpvr_color_mode: "default".to_string(),
            dpvr_gamma: 1.0,
            dpvr_rotation: 0,
            osc_enabled: true,
            osc_target: "127.0.0.1:9000".parse().unwrap(),
        }
    }
}

impl ServerConfig {
    /// Official PICO Connect v20.6.7 maximum VR bitrate per codec (`E(codec)` in `index.js`):
    /// - AVC (H.264): 1000 Mbps (`1_000_000` kbps)
    /// - HEVC (H.265) / AV1: 600 Mbps (`600_000` kbps)
    pub fn max_vr_bitrate_kbps(&self) -> u32 {
        match self.codec {
            VideoCodecType::KH264 => 1_000_000,
            _ => 600_000,
        }
    }

    pub fn effective_bit_depth(&self) -> u32 {
        if self.bit_depth_10 && self.codec == VideoCodecType::KH265 {
            10
        } else {
            8
        }
    }
    pub fn local_device_info(&self) -> DeviceInfo {
        DeviceInfo {
            device_id: self.device_id.clone(),
            device_name: self.device_name.clone(),
            device_os_type: self.device_os_type.clone(),
            device_version: "20.6.7.8".to_string(),
        }
    }

    pub fn local_service_info(&self) -> ServiceInfo {
        ServiceInfo {
            service_id: self.service_id.clone(),
            service_name: "StreamingServiceExternal".to_string(),
            service_version: "2.5.6.7".to_string(),
            service_type: StreamingServiceType::KStreamingServiceMrExternal as i32,
        }
    }

    pub fn app_info(&self) -> PicoConnectAppInfo {
        PicoConnectAppInfo {
            app_version_code: 20_06_07_08,
            app_version_name: "20.6.7.8".to_string(),
            platform_type: self.device_os_type.clone(),
            platform_version_name: "Linux".to_string(),
            cpu_model: "Linux x86_64".to_string(),
            memory_size: "32GB".to_string(),
            graphics_card: "NVIDIA/Linux GPU".to_string(),
            device_id: self.device_id.as_bytes().to_vec(),
        }
    }

    pub fn effective_dp_mode(&self) -> u32 {
        if self.dpvr_mode {
            self.dpvr_clarity_mode.clamp(1, 3)
        } else {
            0
        }
    }

    pub fn effective_vr_fps(&self) -> u32 {
        if self.dpvr_mode {
            90
        } else {
            self.vr_fps.clamp(30, 144)
        }
    }

    pub fn effective_vr_resolution(&self) -> (u32, u32) {
        match self.effective_dp_mode() {
            1 => (2800, 2588),
            2 => (4200, 3882),
            3 => (5600, 5176),
            _ => (self.vr_width.clamp(320, 8192) & !1, self.vr_height.clamp(320, 8192) & !1),
        }
    }

    /// Exact official PICO Connect v20.6.7 nested `config_json` schema (`game`, `desktop`, `general`, `lab`),
    /// verified directly from official `PICOConnect-v20.6.7.8` Electron `index.js`.
    pub fn default_config_json(&self) -> String {
        let codec_str = match self.codec {
            VideoCodecType::KH265 => "hevc",
            VideoCodecType::KAv1 => "av1",
            _ => "avc",
        };
        let mbps = (self.vr_bitrate_kbps / 1000).clamp(20, self.max_vr_bitrate_kbps() / 1000);
        let bit_depth = self.effective_bit_depth();
        let sharpen = self.sharpen_rate.min(100);
        let desk_sharpen = self.desktop_sharpen_rate.min(100);
        let gamma = if self.gamma.is_finite() {
            self.gamma.clamp(0.5, 1.5)
        } else {
            1.0
        };
        let dpvr_gamma = if self.dpvr_gamma.is_finite() {
            self.dpvr_gamma.clamp(0.5, 1.5)
        } else {
            1.0
        };
        let ft_mode = if self.enable_face_tracking {
            self.face_tracking_mode as i32
        } else {
            0
        };

        serde_json::json!({
            "game": {
                "resolution": self.vr_resolution_preset,
                "bitrate": {
                    "smooth": mbps,
                    "sd": mbps,
                    "hd": mbps,
                    "ultra": mbps,
                    "uhd": mbps,
                    "uhdplus": mbps,
                    "legend": mbps,
                    "legendplus": mbps
                },
                "autoBitrate": self.auto_bitrate,
                "frameBuffer": self.frame_buffer,
                "codec": codec_str,
                "bitDepth": bit_depth,
                "asw": self.asw_enabled && !self.dpvr_mode,
                "sharpenRate": sharpen,
                "superResolution": self.super_resolution,
                "gamma": gamma,
                "colorMode": self.color_mode,
                "handTracking": self.enable_hand_tracking,
                "performancePanel": self.performance_panel,
                "dpMode": self.effective_dp_mode()
            },
            "desktop": {
                "sharpenRate": desk_sharpen,
                "mipmapBias": -0.25,
                "clipboard": true,
                "privacyMode": false
            },
            "general": {
                "autoConnect": true,
                "autoKmReverseControl": self.pch_enabled
            },
            "lab": {
                "quic": false,
                "faceTrackingMode": ft_mode,
                "faceTrackingTransferProtocol": 0,
                "bodyTracking": false,
                "superResolution": self.super_resolution,
                "gamma": gamma,
                "runtime": "steamxr",
                "dpvrMode": self.dpvr_mode,
                "dpvrClarityMode": self.dpvr_clarity_mode.clamp(1, 3),
                "dpvrColorMode": self.dpvr_color_mode,
                "dpvrGamma": dpvr_gamma
            }
        })
        .to_string()
    }
}

enum ChannelRole {
    PicoConnectSwitch,
    VideoKeyframeFeedback { keyframe_tx: mpsc::Sender<()> },
    AudioSpeaker,
    AudioMicReceiver { mic_tx: mpsc::Sender<Bytes> },
    VrEventStream,
}

struct ActiveStreamGroup {
    stop_tx: watch::Sender<bool>,
    channels: Vec<u8>,
}

/// Manages a single connected PICO XR headset over TCP or USB.
pub struct PeerSession {
    session_id: u64,
    cfg: ServerConfig,
    sender: PeerSender,
    vr_hub: Arc<VrTrackingHub>,
    status: Option<Arc<RwLock<RuntimeState>>>,
    vdisp_mgr: VirtualDisplayManager,
    haptic_rx: Option<broadcast::Receiver<ControllerVibrationEvent>>,
    tracking_cmd_rx: Option<broadcast::Receiver<TrackingControlCmd>>,
    pch_input_rx: Option<broadcast::Receiver<InputDeviceEvent>>,
    stop_rx: Option<watch::Receiver<bool>>,
    input: VirtualInputDevice,
    next_req_id: AtomicU32,
    next_channel: u8,
    /// Local RX switch channel we allocated & announced to HMD (`AllocateSwitchChannelEvent`).
    local_switch_channel: Option<u8>,
    /// Remote TX switch channel HMD allocated & announced to us (`AllocateSwitchChannelEvent`).
    remote_switch_channel: Option<u8>,
    vr_event_channel: Option<u8>,
    connection_id: String,
    hmd_device_info: Option<DeviceInfo>,
    channel_roles: HashMap<u8, ChannelRole>,
    displays: Vec<DisplayInfo>,
    active_desktop: HashMap<String, ActiveStreamGroup>,
    active_vr: Option<ActiveStreamGroup>,
    active_audio: Option<ActiveStreamGroup>,
    vr_driver_width: u32,
    vr_driver_height: u32,
    vr_driver_fps: u32,
    vr_config_dirty: bool,
    /// Stage 1: Channel 0 `ConnectPeerService` discovery/standby link is active.
    peer_connected: bool,
    /// Stage 2: Headset actually connected via `ConnectToExternalDeviceRequest` (or active stream).
    app_connected: bool,
}

impl PeerSession {
    pub fn new(cfg: ServerConfig, sender: PeerSender, vr_hub: Arc<VrTrackingHub>) -> Self {
        Self::with_runtime(cfg, sender, vr_hub, None, None, None, None)
    }

    pub fn with_runtime(
        cfg: ServerConfig,
        sender: PeerSender,
        vr_hub: Arc<VrTrackingHub>,
        status: Option<Arc<RwLock<RuntimeState>>>,
        haptic_rx: Option<broadcast::Receiver<ControllerVibrationEvent>>,
        tracking_cmd_rx: Option<broadcast::Receiver<TrackingControlCmd>>,
        stop_rx: Option<watch::Receiver<bool>>,
    ) -> Self {
        let (eff_w, eff_h) = cfg.effective_vr_resolution();
        let vr_w = (eff_w.clamp(320, 8192)) & !1;
        let vr_h = (eff_h.clamp(320, 8192)) & !1;
        let vr_fps = cfg.effective_vr_fps();
        let initial_displays = status
            .as_ref()
            .and_then(|s| s.read().ok().map(|g| g.displays.clone()))
            .unwrap_or_default();
        Self {
            session_id: NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed),
            cfg,
            sender,
            vr_hub,
            status,
            vdisp_mgr: VirtualDisplayManager::new(),
            haptic_rx,
            tracking_cmd_rx,
            pch_input_rx: None,
            stop_rx,
            input: VirtualInputDevice::try_open(),
            next_req_id: AtomicU32::new(1),
            next_channel: 1,
            local_switch_channel: None,
            remote_switch_channel: None,
            vr_event_channel: None,
            connection_id: Uuid::new_v4().to_string(),
            hmd_device_info: None,
            channel_roles: HashMap::new(),
            displays: initial_displays,
            active_desktop: HashMap::new(),
            active_vr: None,
            active_audio: None,
            vr_driver_width: vr_w,
            vr_driver_height: vr_h,
            vr_driver_fps: vr_fps,
            vr_config_dirty: false,
            peer_connected: false,
            app_connected: false,
        }
    }

    fn apply_cfg_to_vr_driver(&mut self) {
        let (eff_w, eff_h) = self.cfg.effective_vr_resolution();
        let eff_fps = self.cfg.effective_vr_fps();
        let dp_mode = self.cfg.effective_dp_mode();
        self.vr_driver_width = eff_w;
        self.vr_driver_height = eff_h;
        self.vr_driver_fps = eff_fps;
        self.vr_config_dirty = false;
        self.vr_hub.set_render_resolution(eff_w, eff_h);
        self.vr_hub.set_dp_mode(dp_mode, self.cfg.dpvr_rotation);
        self.vr_hub.set_refresh_rate(eff_fps as f32);
        let _ = write_driver_full_config(eff_w, eff_h, eff_fps, dp_mode, self.cfg.dpvr_rotation);
    }

    pub fn with_virtual_displays(mut self, vdisp_mgr: VirtualDisplayManager) -> Self {
        self.vdisp_mgr = vdisp_mgr;
        self
    }

    pub fn with_pch_input(mut self, pch_input_rx: broadcast::Receiver<InputDeviceEvent>) -> Self {
        self.pch_input_rx = Some(pch_input_rx);
        self
    }

    fn sync_displays_to_runtime(&self) {
        if let Some(st) = &self.status {
            if let Ok(mut guard) = st.write() {
                guard.displays = self.displays.clone();
                guard.displays_revision = guard.displays_revision.wrapping_add(1);
            }
        }
    }

    fn update_connected_status(&self) {
        if !self.app_connected {
            return;
        }
        if let Some(st) = &self.status {
            if let Ok(mut guard) = st.write() {
                let (hmd_name, hmd_os) = self
                    .hmd_device_info
                    .as_ref()
                    .map(|d| (d.device_name.clone(), d.device_os_type.clone()))
                    .unwrap_or_else(|| ("PICO HMD".to_string(), "Android".to_string()));
                guard.connected_peer = Some(ConnectedPeerInfo {
                    session_id: self.session_id,
                    hmd_name,
                    hmd_os,
                    peer_addr: self.sender.peer_addr().to_string(),
                    is_usb: self.sender.is_usb(),
                    desktop_streaming: !self.active_desktop.is_empty(),
                    vr_streaming: self.active_vr.is_some(),
                });
            }
        }
    }

    fn clear_connected_status(&self) {
        if let Some(st) = &self.status {
            if let Ok(mut guard) = st.write() {
                if guard.connected_peer.as_ref().map(|p| p.session_id) == Some(self.session_id) {
                    guard.connected_peer = None;
                }
            }
        }
    }

    fn alloc_req_id(&self) -> u32 {
        self.next_req_id.fetch_add(1, Ordering::Relaxed)
    }

    fn alloc_channel(&mut self) -> anyhow::Result<u8> {
        for _ in 0..240 {
            let ch = self.next_channel;
            self.next_channel = if self.next_channel >= 240 {
                1
            } else {
                self.next_channel + 1
            };
            if ch != 0
                && !self.channel_roles.contains_key(&ch)
                && Some(ch) != self.local_switch_channel
            {
                return Ok(ch);
            }
        }
        Err(anyhow::anyhow!("no free dynamic channels available"))
    }

    fn connection_type(&self) -> ConnectionType {
        if self.sender.is_usb() {
            ConnectionType::KConnectionUsb
        } else {
            ConnectionType::KConnectionTcp
        }
    }

    /// Run the session event loop until the peer disconnects.
    /// If `initiate_handshake` is true (e.g. outbound TCP connection), proactively sends
    /// `ConnectPeerServiceReq` on channel 0.
    pub async fn run(
        mut self,
        mut rx: mpsc::Receiver<TransportPacket>,
        initiate_handshake: bool,
    ) {
        info!(peer = %self.sender.peer_addr(), initiate = initiate_handshake, "starting PICO peer session");

        if initiate_handshake {
            if let Err(e) = self.send_connect_peer_service_req().await {
                warn!("failed sending initial ConnectPeerServiceReq: {e}");
                return;
            }
        }

        let now = tokio::time::Instant::now();
        let mut keepalive_tick =
            tokio::time::interval_at(now + Duration::from_secs(5), Duration::from_secs(5));
        let mut clocksync_tick =
            tokio::time::interval_at(now + Duration::from_secs(3), Duration::from_secs(3));
        let mut clock_seq: u32 = 1;

        let mut haptic_rx = self.haptic_rx.take();
        let mut tracking_cmd_rx = self.tracking_cmd_rx.take();
        let mut pch_input_rx = self.pch_input_rx.take();
        let mut stop_rx = self.stop_rx.take();
        let mut transport_resync_rx = self.sender.subscribe_resync();

        loop {
            tokio::select! {
                stop_res = async {
                    if let Some(rx) = stop_rx.as_mut() {
                        rx.changed().await
                    } else {
                        std::future::pending::<Result<(), watch::error::RecvError>>().await
                    }
                } => {
                    if stop_res.is_err() || stop_rx.as_ref().map(|r| *r.borrow()).unwrap_or(true) {
                        info!(peer = %self.sender.peer_addr(), "stopping peer session on shutdown");
                        break;
                    }
                }
                resync_res = async {
                    if let Some(rx) = transport_resync_rx.as_mut() {
                        rx.changed().await
                    } else {
                        std::future::pending::<Result<(), watch::error::RecvError>>().await
                    }
                } => {
                    match resync_res {
                        Ok(()) => {
                            let mut triggered = 0usize;
                            for role in self.channel_roles.values() {
                                if let ChannelRole::VideoKeyframeFeedback { keyframe_tx } = role {
                                    let _ = keyframe_tx.try_send(());
                                    triggered += 1;
                                }
                            }
                            if triggered > 0 {
                                info!(
                                    peer = %self.sender.peer_addr(),
                                    streams = triggered,
                                    "triggered IDR keyframe resync after TCP congestion purge or reconnect"
                                );
                            }
                        }
                        Err(_) => {
                            transport_resync_rx = None;
                        }
                    }
                }
                pkt = rx.recv() => {
                    match pkt {
                        Some(p) => {
                            if let Err(e) = self.handle_packet(p).await {
                                warn!(peer = %self.sender.peer_addr(), "packet handling error: {e}");
                            }
                        }
                        None => {
                            info!(peer = %self.sender.peer_addr(), "peer session disconnected");
                            push_runtime_log(
                                &self.status,
                                format!("HMD disconnected ({})", self.sender.peer_addr()),
                            );
                            break;
                        }
                    }
                }
                haptic = async {
                    if let Some(rx) = haptic_rx.as_mut() {
                        rx.recv().await
                    } else {
                        std::future::pending::<Result<ControllerVibrationEvent, broadcast::error::RecvError>>().await
                    }
                } => {
                    match haptic {
                        Ok(ev) => {
                            let _ = self.send_haptic_event(&ev).await;
                        }
                        Err(broadcast::error::RecvError::Lagged(n)) => {
                            trace!(skipped = n, "haptic broadcast lagged");
                        }
                        Err(broadcast::error::RecvError::Closed) => {
                            haptic_rx = None;
                        }
                    }
                }
                tcmd = async {
                    if let Some(rx) = tracking_cmd_rx.as_mut() {
                        rx.recv().await
                    } else {
                        std::future::pending::<Result<TrackingControlCmd, broadcast::error::RecvError>>().await
                    }
                } => {
                    match tcmd {
                        Ok(cmd) => {
                            let _ = self.apply_tracking_cmd(cmd).await;
                        }
                        Err(broadcast::error::RecvError::Lagged(n)) => {
                            debug!(skipped = n, "tracking control command broadcast lagged");
                        }
                        Err(broadcast::error::RecvError::Closed) => {
                            tracking_cmd_rx = None;
                        }
                    }
                }
                pinp = async {
                    if let Some(rx) = pch_input_rx.as_mut() {
                        rx.recv().await
                    } else {
                        std::future::pending::<Result<InputDeviceEvent, broadcast::error::RecvError>>().await
                    }
                } => {
                    match pinp {
                        Ok(ev) => {
                            let _ = self.send_switch_notify(event_types::INPUT_DEVICE_EVENT, &ev).await;
                        }
                        Err(broadcast::error::RecvError::Lagged(n)) => {
                            trace!(skipped = n, "PCH input broadcast lagged");
                        }
                        Err(broadcast::error::RecvError::Closed) => {
                            pch_input_rx = None;
                        }
                    }
                }
                _ = keepalive_tick.tick() => {
                    if self.peer_connected {
                        let req = KeepAliveReq {
                            timestamp: now_ms(),
                            service_id: self.cfg.service_id.clone(),
                            connection_id: self.connection_id.clone(),
                            service_version: "2.5.6.7".to_string(),
                        };
                        let wire = encode_request_proto(
                            streaming_cmd::KEEP_ALIVE,
                            self.alloc_req_id(),
                            &req,
                        );
                        if self.sender.send(CHANNEL_RPC_MAIN, wire).await.is_err() {
                            break;
                        }
                    }
                }
                _ = clocksync_tick.tick() => {
                    if self.peer_connected {
                        let req = ClockSyncReq {
                            sequence: clock_seq,
                            t1_us: now_us(),
                        };
                        clock_seq = clock_seq.wrapping_add(1);
                        let wire = encode_request_proto(
                            streaming_cmd::CLOCK_SYNC,
                            self.alloc_req_id(),
                            &req,
                        );
                        let _ = self.sender.send(CHANNEL_RPC_MAIN, wire).await;
                    }
                }
            }
        }

        self.stop_desktop_streaming();
        self.stop_vr_streaming();
        self.stop_audio_streams();
        self.vr_hub.reset_tracking_inputs();
        if let Some(st) = &self.status {
            if let Ok(mut guard) = st.write() {
                if guard.connected_peer.as_ref().map(|p| p.session_id) == Some(self.session_id) {
                    guard.connected_peer = None;
                }
            }
        }
    }

    async fn send_haptic_event(&self, ev: &ControllerVibrationEvent) -> anyhow::Result<()> {
        if let Some(ch) = self.vr_event_channel {
            let em = make_event_message(event_types::CONTROLLER_VIBRATION, ev);
            let wire = encode_notify_proto(event_cmd::NOTIFY_EVENT, &em);
            self.sender.send(ch, wire).await?;
        }
        Ok(())
    }

    async fn apply_tracking_cmd(&mut self, cmd: TrackingControlCmd) -> anyhow::Result<()> {
        match cmd {
            TrackingControlCmd::SetFaceTracking { enable, mode } => {
                self.cfg.enable_face_tracking = enable;
                self.cfg.face_tracking_mode = mode;
                self.send_face_tracking_state(enable, mode).await?;
            }
            TrackingControlCmd::SetEyeTracking { enable } => {
                self.cfg.enable_eye_tracking = enable;
                self.send_eye_tracking_state(enable).await?;
            }
            TrackingControlCmd::SetHandTracking { enable } => {
                self.cfg.enable_hand_tracking = enable;
                if !enable {
                    self.vr_hub.set_hand_tracking_active(false);
                }
                self.send_hand_tracking_state(enable).await?;
            }
            TrackingControlCmd::PushConfigJson(contents) => {
                let ev = ChangeConfigEvent { contents };
                self.send_switch_notify(event_types::CHANGE_CONFIG, &ev)
                    .await?;
                info!("pushed live ChangeConfigEvent to HMD");
            }
            TrackingControlCmd::SetHalfFrameRate(flag) => {
                self.cfg.asw_enabled = flag;
                if !self.cfg.dpvr_mode {
                    let ev = ChangeHalfFrameRateFlagEvent {
                        half_frame_rate_flag: flag,
                    };
                    self.send_switch_notify(event_types::CHANGE_HALF_FRAME_RATE_FLAG, &ev)
                        .await?;
                    info!(asw = flag, "sent ChangeHalfFrameRateFlagEvent (SSW/ASW) to HMD");
                }
            }
            TrackingControlCmd::SetPchEnabled(enable) => {
                self.cfg.pch_enabled = enable;
                let ev = PchEnableEvent { enable };
                self.send_switch_notify(event_types::PCH_ENABLE, &ev).await?;
                info!(enable, "sent PCHEnableEvent (mouse/keyboard sharing) to HMD");
            }
            TrackingControlCmd::SetPchActive {
                active,
                show_cursor,
            } => {
                let ev = PchActiveEvent {
                    active,
                    show_cursor,
                };
                self.send_switch_notify(event_types::PCH_ACTIVE, &ev).await?;
                if let Some(st) = &self.status {
                    if let Ok(mut guard) = st.write() {
                        guard.pch_active = active;
                    }
                }
                debug!(active, show_cursor, "sent PCHActiveEvent to HMD");
            }
            TrackingControlCmd::SendPchInput(ev) => {
                self.send_switch_notify(event_types::INPUT_DEVICE_EVENT, &ev)
                    .await?;
            }
            TrackingControlCmd::UpdateDisplayLayout(displays) => {
                self.displays = displays.clone();
                self.sync_displays_to_runtime();
                if self.cfg.sync_layout_to_os {
                    let displays_for_os = displays.clone();
                    match tokio::task::spawn_blocking(move || {
                        apply_os_display_layout(&displays_for_os)
                    })
                    .await
                    {
                        Ok(Ok(msg)) => push_runtime_log(&self.status, msg),
                        Ok(Err(e)) => warn!("apply_os_display_layout failed: {e}"),
                        Err(e) => warn!("apply_os_display_layout task panicked: {e}"),
                    }
                }
                let ev = UpdateDisplayLayoutEvent {
                    display_info: displays.clone(),
                };
                self.send_switch_notify(event_types::UPDATE_DISPLAY_LAYOUT, &ev)
                    .await?;
                for d in &displays {
                    let (w, h) = d
                        .current_resolution
                        .as_ref()
                        .map(|r| (r.width, r.height))
                        .unwrap_or((1920.0, 1080.0));
                    let map_ev = PchWindowMapEvent {
                        container_id: d.display_id.clone(),
                        display_id: d.display_id.clone(),
                        delete: false,
                        desktop_origin_x: d.origin_x,
                        desktop_origin_y: d.origin_y,
                        desktop_width: w,
                        desktop_height: h,
                    };
                    let _ = self
                        .send_switch_notify(event_types::PCH_WINDOW_MAP, &map_ev)
                        .await;
                }
                info!(count = displays.len(), "pushed display layout + PCHWindowMapEvent");
            }
            TrackingControlCmd::SetSyncLayoutToOs(enable) => {
                self.cfg.sync_layout_to_os = enable;
                info!(enable, "updated sync_layout_to_os");
            }
            TrackingControlCmd::UpdateVrConfig {
                dpvr_mode,
                dpvr_clarity_mode,
                dpvr_rotation,
                dpvr_color_mode,
                dpvr_gamma,
                vr_width,
                vr_height,
                vr_fps,
            } => {
                self.cfg.dpvr_mode = dpvr_mode;
                self.cfg.dpvr_clarity_mode = dpvr_clarity_mode.clamp(1, 3);
                self.cfg.dpvr_rotation = dpvr_rotation.min(3);
                self.cfg.dpvr_color_mode = dpvr_color_mode;
                self.cfg.dpvr_gamma = if dpvr_gamma.is_finite() {
                    dpvr_gamma.clamp(0.5, 1.5)
                } else {
                    1.0
                };
                self.cfg.vr_width = vr_width.clamp(320, 8192) & !1;
                self.cfg.vr_height = vr_height.clamp(320, 8192) & !1;
                self.cfg.vr_fps = vr_fps.clamp(30, 144);
                if self.active_vr.is_none() {
                    self.apply_cfg_to_vr_driver();
                } else {
                    self.vr_config_dirty = true;
                }
                info!(
                    dpvr = self.cfg.dpvr_mode,
                    dp_mode = self.cfg.effective_dp_mode(),
                    w = self.vr_driver_width,
                    h = self.vr_driver_height,
                    fps = self.vr_driver_fps,
                    deferred = self.vr_config_dirty,
                    "updated live VR/DP-VR session config"
                );
            }
        }
        Ok(())
    }

    async fn send_face_tracking_state(
        &self,
        enable: bool,
        mode: FaceTrackingMode,
    ) -> anyhow::Result<()> {
        let ev = ChangeFaceTrackingStateEvent {
            enable_flag: enable,
            facial_simulation_mode: if enable { mode as i32 } else { 0 },
        };
        let em = make_event_message(event_types::CHANGE_FACE_TRACKING_STATE, &ev);
        let wire = encode_notify_proto(event_cmd::NOTIFY_EVENT, &em);
        if let Some(ch) = self.vr_event_channel {
            self.sender.send(ch, wire).await?;
            info!(enable, mode = ?mode, ch, "sent ChangeFaceTrackingStateEvent on VR EventStream");
        } else if let Some(sw) = self.remote_switch_channel.or(self.local_switch_channel) {
            self.sender.send(sw, Bytes::from(em.encode_to_vec())).await?;
        }
        Ok(())
    }

    async fn send_eye_tracking_state(&self, enable: bool) -> anyhow::Result<()> {
        let ev = ChangeEyeTrackingStateEvent { enable_flag: enable };
        let em = make_event_message(event_types::CHANGE_EYE_TRACKING_STATE, &ev);
        let wire = encode_notify_proto(event_cmd::NOTIFY_EVENT, &em);
        if let Some(ch) = self.vr_event_channel {
            self.sender.send(ch, wire).await?;
            info!(enable, ch, "sent ChangeEyeTrackingStateEvent on VR EventStream");
        } else if let Some(sw) = self.remote_switch_channel.or(self.local_switch_channel) {
            self.sender.send(sw, Bytes::from(em.encode_to_vec())).await?;
        }
        Ok(())
    }

    async fn send_hand_tracking_state(&self, enable: bool) -> anyhow::Result<()> {
        let ev = ChangeHandTrackingStateEvent { enable_flag: enable };
        let em = make_event_message(event_types::CHANGE_HAND_TRACKING_STATE, &ev);
        let wire = encode_notify_proto(event_cmd::NOTIFY_EVENT, &em);
        if let Some(ch) = self.vr_event_channel {
            self.sender.send(ch, wire).await?;
            info!(enable, ch, "sent ChangeHandTrackingStateEvent on VR EventStream");
        } else if let Some(sw) = self.remote_switch_channel.or(self.local_switch_channel) {
            self.sender.send(sw, Bytes::from(em.encode_to_vec())).await?;
        }
        Ok(())
    }

    async fn send_connect_peer_service_req(&self) -> anyhow::Result<()> {
        let req = ConnectPeerServiceReq {
            device_info: Some(self.cfg.local_device_info()),
            service_info: Some(self.cfg.local_service_info()),
            connection_id: self.connection_id.clone(),
            telemetry_trace_id: Uuid::new_v4().to_string(),
        };
        let wire = encode_request_proto(
            streaming_cmd::CONNECT_PEER_SERVICE,
            self.alloc_req_id(),
            &req,
        );
        self.sender.send(CHANNEL_RPC_MAIN, wire).await
    }

    async fn ensure_switch_channel_allocated(&mut self) -> anyhow::Result<u8> {
        if let Some(ch) = self.local_switch_channel {
            return Ok(ch);
        }
        let ch = self.alloc_channel()?;
        self.local_switch_channel = Some(ch);
        self.channel_roles.insert(ch, ChannelRole::PicoConnectSwitch);

        let ev = AllocateSwitchChannelEvent {
            switch_type: event_types::SWITCH_TYPE_PICO_CONNECT.to_string(),
            channel_id: ch as i32,
        };
        let msg = make_event_message(event_types::ALLOCATE_SWITCH_CHANNEL, &ev);
        // Official `StreamingServiceExternal::NotifyConnectionRequest -> ProcessAllocateSwitchChannelReq`
        // expects `AllocateSwitchChannelEvent` over `PROCESS_SERVICE_REQUEST` (cmd_id = 201).
        let wire = encode_request_proto(
            streaming_cmd::PROCESS_SERVICE_REQUEST,
            self.alloc_req_id(),
            &msg,
        );
        if let Err(e) = self.sender.send(CHANNEL_RPC_MAIN, wire).await {
            self.local_switch_channel = None;
            self.channel_roles.remove(&ch);
            return Err(e);
        }
        info!(channel = ch, "allocated local PICOConnect switch channel");
        Ok(ch)
    }

    async fn tx_switch_channel(&mut self) -> anyhow::Result<u8> {
        if let Some(ch) = self.remote_switch_channel {
            return Ok(ch);
        }
        self.ensure_switch_channel_allocated().await
    }

    /// Official `SwitchPicoConnectExternal::AllocateRemoteChannel -> SendPeerResetConnectPermission`:
    /// Once the HMD allocates its remote `"PICOConnect"` switch channel, the PC MUST send a raw
    /// `ResetConnectPermissionEvent` on that channel so the headset recognizes the PC app is ready
    /// and sends `ApplyConnectPermissionRequest` to display this host in its scan list.
    async fn send_reset_connect_permission(&mut self) -> anyhow::Result<()> {
        let Some(remote_ch) = self.remote_switch_channel else {
            return Ok(());
        };
        let ev = ResetConnectPermissionEvent {
            reason: Some(crate::proto::ps_rpc::Result {
                // `ps_common::Result(module = 0x10, code = 0x3FD, "Init Connect Permission")`
                // encoded as `(0x10 << 24) | 0x3FD` = `0x100003FD`.
                result_code: 0x1000_03FD,
                description: "Init Connect Permission".to_string(),
            }),
            state_type: PicoConnectStateType::KPicoConnectStateIdle as i32,
        };
        let em = make_event_message(event_types::RESET_CONNECT_PERMISSION, &ev);
        self.sender
            .send(remote_ch, Bytes::from(em.encode_to_vec()))
            .await?;
        info!(
            channel = remote_ch,
            "sent ResetConnectPermissionEvent (Init Connect Permission) on PICOConnect switch channel"
        );
        Ok(())
    }

    /// Handle Channel 0 service events (`AllocateSwitchChannelEvent` / `ReleaseSwitchChannelEvent`).
    /// Returns `Ok(true)` if the peer just allocated its remote `"PICOConnect"` switch channel.
    fn handle_channel0_service_event(&mut self, em: &EventMessage) -> anyhow::Result<bool> {
        let raw_etype = String::from_utf8_lossy(&em.event_type);
        let etype = if raw_etype.contains('.') {
            raw_etype.into_owned()
        } else {
            format!("ps_rpc.{raw_etype}")
        };
        match etype.as_str() {
            event_types::ALLOCATE_SWITCH_CHANNEL | "ps_rpc.AllocateSwitchChannelEvent" => {
                let ev = AllocateSwitchChannelEvent::decode(em.contents.as_slice())?;
                info!(
                    switch_type = %ev.switch_type,
                    channel = ev.channel_id,
                    "HMD allocated remote switch channel"
                );
                let is_pico_connect = ev
                    .switch_type
                    .eq_ignore_ascii_case(event_types::SWITCH_TYPE_PICO_CONNECT)
                    || ev.switch_type.eq_ignore_ascii_case("pico_connect");
                if is_pico_connect && ev.channel_id > 0 && ev.channel_id < 254 {
                    self.remote_switch_channel = Some(ev.channel_id as u8);
                    return Ok(true);
                }
            }
            event_types::RELEASE_SWITCH_CHANNEL | "ps_rpc.ReleaseSwitchChannelEvent" => {
                let ev = ReleaseSwitchChannelEvent::decode(em.contents.as_slice())?;
                info!(
                    switch_type = %ev.switch_type,
                    channel = ev.channel_id,
                    "HMD released remote switch channel"
                );
                if ev.channel_id > 0 && ev.channel_id < 254 {
                    let ch = ev.channel_id as u8;
                    if self.remote_switch_channel == Some(ch) {
                        self.remote_switch_channel = None;
                    }
                }
            }
            other => debug!(event_type = %other, "unhandled Channel 0 service event"),
        }
        Ok(false)
    }

    /// Official `SwitchConnectionManager::SendToConnection`: switch channel messages are sent as
    /// RAW serialized `ps_rpc::EventMessage` directly in the channel payload (no `ps_rpc::Rpc`
    /// `0x20C9` / `0x30` / `0x40` header).
    async fn send_switch_notify<M: Message>(
        &mut self,
        event_type: &str,
        payload: &M,
    ) -> anyhow::Result<()> {
        let ch = self.tx_switch_channel().await?;
        let em = make_event_message(event_type, payload);
        self.sender.send(ch, Bytes::from(em.encode_to_vec())).await
    }

    async fn send_switch_request<M: Message>(
        &mut self,
        event_type: &str,
        payload: &M,
    ) -> anyhow::Result<u32> {
        let ch = self.tx_switch_channel().await?;
        let req_id = self.alloc_req_id();
        let em = make_event_message(event_type, payload);
        self.sender
            .send(ch, Bytes::from(em.encode_to_vec()))
            .await?;
        Ok(req_id)
    }

    async fn handle_packet(&mut self, pkt: TransportPacket) -> anyhow::Result<()> {
        if pkt.channel == CHANNEL_RPC_MAIN {
            return self.handle_main_rpc(pkt.payload).await;
        }

        // Dispatch by dynamic channel role
        match self.channel_roles.get(&pkt.channel) {
            Some(ChannelRole::PicoConnectSwitch) => {
                self.handle_switch_channel(pkt.channel, pkt.payload).await
            }
            Some(ChannelRole::VrEventStream) => {
                self.handle_vr_event_stream(pkt.channel, pkt.payload).await
            }
            Some(ChannelRole::VideoKeyframeFeedback { keyframe_tx }) => {
                if let Ok(CONTROL_REQUEST_KEYFRAME) = parse_control_packet(&pkt.payload) {
                    let _ = keyframe_tx.try_send(());
                }
                Ok(())
            }
            Some(ChannelRole::AudioMicReceiver { mic_tx }) => {
                let _ = mic_tx.try_send(pkt.payload);
                Ok(())
            }
            Some(ChannelRole::AudioSpeaker) => Ok(()),
            None => {
                trace!(
                    channel = pkt.channel,
                    len = pkt.payload.len(),
                    "ignoring packet on unmapped channel"
                );
                Ok(())
            }
        }
    }

    async fn handle_main_rpc(&mut self, payload: Bytes) -> anyhow::Result<()> {
        match decode_rpc(payload)? {
            RpcMessage::Request(req) => {
                match req.cmd_id {
                    streaming_cmd::CONNECT_PEER_SERVICE => {
                        let c = ConnectPeerServiceReq::decode(req.body.as_slice())?;
                        let is_other_pc = c
                            .service_info
                            .as_ref()
                            .is_some_and(|s| s.service_type == StreamingServiceType::KStreamingServiceMrExternal as i32);
                        info!(
                            hmd = ?c.device_info.as_ref().map(|d| &d.device_name),
                            os = ?c.device_info.as_ref().map(|d| &d.device_os_type),
                            conn_id = %c.connection_id,
                            is_other_pc,
                            "Peer ConnectPeerServiceReq"
                        );
                        if is_other_pc {
                            debug!(peer = %self.sender.peer_addr(), "ignoring ConnectPeerServiceReq from another PC host");
                            let resp = ConnectPeerServiceResp {
                                result: err_result(-1, "peer is external PC host"),
                                device_info: Some(self.cfg.local_device_info()),
                                service_info: Some(self.cfg.local_service_info()),
                                connection_id: self.connection_id.clone(),
                                telemetry_trace_id: c.telemetry_trace_id,
                            };
                            let wire = encode_response_proto(req.request_id, 0, &resp);
                            let _ = self.sender.send(CHANNEL_RPC_MAIN, wire).await;
                            return Ok(());
                        }
                        self.hmd_device_info = c.device_info;
                        if !c.connection_id.is_empty() {
                            self.connection_id = c.connection_id.clone();
                        }
                        self.peer_connected = true;
                        push_runtime_log(
                            &self.status,
                            format!(
                                "HMD discovered & ready (waiting for Connect): {} ({})",
                                self.hmd_device_info
                                    .as_ref()
                                    .map(|d| d.device_name.as_str())
                                    .unwrap_or("PICO HMD"),
                                self.sender.peer_addr()
                            ),
                        );
                        let resp = ConnectPeerServiceResp {
                            result: ok_result(),
                            device_info: Some(self.cfg.local_device_info()),
                            service_info: Some(self.cfg.local_service_info()),
                            connection_id: self.connection_id.clone(),
                            telemetry_trace_id: c.telemetry_trace_id,
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                        self.ensure_switch_channel_allocated().await?;
                    }
                    streaming_cmd::COMPATIBLE_CONNECT_PEER_SERVICE => {
                        let c = CompatibleConnectPeerServiceReq::decode(req.body.as_slice())?;
                        info!(device_name = %c.device_name, "HMD CompatibleConnectPeerServiceReq");
                        self.hmd_device_info = Some(DeviceInfo {
                            device_id: c.device_id,
                            device_name: c.device_name,
                            device_os_type: c.device_os_type,
                            device_version: c.service_version,
                        });
                        self.peer_connected = true;
                        let resp = CompatibleConnectPeerServiceResp {
                            result: ok_result(),
                            service_id: self.cfg.service_id.clone(),
                            service_name: "StreamingServiceExternal".to_string(),
                            service_version: "2.5.6.7".to_string(),
                            device_id: self.cfg.device_id.clone(),
                            device_name: self.cfg.device_name.clone(),
                            device_os_type: self.cfg.device_os_type.clone(),
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                        self.ensure_switch_channel_allocated().await?;
                    }
                    streaming_cmd::DISCONNECT_PEER_SERVICE => {
                        let d = DisconnectPeerServiceReq::decode(req.body.as_slice())?;
                        info!(reason = d.reason_code, "HMD DisconnectPeerServiceReq");
                        let resp = DisconnectPeerServiceResp {
                            result: ok_result(),
                            service_id: self.cfg.service_id.clone(),
                            connection_id: self.connection_id.clone(),
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                        self.peer_connected = false;
                        self.app_connected = false;
                        self.stop_desktop_streaming();
                        self.stop_vr_streaming();
                        self.clear_connected_status();
                    }
                    streaming_cmd::KEEP_ALIVE => {
                        let ka = KeepAliveReq::decode(req.body.as_slice())?;
                        trace!(ts = ka.timestamp, "KeepAliveReq");
                        let resp = KeepAliveResp {
                            timestamp: ka.timestamp,
                            service_id: self.cfg.service_id.clone(),
                            connection_id: self.connection_id.clone(),
                            service_version: "2.5.6.7".to_string(),
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                    }
                    streaming_cmd::CLOCK_SYNC => {
                        let t2 = now_us();
                        let cs = ClockSyncReq::decode(req.body.as_slice())?;
                        let t3 = now_us();
                        let resp = ClockSyncResp {
                            sequence: cs.sequence,
                            t1_us: cs.t1_us,
                            t2_us: t2,
                            t3_us: t3,
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                    }
                    streaming_cmd::PROCESS_SERVICE_REQUEST => {
                        let em = EventMessage::decode(req.body.as_slice())?;
                        let allocated_remote_switch = self.handle_channel0_service_event(&em)?;
                        // Official peer expects `EventMessage { contents: ps_rpc::Result("Success") }`
                        let ok_em = EventMessage {
                            event_id: 0,
                            event_type: Vec::new(),
                            contents: crate::proto::ps_rpc::Result {
                                result_code: 0,
                                description: "Success".to_string(),
                            }
                            .encode_to_vec(),
                        };
                        let wire = encode_response_proto(req.request_id, 0, &ok_em);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                        if allocated_remote_switch {
                            // Ensure HMD has our local switch channel before prompting it to
                            // send `ApplyConnectPermissionRequest`.
                            let _ = self.ensure_switch_channel_allocated().await;
                            if let Err(e) = self.send_reset_connect_permission().await {
                                warn!("failed sending ResetConnectPermissionEvent: {e}");
                            }
                        }
                    }
                    streaming_cmd::COMPATIBLE_CREATE_SESSION => {
                        let cr = CreateSessionReq::decode(req.body.as_slice())?;
                        let sid = cr
                            .session_param
                            .map(|s| s.session_id)
                            .unwrap_or_default();
                        let resp = CreateSessionResp {
                            result: ok_result(),
                            session_id: sid,
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                    }
                    streaming_cmd::COMPATIBLE_UPDATE_SESSION_STATE => {
                        let up = UpdateSessionStateReq::decode(req.body.as_slice())?;
                        let sid = up
                            .session_param
                            .map(|s| s.session_id)
                            .unwrap_or_default();
                        let resp = UpdateSessionStateResp {
                            result: ok_result(),
                            session_id: sid,
                        };
                        let wire = encode_response_proto(req.request_id, 0, &resp);
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                    }
                    other => {
                        debug!(cmd_id = other, "unhandled Channel 0 request");
                        let wire = encode_response_proto(req.request_id, -1, &EventMessage::default());
                        self.sender.send(CHANNEL_RPC_MAIN, wire).await?;
                    }
                }
            }
            RpcMessage::Response(resp) => {
                // Check if this is ConnectPeerServiceResp or ClockSyncResp
                if let Ok(c) = ConnectPeerServiceResp::decode(resp.body.as_slice()) {
                    if c.device_info.is_some() && !self.peer_connected {
                        let is_other_pc = c
                            .service_info
                            .as_ref()
                            .is_some_and(|s| s.service_type == StreamingServiceType::KStreamingServiceMrExternal as i32);
                        if is_other_pc {
                            debug!(
                                peer = %self.sender.peer_addr(),
                                name = ?c.device_info.as_ref().map(|d| &d.device_name),
                                "ignoring ConnectPeerServiceResp from another PC host"
                            );
                            return Ok(());
                        }
                        info!(
                            hmd = ?c.device_info.as_ref().map(|d| &d.device_name),
                            "ConnectPeerServiceResp accepted (standby discovery link ready)"
                        );
                        self.hmd_device_info = c.device_info;
                        self.peer_connected = true;
                        push_runtime_log(
                            &self.status,
                            format!(
                                "HMD discovered & ready (waiting for Connect): {} ({})",
                                self.hmd_device_info
                                    .as_ref()
                                    .map(|d| d.device_name.as_str())
                                    .unwrap_or("PICO HMD"),
                                self.sender.peer_addr()
                            ),
                        );
                        self.ensure_switch_channel_allocated().await?;
                    }
                }
                if let Ok(cs) = ClockSyncResp::decode(resp.body.as_slice()) {
                    if cs.t2_us != 0 && cs.t3_us != 0 {
                        let t4 = now_us();
                        // NTP clock offset: ((t2 - t1) + (t3 - t4)) / 2
                        let offset = ((cs.t2_us - cs.t1_us) + (cs.t3_us - t4)) / 2;
                        self.vr_hub.update_clock_offset(offset);
                        trace!(seq = cs.sequence, offset_us = offset, "ClockSync updated");
                    }
                }
            }
            RpcMessage::Notify { cmd_id, body } => match cmd_id {
                streaming_cmd::PROCESS_SERVICE_NOTIFY => {
                    let em = EventMessage::decode(body.as_ref())?;
                    if self.handle_channel0_service_event(&em)? {
                        let _ = self.ensure_switch_channel_allocated().await;
                        if let Err(e) = self.send_reset_connect_permission().await {
                            warn!("failed sending ResetConnectPermissionEvent: {e}");
                        }
                    }
                }
                streaming_cmd::COMPATIBLE_PROCESS_SERVICE_EVENT => {
                    let ev = CompatibleServiceEventNotify::decode(body.as_ref())?;
                    if let Some(em) = ev.event {
                        let _ = self.handle_pico_connect_event(em, None, CHANNEL_RPC_MAIN).await;
                    }
                }
                _ => trace!(cmd_id, "ignored Channel 0 notify"),
            },
            RpcMessage::Raw(_) => {}
        }
        Ok(())
    }

    async fn handle_switch_channel(&mut self, channel: u8, payload: Bytes) -> anyhow::Result<()> {
        // Official PICO Connect v20.6.7 `SwitchConnectionManager::NotifyReceiveData` carries
        // RAW serialized `ps_rpc::EventMessage` directly in the switch channel payload (protobuf
        // field tags 0x08 / 0x12 / 0x1A; no `ps_rpc::Rpc` 0x20C9 / 0x30 / 0x40 framing).
        if matches!(payload.first(), Some(0x08 | 0x12 | 0x1A)) {
            if let Ok(em) = EventMessage::decode(payload.as_ref()) {
                if !em.event_type.is_empty()
                    && em
                        .event_type
                        .iter()
                        .all(|b| b.is_ascii_alphanumeric() || *b == b'.' || *b == b'_')
                {
                    debug!(
                        channel,
                        event_type = %String::from_utf8_lossy(&em.event_type),
                        len = em.contents.len(),
                        "received raw EventMessage on PICOConnect switch channel"
                    );
                    return self.handle_pico_connect_event(em, None, channel).await;
                }
            }
        }

        // Fallback for legacy/test EventServer-framed switch packets (`0x20C9` / `0x30` / `0x40`).
        match decode_rpc(payload)? {
            RpcMessage::Notify { cmd_id, body } => {
                if cmd_id == event_cmd::NOTIFY_EVENT {
                    let em = EventMessage::decode(body.as_ref())?;
                    self.handle_pico_connect_event(em, None, channel).await?;
                }
            }
            RpcMessage::Request(req) => {
                if req.cmd_id == event_cmd::REQUEST_EVENT {
                    let em = EventMessage::decode(req.body.as_slice())?;
                    self.handle_pico_connect_event(em, Some(req.request_id), channel)
                        .await?;
                }
            }
            RpcMessage::Response(resp) => {
                trace!(req_id = resp.request_id, err = resp.error_code, "switch RPC response");
                if let Ok(em) = EventMessage::decode(resp.body.as_slice()) {
                    if !em.event_type.is_empty() {
                        let _ = self.handle_pico_connect_event(em, None, channel).await;
                    }
                }
            }
            RpcMessage::Raw(_) => {}
        }
        Ok(())
    }

    async fn reply_event<M: Message>(
        &mut self,
        reply_req_id: Option<u32>,
        channel: u8,
        event_type: &str,
        msg: &M,
    ) -> anyhow::Result<()> {
        let em = make_event_message(event_type, msg);
        if let Some(req_id) = reply_req_id {
            let wire = encode_response_proto(req_id, 0, &em);
            self.sender.send(channel, wire).await
        } else {
            // Official `SwitchConnectionManager::SendToConnection`: send RAW `EventMessage`
            // on the remote switch channel (or fallback to `channel` when not set).
            let tx_ch = self.remote_switch_channel.unwrap_or(channel);
            self.sender
                .send(tx_ch, Bytes::from(em.encode_to_vec()))
                .await
        }
    }

    async fn handle_pico_connect_event(
        &mut self,
        em: EventMessage,
        reply_req_id: Option<u32>,
        channel: u8,
    ) -> anyhow::Result<()> {
        let raw_etype = String::from_utf8_lossy(&em.event_type);
        let etype = if raw_etype.contains('.') {
            raw_etype.into_owned()
        } else {
            format!("ps_rpc.pico_connect.{raw_etype}")
        };
        match etype.as_str() {
            // ======================== HANDSHAKE & PERMISSION ========================
            event_types::APPLY_CONNECT_PERMISSION_REQ => {
                let req = ApplyConnectPermissionRequest::decode(em.contents.as_slice())?;
                info!(
                    hmd = ?req.device_info.as_ref().map(|d| &d.device_name),
                    "ApplyConnectPermissionRequest -> auto-approved"
                );
                if req.device_info.is_some() {
                    self.hmd_device_info = req.device_info;
                }
                push_runtime_log(
                    &self.status,
                    format!(
                        "HMD permission approved (visible in headset list): {} ({})",
                        self.hmd_device_info
                            .as_ref()
                            .map(|d| d.device_name.as_str())
                            .unwrap_or("PICO HMD"),
                        self.sender.peer_addr()
                    ),
                );
                let resp = ApplyConnectPermissionResponse {
                    result: ok_result(),
                    device_info: Some(self.cfg.local_device_info()),
                    connection_type: self.connection_type() as i32,
                    state_type: PicoConnectStateType::KPicoConnectStateIdle as i32,
                    app_info: Some(self.cfg.app_info()),
                    config_json_string: self.cfg.default_config_json(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::APPLY_CONNECT_PERMISSION_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::CONNECT_TO_EXTERNAL_DEVICE_REQ => {
                let req = ConnectToExternalDeviceRequest::decode(em.contents.as_slice())?;
                info!(
                    hmd = ?req.hmd_device_info.as_ref().map(|d| &d.device_name),
                    local_addr = %req.local_address,
                    "ConnectToExternalDeviceRequest -> connected!"
                );
                if req.hmd_device_info.is_some() {
                    self.hmd_device_info = req.hmd_device_info;
                }
                self.app_connected = true;
                self.update_connected_status();
                push_runtime_log(
                    &self.status,
                    format!(
                        "HMD connected: {} ({})",
                        self.hmd_device_info
                            .as_ref()
                            .map(|d| d.device_name.as_str())
                            .unwrap_or("PICO HMD"),
                        self.sender.peer_addr()
                    ),
                );
                let resp = ConnectToExternalDeviceResponse {
                    result: ok_result(),
                    hmd_device_info: self.hmd_device_info.clone(),
                    external_device_info: Some(self.cfg.local_device_info()),
                    connection_type: self.connection_type() as i32,
                    state_type: PicoConnectStateType::KPicoConnectStateConnected as i32,
                    config_json_str: self.cfg.default_config_json(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::CONNECT_TO_EXTERNAL_DEVICE_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::DISCONNECT_FROM_PEER_DEVICE_REQ => {
                let req = DisconnectFromPeerDeviceRequest::decode(em.contents.as_slice())?;
                info!(reason = ?req.reason, "DisconnectFromPeerDeviceRequest");
                self.app_connected = false;
                self.stop_desktop_streaming();
                self.stop_vr_streaming();
                self.clear_connected_status();
                push_runtime_log(
                    &self.status,
                    format!(
                        "HMD disconnected from session: {} ({})",
                        self.hmd_device_info
                            .as_ref()
                            .map(|d| d.device_name.as_str())
                            .unwrap_or("PICO HMD"),
                        self.sender.peer_addr()
                    ),
                );
                let resp = DisconnectFromPeerDeviceResponse {
                    result: ok_result(),
                    hmd_device_info: self.hmd_device_info.clone(),
                    external_device_info: Some(self.cfg.local_device_info()),
                    connection_type: self.connection_type() as i32,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::DISCONNECT_FROM_PEER_DEVICE_RESP,
                    &resp,
                )
                .await?;
            }

            // ======================== DESKTOP STREAMING ========================
            event_types::START_DISPLAY_DETECT_REQ => {
                let req = StartDisplayDetectRequest::decode(em.contents.as_slice())?;
                let mut displays = tokio::task::spawn_blocking(detect_displays)
                    .await
                    .unwrap_or_default();
                for (vinfo, _) in self.vdisp_mgr.list_virtual_displays().await {
                    if !displays.iter().any(|d| d.display_id == vinfo.display_id) {
                        displays.push(vinfo);
                    }
                }
                self.displays = displays;
                self.sync_displays_to_runtime();
                info!(count = self.displays.len(), "StartDisplayDetectRequest");
                let resp = StartDisplayDetectResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    display_infos: self.displays.clone(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::START_DISPLAY_DETECT_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::STOP_DISPLAY_DETECT_REQ => {
                let req = StopDisplayDetectRequest::decode(em.contents.as_slice())?;
                let resp = StopDisplayDetectResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::STOP_DISPLAY_DETECT_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::LAUNCH_DISPLAY_REQ => {
                let req = LaunchDisplayRequest::decode(em.contents.as_slice())?;
                let dinfo = self
                    .displays
                    .iter()
                    .find(|d| d.display_id == req.display_id)
                    .cloned()
                    .or_else(|| self.displays.first().cloned());
                let resp = LaunchDisplayResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    display_info: dinfo,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::LAUNCH_DISPLAY_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::ADD_VIRTUAL_DISPLAY_REQ => {
                let req = AddVirtualDisplayRequest::decode(em.contents.as_slice())?;
                let fps = req.frame_rate.max(60) as u32;
                let (vdisp, _node_id) = self
                    .vdisp_mgr
                    .create_virtual_display(1920, 1080, fps)
                    .await?;
                self.displays.push(vdisp.clone());
                self.sync_displays_to_runtime();
                push_runtime_log(
                    &self.status,
                    format!("Created virtual display: {}", vdisp.display_name),
                );
                let resp = AddVirtualDisplayResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    display_info: Some(vdisp),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::ADD_VIRTUAL_DISPLAY_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::CLOSE_DISPLAY_REQ => {
                let req = CloseDisplayRequest::decode(em.contents.as_slice())?;
                let mut closed_any = false;
                for did in &req.display_id {
                    if self.vdisp_mgr.close_virtual_display(did).await {
                        self.displays.retain(|d| d.display_id != *did);
                        closed_any = true;
                        push_runtime_log(&self.status, format!("Closed virtual display: {did}"));
                    }
                }
                if closed_any {
                    self.sync_displays_to_runtime();
                }
                let resp = CloseDisplayResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    display_id: req.display_id,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::CLOSE_DISPLAY_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::SET_DISPLAY_RESOLUTION_REQ => {
                let req = SetDisplayResolutionRequest::decode(em.contents.as_slice())?;
                let resp = SetDisplayResolutionResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    display_id: req.display_id,
                    resolution: req.resolution,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::SET_DISPLAY_RESOLUTION_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::START_DISPLAY_STREAMING_REQ => {
                let req = StartDisplayStreamingRequest::decode(em.contents.as_slice())?;
                info!(
                    streams = req.streaming_params.len(),
                    "StartDisplayStreamingRequest"
                );
                let applied = self.start_desktop_streaming(&req.streaming_params).await?;
                let resp = StartDisplayStreamingResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    streaming_params: applied,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::START_DISPLAY_STREAMING_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::CHANGE_DISPLAY_STREAMING_PARAM_REQ => {
                let req = ChangeDisplayStreamingParamRequest::decode(em.contents.as_slice())?;
                let applied = self.start_desktop_streaming(&req.streaming_params).await?;
                let resp = ChangeDisplayStreamingParamResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    streaming_params: applied,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::CHANGE_DISPLAY_STREAMING_PARAM_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::STOP_DISPLAY_STREAMING_REQ => {
                let req = StopDisplayStreamingRequest::decode(em.contents.as_slice())?;
                info!(
                    stop_all = req.stop_all_flag,
                    ids = ?req.display_ids,
                    "StopDisplayStreamingRequest"
                );
                if req.stop_all_flag || req.display_ids.is_empty() {
                    self.stop_desktop_streaming();
                } else {
                    self.stop_desktop_displays(&req.display_ids);
                }
                let resp = StopDisplayStreamingResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::STOP_DISPLAY_STREAMING_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::SET_PRIVACY_MODE_REQ => {
                let req = SetPrivacyModeRequest::decode(em.contents.as_slice())?;
                let resp = SetPrivacyModeResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    privacy_mode: req.privacy_mode,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::SET_PRIVACY_MODE_RESP,
                    &resp,
                )
                .await?;
            }

            // ======================== DESKTOP INPUT EVENTS ========================
            event_types::MOTION_EVENT => {
                if let Ok(ev) = MotionEvent::decode(em.contents.as_slice()) {
                    self.input.handle_motion(&ev);
                }
            }
            event_types::MULTI_MOTION_EVENT => {
                if let Ok(ev) = MultiMotionEvent::decode(em.contents.as_slice()) {
                    self.input.handle_multi_motion(&ev);
                }
            }
            event_types::MULTIPLE_TOUCH_EVENT => {
                if let Ok(ev) = MultipleTouchEvent::decode(em.contents.as_slice()) {
                    self.input.handle_touch(&ev);
                }
            }
            event_types::INPUT_DEVICE_EVENT => {
                if let Ok(ev) = InputDeviceEvent::decode(em.contents.as_slice()) {
                    self.input.handle_input_device(&ev);
                }
            }
            event_types::CLIPBOARD_UPDATE => {
                if let Ok(ev) = ClipboardUpdateEvent::decode(em.contents.as_slice()) {
                    info!(mime = %ev.mime_type, len = ev.text.len(), "HMD ClipboardUpdateEvent");
                }
            }

            // ======================== VR / STEAMVR / OPENXR ========================
            event_types::GET_STEAMVR_STATE_REQ => {
                let req = GetSteamVrStateRequest::decode(em.contents.as_slice())?;
                let state = if self.active_vr.is_some() {
                    SteamVrState::KSteamVrStateStreaming
                } else {
                    SteamVrState::KSteamVrStateConnected
                };
                let resp = GetSteamVrStateResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    state: state as i32,
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::GET_STEAMVR_STATE_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::LAUNCH_STEAMVR_REQ => {
                let req = LaunchSteamVrRequest::decode(em.contents.as_slice())?;
                info!("LaunchSteamVRRequest -> Linux VR backend ready");
                let resp = LaunchSteamVrResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::LAUNCH_STEAMVR_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::INITIALIZE_STEAMVR_DRIVER_REQ => {
                let req = InitializeSteamVrDriverRequest::decode(em.contents.as_slice())?;
                if self.cfg.dpvr_mode {
                    let (dp_w, dp_h) = self.cfg.effective_vr_resolution();
                    self.vr_driver_width = dp_w;
                    self.vr_driver_height = dp_h;
                    self.vr_driver_fps = 90;
                } else {
                    if req.width > 0 {
                        self.vr_driver_width = (req.width as u32).clamp(320, 8192) & !1;
                    }
                    if req.height > 0 {
                        self.vr_driver_height = (req.height as u32).clamp(320, 8192) & !1;
                    }
                    if req.frame_rate > 0 {
                        self.vr_driver_fps = (req.frame_rate as u32).clamp(30, 144);
                    }
                }
                let dp_mode = self.cfg.effective_dp_mode();
                self.vr_config_dirty = false;
                self.vr_hub.set_refresh_rate(self.vr_driver_fps as f32);
                self.vr_hub
                    .set_render_resolution(self.vr_driver_width, self.vr_driver_height);
                self.vr_hub.set_dp_mode(dp_mode, self.cfg.dpvr_rotation);
                let _ = write_driver_full_config(
                    self.vr_driver_width,
                    self.vr_driver_height,
                    self.vr_driver_fps,
                    dp_mode,
                    self.cfg.dpvr_rotation,
                );
                info!(
                    w = self.vr_driver_width,
                    h = self.vr_driver_height,
                    fps = self.vr_driver_fps,
                    dp_mode,
                    "InitializeSteamVRDriverRequest"
                );
                let resp = InitializeSteamVrDriverResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                    width: self.vr_driver_width as i32,
                    height: self.vr_driver_height as i32,
                    frame_rate: self.vr_driver_fps as i32,
                    half_frame_rate_flag: !self.cfg.dpvr_mode
                        && (self.cfg.asw_enabled || req.half_frame_rate_flag),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::INITIALIZE_STEAMVR_DRIVER_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::START_STEAMVR_DRIVER_REQ => {
                let req = StartSteamVrDriverRequest::decode(em.contents.as_slice())?;
                info!("StartSteamVRDriverRequest");
                let resp = StartSteamVrDriverResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::START_STEAMVR_DRIVER_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::STOP_STEAMVR_DRIVER_REQ => {
                let req = StopSteamVrDriverRequest::decode(em.contents.as_slice())?;
                info!("StopSteamVRDriverRequest");
                self.stop_vr_streaming();
                let resp = StopSteamVrDriverResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::STOP_STEAMVR_DRIVER_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::START_STEAMVR_STREAMING_REQ => {
                let req = StartSteamVrStreamingRequest::decode(em.contents.as_slice())?;
                info!("StartSteamVRStreamingRequest -> launching dual-eye VR session");
                let res = self
                    .start_vr_streaming(StreamingContentType::KStreamingContentSteamVrApp)
                    .await;
                let resp = StartSteamVrStreamingResponse {
                    request_id: req.request_id,
                    result: match res {
                        Ok(()) => ok_result(),
                        Err(e) => err_result(-1, e.to_string()),
                    },
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::START_STEAMVR_STREAMING_RESP,
                    &resp,
                )
                .await?;
                if resp.result.as_ref().map(|r| r.result_code == 0).unwrap_or(false) {
                    if self.cfg.asw_enabled && !self.cfg.dpvr_mode {
                        let _ = self
                            .send_switch_notify(
                                event_types::CHANGE_HALF_FRAME_RATE_FLAG,
                                &ChangeHalfFrameRateFlagEvent {
                                    half_frame_rate_flag: true,
                                },
                            )
                            .await;
                    }
                    if self.cfg.enable_face_tracking {
                        let _ = self
                            .send_face_tracking_state(true, self.cfg.face_tracking_mode)
                            .await;
                    }
                    if self.cfg.enable_eye_tracking {
                        let _ = self.send_eye_tracking_state(true).await;
                    }
                    if self.cfg.enable_hand_tracking {
                        let _ = self.send_hand_tracking_state(true).await;
                    }
                }
            }
            event_types::STOP_STEAMVR_STREAMING_REQ => {
                let req = StopSteamVrStreamingRequest::decode(em.contents.as_slice())?;
                info!("StopSteamVRStreamingRequest");
                self.stop_vr_streaming();
                let resp = StopSteamVrStreamingResponse {
                    request_id: req.request_id,
                    result: ok_result(),
                };
                self.reply_event(
                    reply_req_id,
                    channel,
                    event_types::STOP_STEAMVR_STREAMING_RESP,
                    &resp,
                )
                .await?;
            }
            event_types::CHANGE_FRAME_RATE => {
                if let Ok(ev) = ChangeFrameRateEvent::decode(em.contents.as_slice()) {
                    if self.cfg.dpvr_mode {
                        self.vr_driver_fps = 90;
                        self.vr_hub.set_refresh_rate(90.0);
                        info!(requested = ev.frame_rate, "ignoring ChangeFrameRateEvent in DP-VR mode (pinned to 90Hz)");
                    } else if ev.frame_rate > 0 {
                        self.vr_driver_fps = (ev.frame_rate as u32).clamp(30, 144);
                        self.vr_hub.set_refresh_rate(self.vr_driver_fps as f32);
                        let _ = write_driver_full_config(
                            self.vr_driver_width,
                            self.vr_driver_height,
                            self.vr_driver_fps,
                            0,
                            self.cfg.dpvr_rotation,
                        );
                        info!(fps = self.vr_driver_fps, "VR frame rate updated");
                    }
                }
            }
            event_types::CHANGE_HALF_FRAME_RATE_FLAG => {
                if let Ok(ev) = ChangeHalfFrameRateFlagEvent::decode(em.contents.as_slice()) {
                    self.cfg.asw_enabled = ev.half_frame_rate_flag;
                    info!(asw = ev.half_frame_rate_flag, "HMD ChangeHalfFrameRateFlagEvent");
                }
            }
            event_types::CHANGE_DISPLAY_WINDOW_LAYOUT => {
                if let Ok(ev) = ChangeDisplayWindowLayoutEvent::decode(em.contents.as_slice()) {
                    for wl in &ev.window_layouts {
                        if let Some(d) = self
                            .displays
                            .iter_mut()
                            .find(|d| d.display_id == wl.display_id)
                        {
                            d.origin_x = wl.origin_x;
                            d.origin_y = wl.origin_y;
                        }
                    }
                    self.sync_displays_to_runtime();
                    if self.cfg.sync_layout_to_os {
                        let displays_for_os = self.displays.clone();
                        match tokio::task::spawn_blocking(move || {
                            apply_os_display_layout(&displays_for_os)
                        })
                        .await
                        {
                            Ok(Ok(msg)) => push_runtime_log(
                                &self.status,
                                format!("HMD layout change -> {msg}"),
                            ),
                            Ok(Err(e)) => warn!("sync HMD display layout to OS failed: {e}"),
                            Err(e) => warn!("sync HMD display layout task panicked: {e}"),
                        }
                    } else {
                        push_runtime_log(
                            &self.status,
                            format!(
                                "HMD updated {} display position(s) (synced to control panel)",
                                ev.window_layouts.len()
                            ),
                        );
                    }
                    info!(count = ev.window_layouts.len(), "HMD updated display window layout");
                }
            }
            event_types::PCH_ENABLE => {
                if let Ok(ev) = PchEnableEvent::decode(em.contents.as_slice()) {
                    self.cfg.pch_enabled = ev.enable;
                    info!(enable = ev.enable, "HMD PCHEnableEvent");
                }
            }
            event_types::PCH_ACTIVE => {
                if let Ok(ev) = PchActiveEvent::decode(em.contents.as_slice()) {
                    if let Some(st) = &self.status {
                        if let Ok(mut guard) = st.write() {
                            guard.pch_active = ev.active;
                        }
                    }
                    info!(active = ev.active, show_cursor = ev.show_cursor, "HMD PCHActiveEvent");
                }
            }
            event_types::PCH_REQUEST => {
                if let Ok(ev) = PchRequestEvent::decode(em.contents.as_slice()) {
                    if let Some(st) = &self.status {
                        if let Ok(mut guard) = st.write() {
                            guard.pch_active = ev.active;
                        }
                    }
                    debug!(active = ev.active, x = ev.mouse_position_x, y = ev.mouse_position_y, "HMD PCHRequestEvent");
                }
            }
            event_types::PCH_WINDOW_MAP => {
                if let Ok(ev) = PchWindowMapEvent::decode(em.contents.as_slice()) {
                    debug!(display = %ev.display_id, delete = ev.delete, "HMD PCHWindowMapEvent");
                }
            }

            // ======================== MISC / TELEMETRY ========================
            event_types::SET_STREAMING_SESSION_PARAM_RESP => {
                if let Ok(resp) = SetStreamingSessionParamResponse::decode(em.contents.as_slice()) {
                    info!(
                        content_type = resp.content_type,
                        result = ?resp.result,
                        "HMD SetStreamingSessionParamResponse"
                    );
                }
            }
            event_types::CHANGE_CONFIG => {
                if let Ok(ev) = ChangeConfigEvent::decode(em.contents.as_slice()) {
                    debug!(config = %ev.contents, "HMD ChangeConfigEvent");
                }
            }
            event_types::DYNAMIC_COMMAND => {
                if let Ok(ev) = DynamicCommandEvent::decode(em.contents.as_slice()) {
                    debug!(cmd = %ev.command, "HMD DynamicCommandEvent");
                }
            }
            event_types::DESKTOP_STREAMING_HMD => {
                if let Ok(ev) = DesktopStreamingHmdEvent::decode(em.contents.as_slice()) {
                    debug!(
                        wifi_ch = %ev.wireless_channel,
                        rssi = %ev.wireless_rssi,
                        speed = %ev.wireless_speed,
                        "DesktopStreamingHmdEvent"
                    );
                }
            }
            event_types::UPDATE_STREAMING_STATISTICS => {
                if let Ok(ev) = UpdateStreamingStatisticsEvent::decode(em.contents.as_slice()) {
                    trace!(ts = ev.timestamp_ms, "UpdateStreamingStatisticsEvent");
                }
            }
            event_types::UPDATE_DESKTOP_STREAMING_STATISTICS => {
                if let Ok(ev) =
                    UpdateDesktopStreamingStatisticsEvent::decode(em.contents.as_slice())
                {
                    trace!(
                        fps = ev.frame_rate,
                        bitrate = ev.bitrate_kbps,
                        delay_ms = ev.total_delay,
                        "UpdateDesktopStreamingStatisticsEvent"
                    );
                }
            }
            event_types::DEVICE_BATTERY_VOLUMES => {
                if let Ok(ev) = DeviceBatteryVolumesEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_battery_volumes(&ev);
                }
            }
            other => {
                info!(event_type = %other, len = em.contents.len(), "unhandled PICOConnect switch event");
            }
        }
        Ok(())
    }

    async fn handle_vr_event_stream(&mut self, _channel: u8, payload: Bytes) -> anyhow::Result<()> {
        let em = match decode_rpc(payload)? {
            RpcMessage::Notify { body, .. } => EventMessage::decode(body.as_ref())?,
            RpcMessage::Request(req) => EventMessage::decode(req.body.as_slice())?,
            _ => return Ok(()),
        };
        let raw_etype = String::from_utf8_lossy(&em.event_type);
        let etype = if raw_etype.contains('.') {
            raw_etype.into_owned()
        } else {
            format!("ps_rpc.{raw_etype}")
        };
        match etype.as_str() {
            event_types::DEVICE_POSE => {
                if let Ok(ev) = DevicePoseEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_device_pose(&ev);
                }
            }
            event_types::VIEW_LOCATIONS => {
                if let Ok(ev) = ViewLocationsEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_view_locations(&ev);
                }
            }
            event_types::CONTROLLER_BUTTON => {
                if let Ok(ev) = ControllerButtonEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_controller_button(&ev);
                }
            }
            event_types::CONTROLLER_STATE => {
                if let Ok(ev) = ControllerStateEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_controller_state(&ev);
                }
            }
            event_types::FOV_CHANGED => {
                if let Ok(ev) = FovChangedEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_fov_changed(&ev);
                }
            }
            event_types::IPD_CHANGED => {
                if let Ok(ev) = IpdChangedEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_ipd_changed(&ev);
                }
            }
            event_types::DEVICE_BATTERY_VOLUMES => {
                if let Ok(ev) = DeviceBatteryVolumesEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_battery_volumes(&ev);
                }
            }
            event_types::FACIAL_SIMULATION_DATA => {
                if let Ok(ev) = FacialSimulationDataEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_face_tracking(&ev);
                }
            }
            event_types::EYE_TRACKING_DATA => {
                if let Ok(ev) = EyeTrackingDataEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_eye_tracking(&ev);
                }
            }
            event_types::HAND_TRACKING_DATA => {
                if let Ok(ev) = HandJointLocationsEvent::decode(em.contents.as_slice()) {
                    self.vr_hub.on_hand_tracking(&ev);
                }
            }
            other => {
                trace!(event_type = %other, "VR EventStream event");
            }
        }
        Ok(())
    }

    async fn start_desktop_streaming(
        &mut self,
        requested: &[DisplayStreamingParam],
    ) -> anyhow::Result<Vec<DisplayStreamingParam>> {
        self.stop_desktop_streaming();
        let mut owned_channels = Vec::new();
        let mut video_streams = Vec::new();
        let mut applied_params = Vec::new();

        struct PendingDesktopStream {
            display_id: String,
            vch: u8,
            pw_node_id: Option<u32>,
            enc_cfg: VideoEncoderConfig,
            kf_rx: mpsc::Receiver<()>,
        }
        let mut pending_videos: Vec<PendingDesktopStream> = Vec::new();

        let params: Vec<DisplayStreamingParam> = if requested.is_empty() {
            vec![DisplayStreamingParam {
                display_id: self
                    .displays
                    .first()
                    .map(|d| d.display_id.clone())
                    .unwrap_or_else(|| "display-0".to_string()),
                resolution: Some(Resolution {
                    width: 1920.0,
                    height: 1080.0,
                    scale: 1.0,
                }),
                frame_rate: self.cfg.desktop_fps as i32,
                bitrate_kbps: self.cfg.desktop_bitrate_kbps as i32,
                reason: ok_result(),
                capture_resolution: None,
                rotation_clockwise_degree: 0,
            }]
        } else {
            requested.to_vec()
        };

        let conn_type = self.connection_type() as i32;

        for p in &params {
            let vch = match self.alloc_channel() {
                Ok(ch) => ch,
                Err(e) => {
                    for ch in owned_channels {
                        self.channel_roles.remove(&ch);
                    }
                    return Err(e);
                }
            };
            owned_channels.push(vch);
            let (kf_tx, kf_rx) = mpsc::channel(8);
            self.channel_roles
                .insert(vch, ChannelRole::VideoKeyframeFeedback { keyframe_tx: kf_tx });

            let width = p
                .resolution
                .as_ref()
                .filter(|r| r.width.is_finite())
                .map(|r| (r.width.clamp(320.0, 4096.0) as u32) & !1)
                .unwrap_or(1920);
            let height = p
                .resolution
                .as_ref()
                .filter(|r| r.height.is_finite())
                .map(|r| (r.height.clamp(240.0, 4096.0) as u32) & !1)
                .unwrap_or(1080);
            let fps = if p.frame_rate > 0 {
                (p.frame_rate as u32).clamp(15, 144)
            } else {
                self.cfg.desktop_fps.clamp(15, 144)
            };
            let bitrate = if p.bitrate_kbps > 0 {
                (p.bitrate_kbps as u32).clamp(1_000, 150_000)
            } else {
                self.cfg.desktop_bitrate_kbps.clamp(1_000, 150_000)
            };

            let stream_id = Uuid::new_v4().to_string();
            video_streams.push(VideoStream {
                stream_id: stream_id.into_bytes(),
                description: p.display_id.as_bytes().to_vec(),
                video_codec_config: Some(VideoCodecConfig {
                    video_codec_type: self.cfg.codec as i32,
                    width: width as i32,
                    height: height as i32,
                    bitrate_kbps: bitrate as i32,
                    fps: fps as i32,
                    slice_enabled: false,
                    gop: fps,
                    bit_depth: VideoBitDepth::K8Bit as i32,
                }),
                connection_config: Some(ConnectionConfig {
                    connection_type: conn_type,
                    addr: Vec::new(),
                    port: 0,
                    direction: Direction::KSend as i32,
                    channel: vch as u32,
                }),
                package_config: Some(PackageConfig {
                    packet_type: self.cfg.package_type as i32,
                    rtp_param: None,
                }),
                render_width: width as i32,
                render_height: height as i32,
                effective_width: width as i32,
                effective_height: height as i32,
                alpha_extension: false,
                depth_layout_mode: 0,
                alpha_transmission_mode: 0,
            });

            let enc_cfg = VideoEncoderConfig {
                width,
                height,
                fps,
                bitrate_kbps: bitrate,
                codec: self.cfg.codec,
                backend: self.cfg.encoder_backend,
                gop: fps,
                bit_depth_10: false,
            };
            let pw_node_id = self.vdisp_mgr.pipewire_node_id(&p.display_id).await;
            pending_videos.push(PendingDesktopStream {
                display_id: p.display_id.clone(),
                vch,
                pw_node_id,
                enc_cfg,
                kf_rx,
            });

            let mut ap = p.clone();
            ap.reason = ok_result();
            applied_params.push(ap);
        }

        // Allocate audio channels (replacing any prior audio stream to prevent duplicate pw-cat)
        let pending_audio = match self.prepare_audio_streams() {
            Ok(a) => a,
            Err(e) => {
                for ch in owned_channels {
                    self.channel_roles.remove(&ch);
                }
                return Err(e);
            }
        };

        let session_param = SessionParam {
            session_id: Uuid::new_v4().to_string().into_bytes(),
            description: b"desktop".to_vec(),
            connection_type: conn_type,
            audio_streams: pending_audio.streams.clone(),
            video_streams,
            event_streams: Vec::new(),
            // Deferred: companion UdpProbeSession + dynamic encoder bitrate ABR not yet implemented.
            udp_probe: None,
        };

        let set_req = SetStreamingSessionParamRequest {
            request_id: Uuid::new_v4().to_string().into_bytes(),
            content_type: StreamingContentType::KStreamingContentDesktop as i32,
            session_param: Some(session_param),
            config_json: self.cfg.default_config_json().into_bytes(),
            audio_config: Vec::new(),
        };
        if let Err(e) = self
            .send_switch_request(event_types::SET_STREAMING_SESSION_PARAM_REQ, &set_req)
            .await
        {
            for ch in owned_channels {
                self.channel_roles.remove(&ch);
            }
            self.rollback_pending_audio(&pending_audio);
            return Err(e);
        }

        // Only spawn video & audio pipelines after SetStreamingSessionParamRequest succeeds
        for pv in pending_videos {
            let (d_stop_tx, d_stop_rx) = watch::channel(false);
            spawn_desktop_video_streamer(
                pv.display_id.clone(),
                pv.vch,
                self.cfg.package_type,
                self.cfg.capture_source,
                pv.pw_node_id,
                pv.enc_cfg,
                self.sender.clone(),
                pv.kf_rx,
                d_stop_rx,
            );
            if let Some(prev) = self.active_desktop.insert(
                pv.display_id,
                ActiveStreamGroup {
                    stop_tx: d_stop_tx,
                    channels: vec![pv.vch],
                },
            ) {
                let _ = prev.stop_tx.send(true);
                for ch in prev.channels {
                    self.channel_roles.remove(&ch);
                }
            }
        }
        self.activate_pending_audio(pending_audio);

        self.app_connected = true;
        self.update_connected_status();
        push_runtime_log(&self.status, "Desktop streaming started");
        Ok(applied_params)
    }

    async fn start_vr_streaming(
        &mut self,
        content_type: StreamingContentType,
    ) -> anyhow::Result<()> {
        self.stop_vr_streaming();
        let (stop_tx, stop_rx) = watch::channel(false);
        let mut owned_channels = Vec::new();
        let conn_type = self.connection_type() as i32;

        // Allocate VR EventStream channel for 6DoF poses, controller buttons, FOV/IPD, face/eye tracking & haptics
        let ev_ch = self.alloc_channel()?;
        owned_channels.push(ev_ch);
        self.vr_event_channel = Some(ev_ch);
        self.channel_roles
            .insert(ev_ch, ChannelRole::VrEventStream);
        let event_streams = vec![EventStream {
            stream_id: Uuid::new_v4().to_string().into_bytes(),
            connection_config: Some(ConnectionConfig {
                connection_type: conn_type,
                addr: Vec::new(),
                port: 0,
                direction: Direction::KSendAndReceive as i32,
                channel: ev_ch as u32,
            }),
        }];

        // Official PICO DP-VR Direct Mode: zero video streams over USB/LAN!
        // Video travels directly over DisplayPort 1.4+DSC (5176x2804@90Hz) inside driver_pico_linux.so.
        if self.cfg.dpvr_mode {
            let (dp_w, dp_h) = self.cfg.effective_vr_resolution();
            let dp_mode = self.cfg.effective_dp_mode();
            self.vr_driver_width = dp_w;
            self.vr_driver_height = dp_h;
            self.vr_driver_fps = 90;
            self.vr_hub.set_render_resolution(dp_w, dp_h);
            self.vr_hub.set_refresh_rate(90.0);
            self.vr_hub.set_dp_mode(dp_mode, self.cfg.dpvr_rotation);
            let _ = write_driver_full_config(
                dp_w,
                dp_h,
                90,
                dp_mode,
                self.cfg.dpvr_rotation,
            );

            let pending_audio = match self.prepare_audio_streams() {
                Ok(a) => a,
                Err(e) => {
                    self.vr_event_channel = None;
                    for ch in owned_channels {
                        self.channel_roles.remove(&ch);
                    }
                    return Err(e);
                }
            };

            let session_param = SessionParam {
                session_id: Uuid::new_v4().to_string().into_bytes(),
                description: b"steamvr".to_vec(),
                connection_type: conn_type,
                audio_streams: pending_audio.streams.clone(),
                video_streams: Vec::new(), // DP session must not negotiate video streams
                event_streams,
                udp_probe: None,
            };

            let set_req = SetStreamingSessionParamRequest {
                request_id: Uuid::new_v4().to_string().into_bytes(),
                content_type: content_type as i32,
                session_param: Some(session_param),
                config_json: self.cfg.default_config_json().into_bytes(),
                audio_config: Vec::new(),
            };
            if let Err(e) = self
                .send_switch_request(event_types::SET_STREAMING_SESSION_PARAM_REQ, &set_req)
                .await
            {
                self.vr_event_channel = None;
                for ch in owned_channels {
                    self.channel_roles.remove(&ch);
                }
                self.rollback_pending_audio(&pending_audio);
                return Err(e);
            }

            self.activate_pending_audio(pending_audio);
            self.active_vr = Some(ActiveStreamGroup {
                stop_tx,
                channels: owned_channels,
            });
            self.app_connected = true;
            self.update_connected_status();
            push_runtime_log(
                &self.status,
                format!(
                    "DP-VR Direct Mode started (dpMode={dp_mode}, render={}x{} -> DP 5176x2804@90Hz, video_streams=0)",
                    dp_w, dp_h
                ),
            );
            return Ok(());
        }

        // Non-DP-VR streaming mode: explicitly clear any prior DP-VR mode in hub & driver config.
        self.vr_hub.set_dp_mode(0, self.cfg.dpvr_rotation);
        self.vr_hub
            .set_render_resolution(self.vr_driver_width, self.vr_driver_height);
        self.vr_hub.set_refresh_rate(self.vr_driver_fps as f32);
        let _ = write_driver_full_config(
            self.vr_driver_width,
            self.vr_driver_height,
            self.vr_driver_fps,
            0,
            self.cfg.dpvr_rotation,
        );

        // Allocate dual-eye video channels: "left_eye" & "right_eye" (verified from BuildSteamVRVideoStreamParam!)
        let clamped_vr_bitrate = self
            .cfg
            .vr_bitrate_kbps
            .min(self.cfg.max_vr_bitrate_kbps());
        let per_eye_bitrate = (clamped_vr_bitrate / 2).max(5_000);
        let encode_fps = if self.cfg.asw_enabled {
            (self.vr_driver_fps / 2).max(36)
        } else {
            self.vr_driver_fps
        };
        let is_10bit = self.cfg.effective_bit_depth() == 10;
        let bit_depth_proto = if is_10bit {
            VideoBitDepth::K10Bit as i32
        } else {
            VideoBitDepth::K8Bit as i32
        };

        let left_ch = match self.alloc_channel() {
            Ok(ch) => ch,
            Err(e) => {
                self.vr_event_channel = None;
                for ch in owned_channels {
                    self.channel_roles.remove(&ch);
                }
                return Err(e);
            }
        };
        owned_channels.push(left_ch);
        let (left_kf_tx, left_kf_rx) = mpsc::channel(8);
        self.channel_roles.insert(
            left_ch,
            ChannelRole::VideoKeyframeFeedback {
                keyframe_tx: left_kf_tx,
            },
        );

        let right_ch = match self.alloc_channel() {
            Ok(ch) => ch,
            Err(e) => {
                self.vr_event_channel = None;
                for ch in owned_channels {
                    self.channel_roles.remove(&ch);
                }
                return Err(e);
            }
        };
        owned_channels.push(right_ch);
        let (right_kf_tx, right_kf_rx) = mpsc::channel(8);
        self.channel_roles.insert(
            right_ch,
            ChannelRole::VideoKeyframeFeedback {
                keyframe_tx: right_kf_tx,
            },
        );

        // H.264/AVC hardware encoders cap at 4096x4096; preserve full SteamVR render_width/height
        // while proportionally capping the encoded stream dimensions when codec is H.264.
        let (enc_w, enc_h) = if self.cfg.codec == VideoCodecType::KH264
            && (self.vr_driver_width > 4096 || self.vr_driver_height > 4096)
        {
            let max_dim = self.vr_driver_width.max(self.vr_driver_height) as f64;
            let scale = 4096.0 / max_dim;
            let w = ((self.vr_driver_width as f64 * scale).floor() as u32).clamp(320, 4096) & !1;
            let h = ((self.vr_driver_height as f64 * scale).floor() as u32).clamp(320, 4096) & !1;
            warn!(
                render_w = self.vr_driver_width,
                render_h = self.vr_driver_height,
                enc_w = w,
                enc_h = h,
                "H.264 codec capped encode resolution to 4096 max (switch to H.265/AV1 for 4320+/5184+)"
            );
            (w, h)
        } else {
            (self.vr_driver_width, self.vr_driver_height)
        };

        let mut video_streams = Vec::with_capacity(2);
        for (eye_name, vch) in [("left_eye", left_ch), ("right_eye", right_ch)] {
            video_streams.push(VideoStream {
                stream_id: Uuid::new_v4().to_string().into_bytes(),
                description: eye_name.as_bytes().to_vec(),
                video_codec_config: Some(VideoCodecConfig {
                    video_codec_type: self.cfg.codec as i32,
                    width: enc_w as i32,
                    height: enc_h as i32,
                    bitrate_kbps: per_eye_bitrate as i32,
                    fps: encode_fps as i32,
                    slice_enabled: false,
                    gop: encode_fps,
                    bit_depth: bit_depth_proto,
                }),
                connection_config: Some(ConnectionConfig {
                    connection_type: conn_type,
                    addr: Vec::new(),
                    port: 0,
                    direction: Direction::KSend as i32,
                    channel: vch as u32,
                }),
                package_config: Some(PackageConfig {
                    packet_type: self.cfg.package_type as i32,
                    rtp_param: None,
                }),
                render_width: self.vr_driver_width as i32,
                render_height: self.vr_driver_height as i32,
                effective_width: enc_w as i32,
                effective_height: enc_h as i32,
                alpha_extension: false,
                depth_layout_mode: 0,
                alpha_transmission_mode: 0,
            });
        }

        let pending_audio = match self.prepare_audio_streams() {
            Ok(a) => a,
            Err(e) => {
                self.vr_event_channel = None;
                for ch in owned_channels {
                    self.channel_roles.remove(&ch);
                }
                return Err(e);
            }
        };

        let session_param = SessionParam {
            session_id: Uuid::new_v4().to_string().into_bytes(),
            description: b"steamvr".to_vec(),
            connection_type: conn_type,
            audio_streams: pending_audio.streams.clone(),
            video_streams,
            event_streams,
            // Deferred: companion UdpProbeSession + dynamic encoder bitrate ABR not yet implemented.
            udp_probe: None,
        };

        let set_req = SetStreamingSessionParamRequest {
            request_id: Uuid::new_v4().to_string().into_bytes(),
            content_type: content_type as i32,
            session_param: Some(session_param),
            config_json: self.cfg.default_config_json().into_bytes(),
            audio_config: Vec::new(),
        };
        if let Err(e) = self
            .send_switch_request(event_types::SET_STREAMING_SESSION_PARAM_REQ, &set_req)
            .await
        {
            self.vr_event_channel = None;
            for ch in owned_channels {
                self.channel_roles.remove(&ch);
            }
            self.rollback_pending_audio(&pending_audio);
            return Err(e);
        }

        // Only spawn encoders & audio after SetStreamingSessionParamRequest is transmitted
        let per_eye_enc_cfg = VideoEncoderConfig {
            width: enc_w,
            height: enc_h,
            fps: encode_fps,
            bitrate_kbps: per_eye_bitrate,
            codec: self.cfg.codec,
            backend: self.cfg.encoder_backend,
            gop: encode_fps,
            bit_depth_10: is_10bit,
        };
        spawn_vr_stereo_streamer(
            left_ch,
            right_ch,
            self.cfg.package_type,
            self.cfg.vr_frame_source,
            per_eye_enc_cfg,
            Arc::clone(&self.vr_hub),
            self.sender.clone(),
            left_kf_rx,
            right_kf_rx,
            stop_rx.clone(),
        );
        self.activate_pending_audio(pending_audio);

        self.active_vr = Some(ActiveStreamGroup {
            stop_tx,
            channels: owned_channels,
        });
        self.app_connected = true;
        self.update_connected_status();
        push_runtime_log(
            &self.status,
            format!(
                "VR streaming started ({}x{} @{}fps, face_tracking={}, eye_tracking={})",
                self.vr_driver_width,
                self.vr_driver_height,
                self.vr_driver_fps,
                self.cfg.enable_face_tracking,
                self.cfg.enable_eye_tracking
            ),
        );
        Ok(())
    }

    fn prepare_audio_streams(&mut self) -> anyhow::Result<PendingAudioStreams> {
        // Stop any existing audio pair first so desktop+VR switches never spawn duplicate pw-cat streams
        self.stop_audio_streams();

        let conn_type = self.connection_type() as i32;
        let codec_cfg = AudioCodecConfig {
            audio_codec_type: AudioCodecType::KPcm as i32,
            channels: AUDIO_CHANNELS,
            sample_depth: AUDIO_SAMPLE_DEPTH,
            sample_rate: AUDIO_SAMPLE_RATE,
        };

        let spk_ch = self.alloc_channel()?;
        self.channel_roles.insert(spk_ch, ChannelRole::AudioSpeaker);

        let mic_ch = match self.alloc_channel() {
            Ok(ch) => ch,
            Err(e) => {
                self.channel_roles.remove(&spk_ch);
                return Err(e);
            }
        };
        let (mic_tx, mic_rx) = mpsc::channel(64);
        self.channel_roles
            .insert(mic_ch, ChannelRole::AudioMicReceiver { mic_tx });

        let streams = vec![
            AudioStream {
                stream_id: Uuid::new_v4().to_string().into_bytes(),
                audio_codec_config: Some(codec_cfg.clone()),
                connection_config: Some(ConnectionConfig {
                    connection_type: conn_type,
                    addr: Vec::new(),
                    port: 0,
                    direction: Direction::KSend as i32,
                    channel: spk_ch as u32,
                }),
                package_config: Some(PackageConfig {
                    packet_type: PackageType::KDynamic as i32,
                    rtp_param: None,
                }),
            },
            AudioStream {
                stream_id: Uuid::new_v4().to_string().into_bytes(),
                audio_codec_config: Some(codec_cfg),
                connection_config: Some(ConnectionConfig {
                    connection_type: conn_type,
                    addr: Vec::new(),
                    port: 0,
                    direction: Direction::KReceive as i32,
                    channel: mic_ch as u32,
                }),
                package_config: Some(PackageConfig {
                    packet_type: PackageType::KDynamic as i32,
                    rtp_param: None,
                }),
            },
        ];

        Ok(PendingAudioStreams {
            spk_ch,
            mic_ch,
            mic_rx,
            streams,
        })
    }

    fn rollback_pending_audio(&mut self, pending: &PendingAudioStreams) {
        self.channel_roles.remove(&pending.spk_ch);
        self.channel_roles.remove(&pending.mic_ch);
    }

    fn activate_pending_audio(&mut self, pending: PendingAudioStreams) {
        let (stop_tx, stop_rx) = watch::channel(false);
        spawn_audio_sender(self.sender.clone(), pending.spk_ch, stop_rx.clone());
        spawn_audio_receiver(pending.mic_rx, stop_rx);
        self.active_audio = Some(ActiveStreamGroup {
            stop_tx,
            channels: vec![pending.spk_ch, pending.mic_ch],
        });
    }

    fn stop_audio_streams(&mut self) {
        if let Some(grp) = self.active_audio.take() {
            let _ = grp.stop_tx.send(true);
            for ch in grp.channels {
                self.channel_roles.remove(&ch);
            }
        }
    }

    fn stop_desktop_displays(&mut self, display_ids: &[String]) {
        let mut stopped_any = false;
        for id in display_ids {
            if let Some(grp) = self.active_desktop.remove(id) {
                let _ = grp.stop_tx.send(true);
                for ch in grp.channels {
                    self.channel_roles.remove(&ch);
                }
                stopped_any = true;
            }
        }
        if stopped_any {
            if self.active_desktop.is_empty() && self.active_vr.is_none() {
                self.stop_audio_streams();
            }
            if self.app_connected {
                self.update_connected_status();
            }
        }
    }

    fn stop_desktop_streaming(&mut self) {
        if !self.active_desktop.is_empty() {
            for (_, grp) in self.active_desktop.drain() {
                let _ = grp.stop_tx.send(true);
                for ch in grp.channels {
                    self.channel_roles.remove(&ch);
                }
            }
            if self.active_vr.is_none() {
                self.stop_audio_streams();
            }
            if self.app_connected {
                self.update_connected_status();
            }
        }
    }

    fn stop_vr_streaming(&mut self) {
        self.vr_event_channel = None;
        self.vr_hub.reset_tracking_inputs();
        if let Some(grp) = self.active_vr.take() {
            let _ = grp.stop_tx.send(true);
            for ch in grp.channels {
                self.channel_roles.remove(&ch);
            }
            if self.active_desktop.is_empty() {
                self.stop_audio_streams();
            }
            if self.app_connected {
                self.update_connected_status();
            }
        }
        if self.vr_config_dirty {
            self.apply_cfg_to_vr_driver();
        }
    }
}

struct PendingAudioStreams {
    spk_ch: u8,
    mic_ch: u8,
    mic_rx: mpsc::Receiver<Bytes>,
    streams: Vec<AudioStream>,
}
