//! Async Tokio TCP multiplexed transport for PICO Connect with priority queuing
//! (control/RPC/audio strictly prioritized over bounded lossy video frames).

use std::net::SocketAddr;

use anyhow::{Context, Result};
use bytes::{Bytes, BytesMut};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tracing::{debug, trace, warn};

use super::framing::{PacketDecoder, encode_packet, parse_reconnect_hello};
use super::{CHANNEL_RECONNECT_HELLO, TransportPacket};

/// Handle for sending multiplexed packets to a connected peer (TCP or USB).
/// Uses a dedicated high-priority control/audio queue and a small bounded video queue
/// so congested video never head-of-line blocks KeepAlive, ClockSync, haptics, or audio.
#[derive(Clone)]
pub struct PeerSender {
    ctrl_tx: mpsc::Sender<TransportPacket>,
    video_tx: mpsc::Sender<TransportPacket>,
    peer_addr: String,
    is_usb: bool,
}

impl PeerSender {
    pub fn new(
        ctrl_tx: mpsc::Sender<TransportPacket>,
        video_tx: mpsc::Sender<TransportPacket>,
        peer_addr: String,
        is_usb: bool,
    ) -> Self {
        Self {
            ctrl_tx,
            video_tx,
            peer_addr,
            is_usb,
        }
    }

    pub fn peer_addr(&self) -> &str {
        &self.peer_addr
    }

    pub fn is_usb(&self) -> bool {
        self.is_usb
    }

    /// Send a packet reliably on the high-priority control/RPC/audio queue.
    pub async fn send(&self, channel: u8, payload: Bytes) -> Result<()> {
        self.ctrl_tx
            .send(TransportPacket { channel, payload })
            .await
            .map_err(|_| anyhow::anyhow!("transport control channel closed"))
    }

    /// Non-blocking send on the small bounded video queue (drops stale frame under congestion).
    pub fn try_send_video(&self, channel: u8, payload: Bytes) -> bool {
        self.video_tx
            .try_send(TransportPacket { channel, payload })
            .is_ok()
    }
}

/// Configure low-latency TCP socket options (TCP_NODELAY, large send/recv buffers).
pub fn configure_tcp_stream(stream: &TcpStream) {
    let _ = stream.set_nodelay(true);
    let sock_ref = socket2::SockRef::from(stream);
    let _ = sock_ref.set_send_buffer_size(4 * 1024 * 1024);
    let _ = sock_ref.set_recv_buffer_size(4 * 1024 * 1024);
}

/// Split a `TcpStream` into a `PeerSender` and an incoming `mpsc::Receiver<TransportPacket>`.
pub fn spawn_tcp_transport(
    stream: TcpStream,
    peer_addr: SocketAddr,
) -> (PeerSender, mpsc::Receiver<TransportPacket>) {
    configure_tcp_stream(&stream);
    let (mut reader, mut writer) = stream.into_split();

    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<TransportPacket>(256);
    // Keep video queue small (8 frames max) to prevent bufferbloat & stale latency
    let (video_tx, mut video_rx) = mpsc::channel::<TransportPacket>(8);
    let (in_tx, in_rx) = mpsc::channel::<TransportPacket>(256);

    let addr_str = peer_addr.to_string();

    // Priority writer task: drains control/audio strictly before video, shuts down socket on exit
    let writer_addr = addr_str.clone();
    tokio::spawn(async move {
        let mut frame_buf = BytesMut::with_capacity(64 * 1024);
        loop {
            let pkt = tokio::select! {
                biased;
                c = ctrl_rx.recv() => match c {
                    Some(p) => p,
                    None => break,
                },
                v = video_rx.recv() => match v {
                    Some(p) => p,
                    None => {
                        // Video sender dropped; continue draining control until closed
                        match ctrl_rx.recv().await {
                            Some(p) => p,
                            None => break,
                        }
                    }
                },
            };

            frame_buf.clear();
            if let Err(e) = encode_packet(pkt.channel, &pkt.payload, &mut frame_buf) {
                warn!(peer = %writer_addr, "encode error: {e}");
                continue;
            }
            trace!(
                peer = %writer_addr,
                channel = pkt.channel,
                len = pkt.payload.len(),
                "TCP TX"
            );
            if let Err(e) = writer.write_all(&frame_buf).await {
                debug!(peer = %writer_addr, "TCP write closed: {e}");
                break;
            }
        }
        let _ = writer.shutdown().await;
    });

    // Reader task: exits promptly if PeerSession drops `in_rx`
    let reader_addr = addr_str.clone();
    tokio::spawn(async move {
        let mut dec = PacketDecoder::new();
        let mut tmp = vec![0u8; 64 * 1024];
        loop {
            let read_res = tokio::select! {
                _ = in_tx.closed() => {
                    debug!(peer = %reader_addr, "TCP session dropped receiver, closing reader");
                    break;
                }
                res = reader.read(&mut tmp) => res,
            };
            match read_res {
                Ok(0) => {
                    debug!(peer = %reader_addr, "TCP peer closed connection");
                    break;
                }
                Ok(n) => {
                    dec.push(&tmp[..n]);
                    loop {
                        match dec.decode_next() {
                            Ok(Some(pkt)) => {
                                if pkt.channel == CHANNEL_RECONNECT_HELLO {
                                    if let Ok(token) = parse_reconnect_hello(&pkt.payload) {
                                        debug!(
                                            peer = %reader_addr,
                                            token = format_args!("{token:#018x}"),
                                            "received PRC1 reconnect hello"
                                        );
                                    }
                                    continue;
                                }
                                trace!(
                                    peer = %reader_addr,
                                    channel = pkt.channel,
                                    len = pkt.payload.len(),
                                    "TCP RX"
                                );
                                if in_tx.send(pkt).await.is_err() {
                                    return;
                                }
                            }
                            Ok(None) => break,
                            Err(e) => {
                                warn!(peer = %reader_addr, "TCP framing error: {e}");
                                return;
                            }
                        }
                    }
                }
                Err(e) => {
                    debug!(peer = %reader_addr, "TCP read error: {e}");
                    break;
                }
            }
        }
    });

    (PeerSender::new(ctrl_tx, video_tx, addr_str, false), in_rx)
}

/// Dial an HMD's TCP service port.
pub async fn connect_tcp(addr: SocketAddr) -> Result<(PeerSender, mpsc::Receiver<TransportPacket>)> {
    let stream = TcpStream::connect(addr)
        .await
        .with_context(|| format!("connecting to PICO HMD at {addr}"))?;
    Ok(spawn_tcp_transport(stream, addr))
}
