pub mod broadcast;
pub mod mdns;

use std::net::SocketAddr;

/// Discovered remote PICO streaming service peer (typically a PICO XR headset on LAN).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DiscoveredPeer {
    pub service_id: String,
    pub addr: SocketAddr,
    pub method: &'static str,
}
