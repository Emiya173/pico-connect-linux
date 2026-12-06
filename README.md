# pico-connect-linux

**English** | [简体中文](README_ZH.md)

## Feature Status

| Connection Mode | Feature | Status |
| :--- | :--- | :---: |
| **WiFi** | Desktop Streaming | ✅ Working |
| **WiFi** | Virtual Displays | ✅ Working |
| **WiFi** | Keyboard & Mouse Sharing (PCH) | ✅ Working |
| **WiFi** | VR Streaming & Hand Tracking | ✅ Working |
| **WiFi** | Built-in VRCFT Protocol (Face & Eye Tracking) | ✅ Working |
| **USB** | USB Mode Features | 🚧 WIP |
| **DP-VR** | DisplayPort Direct Mode (`5176×2804@90Hz`) | 🚧 WIP |

An open-source Linux (NixOS-friendly) reimplementation of **PICO Connect v20.6.7.8**, **primarily built and adapted for PICO Space Pro on Linux** (while remaining compatible with other PICO headsets using the PICO Connect protocol). It provides the full streaming server protocol, **DisplayPort 1.4 + DSC lossless DP-VR Direct Mode** (`5176×2804@90Hz` via Wayland DRM Lease / Vulkan `VK_KHR_display`), native SteamVR Linux Direct-Mode capture driver (with dynamic 6xxx+ SSAA support), seamless controller ↔ 31-bone hand tracking switching, built-in **VRCFaceTracking (VRCFT)** Unified Expressions v2 engine, Wayland mouse/keyboard crossing (PCH), virtual displays, and a headless command-line host.

Based on protocol & shader analysis of the official `PICOConnect-v20.6.7.8` desktop clients, covering:

- **Multiplexed Transport**: TCP + Zig/libusb USB Bulk (all 30 PICO VID/PID pairs), 5-byte packet framing (channel + big-endian payload length), priority control/video queues, Linux DSCP AF41 QoS (`IP_TOS`/`SO_PRIORITY`) & TCP keepalive, `TCP_INFO` congestion detection + stale video queue purging (`DropQueuedMediaData`) & IDR keyframe resync, and 17-byte `PRC1` 5-second transparent TCP reconnect
- **LAN Discovery**: UDP broadcast (`61375` / `61537` / `61735`, key `PicoStreamingServiceDiscoveryBroadcast000`) + mDNS (`_picoxrss2._tcp.local.`)
- **Complete RPC Stack**: All 26 `.proto` definitions compiled to Zig types with `protoc` and `tools/proto_zig.py`, handling Channel 0 (`StreamingServer`), Switch channel (`PICOConnect` / `EventServer`), KeepAlive, and NTP-style `ClockSync`
- **Lossless DP-VR Direct Mode (DisplayPort 1.4 + DSC)** *(experimental — implemented from official protocol/DXBC shaders, awaiting live hardware verification)*:
  - Zero video encoding over USB/LAN (`video_streams = []`, pinned 90 Hz, ASW suppressed); USB 2.0 (480 Mbps) carries 6DoF/eye/hand/face tracking & audio (<10 Mbps), leaving all 4 high-speed Type-C lanes for DP 1.4 HBR3 + DSC
  - Zero-dependency Wayland `wp_drm_lease_v1` (multi-GPU / KDE Plasma 6 KWin) + `VK_EXT_acquire_drm_display` and `VK_KHR_display` fallback; auto-detects PICO EDID (`PIR` / `0x3241`) or `5176×2804` mode (`PICO_DP_CONNECTOR` override supported)
  - Official 3 DP clarity tiers: **Mode 1** `2800×2588` (1:1 linear), **Mode 2** `4200×3882` (fixed-foveated AADT), **Mode 3** `5600×5176` (eye-tracked dynamic ET-AADT), with 4-way eye rotation calibration and Linear→sRGB OETF
  - Bit-exact 4-row **457-bit per-eye in-frame metadata shader** (`0xAA` sync preamble + `frame_index / fov[4] / orientation[4] / position[3] / gaze[2]` + odd parity) encoded into rows `0` and `2803` of the `5176×2804` DP frame
- **Streaming Quality Alignment (v20.6.7.8)**:
  - Codecs: **H.264 / AVC** (up to **1000 Mbps**, automatic 4096-max encode guard), **H.265 / HEVC** (up to **600 Mbps**, optional **10-bit**), and **AV1** (up to **600 Mbps**)
  - Hardware encoders: NVIDIA **NVENC**, **VA-API**, and automatic CPU software fallback (`libx264` / `libx265` / `libsvtav1`)
  - 8 official VR per-eye resolution presets (`Smooth 1728²` → `Legend+ 5184²`, plus DP Max `5600×5176` and custom up to `8192×8192`), live hot-apply **SSW / ASW** frame interpolation, **Super Resolution**, **Sharpening**, **Gamma**, **Color Mode**, **Auto Bitrate**, **Frame Buffer**, and **Performance Panel**
- **Desktop Streaming, Virtual Displays & Seamless PCH**:
  - Reports multi-monitor geometry to the headset using wlroots, KDE or X11 display information
  - Native KDE Plasma 6 Wayland **Virtual Displays** via `org.freedesktop.portal.ScreenCast` (`SourceType::Virtual`), piped directly into the unified PipeWire → NVENC/VA-API encoder
  - Native Wayland/KDE **Edge-Crossing Mouse & Keyboard Sharing (PCH)** via `org.freedesktop.portal.InputCapture` v1/v2 + `libei` (EIS) — slide your physical mouse off the monitor edge directly into the PICO headset (slide back or press `Ctrl+Alt+Esc` to return)
  - `/dev/uinput` virtual input injection + PipeWire 48 kHz bidirectional audio (isolated virtual `PICO_Headset_Mic` sink to prevent acoustic feedback)
- **SteamVR Linux Native Direct-Mode Driver** (`steamvr-driver/driver_pico_linux.so`):
  - Uses OpenVR 2.x Linux Direct-Mode APIs (`IVRDriverDirectModeComponent_009` + `IVRIPCResourceManagerClient_003` + `VK_KHR_external_memory_fd` + `VkMemoryDedicatedAllocateInfo`) with dynamic per-eye render resolution, 256 MiB SHM + GPU `vkCmdBlitImage` downscale for 6xxx+ SteamVR supersampling, HDR (`R16G16B16A16_SFLOAT`), UV bounds, and SBS textures
  - Zero global Vulkan layer injection required — works seamlessly across NixOS Steam `bwrap` / `uu-netns` sandboxes and NVIDIA RTX GPUs (legacy `libpico_vulkan_layer.so` also included as an optional fallback)
  - Streams 6DoF HMD + dual controller poses, inputs, FOV/IPD/refresh rate to `vrserver`, and forwards haptics (`ControllerVibrationEvent`) back to the headset
  - **Full Hand Tracking Passthrough & Seamless Switching (PICO Space Pro Ready)**: decodes all 26 OpenXR hand joints (`HandJointLocationsEvent`) into SteamVR **31-bone Skeletal Input** (`/input/skeleton/left` & `/input/skeleton/right`, verified against Valve's `vr_glove_*_model_slim.glb` bone basis), with automatic controller stale-pose expiry for seamless **controller ↔ bare-hand** switching (aim-ray 6DoF pose, index pinch → Trigger, grasp/middle pinch → Grip, ring pinch → A/X, little pinch → Menu/Dashboard)
- **Built-in VRCFaceTracking (VRCFT) + Eye Tracking**:
  - Controls PICO headset face tracking (Mode 1: 52 IR face / Mode 2: 20 audio lips / Mode 3: 72 hybrid / Mode 4: visemes), eye tracking (with 2D gaze foveation metadata), and hand tracking
  - Sends Unified Expressions v2 (`/avatar/parameters/FT/v2/...`) and native VRChat eye tracking (`/tracking/eye/...`) to `--osc-target`, which defaults to `127.0.0.1:9000`.

---

## Does It Require a PICO Account Login?

**No!**

The LAN and USB connection handshake (`ConnectPeerService` → `ApplyConnectPermissionRequest` → `ConnectToExternalDeviceRequest`) runs completely locally without cloud authentication tokens.

> **Note**: Keep **"Private Access (same account only)"** disabled in the headset's PICO Connect settings so it can discover and connect to your Linux host without logging in.

---

## Quick Start (NixOS / Linux)

### Build and inspect the host

```bash
nix build
./result/bin/pico-connect-linux --list-displays
./result/bin/pico-connect-linux --help
```

Zig drives the GStreamer and FFmpeg paths for desktop and stereo encoding. Wayland capture matches portal grants to physical monitors and can crop a combined workspace stream per monitor. The SteamVR bridge sends tracking updates on pose changes and switches the tracking and haptic channels together when the driver reconnects.

The shared-memory SteamVR path also encodes each eye in process. It matches encoded timestamps to the pose captured with each frame and drains delayed frames when the source closes.

The package includes the CLI, SteamVR driver, and Vulkan layer. Run `nix develop -c zig build` to compile all three with Zig. The CLI goes into `zig-out/bin/` and the two C++20 shared libraries go into `zig-out/lib/`. To build just the libraries, run `nix develop -c zig build drivers`.

Zig handles the service handshake, desktop and SteamVR requests and replies, Wayland portals, and media pipelines. Zig also owns connection handling, capture workers and tracking state. On Wayland, the host selects or restores shared monitors at startup before discovering headsets. The headset sees only the selected physical monitors. Reconnecting reuses that selection. To choose again, start the host with `--select-displays`. Portals that support persistent access can remember the selection across host restarts. Keyboard and mouse permissions remain per headset. Each requested monitor has its own video stream. On Umbriel, adding a display from the headset creates a dedicated virtual output. The host captures it by name using wf-recorder and removes it when closed. Set `PICO_PRIMARY_OUTPUT=DP-1` to choose the primary connector. Other displays are positioned relative to it. Desktop and SteamVR streaming route speaker playback to the headset and restore local playback when the stream ends.

In Umbriel's input capture prompt, press **R** on the host's physical keyboard to remember the grant for this headset. Enter grants access for the current session. The host logs `remembered input permission` after saving the grant.

### Run the server

For encoded streaming over USB, run `./result/bin/pico-connect-linux --usb-only`, then select this PC and open the desktop in PICO Connect on the headset.

```bash
# Install and register the SteamVR Direct-Mode driver
./result/bin/pico-connect-linux --install-steamvr

# Start streaming server (face tracking Mode 3 + eye tracking + built-in VRCFT OSC 127.0.0.1:9000)
./result/bin/pico-connect-linux \
  --name "My-NixOS-PC" \
  --codec h265 \
  --encoder auto \
  --vr-width 2592 --vr-height 2592 --vr-fps 90 --vr-bitrate 150000

# Wired DP-VR uses the GPU DisplayPort for video and USB for tracking and control, with LAN connections disabled
./result/bin/pico-connect-linux --dpvr-only

# Unregister SteamVR driver
./result/bin/pico-connect-linux --unregister-steamvr
```

### Run Tests

```bash
nix develop -c zig build test
nix develop -c zig build test-cli
nix develop -c zig build test-discovery
```

---

## Project Structure

```text
pico-connect-linux/
├── flake.nix                         # Nix devShell (Zig, protoc, libusb, OpenVR, Vulkan, Wayland/X11)
├── zig/                              # CLI, USB Bulk, TCP dialing, PRC1 recovery, framing and socket tuning, Protobuf/RPC, discovery, tracking, OSC/OSCQuery, desktop capture and encoding, video framing, display layout and pointer barriers, session settings and SteamVR installation
├── proto/                            # 26 protocol .proto definitions (PICO Connect v20.6.7.8)
├── steamvr-driver/
│   ├── driver_pico_linux.cpp         # OpenVR driver + Linux Direct Mode (IVRDriverDirectModeComponent_009)
│   ├── dp_direct_output.h            # Wayland wp_drm_lease_v1 + Vulkan VK_KHR_display DP-VR output pipeline
│   ├── dp_shaders_spv.h              # Compiled SPIR-V shaders (AADT/ET-AADT pack + 457-bit metadata)
│   ├── shaders/                      # GLSL sources (dp_fullscreen.vert, dp_pack.frag, dp_metadata.frag)
│   ├── vk_capture_layer.cpp          # Optional legacy Vulkan Implicit Layer fallback
│   └── build.sh                      # Driver build script
└── tests/headless_cli.py              # Zig host loopback handshake, reconnect and video decoding
```

---

## License & Disclaimer

This project is licensed under the **GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)** — see [LICENSE](LICENSE) and [NOTICE](NOTICE) for details.

> **Disclaimer**: This project is **NOT** an official PICO application and is **NOT** affiliated with, endorsed, authorized, or supported by PICO. It is provided solely as an independent alternative for Linux desktop environments. All PICO software, hardware, trademarks, and related products belong exclusively to their respective official PICO entities. This software is provided "AS IS", without warranty of any kind.
