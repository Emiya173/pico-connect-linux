//! Linux Desktop Screen Capture & Streaming pipeline.
//!
//! Captures the Linux desktop via:
//! - PipeWire/GStreamer (`gst-launch-1.0 pipewiresrc ! ...`) for Wayland virtual displays
//!   (by PipeWire `node_id`) or when `--capture pipewire` / `PICO_PW_NODE` is selected,
//!   piped through the unified FFmpeg hardware/software encoder (`NVENC` / `VA-API` / Software,
//!   H.264 / H.265 / AV1, 10-bit, keyframe recovery).
//! - X11 (`ffmpeg -f x11grab`) when running under X11 or XWayland (`DISPLAY` set).
//! - Synthetic animated test pattern (`ffmpeg -f lavfi -i testsrc2`) as fallback or `--capture test`.
//!
//! Encoded Access Units are wrapped in `PICODynamicExtensionPacket` (`kDynamicExtension = 4`),
//! `PicoDynamicPacket` (`kDynamic = 3`), or `kRaw = 0` and transmitted over the allocated
//! PICO Connect video channel.

use std::process::Stdio;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bytes::Bytes;
use tokio::io::AsyncReadExt;
use tokio::process::Command;
use tokio::sync::{mpsc, watch};
use tracing::{debug, info, warn};

use crate::media::dynamic_packet::{
    DynamicExtension, PicoDynamicHeader, PoseHeader, serialize_dynamic_extension_packet,
};
use crate::media::encoder::{
    CaptureSource, EncoderBackend, VideoEncoderConfig, VideoFrameSplitter,
    build_ffmpeg_encoder_args, effective_backend, spawn_raw_rgb_encoder, spawn_stderr_drain,
};
use crate::proto::ps_rpc::package_config::PackageType;
use crate::transport::tcp::PeerSender;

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

fn package_desktop_au(package_type: PackageType, frame_index: u32, au: Bytes) -> Bytes {
    let t_ms = now_ms();
    let t_ns = now_ns();
    match package_type {
        PackageType::KDynamicExtension => {
            let exts = [
                DynamicExtension::TimeStatics {
                    pose_generated_timestamp_ns: t_ns,
                    capture_start_timestamp_ns: t_ns,
                    present_time_cost_ns: 0,
                },
                DynamicExtension::CodecInfo {
                    start_timestamp_ms: t_ms,
                    finish_timestamp_ms: t_ms,
                },
            ];
            serialize_dynamic_extension_packet(frame_index, &exts, &au)
        }
        PackageType::KRaw => au,
        _ => {
            let hdr = PicoDynamicHeader {
                frame_index,
                pose: PoseHeader::identity(),
                gaze_x: 0.5,
                gaze_y: 0.5,
                timestamp_ns: t_ns,
                stat_encode_start: 0,
                stat_encode_finish: 0,
                stat_present_cost: 0,
            };
            hdr.serialize(&au)
        }
    }
}

/// Spawn a desktop video streaming task sending frames on `video_channel`.
pub fn spawn_desktop_video_streamer(
    display_id: String,
    video_channel: u8,
    package_type: PackageType,
    capture_source: CaptureSource,
    pipewire_node_id: Option<u32>,
    mut cfg: VideoEncoderConfig,
    sender: PeerSender,
    mut keyframe_rx: mpsc::Receiver<()>,
    mut stop_rx: watch::Receiver<bool>,
) {
    // Normalize dimensions to valid even values
    cfg.width = (cfg.width.max(320)) & !1;
    cfg.height = (cfg.height.max(240)) & !1;
    cfg.fps = cfg.fps.clamp(15, 144);

    tokio::spawn(async move {
        let resolved_capture = match capture_source {
            CaptureSource::Auto => {
                if pipewire_node_id.is_some()
                    || (std::env::var("WAYLAND_DISPLAY").is_ok()
                        && std::env::var("DISPLAY").is_err())
                {
                    CaptureSource::PipeWire
                } else if std::env::var("DISPLAY").is_ok() {
                    CaptureSource::X11
                } else {
                    CaptureSource::TestPattern
                }
            }
            other => other,
        };

        if resolved_capture == CaptureSource::PipeWire {
            let pw_node = pipewire_node_id
                .map(|n| n.to_string())
                .or_else(|| std::env::var("PICO_PW_NODE").ok());
            if let Some(node) = pw_node {
                info!(
                    display = %display_id,
                    channel = video_channel,
                    pw_node = %node,
                    "starting unified GStreamer PipeWire -> FFmpeg capture pipeline"
                );
                run_gstreamer_pipewire_capture(
                    display_id,
                    node,
                    video_channel,
                    package_type,
                    cfg,
                    sender,
                    keyframe_rx,
                    stop_rx,
                )
                .await;
                return;
            } else {
                warn!(
                    display = %display_id,
                    "no PipeWire node_id or PICO_PW_NODE available; falling back to testsrc2 pattern"
                );
            }
        }

        let effective_capture = if resolved_capture == CaptureSource::PipeWire {
            CaptureSource::TestPattern
        } else {
            resolved_capture
        };

        let mut backend = effective_backend(cfg.backend);
        let mut frame_index: u32 = 1;
        let mut last_kf_restart = Instant::now() - Duration::from_secs(5);
        let scale_filter = format!("scale={}:{}", cfg.width, cfg.height);

        'encoder_loop: while !*stop_rx.borrow() {
            let (enc_name, pre_input, post_input) =
                build_ffmpeg_encoder_args(&cfg, backend, Some(&scale_filter));
            let size_arg = format!("{}x{}", cfg.width, cfg.height);
            let fps_arg = cfg.fps.to_string();

            let mut args: Vec<String> = vec!["-hide_banner".into(), "-loglevel".into(), "error".into()];
            args.extend(pre_input);
            match effective_capture {
                CaptureSource::X11 => {
                    let display = std::env::var("DISPLAY").unwrap_or_else(|_| ":0".into());
                    args.extend([
                        "-f".into(), "x11grab".into(),
                        "-framerate".into(), fps_arg,
                        "-video_size".into(), size_arg,
                        "-i".into(), display,
                    ]);
                }
                _ => {
                    args.extend([
                        "-re".into(),
                        "-f".into(), "lavfi".into(),
                        "-i".into(), format!("testsrc2=size={size_arg}:rate={fps_arg}"),
                    ]);
                }
            }
            args.extend(post_input);

            info!(
                display = %display_id,
                channel = video_channel,
                capture = ?effective_capture,
                encoder = enc_name,
                width = cfg.width,
                height = cfg.height,
                fps = cfg.fps,
                bitrate_kbps = cfg.bitrate_kbps,
                "starting desktop video stream"
            );

            let mut child = match Command::new("ffmpeg")
                .args(&args)
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true)
                .spawn()
            {
                Ok(c) => c,
                Err(e) => {
                    if backend != EncoderBackend::Software {
                        warn!(
                            display = %display_id,
                            encoder = enc_name,
                            "ffmpeg spawn failed ({e}); falling back to software encoder"
                        );
                        backend = EncoderBackend::Software;
                        continue;
                    }
                    warn!(
                        display = %display_id,
                        "ffmpeg failed to spawn ({e}); waiting for stream stop"
                    );
                    while !*stop_rx.borrow() {
                        if stop_rx.changed().await.is_err() {
                            break;
                        }
                    }
                    return;
                }
            };

            let mut stdout = child.stdout.take().unwrap();
            if let Some(stderr) = child.stderr.take() {
                spawn_stderr_drain(stderr, "desktop-ffmpeg");
            }

            let mut splitter = VideoFrameSplitter::new(cfg.codec);
            let mut buf = vec![0u8; 64 * 1024];
            let mut frames_this_run: u64 = 0;
            let mut restart_for_keyframe = false;

            loop {
                tokio::select! {
                    res = stop_rx.changed() => {
                        if res.is_err() || *stop_rx.borrow() {
                            info!(display = %display_id, channel = video_channel, "stopping desktop video stream");
                            let _ = child.kill().await;
                            break 'encoder_loop;
                        }
                    }
                    Some(()) = keyframe_rx.recv() => {
                        if last_kf_restart.elapsed() >= Duration::from_millis(250) {
                            last_kf_restart = Instant::now();
                            debug!(display = %display_id, "keyframe requested by HMD -> restarting desktop encoder for immediate IDR");
                            restart_for_keyframe = true;
                            break;
                        }
                    }
                    res = stdout.read(&mut buf) => {
                        match res {
                            Ok(0) => {
                                debug!(display = %display_id, encoder = enc_name, frames = frames_this_run, "ffmpeg desktop stream EOF");
                                break;
                            }
                            Ok(n) => {
                                for au in splitter.push(&buf[..n]) {
                                    let pkt = package_desktop_au(package_type, frame_index, au);
                                    sender.try_send_video(video_channel, pkt);
                                    frame_index = frame_index.wrapping_add(1);
                                    frames_this_run += 1;
                                }
                            }
                            Err(e) => {
                                debug!(display = %display_id, "ffmpeg read error: {e}");
                                break;
                            }
                        }
                    }
                }
            }

            let _ = child.kill().await;

            if restart_for_keyframe {
                continue;
            }
            if frames_this_run == 0 && backend != EncoderBackend::Software {
                warn!(
                    display = %display_id,
                    encoder = enc_name,
                    "hardware desktop encoder produced 0 frames; falling back to software encoder"
                );
                backend = EncoderBackend::Software;
                continue;
            }
            break;
        }
    });
}

#[allow(clippy::too_many_arguments)]
async fn run_gstreamer_pipewire_capture(
    display_id: String,
    pw_node: String,
    video_channel: u8,
    package_type: PackageType,
    cfg: VideoEncoderConfig,
    sender: PeerSender,
    keyframe_rx: mpsc::Receiver<()>,
    mut stop_rx: watch::Receiver<bool>,
) {
    let caps = format!(
        "video/x-raw,format=RGB,width={},height={},framerate={}/1",
        cfg.width, cfg.height, cfg.fps
    );
    let path_arg = format!("path={pw_node}");
    let mut child = match Command::new("gst-launch-1.0")
        .args([
            "-q",
            "pipewiresrc",
            &path_arg,
            "do-timestamp=true",
            "!",
            "videoconvert",
            "!",
            "videoscale",
            "!",
            &caps,
            "!",
            "fdsink",
            "fd=1",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            warn!(display = %display_id, "gst-launch-1.0 unavailable ({e})");
            while !*stop_rx.borrow() {
                if stop_rx.changed().await.is_err() {
                    break;
                }
            }
            return;
        }
    };

    let mut stdout = child.stdout.take().unwrap();
    if let Some(stderr) = child.stderr.take() {
        spawn_stderr_drain(stderr, "pipewire-gst");
    }

    let (raw_tx, raw_rx) = mpsc::channel::<(Vec<u8>, ())>(4);
    let (enc_tx, mut enc_rx) = mpsc::channel::<(Bytes, Option<()>)>(8);

    // Spawn unified FFmpeg encoder (NVENC / VA-API / Software, H.264 / H.265 / AV1, keyframe recovery)
    let enc_stop = stop_rx.clone();
    spawn_raw_rgb_encoder(cfg.clone(), raw_rx, enc_tx, keyframe_rx, enc_stop);

    // Spawn AU packetizer & sender task
    let mut send_stop = stop_rx.clone();
    let send_task = tokio::spawn(async move {
        let mut frame_index: u32 = 1;
        loop {
            tokio::select! {
                res = send_stop.changed() => {
                    if res.is_err() || *send_stop.borrow() {
                        break;
                    }
                }
                maybe_au = enc_rx.recv() => {
                    let Some((au, _)) = maybe_au else { break };
                    let pkt = package_desktop_au(package_type, frame_index, au);
                    sender.try_send_video(video_channel, pkt);
                    frame_index = frame_index.wrapping_add(1);
                }
            }
        }
    });

    // Read exact RGB24 frames from GStreamer stdout and forward into raw_tx
    let frame_bytes = (cfg.width as usize) * (cfg.height as usize) * 3;
    let mut frame_buf = vec![0u8; frame_bytes];
    let mut filled = 0usize;

    loop {
        tokio::select! {
            res = stop_rx.changed() => {
                if res.is_err() || *stop_rx.borrow() {
                    break;
                }
            }
            res = stdout.read(&mut frame_buf[filled..]) => {
                match res {
                    Ok(0) => {
                        debug!(display = %display_id, "GStreamer PipeWire capture EOF");
                        break;
                    }
                    Ok(n) => {
                        filled += n;
                        if filled == frame_bytes {
                            let frame = std::mem::replace(&mut frame_buf, vec![0u8; frame_bytes]);
                            filled = 0;
                            // Drop frame if encoder is temporarily busy to preserve minimum latency
                            let _ = raw_tx.try_send((frame, ()));
                        }
                    }
                    Err(e) => {
                        debug!(display = %display_id, "GStreamer PipeWire read error: {e}");
                        break;
                    }
                }
            }
        }
    }

    drop(raw_tx);
    let _ = child.kill().await;
    let _ = send_task.await;
}
