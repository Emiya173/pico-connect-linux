//! UDP broadcast discovery matching `ps_service::BroadcastServer`.
//!
//! Verified from `ps_server` disassembly:
//! - Broadcast ports: `61375` (`0xEFBF`), `61537` (`0xF061`), `61735` (`0xF127`)
//! - Password: `"PicoStreamingServiceDiscoveryBroadcast000"`
//! - Payload: raw serialized `ps_service::BroadcastMessage { password, id, port }`

use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::time::Duration;

use prost::Message;
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, watch};
use tracing::{debug, info, warn};

use super::DiscoveredPeer;
use crate::proto::ps_service::BroadcastMessage;

pub const BROADCAST_PASSWORD: &str = "PicoStreamingServiceDiscoveryBroadcast000";
pub const BROADCAST_PORTS: &[u16] = &[61375, 61537, 61735];

fn bind_reusable_udp(port: u16) -> anyhow::Result<UdpSocket> {
    let sock = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
    sock.set_reuse_address(true)?;
    #[cfg(unix)]
    let _ = sock.set_reuse_port(true);
    sock.set_broadcast(true)?;
    sock.set_nonblocking(true)?;
    let addr = SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, port);
    sock.bind(&addr.into())?;
    let std_sock: std::net::UdpSocket = sock.into();
    Ok(UdpSocket::from_std(std_sock)?)
}

/// Spawn stoppable UDP broadcast announce + listen loops on all three PICO discovery ports.
pub fn spawn_udp_broadcast_discovery(
    local_service_id: String,
    tcp_service_port: u16,
    discovered_tx: mpsc::Sender<DiscoveredPeer>,
    stop_rx: watch::Receiver<bool>,
) {
    for &bcast_port in BROADCAST_PORTS {
        let local_id = local_service_id.clone();
        let tx = discovered_tx.clone();
        let mut stop = stop_rx.clone();
        tokio::spawn(async move {
            let sock = match bind_reusable_udp(bcast_port) {
                Ok(s) => s,
                Err(e) => {
                    warn!(port = bcast_port, "failed to bind UDP discovery port: {e}");
                    return;
                }
            };
            info!(
                udp_port = bcast_port,
                tcp_port = tcp_service_port,
                service_id = %local_id,
                "UDP broadcast discovery active"
            );

            let announce = BroadcastMessage {
                password: BROADCAST_PASSWORD.to_string(),
                id: local_id.clone(),
                port: tcp_service_port as u32,
            };
            let announce_bytes = announce.encode_to_vec();
            let bcast_dst = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::BROADCAST, bcast_port));

            let mut interval = tokio::time::interval(Duration::from_secs(2));
            let mut buf = vec![0u8; 4096];

            loop {
                tokio::select! {
                    res = stop.changed() => {
                        if res.is_err() || *stop.borrow() {
                            debug!(port = bcast_port, "UDP broadcast discovery stopped");
                            break;
                        }
                    }
                    _ = tx.closed() => {
                        break;
                    }
                    _ = interval.tick() => {
                        if let Err(e) = sock.send_to(&announce_bytes, bcast_dst).await {
                            debug!(port = bcast_port, "UDP broadcast send error: {e}");
                        }
                    }
                    recv = sock.recv_from(&mut buf) => {
                        match recv {
                            Ok((n, src_addr)) => {
                                if let Ok(msg) = BroadcastMessage::decode(&buf[..n]) {
                                    if msg.password == BROADCAST_PASSWORD && msg.id != local_id && msg.port > 0 && msg.port <= 65535 {
                                        let peer_addr = SocketAddr::new(src_addr.ip(), msg.port as u16);
                                        debug!(
                                            udp_port = bcast_port,
                                            peer_id = %msg.id,
                                            peer_addr = %peer_addr,
                                            "discovered PICO peer via UDP broadcast"
                                        );
                                        let _ = tx.try_send(DiscoveredPeer {
                                            service_id: msg.id,
                                            addr: peer_addr,
                                            method: "udp_broadcast",
                                        });
                                    }
                                }
                            }
                            Err(e) => {
                                debug!(port = bcast_port, "UDP recv error: {e}");
                            }
                        }
                    }
                }
            }
        });
    }
}
