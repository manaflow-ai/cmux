//! What a direct path physically rides, so a faster link wins at once.
//!
//! RTT alone cannot rank a Thunderbolt Bridge above wired Ethernet: both
//! answer in well under a millisecond, and the selector's hysteresis margin
//! (3 ms) keeps whichever answered first. Yet one carries 20-38 Gbit/s and
//! the other 1. The medium is a fact about the local interface the peer's
//! address is on, so it is decided once, from this machine's own interface
//! table, and never from anything the peer or the network says.
//!
//! The medium only orders paths. It never admits one: every path still
//! carries the same end-to-end session and is used only after an
//! authenticated probe answers on it.

use std::net::IpAddr;

/// The link a path rides, best first (the derived order is the rank).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Medium {
    /// A point-to-point or same-host link: a Thunderbolt Bridge (macOS
    /// `bridge*`, Linux `thunderbolt*`), a local VM's bridge, or loopback.
    Link,
    /// An address on a network this machine is directly attached to
    /// (Ethernet, Wi-Fi).
    Lan,
    /// Anything routed: through a gateway, a VPN or overlay interface, a
    /// tailnet address, or a relay.
    Routed,
}

impl Medium {
    pub fn wire_name(self) -> &'static str {
        match self {
            Medium::Link => "link",
            Medium::Lan => "lan",
            Medium::Routed => "routed",
        }
    }
}

/// One address of this machine's interfaces with its prefix length.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalNetwork {
    pub interface: String,
    pub address: IpAddr,
    pub prefix: u8,
}

/// The medium of an interface by its name, when the name says.
#[inline]
fn interface_medium(name: &str) -> Medium {
    match name.as_bytes().first().copied() {
        Some(b'b') if name.starts_with("bridge") => Medium::Link,
        Some(b't') => {
            if name.starts_with("thunderbolt") {
                Medium::Link
            } else if name.starts_with("tun")
                || name.starts_with("tap")
                || name.starts_with("tailscale")
            {
                Medium::Routed
            } else {
                Medium::Lan
            }
        }
        Some(b'u') if name.starts_with("utun") => Medium::Routed,
        Some(b'w') if name.starts_with("wg") => Medium::Routed,
        Some(b'i') if name.starts_with("ipsec") => Medium::Routed,
        Some(b'p') if name.starts_with("ppp") => Medium::Routed,
        Some(b'g') if name.starts_with("gif") => Medium::Routed,
        Some(b's') if name.starts_with("stf") => Medium::Routed,
        _ => Medium::Lan,
    }
}

/// Tailnet overlay addresses (100.64.0.0/10 and fd7a:115c:a1e0::/48): a
/// peer there is reached through the overlay, whatever interface shows it.
fn is_overlay(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            a == 100 && (b & 0xc0) == 64
        }
        IpAddr::V6(v6) => {
            let s = v6.segments();
            s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0
        }
    }
}

fn unmapped(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4),
        v4 => v4,
    }
}

/// The medium a path to `remote` rides, from this machine's `networks`: the
/// interface with the longest prefix containing `remote` decides; no
/// on-link interface means the path is routed.
///
/// When several interfaces share that longest prefix (Wi-Fi and Ethernet on
/// one subnet, or a VPN that claims the LAN's range), the answer must not
/// depend on the order getifaddrs lists them in, and the table alone cannot
/// say which one the kernel routes through. The slowest of them wins: the
/// medium only orders paths, so understating one costs at most the RTT
/// ordering that ranks same-medium paths, while overstating one could put a
/// VPN path ahead of a real LAN path.
pub fn medium_of(remote: IpAddr, networks: &[LocalNetwork]) -> Medium {
    let remote = unmapped(remote);
    if remote.is_loopback() {
        return Medium::Link;
    }
    if is_overlay(remote) {
        return Medium::Routed;
    }
    let mut best: Option<(u8, Medium)> = None;
    match remote {
        IpAddr::V4(remote_v4) => {
            let target = u32::from(remote_v4);
            for network in networks {
                if let Some((best_prefix, _)) = best
                    && network.prefix < best_prefix
                {
                    continue;
                }
                let IpAddr::V4(net) = network.address else { continue };
                let shift = 32u32.saturating_sub(u32::from(network.prefix.min(32)));
                let mask = u32::MAX.checked_shl(shift).unwrap_or(0);
                if (u32::from(net) ^ target) & mask != 0 {
                    continue;
                }
                let medium = interface_medium(&network.interface);
                best = match best {
                    Some((best_prefix, best_medium)) if network.prefix == best_prefix => {
                        Some((best_prefix, best_medium.max(medium)))
                    }
                    _ => Some((network.prefix, medium)),
                };
            }
        }
        IpAddr::V6(remote_v6) => {
            let target = u128::from(remote_v6);
            for network in networks {
                if let Some((best_prefix, _)) = best
                    && network.prefix < best_prefix
                {
                    continue;
                }
                let IpAddr::V6(net) = network.address else { continue };
                let shift = 128u32.saturating_sub(u32::from(network.prefix.min(128)));
                let mask = u128::MAX.checked_shl(shift).unwrap_or(0);
                if (u128::from(net) ^ target) & mask != 0 {
                    continue;
                }
                let medium = interface_medium(&network.interface);
                best = match best {
                    Some((best_prefix, best_medium)) if network.prefix == best_prefix => {
                        Some((best_prefix, best_medium.max(medium)))
                    }
                    _ => Some((network.prefix, medium)),
                };
            }
        }
    }
    best.map_or(Medium::Routed, |(_, medium)| medium)
}

/// This machine's up interface addresses and prefixes (getifaddrs).
#[cfg(all(unix, feature = "local-networks"))]
pub fn local_networks() -> Vec<LocalNetwork> {
    use std::ffi::CStr;
    use std::net::{Ipv4Addr, Ipv6Addr};
    let mut out = Vec::new();
    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: getifaddrs allocates a list we walk read-only and free once;
    // every pointer read is checked for null and cast by its family.
    unsafe {
        if libc::getifaddrs(&mut head) != 0 {
            return out;
        }
        let mut cursor = head;
        while !cursor.is_null() {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if entry.ifa_addr.is_null()
                || entry.ifa_netmask.is_null()
                || entry.ifa_name.is_null()
                || entry.ifa_flags & (libc::IFF_UP as u32) == 0
            {
                continue;
            }
            let Ok(interface) = CStr::from_ptr(entry.ifa_name).to_str() else { continue };
            let (address, prefix) = match i32::from((*entry.ifa_addr).sa_family) {
                libc::AF_INET => {
                    let sin = &*(entry.ifa_addr as *const libc::sockaddr_in);
                    let mask = &*(entry.ifa_netmask as *const libc::sockaddr_in);
                    let address = IpAddr::V4(Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)));
                    (address, u32::from_be(mask.sin_addr.s_addr).count_ones())
                }
                libc::AF_INET6 => {
                    let sin6 = &*(entry.ifa_addr as *const libc::sockaddr_in6);
                    let mask = &*(entry.ifa_netmask as *const libc::sockaddr_in6);
                    let address = IpAddr::V6(Ipv6Addr::from(sin6.sin6_addr.s6_addr));
                    (address, u128::from_be_bytes(mask.sin6_addr.s6_addr).count_ones())
                }
                _ => continue,
            };
            let prefix = u8::try_from(prefix).unwrap_or(0);
            out.push(LocalNetwork { interface: interface.to_owned(), address, prefix });
        }
        libc::freeifaddrs(head);
    }
    out
}

/// No interface table on this platform: every path counts as routed
/// unless its address says otherwise.
#[cfg(not(all(unix, feature = "local-networks")))]
pub fn local_networks() -> Vec<LocalNetwork> {
    Vec::new()
}

#[cfg(test)]
#[path = "medium_tests.rs"]
mod tests;
