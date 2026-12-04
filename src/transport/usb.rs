//! Direct USB bulk transport for PICO headsets (`nusb` pure-Rust libusb alternative).
//!
//! Matches the exact 30-entry `kDefaultUsbDeviceDescriptorInfoList` extracted from
//! `ps_service::ServiceDetectorImpl::StartUsbServer()` in PICO Connect v20.6.7.8:
//! - Vendor 0x2D40 (PICO): PIDs 0x00B4..=0x00B7, 0x00C0..=0x00CB, 0x00CD..=0x00D8
//! - Vendor 0x05C6 (Qualcomm): PIDs 0x9101, 0x9102
//! - Vendor-specific CSP interface (class 0xFF, subclass 0xFF, protocol 0x00; fallback 0xFF)
//!   with bulk IN/OUT endpoints.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::BytesMut;
use nusb::transfer::{Direction, EndpointType, RequestBuffer};
use tokio::sync::{mpsc, watch};
use tracing::{debug, info, warn};

use super::TransportPacket;
use super::framing::{PacketDecoder, encode_packet};
use super::tcp::PeerSender;

/// Exact VID/PID table from `ServiceDetectorImpl::StartUsbServer()`.
pub const PICO_USB_DEVICES: &[(u16, u16)] = &[
    (0x2D40, 0x00C0),
    (0x2D40, 0x00C1),
    (0x2D40, 0x00C2),
    (0x2D40, 0x00C3),
    (0x2D40, 0x00C4),
    (0x2D40, 0x00C5),
    (0x2D40, 0x00C6),
    (0x2D40, 0x00C7),
    (0x2D40, 0x00C8),
    (0x2D40, 0x00C9),
    (0x2D40, 0x00CA),
    (0x2D40, 0x00CB),
    (0x2D40, 0x00CD),
    (0x2D40, 0x00CE),
    (0x2D40, 0x00CF),
    (0x2D40, 0x00D0),
    (0x2D40, 0x00D1),
    (0x2D40, 0x00D2),
    (0x2D40, 0x00D3),
    (0x2D40, 0x00D4),
    (0x2D40, 0x00D5),
    (0x2D40, 0x00D6),
    (0x2D40, 0x00D7),
    (0x2D40, 0x00D8),
    (0x2D40, 0x00B4),
    (0x2D40, 0x00B5),
    (0x2D40, 0x00B6),
    (0x2D40, 0x00B7),
    (0x05C6, 0x9101),
    (0x05C6, 0x9102),
];

pub fn is_pico_usb_device(vid: u16, pid: u16) -> bool {
    PICO_USB_DEVICES.contains(&(vid, pid))
}

/// Spawn a stoppable USB watcher that polls for attached PICO headsets and emits connected transports.
pub fn spawn_usb_watcher(
    new_conn_tx: mpsc::Sender<(PeerSender, mpsc::Receiver<TransportPacket>)>,
    mut stop_rx: watch::Receiver<bool>,
) {
    tokio::spawn(async move {
        let active_devices = Arc::new(Mutex::new(HashSet::<(u8, u8)>::new()));
        let mut tick = tokio::time::interval(Duration::from_secs(2));

        loop {
            tokio::select! {
                res = stop_rx.changed() => {
                    if res.is_err() || *stop_rx.borrow() {
                        debug!("USB watcher stopped");
                        break;
                    }
                }
                _ = new_conn_tx.closed() => {
                    break;
                }
                _ = tick.tick() => {
                    match nusb::list_devices() {
                        Ok(devices) => {
                            let mut seen = HashSet::new();
                            for dev_info in devices {
                                if !is_pico_usb_device(dev_info.vendor_id(), dev_info.product_id()) {
                                    continue;
                                }
                                let key = (dev_info.bus_number(), dev_info.device_address());
                                seen.insert(key);
                                if !active_devices.lock().unwrap().insert(key) {
                                    continue;
                                }
                                let label = format!(
                                    "usb:{:04x}:{:04x}@{}:{}",
                                    dev_info.vendor_id(),
                                    dev_info.product_id(),
                                    key.0,
                                    key.1
                                );
                                match open_pico_usb_bulk(
                                    &dev_info,
                                    label.clone(),
                                    key,
                                    Arc::clone(&active_devices),
                                    stop_rx.clone(),
                                ) {
                                    Ok((sender, rx)) => {
                                        info!(device = %label, "opened PICO USB bulk transport");
                                        if new_conn_tx.send((sender, rx)).await.is_err() {
                                            return;
                                        }
                                    }
                                    Err(e) => {
                                        active_devices.lock().unwrap().remove(&key);
                                        debug!(device = %label, "USB open skipped: {e}");
                                    }
                                }
                            }
                            active_devices.lock().unwrap().retain(|k| seen.contains(k));
                        }
                        Err(e) => {
                            debug!("USB enumerate failed: {e}");
                        }
                    }
                }
            }
        }
    });
}

fn open_pico_usb_bulk(
    dev_info: &nusb::DeviceInfo,
    label: String,
    key: (u8, u8),
    active_devices: Arc<Mutex<HashSet<(u8, u8)>>>,
    stop_rx: watch::Receiver<bool>,
) -> anyhow::Result<(PeerSender, mpsc::Receiver<TransportPacket>)> {
    let device = dev_info.open()?;
    let config = device.active_configuration()?;

    // Find vendor-specific CSP interface (official 30-entry table: class=0xFF, subclass=0xFF, protocol=0x00;
    // also accept protocol=0xFF for legacy firmware compatibility) with bulk IN & OUT endpoints.
    let mut chosen = None;
    for iface in config.interfaces() {
        for alt in iface.alt_settings() {
            if alt.class() == 0xFF
                && alt.subclass() == 0xFF
                && (alt.protocol() == 0x00 || alt.protocol() == 0xFF)
            {
                let mut ep_in = None;
                let mut ep_out = None;
                for ep in alt.endpoints() {
                    if ep.transfer_type() == EndpointType::Bulk {
                        match ep.direction() {
                            Direction::In => ep_in = Some(ep.address()),
                            Direction::Out => ep_out = Some(ep.address()),
                        }
                    }
                }
                if let (Some(i), Some(o)) = (ep_in, ep_out) {
                    chosen = Some((iface.interface_number(), i, o));
                    break;
                }
            }
        }
        if chosen.is_some() {
            break;
        }
    }

    let (iface_num, ep_in, ep_out) =
        chosen.ok_or_else(|| anyhow::anyhow!("no PICO CSP bulk interface (ff/ff/00) found"))?;

    let interface = device.claim_interface(iface_num)?;
    info!(
        device = %label,
        iface = iface_num,
        ep_in = format_args!("0x{:02x}", ep_in),
        ep_out = format_args!("0x{:02x}", ep_out),
        "claimed PICO USB CSP interface"
    );
    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<TransportPacket>(256);
    let (video_tx, mut video_rx) = mpsc::channel::<TransportPacket>(8);
    let (in_tx, in_rx) = mpsc::channel::<TransportPacket>(256);

    // USB Bulk OUT task (priority control/audio before bounded video)
    let iface_out = interface.clone();
    let label_out = label.clone();
    let mut stop_out = stop_rx.clone();
    tokio::spawn(async move {
        let mut frame_buf = BytesMut::with_capacity(64 * 1024);
        loop {
            let pkt = tokio::select! {
                biased;
                res = stop_out.changed() => {
                    if res.is_err() || *stop_out.borrow() { break; }
                    continue;
                }
                c = ctrl_rx.recv() => match c {
                    Some(p) => p,
                    None => break,
                },
                v = video_rx.recv() => match v {
                    Some(p) => p,
                    None => match ctrl_rx.recv().await {
                        Some(p) => p,
                        None => break,
                    },
                },
            };

            frame_buf.clear();
            if let Err(e) = encode_packet(pkt.channel, &pkt.payload, &mut frame_buf) {
                warn!(device = %label_out, "USB encode error: {e}");
                continue;
            }
            let comp = tokio::select! {
                res = stop_out.changed() => {
                    if res.is_err() || *stop_out.borrow() { break; }
                    continue;
                }
                c = iface_out.bulk_out(ep_out, frame_buf.to_vec()) => c,
            };
            if let Err(e) = comp.status {
                debug!(device = %label_out, ch = pkt.channel, "USB bulk OUT stopped: {e}");
                break;
            }
        }
    });

    // USB Bulk IN task: releases claimed interface & clears active_devices entry on exit
    let label_in = label.clone();
    let mut stop_in = stop_rx;
    tokio::spawn(async move {
        let mut dec = PacketDecoder::new();
        loop {
            let comp = tokio::select! {
                res = stop_in.changed() => {
                    if res.is_err() || *stop_in.borrow() { break; }
                    continue;
                }
                _ = in_tx.closed() => {
                    debug!(device = %label_in, "USB session closed receiver, releasing interface");
                    break;
                }
                c = interface.bulk_in(ep_in, RequestBuffer::new(64 * 1024)) => c,
            };
            match comp.status {
                Ok(()) => {
                    dec.push(&comp.data);
                    loop {
                        match dec.decode_next() {
                            Ok(Some(pkt)) => {
                                if in_tx.send(pkt).await.is_err() {
                                    active_devices.lock().unwrap().remove(&key);
                                    return;
                                }
                            }
                            Ok(None) => break,
                            Err(e) => {
                                warn!(device = %label_in, "USB framing error: {e}");
                                active_devices.lock().unwrap().remove(&key);
                                return;
                            }
                        }
                    }
                }
                Err(e) => {
                    debug!(device = %label_in, "USB bulk IN stopped: {e}");
                    break;
                }
            }
        }
        active_devices.lock().unwrap().remove(&key);
    });

    Ok((PeerSender::new(ctrl_tx, video_tx, label, true), in_rx))
}
