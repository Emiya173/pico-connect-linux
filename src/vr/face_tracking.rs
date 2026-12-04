//! PICO Face Tracking & Eye Tracking protocol implementation + Built-in VRCFaceTracking (VRCFT)
//! Standalone Unified Expressions v2 Engine (no external VRCFT app required!).
//!
//! Protocol messages (verified from `face_tracking.proto` & `eye_tracking.proto`):
//! - Control PC -> HMD (over VR `EventStream` / Switch channel):
//!   - `ps_rpc.ChangeFaceTrackingStateEvent { enable_flag, facial_simulation_mode }`
//!     - Mode 1: `PXR_FTM_FACE` (52 ARKit-compatible facial blendshapes via IR cameras)
//!     - Mode 2: `PXR_FTM_LIPS` (20 audio lip-sync weights)
//!     - Mode 3: `PXR_FTM_FACE_LIPS_BS` (Hybrid 52 face + 20 lip = 72 blendshapes)
//!     - Mode 4: `PXR_FTM_FACE_LIPS_VIS` (Face + visemes)
//!   - `ps_rpc.ChangeEyeTrackingStateEvent { enable_flag }`
//!   - `ps_rpc.ChangeHandTrackingStateEvent { enable_flag }`
//! - Data HMD -> PC (over VR `EventStream` channel):
//!   - `ps_rpc.FacialSimulationDataEvent`
//!   - `ps_rpc.EyeTrackingDataEvent`
//!
//! Output modes (`VrcftOutputMode`):
//! 1. `VrcftStandalone` (default): Directly replaces `benaclejames/VRCFaceTracking` by emitting the
//!    complete VRCFT Unified Expressions v2 (`/avatar/parameters/FT/v2/...`, 58+ single + combined
//!    parameters) + VRChat native eye tracking (`/tracking/eye/...`) + OSCQuery HTTP/mDNS discovery!
//! 2. `ExternalVrcftUdp`: Streams raw PICO 72-float blendshape packets over UDP (`127.0.0.1:29763`)
//!    for external VRCFaceTracking PICO modules.
//! 3. `Dual`: Emits both Standalone Unified Expressions OSC AND External VRCFT UDP packets.

use std::net::SocketAddr;

use bytes::{BufMut, BytesMut};
use mdns_sd::{ServiceDaemon, ServiceInfo};
use serde::Serialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, UdpSocket};
use tokio::sync::watch;
use tracing::{debug, info, trace, warn};

use crate::proto::ps_rpc::{EyeTrackingDataEvent, FacialSimulationDataEvent};

#[inline]
fn sanitize_f32(v: f32, min: f32, max: f32) -> f32 {
    if v.is_finite() {
        v.clamp(min, max)
    } else {
        0.0
    }
}

/// Compute `(pitch_deg, yaw_deg)` from a 3D gaze direction vector (OpenXR/PICO: +X right, +Y up, -Z forward).
/// Returns `(0.0, 0.0)` for degenerate / non-finite vectors so `atan2(0, -0)` never produces `+180°`.
#[inline]
fn gaze_pitch_yaw_deg(v: [f32; 3]) -> (f32, f32) {
    let len_sq = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    if !len_sq.is_finite() || len_sq < 1e-6 {
        return (0.0, 0.0);
    }
    let inv = len_sq.sqrt().recip();
    let x = v[0] * inv;
    let y = v[1] * inv;
    let z = v[2] * inv;
    // VRChat /tracking/eye/LeftRightPitchYaw convention: +pitch looks down, +yaw looks right
    let pitch = (-y).clamp(-1.0, 1.0).asin().to_degrees();
    let yaw = x.atan2(-z).to_degrees();
    (sanitize_f32(pitch, -90.0, 90.0), sanitize_f32(yaw, -90.0, 90.0))
}

/// Standard PICO XR / ARKit 52 facial expression blendshape names in exact index order (0..52).
pub const PICO_BLENDSHAPE_NAMES: [&str; 52] = [
    "EyeLookDownLeft",       // 0
    "NoseSneerLeft",         // 1
    "EyeLookInLeft",         // 2
    "BrowInnerUp",           // 3
    "BrowDownRight",         // 4
    "MouthClose",            // 5
    "MouthLowerDownRight",   // 6
    "JawOpen",               // 7
    "MouthUpperUpRight",     // 8
    "MouthShrugUpper",       // 9
    "MouthFunnel",           // 10
    "EyeLookInRight",        // 11
    "EyeLookDownRight",      // 12
    "NoseSneerRight",        // 13
    "MouthRollUpper",        // 14
    "JawRight",              // 15
    "BrowDownLeft",          // 16
    "MouthShrugLower",       // 17
    "MouthRollLower",        // 18
    "MouthSmileLeft",        // 19
    "MouthPressLeft",        // 20
    "MouthSmileRight",       // 21
    "MouthPressRight",       // 22
    "MouthDimpleRight",      // 23
    "MouthLeft",             // 24
    "JawForward",            // 25
    "EyeSquintLeft",         // 26
    "MouthFrownLeft",        // 27
    "EyeBlinkLeft",          // 28
    "CheekSquintLeft",       // 29
    "BrowOuterUpLeft",       // 30
    "EyeLookUpLeft",         // 31
    "JawLeft",               // 32
    "MouthStretchLeft",      // 33
    "MouthPucker",           // 34
    "EyeLookUpRight",        // 35
    "BrowOuterUpRight",      // 36
    "CheekSquintRight",      // 37
    "EyeBlinkRight",         // 38
    "MouthUpperUpLeft",      // 39
    "MouthFrownRight",       // 40
    "EyeSquintRight",        // 41
    "MouthStretchRight",     // 42
    "CheekPuff",             // 43
    "EyeLookOutLeft",        // 44
    "EyeLookOutRight",       // 45
    "EyeWideRight",          // 46
    "EyeWideLeft",           // 47
    "MouthRight",            // 48
    "MouthDimpleLeft",       // 49
    "MouthLowerDownLeft",    // 50
    "TongueOut",             // 51
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum FaceTrackingMode {
    Disabled = 0,
    FaceOnly = 1,
    LipsOnly = 2,
    HybridFaceAndLips = 3,
    FaceAndVisemes = 4,
}

/// Output protocol mode for face & eye tracking data.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VrcftOutputMode {
    /// Built-in VRCFaceTracking (Unified Expressions v2 + native VRChat eye OSC + OSCQuery) — no external VRCFT needed!
    VrcftStandalone,
    /// Raw PICO 72-float UDP bridge (`127.0.0.1:29763`) for external VRCFaceTracking modules.
    ExternalVrcftUdp,
    /// Emit both Standalone Unified Expressions OSC and External VRCFT UDP bridge simultaneously.
    Dual,
}

impl Default for VrcftOutputMode {
    fn default() -> Self {
        Self::VrcftStandalone
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct FaceTrackingSnapshot {
    pub active: bool,
    pub upper_valid: bool,
    pub lower_valid: bool,
    pub timestamp_ns: i64,
    /// Up to 72 PICO blendshape weights (indices 0..52 match `PICO_BLENDSHAPE_NAMES`).
    pub weights: Vec<f32>,
    pub lip_weights: Vec<f32>,
}

impl Default for FaceTrackingSnapshot {
    fn default() -> Self {
        Self {
            active: false,
            upper_valid: false,
            lower_valid: false,
            timestamp_ns: 0,
            weights: vec![0.0; 52],
            lip_weights: Vec::new(),
        }
    }
}

impl FaceTrackingSnapshot {
    pub fn update_from_proto(&mut self, ev: &FacialSimulationDataEvent) {
        self.active = ev.is_active;
        self.upper_valid = ev.upper_face_data_valid;
        self.lower_valid = ev.lower_face_data_valid;
        self.timestamp_ns = ev.timestamp_ns;
        if !ev.face_expression_weight.is_empty() {
            self.weights = ev.face_expression_weight.clone();
        }
        if !ev.lip_expression_data.is_empty() {
            self.lip_weights = ev.lip_expression_data.clone();
        }
    }

    pub fn weight(&self, idx: usize) -> f32 {
        sanitize_f32(self.weights.get(idx).copied().unwrap_or(0.0), 0.0, 1.0)
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct EyeTrackingSnapshot {
    pub active: bool,
    pub timestamp_ns: i64,
    pub left_gaze_dir: [f32; 3],
    pub right_gaze_dir: [f32; 3],
    pub combined_gaze_dir: [f32; 3],
    pub left_openness: f32,
    pub right_openness: f32,
    pub left_pupil_dilation: f32,
    pub right_pupil_dilation: f32,
    /// Normalized 2D gaze coordinates (0..1) for foveated encoding.
    pub left_gaze_2d: [f32; 2],
    pub right_gaze_2d: [f32; 2],
}

impl Default for EyeTrackingSnapshot {
    fn default() -> Self {
        Self {
            active: false,
            timestamp_ns: 0,
            left_gaze_dir: [0.0, 0.0, -1.0],
            right_gaze_dir: [0.0, 0.0, -1.0],
            combined_gaze_dir: [0.0, 0.0, -1.0],
            left_openness: 1.0,
            right_openness: 1.0,
            left_pupil_dilation: 0.5,
            right_pupil_dilation: 0.5,
            left_gaze_2d: [0.5, 0.5],
            right_gaze_2d: [0.5, 0.5],
        }
    }
}

impl EyeTrackingSnapshot {
    pub fn update_from_proto(&mut self, ev: &EyeTrackingDataEvent) {
        self.timestamp_ns = ev.timestamp_ns;
        self.active = ev.et_pico_available && ev.et_pico.is_some();
        if self.active {
            if let Some(et) = &ev.et_pico {
                if let Some(v) = &et.left_eye_gaze_vector {
                    self.left_gaze_dir = [
                        sanitize_f32(v.x, -10.0, 10.0),
                        sanitize_f32(v.y, -10.0, 10.0),
                        sanitize_f32(v.z, -10.0, 10.0),
                    ];
                }
                if let Some(v) = &et.right_eye_gaze_vector {
                    self.right_gaze_dir = [
                        sanitize_f32(v.x, -10.0, 10.0),
                        sanitize_f32(v.y, -10.0, 10.0),
                        sanitize_f32(v.z, -10.0, 10.0),
                    ];
                }
                if let Some(v) = &et.combined_eye_gaze_vector {
                    self.combined_gaze_dir = [
                        sanitize_f32(v.x, -10.0, 10.0),
                        sanitize_f32(v.y, -10.0, 10.0),
                        sanitize_f32(v.z, -10.0, 10.0),
                    ];
                }
                self.left_openness = sanitize_f32(et.left_eye_openness, 0.0, 1.0);
                self.right_openness = sanitize_f32(et.right_eye_openness, 0.0, 1.0);
                self.left_pupil_dilation = sanitize_f32(et.left_eye_pupil_dilation, 0.0, 1.0);
                self.right_pupil_dilation = sanitize_f32(et.right_eye_pupil_dilation, 0.0, 1.0);
            }
        }
        if let Some(g) = &ev.gaze_data {
            // HMD `OpenXrProgramImpl::TransformScreenToEye` emits 2D gaze in OpenGL NDC
            // `[-1.0, +1.0]` (X: -1=left..+1=right, Y: -1=bottom..+1=top).
            // Convert to normalized `[0.0, 1.0]` top-down UV matching `AADTModuleGLES` & Vulkan.
            let ndc_to_uv = |nx: f32, ny: f32| -> [f32; 2] {
                if !nx.is_finite() || !ny.is_finite() {
                    return [0.5, 0.5];
                }
                let u = ((nx.clamp(-1.0, 1.0) + 1.0) * 0.5).clamp(0.0, 1.0);
                let v = (1.0 - (ny.clamp(-1.0, 1.0) + 1.0) * 0.5).clamp(0.0, 1.0);
                [u, v]
            };
            self.left_gaze_2d = ndc_to_uv(g.left_eye_gaze_x, g.left_eye_gaze_y);
            self.right_gaze_2d = ndc_to_uv(g.right_eye_gaze_x, g.right_eye_gaze_y);
        }
    }
}

/// Pure-Rust VRCFaceTracking (VRCFT) Standalone OSC 1.0 + External VRCFT UDP Bridge emitter.
pub struct OscFaceForwarder {
    sock: Option<UdpSocket>,
    target: SocketAddr,
    vrcft_udp_target: SocketAddr,
    mode: VrcftOutputMode,
    enabled: bool,
}

impl OscFaceForwarder {
    pub fn new(target: SocketAddr, enabled: bool) -> Self {
        let sock = std::net::UdpSocket::bind("0.0.0.0:0")
            .ok()
            .and_then(|s| {
                s.set_nonblocking(true).ok()?;
                UdpSocket::from_std(s).ok()
            });
        Self {
            sock,
            target,
            vrcft_udp_target: "127.0.0.1:29763".parse().unwrap(),
            mode: VrcftOutputMode::VrcftStandalone,
            enabled,
        }
    }

    pub fn set_enabled(&mut self, enabled: bool) {
        self.enabled = enabled;
    }

    pub fn set_target(&mut self, target: SocketAddr) {
        self.target = target;
    }

    pub fn set_mode(&mut self, mode: VrcftOutputMode) {
        self.mode = mode;
    }

    pub async fn send_face_and_eye(&self, face: &FaceTrackingSnapshot, eye: &EyeTrackingSnapshot) {
        if !self.enabled {
            return;
        }
        let Some(sock) = &self.sock else {
            return;
        };

        if matches!(
            self.mode,
            VrcftOutputMode::VrcftStandalone | VrcftOutputMode::Dual
        ) {
            let bundles = build_vrcft_unified_bundles(face, eye);
            for b in bundles {
                if let Err(e) = sock.send_to(&b, self.target).await {
                    debug!(target = %self.target, "VRCFT OSC UDP send error: {e}");
                } else {
                    trace!(target = %self.target, bytes = b.len(), "sent VRCFT Unified Expressions OSC bundle");
                }
            }
        }

        if matches!(
            self.mode,
            VrcftOutputMode::ExternalVrcftUdp | VrcftOutputMode::Dual
        ) && face.active
        {
            let pkt = encode_pico_vrcft_udp_packet(face);
            let _ = sock.send_to(&pkt, self.vrcft_udp_target).await;
        }
    }
}

/// Build complete VRCFaceTracking Unified Expressions v2 OSC bundles (split into <= 1200B UDP datagrams
/// so nothing is ever dropped by loopback MTU).
pub fn build_vrcft_unified_bundles(
    face: &FaceTrackingSnapshot,
    eye: &EyeTrackingSnapshot,
) -> Vec<BytesMut> {
    let mut entries: Vec<BytesMut> = Vec::with_capacity(64);
    let mut eye_extra: Vec<BytesMut> = Vec::new();

    if eye.active {
        let (l_pitch, l_yaw) = gaze_pitch_yaw_deg(eye.left_gaze_dir);
        let (r_pitch, r_yaw) = gaze_pitch_yaw_deg(eye.right_gaze_dir);
        eye_extra.push(encode_osc_message_f32x4(
            "/tracking/eye/LeftRightPitchYaw",
            [l_pitch, l_yaw, r_pitch, r_yaw],
        ));
    }

    let mut add_f32 = |addr: &str, val: f32| {
        entries.push(encode_osc_message_f32(addr, val));
    };

    if face.active && face.weights.len() >= 52 {
        // ---- Jaw & Mouth Core ----
        let jaw_open = face.weight(7);
        let jaw_x = (face.weight(15) - face.weight(32)).clamp(-1.0, 1.0);
        let jaw_fwd = face.weight(25);
        let mouth_closed = face.weight(5);
        let mouth_x = (face.weight(48) - face.weight(24)).clamp(-1.0, 1.0);

        add_f32("/avatar/parameters/FT/v2/JawOpen", jaw_open);
        add_f32("/avatar/parameters/FT/v2/JawLeft", face.weight(32));
        add_f32("/avatar/parameters/FT/v2/JawRight", face.weight(15));
        add_f32("/avatar/parameters/FT/v2/JawX", jaw_x);
        add_f32("/avatar/parameters/FT/v2/JawForward", jaw_fwd);
        add_f32("/avatar/parameters/FT/v2/MouthClosed", mouth_closed);
        add_f32("/avatar/parameters/FT/v2/MouthX", mouth_x);
        add_f32("/avatar/parameters/FT/v2/MouthUpperX", mouth_x);
        add_f32("/avatar/parameters/FT/v2/MouthLowerX", mouth_x);

        // ---- Lips (Funnel, Pucker, Suck, Raiser) ----
        let funnel = face.weight(10);
        let pucker = face.weight(34);
        let roll_up = face.weight(14);
        let roll_lo = face.weight(18);
        let shrug_up = face.weight(9);
        let shrug_lo = face.weight(17);

        add_f32("/avatar/parameters/FT/v2/LipFunnel", funnel);
        add_f32("/avatar/parameters/FT/v2/LipFunnelUpper", funnel);
        add_f32("/avatar/parameters/FT/v2/LipFunnelLower", funnel);
        add_f32("/avatar/parameters/FT/v2/LipPucker", pucker);
        add_f32("/avatar/parameters/FT/v2/LipPuckerUpper", pucker);
        add_f32("/avatar/parameters/FT/v2/LipPuckerLower", pucker);
        add_f32("/avatar/parameters/FT/v2/LipSuckUpper", roll_up);
        add_f32("/avatar/parameters/FT/v2/LipSuckLower", roll_lo);
        add_f32("/avatar/parameters/FT/v2/MouthRaiserUpper", shrug_up);
        add_f32("/avatar/parameters/FT/v2/MouthRaiserLower", shrug_lo);

        // ---- Mouth Expressions & Combined VRCFT v2 Parameters ----
        let smile_l = face.weight(19);
        let smile_r = face.weight(21);
        let frown_l = face.weight(27);
        let frown_r = face.weight(40);
        let up_l = face.weight(39);
        let up_r = face.weight(8);
        let lo_l = face.weight(50);
        let lo_r = face.weight(6);

        add_f32("/avatar/parameters/FT/v2/MouthSmileLeft", smile_l);
        add_f32("/avatar/parameters/FT/v2/MouthSmileRight", smile_r);
        add_f32("/avatar/parameters/FT/v2/MouthFrownLeft", frown_l);
        add_f32("/avatar/parameters/FT/v2/MouthFrownRight", frown_r);
        add_f32("/avatar/parameters/FT/v2/MouthSadLeft", frown_l);
        add_f32("/avatar/parameters/FT/v2/MouthSadRight", frown_r);
        add_f32(
            "/avatar/parameters/FT/v2/SmileSadLeft",
            (smile_l - frown_l).clamp(-1.0, 1.0),
        );
        add_f32(
            "/avatar/parameters/FT/v2/SmileSadRight",
            (smile_r - frown_r).clamp(-1.0, 1.0),
        );
        add_f32("/avatar/parameters/FT/v2/MouthUpperUpLeft", up_l);
        add_f32("/avatar/parameters/FT/v2/MouthUpperUpRight", up_r);
        add_f32("/avatar/parameters/FT/v2/MouthUpperUp", 0.5 * (up_l + up_r));
        add_f32("/avatar/parameters/FT/v2/MouthLowerDownLeft", lo_l);
        add_f32("/avatar/parameters/FT/v2/MouthLowerDownRight", lo_r);
        add_f32("/avatar/parameters/FT/v2/MouthLowerDown", 0.5 * (lo_l + lo_r));
        add_f32("/avatar/parameters/FT/v2/MouthStretchLeft", face.weight(33));
        add_f32("/avatar/parameters/FT/v2/MouthStretchRight", face.weight(42));
        add_f32("/avatar/parameters/FT/v2/MouthDimpleLeft", face.weight(49));
        add_f32("/avatar/parameters/FT/v2/MouthDimpleRight", face.weight(23));
        add_f32("/avatar/parameters/FT/v2/MouthPressLeft", face.weight(20));
        add_f32("/avatar/parameters/FT/v2/MouthPressRight", face.weight(22));
        add_f32("/avatar/parameters/FT/v2/MouthTightenerLeft", face.weight(20));
        add_f32("/avatar/parameters/FT/v2/MouthTightenerRight", face.weight(22));

        // ---- Cheeks, Nose & Tongue ----
        let cheek_puff = face.weight(43);
        add_f32("/avatar/parameters/FT/v2/CheekPuffLeft", cheek_puff);
        add_f32("/avatar/parameters/FT/v2/CheekPuffRight", cheek_puff);
        add_f32("/avatar/parameters/FT/v2/CheekSquintLeft", face.weight(29));
        add_f32("/avatar/parameters/FT/v2/CheekSquintRight", face.weight(37));
        add_f32("/avatar/parameters/FT/v2/NoseSneerLeft", face.weight(1));
        add_f32("/avatar/parameters/FT/v2/NoseSneerRight", face.weight(13));
        add_f32("/avatar/parameters/FT/v2/TongueOut", face.weight(51));

        // ---- Brows (Single + VRCFT v2 Combined BrowExpression) ----
        let brow_in = face.weight(3);
        let brow_out_l = face.weight(30);
        let brow_out_r = face.weight(36);
        let brow_dn_l = face.weight(16);
        let brow_dn_r = face.weight(4);
        add_f32("/avatar/parameters/FT/v2/BrowInnerUp", brow_in);
        add_f32("/avatar/parameters/FT/v2/BrowInnerUpLeft", brow_in);
        add_f32("/avatar/parameters/FT/v2/BrowInnerUpRight", brow_in);
        add_f32("/avatar/parameters/FT/v2/BrowOuterUpLeft", brow_out_l);
        add_f32("/avatar/parameters/FT/v2/BrowOuterUpRight", brow_out_r);
        add_f32("/avatar/parameters/FT/v2/BrowDownLeft", brow_dn_l);
        add_f32("/avatar/parameters/FT/v2/BrowDownRight", brow_dn_r);
        add_f32(
            "/avatar/parameters/FT/v2/BrowExpressionLeft",
            (0.5 * (brow_in + brow_out_l) - brow_dn_l).clamp(-1.0, 1.0),
        );
        add_f32(
            "/avatar/parameters/FT/v2/BrowExpressionRight",
            (0.5 * (brow_in + brow_out_r) - brow_dn_r).clamp(-1.0, 1.0),
        );

        // ---- Eyelids (Single + VRCFT v2 ExpandedSqueeze) ----
        let blink_l = face.weight(28);
        let blink_r = face.weight(38);
        let wide_l = face.weight(47);
        let wide_r = face.weight(46);
        let squint_l = face.weight(26);
        let squint_r = face.weight(41);
        let lid_l = 1.0 - blink_l;
        let lid_r = 1.0 - blink_r;
        add_f32("/avatar/parameters/FT/v2/EyeClosedLeft", blink_l);
        add_f32("/avatar/parameters/FT/v2/EyeClosedRight", blink_r);
        add_f32("/avatar/parameters/FT/v2/EyeLidLeft", lid_l);
        add_f32("/avatar/parameters/FT/v2/EyeLidRight", lid_r);
        add_f32("/avatar/parameters/FT/v2/EyeWideLeft", wide_l);
        add_f32("/avatar/parameters/FT/v2/EyeWideRight", wide_r);
        add_f32("/avatar/parameters/FT/v2/EyeSquintLeft", squint_l);
        add_f32("/avatar/parameters/FT/v2/EyeSquintRight", squint_r);
        // VRCFT v2 combined: >0.75 is EyeWide, 0..0.75 is EyeOpen, <0 is EyeSquint
        let exp_sq_l = if lid_l < 0.05 {
            -squint_l
        } else {
            (lid_l * 0.75 + wide_l * 0.25).clamp(0.0, 1.0)
        };
        let exp_sq_r = if lid_r < 0.05 {
            -squint_r
        } else {
            (lid_r * 0.75 + wide_r * 0.25).clamp(0.0, 1.0)
        };
        add_f32(
            "/avatar/parameters/FT/v2/EyeLidExpandedSqueezeLeft",
            exp_sq_l,
        );
        add_f32(
            "/avatar/parameters/FT/v2/EyeLidExpandedSqueezeRight",
            exp_sq_r,
        );
    }

    if eye.active {
        let (l_pitch, l_yaw) = gaze_pitch_yaw_deg(eye.left_gaze_dir);
        let (r_pitch, r_yaw) = gaze_pitch_yaw_deg(eye.right_gaze_dir);
        let l_open = sanitize_f32(eye.left_openness, 0.0, 1.0);
        let r_open = sanitize_f32(eye.right_openness, 0.0, 1.0);
        let closed = sanitize_f32(1.0 - 0.5 * (l_open + r_open), 0.0, 1.0);
        add_f32("/tracking/eye/EyesClosedAmount", closed);

        // VRCFT Unified Expressions v2 convention: +EyeX looks right, +EyeY looks UP (opposite of +pitch down!)
        let lx = sanitize_f32(l_yaw / 45.0, -1.0, 1.0);
        let ly = sanitize_f32(-l_pitch / 35.0, -1.0, 1.0);
        let rx = sanitize_f32(r_yaw / 45.0, -1.0, 1.0);
        let ry = sanitize_f32(-r_pitch / 35.0, -1.0, 1.0);
        add_f32("/avatar/parameters/FT/v2/EyeLeftX", lx);
        add_f32("/avatar/parameters/FT/v2/EyeLeftY", ly);
        add_f32("/avatar/parameters/FT/v2/EyeRightX", rx);
        add_f32("/avatar/parameters/FT/v2/EyeRightY", ry);
        add_f32("/avatar/parameters/FT/v2/EyeX", 0.5 * (lx + rx));
        add_f32("/avatar/parameters/FT/v2/EyeY", 0.5 * (ly + ry));
        add_f32(
            "/avatar/parameters/FT/v2/EyeDilation",
            sanitize_f32(
                0.5 * (eye.left_pupil_dilation + eye.right_pupil_dilation),
                0.0,
                1.0,
            ),
        );
    }

    drop(add_f32);
    entries.extend(eye_extra);

    // Pack messages into MTU-safe OSC bundles (~1150 bytes each)
    let mut bundles = Vec::new();
    let mut cur = new_osc_bundle();
    for msg in entries {
        if cur.len() + 4 + msg.len() > 1150 && cur.len() > 16 {
            bundles.push(cur);
            cur = new_osc_bundle();
        }
        cur.put_u32(msg.len() as u32);
        cur.put_slice(&msg);
    }
    if cur.len() > 16 {
        bundles.push(cur);
    }
    bundles
}

/// Encode raw PICO 72-float packet (52 ARKit face + 20 lip blendshapes, little-endian f32)
/// compatible with external VRCFaceTracking PICO UDP modules (default `127.0.0.1:29763`).
pub fn encode_pico_vrcft_udp_packet(face: &FaceTrackingSnapshot) -> Vec<u8> {
    let mut out = Vec::with_capacity(72 * 4);
    for i in 0..52 {
        out.extend_from_slice(&face.weight(i).to_le_bytes());
    }
    for i in 0..20 {
        let v = sanitize_f32(face.lip_weights.get(i).copied().unwrap_or(0.0), 0.0, 1.0);
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

/// Spawn a lightweight OSCQuery HTTP + mDNS (`_oscjson._tcp.local.`) advertiser just like
/// `VRCFaceTracking` does so VRChat auto-discovers our built-in face & eye tracking provider!
pub fn spawn_vrcft_oscquery_service(mut stop_rx: watch::Receiver<bool>) {
    tokio::spawn(async move {
        let listener = match TcpListener::bind("127.0.0.1:0").await {
            Ok(l) => l,
            Err(e) => {
                debug!("OSCQuery HTTP bind failed: {e}");
                return;
            }
        };
        let http_port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
        if http_port == 0 {
            return;
        }

        // Bind a real ephemeral UDP port for incoming VRChat OSC notifications (e.g. /avatar/change)
        let osc_rx_sock = match UdpSocket::bind("127.0.0.1:0").await {
            Ok(s) => s,
            Err(e) => {
                debug!("OSCQuery UDP listener bind failed: {e}");
                return;
            }
        };
        let osc_rx_port = osc_rx_sock.local_addr().map(|a| a.port()).unwrap_or(0);
        if osc_rx_port == 0 {
            return;
        }

        // Drain incoming OSC UDP notifications so kernel receive buffer never fills
        let mut udp_stop = stop_rx.clone();
        tokio::spawn(async move {
            let mut buf = [0u8; 2048];
            loop {
                tokio::select! {
                    res = udp_stop.changed() => {
                        if res.is_err() || *udp_stop.borrow() {
                            break;
                        }
                    }
                    res = osc_rx_sock.recv_from(&mut buf) => {
                        if res.is_err() {
                            break;
                        }
                    }
                }
            }
        });

        // Advertise `_oscjson._tcp.local.` over mDNS for VRChat OSCQuery discovery
        let mdns_guard = ServiceDaemon::new().ok().and_then(|mdns| {
            let host = format!("pico-vrcft-{http_port}.local.");
            let info = ServiceInfo::new(
                "_oscjson._tcp.local.",
                "PICO-Connect-VRCFT",
                &host,
                "127.0.0.1",
                http_port,
                None,
            )
            .ok()?;
            let _ = mdns.register(info);
            Some(mdns)
        });

        info!(
            http_port,
            osc_port = osc_rx_port,
            "built-in VRCFT OSCQuery HTTP/mDNS service active"
        );

        let host_info = serde_json::json!({
            "NAME": "PICO-Connect-Linux-VRCFT",
            "OSC_IP": "127.0.0.1",
            "OSC_PORT": osc_rx_port,
            "OSC_TRANSPORT": "UDP",
            "EXTENSIONS": {
                "ACCESS": true,
                "CLIPMODE": false,
                "RANGE": true,
                "TYPE": true,
                "VALUE": true
            }
        })
        .to_string();

        let avatar_change_node = serde_json::json!({
            "FULL_PATH": "/avatar/change",
            "ACCESS": 2,
            "TYPE": "s"
        })
        .to_string();

        let avatar_node = serde_json::json!({
            "FULL_PATH": "/avatar",
            "ACCESS": 0,
            "CONTENTS": {
                "change": {
                    "FULL_PATH": "/avatar/change",
                    "ACCESS": 2,
                    "TYPE": "s"
                }
            }
        })
        .to_string();

        let root_node = serde_json::json!({
            "FULL_PATH": "/",
            "ACCESS": 0,
            "CONTENTS": {
                "avatar": {
                    "FULL_PATH": "/avatar",
                    "ACCESS": 0,
                    "CONTENTS": {
                        "change": {
                            "FULL_PATH": "/avatar/change",
                            "ACCESS": 2,
                            "TYPE": "s"
                        }
                    }
                }
            }
        })
        .to_string();

        loop {
            tokio::select! {
                res = stop_rx.changed() => {
                    if res.is_err() || *stop_rx.borrow() {
                        break;
                    }
                }
                accept_res = listener.accept() => {
                    let Ok((mut stream, _)) = accept_res else {
                        warn!("OSCQuery accept ended");
                        break;
                    };
                    let hi = host_info.clone();
                    let rn = root_node.clone();
                    let an = avatar_node.clone();
                    let acn = avatar_change_node.clone();
                    tokio::spawn(async move {
                        let mut req_buf = [0u8; 1024];
                        if let Ok(n) = stream.read(&mut req_buf).await {
                            let req = String::from_utf8_lossy(&req_buf[..n]);
                            let target = req
                                .lines()
                                .next()
                                .and_then(|l| l.split_whitespace().nth(1))
                                .unwrap_or("/");
                            let (path, query) = match target.split_once('?') {
                                Some((p, q)) => (p, Some(q)),
                                None => (target, None),
                            };
                            let (status, body) = if query.map(|q| q.contains("HOST_INFO")).unwrap_or(false) {
                                ("200 OK", hi)
                            } else {
                                match path {
                                    "/" => ("200 OK", rn),
                                    "/avatar" => ("200 OK", an),
                                    "/avatar/change" => ("200 OK", acn),
                                    _ => ("404 Not Found", "{}".to_string()),
                                }
                            };
                            let resp = format!(
                                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                body.len(),
                                body
                            );
                            let _ = stream.write_all(resp.as_bytes()).await;
                        }
                    });
                }
            }
        }

        if let Some(mdns) = mdns_guard {
            let _ = mdns.shutdown();
        }
        debug!("OSCQuery HTTP/mDNS service stopped");
    });
}

fn new_osc_bundle() -> BytesMut {
    let mut bundle = BytesMut::with_capacity(1200);
    bundle.put_slice(b"#bundle\0");
    bundle.put_u64(1); // immediate OSC timetag
    bundle
}

fn put_osc_str(buf: &mut BytesMut, s: &str) {
    buf.put_slice(s.as_bytes());
    buf.put_u8(0);
    while buf.len() % 4 != 0 {
        buf.put_u8(0);
    }
}

pub fn encode_osc_message_f32(address: &str, value: f32) -> BytesMut {
    let mut buf = BytesMut::with_capacity(address.len() + 16);
    put_osc_str(&mut buf, address);
    put_osc_str(&mut buf, ",f");
    buf.put_f32(value);
    buf
}

pub fn encode_osc_message_f32x4(address: &str, values: [f32; 4]) -> BytesMut {
    let mut buf = BytesMut::with_capacity(address.len() + 32);
    put_osc_str(&mut buf, address);
    put_osc_str(&mut buf, ",ffff");
    for v in values {
        buf.put_f32(v);
    }
    buf
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn osc_f32_alignment_and_big_endian() {
        let m = encode_osc_message_f32("/avatar/parameters/FT/v2/JawOpen", 0.75);
        assert_eq!(m.len() % 4, 0);
        assert!(m.starts_with(b"/avatar/parameters/FT/v2/JawOpen\0"));
        let f = f32::from_be_bytes(m[m.len() - 4..].try_into().unwrap());
        assert!((f - 0.75).abs() < 1e-6);
    }

    #[test]
    fn vrcft_standalone_unified_expressions_bundles_mtu_safe() {
        let mut face = FaceTrackingSnapshot::default();
        face.active = true;
        face.weights[7] = 0.9; // JawOpen
        face.weights[19] = 0.7; // MouthSmileLeft
        let mut eye = EyeTrackingSnapshot::default();
        eye.active = true;
        let bundles = build_vrcft_unified_bundles(&face, &eye);
        assert!(bundles.len() >= 2);
        for b in &bundles {
            assert!(b.starts_with(b"#bundle\0"));
            assert!(b.len() <= 1200);
        }
        let udp = encode_pico_vrcft_udp_packet(&face);
        assert_eq!(udp.len(), 72 * 4);
    }

    #[test]
    fn sanitizes_nan_zero_gaze_and_eye_y_sign() {
        let mut face = FaceTrackingSnapshot::default();
        face.active = true;
        face.weights[7] = f32::NAN;
        face.weights[19] = f32::INFINITY;
        assert_eq!(face.weight(7), 0.0);
        assert_eq!(face.weight(19), 0.0);

        // Zero gaze vector must return (0, 0), not +180 degrees
        assert_eq!(gaze_pitch_yaw_deg([0.0, 0.0, 0.0]), (0.0, 0.0));
        assert_eq!(gaze_pitch_yaw_deg([f32::NAN, 0.0, -1.0]), (0.0, 0.0));

        // Looking UP (+Y) produces negative VRChat pitch and positive VRCFT EyeY
        let (pitch, yaw) = gaze_pitch_yaw_deg([0.0, 0.5, -0.866_025_4]);
        assert!(pitch < -25.0 && pitch > -35.0);
        assert!(yaw.abs() < 1e-3);
        let eye_y = sanitize_f32(-pitch / 35.0, -1.0, 1.0);
        assert!(eye_y > 0.7);

        // EyeGazeData2D is OpenGL NDC [-1, +1] (Y-up) -> normalized top-down UV [0, 1]
        let mut eye = EyeTrackingSnapshot::default();
        eye.update_from_proto(&EyeTrackingDataEvent {
            gaze_data: Some(crate::proto::ps_rpc::EyeGazeData2D {
                left_eye_gaze_x: 0.0,
                left_eye_gaze_y: 0.0,
                right_eye_gaze_x: -1.0,
                right_eye_gaze_y: 1.0,
            }),
            ..Default::default()
        });
        assert!((eye.left_gaze_2d[0] - 0.5).abs() < 1e-6);
        assert!((eye.left_gaze_2d[1] - 0.5).abs() < 1e-6);
        assert!(eye.right_gaze_2d[0].abs() < 1e-6);
        assert!(eye.right_gaze_2d[1].abs() < 1e-6);
    }
}
