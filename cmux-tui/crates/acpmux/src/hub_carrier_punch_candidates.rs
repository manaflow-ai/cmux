//! Candidate address filtering and priority ordering for TCP hole punching.

use std::net::{IpAddr, SocketAddr};

use super::MAX_CANDIDATES;

/// Whether `ip` is in Tailscale's ranges (100.64/10, fd7a:115c:a1e0::/48): a tailnet address,
/// offered first and opened toward first ([`local_candidates`], [`usable_toward`]).
pub fn tailnet_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            o[0] == 100 && (o[1] & 0xc0) == 64
        }
        IpAddr::V6(v6) => {
            let s = v6.segments();
            s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0
        }
    }
}

/// Whether `ip` is one a machine on another network might reach this one at outside the
/// tailnet: a LAN IPv4 (a machine on the same LAN), a public IPv4 on the interface, or a global
/// or unique-local IPv6. Never loopback, link-local, multicast or Tailscale's ranges (those are
/// [`tailnet_ip`], offered on their own).
pub fn candidate_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            let cgnat = o[0] == 100 && (o[1] & 0xc0) == 64;
            !(v4.is_loopback()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_multicast()
                || v4.is_broadcast()
                || cgnat)
        }
        IpAddr::V6(v6) => {
            if v6.to_ipv4_mapped().is_some() {
                return false;
            }
            let s = v6.segments();
            let tailscale = s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0;
            let link_local = (s[0] & 0xffc0) == 0xfe80;
            !(v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || link_local
                || tailscale)
        }
    }
}

/// The candidates of a machine listening on `port` with these interface addresses and its
/// `mapped` public addresses (the router's mapping, then the port's STUN-read public address,
/// [`reflexive`]): tailnet addresses first (the path is already open when both machines are on
/// the tailnet, and they are never cut by the cap), then the mapped (reachable from anywhere),
/// then IPv6 (no NAT between two IPv6 hosts), then LAN IPv4. Deduplicated, at most
/// [`MAX_CANDIDATES`].
pub fn local_candidates(
    port: u16,
    addresses: impl IntoIterator<Item = IpAddr>,
    mapped: impl IntoIterator<Item = SocketAddr>,
) -> Vec<SocketAddr> {
    let mut tailnet = Vec::new();
    let mut v6_global = Vec::new();
    let mut v6_ula = Vec::new();
    let mut v4 = Vec::new();
    for ip in addresses {
        if tailnet_ip(ip) && !ip.is_unspecified() {
            tailnet.push(SocketAddr::new(ip, port));
            continue;
        }
        if !candidate_ip(ip) {
            continue;
        }
        match ip {
            IpAddr::V6(v6) if (v6.segments()[0] & 0xfe00) == 0xfc00 => {
                v6_ula.push(SocketAddr::new(ip, port));
            }
            IpAddr::V6(_) => v6_global.push(SocketAddr::new(ip, port)),
            IpAddr::V4(_) => v4.push(SocketAddr::new(ip, port)),
        }
    }
    let mut out = Vec::new();
    for candidate in tailnet.into_iter().chain(mapped).chain(v6_global).chain(v4).chain(v6_ula) {
        if !out.contains(&candidate) && out.len() < MAX_CANDIDATES {
            out.push(candidate);
        }
    }
    out
}

/// Whether `name` is a bridge or virtual link a container or VM host keeps for its own guests
/// (Docker's `docker0` and `br-*`, libvirt, LXD/LXC, podman, CNI, veth pairs). Its address is
/// the same on every such host (Docker's 172.17.0.1), so no other machine reaches this one at
/// it: offered, it sends the far side's punch into the far side's own bridge.
pub fn host_bridge(name: &str) -> bool {
    const PREFIXES: [&str; 15] = [
        "docker", "br-", "veth", "virbr", "lxdbr", "lxcbr", "podman", "cni", "flannel", "cali",
        "vnet", "vmdh", "vhdrillb", "fc-", "tap",
    ];
    PREFIXES.iter().any(|p| name.starts_with(p))
}

/// Whether `ip` is one of this machine's own addresses, on any interface, up or down: a socket
/// binds to it. A connect to it reaches this machine, never the far one, so a far side's
/// candidate that is one (another host's `docker0` 172.17.0.1, a VM template's address) is a
/// connection to this machine's own listener.
pub fn own_address(ip: IpAddr) -> bool {
    std::net::UdpSocket::bind(SocketAddr::new(ip, 0)).is_ok()
}
