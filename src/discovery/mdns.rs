//! mDNS / DNS-SD discovery matching `ps_service::DnssdServiceMac` (`_picoxrss2._tcp`).

use std::net::SocketAddr;
use std::time::Duration;

use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use tokio::sync::{mpsc, watch};
use tracing::{debug, info, warn};

use super::DiscoveredPeer;

pub const MDNS_SERVICE_TYPE: &str = "_picoxrss2._tcp.local.";

/// Advertise our local TCP service and browse for PICO headsets over mDNS (cleanly shut down on stop).
pub fn spawn_mdns_discovery(
    local_service_id: String,
    tcp_service_port: u16,
    discovered_tx: mpsc::Sender<DiscoveredPeer>,
    stop_rx: watch::Receiver<bool>,
) {
    tokio::task::spawn_blocking(move || {
        let mdns = match ServiceDaemon::new() {
            Ok(d) => d,
            Err(e) => {
                warn!("mDNS daemon failed to start (UDP broadcast still active): {e}");
                return;
            }
        };

        let host_label = format!("{}.local.", local_service_id.replace(['.', ' '], "-"));
        let svc_info = match ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            &local_service_id,
            &host_label,
            "",
            tcp_service_port,
            None,
        ) {
            Ok(s) => s.enable_addr_auto(),
            Err(e) => {
                warn!("mDNS ServiceInfo build failed: {e}");
                let _ = mdns.shutdown();
                return;
            }
        };

        if let Err(e) = mdns.register(svc_info) {
            warn!("mDNS register failed: {e}");
        } else {
            info!(
                service_type = MDNS_SERVICE_TYPE,
                instance = %local_service_id,
                port = tcp_service_port,
                "mDNS service registered"
            );
        }

        let receiver = match mdns.browse(MDNS_SERVICE_TYPE) {
            Ok(r) => r,
            Err(e) => {
                warn!("mDNS browse failed: {e}");
                let _ = mdns.shutdown();
                return;
            }
        };

        loop {
            if *stop_rx.borrow() || !stop_rx.has_changed().is_ok() || discovered_tx.is_closed() {
                break;
            }
            match receiver.recv_timeout(Duration::from_millis(500)) {
                Ok(ServiceEvent::ServiceResolved(info)) => {
                    let fullname = info.get_fullname();
                    let instance_id = fullname
                        .split('.')
                        .next()
                        .unwrap_or(fullname)
                        .to_string();
                    if instance_id == local_service_id || instance_id.starts_with("xre_") {
                        continue;
                    }
                    let port = info.get_port();
                    for ip in info.get_addresses_v4() {
                        let addr = SocketAddr::new(std::net::IpAddr::V4(*ip), port);
                        debug!(peer_id = %instance_id, addr = %addr, "discovered PICO peer via mDNS");
                        let _ = discovered_tx.try_send(DiscoveredPeer {
                            service_id: instance_id.clone(),
                            addr,
                            method: "mdns",
                        });
                    }
                }
                Ok(_) => {}
                Err(_) => {
                    if receiver.is_disconnected()
                        || *stop_rx.borrow()
                        || stop_rx.has_changed().is_err()
                    {
                        break;
                    }
                }
            }
        }

        let _ = mdns.shutdown();
        debug!("mDNS discovery daemon shut down");
    });
}
