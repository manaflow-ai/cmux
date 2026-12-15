//! Opt-in non-loopback TCP egress (`remote-egress-v1`) for `loopback-forward-v1`.
//!
//! When a Unix control client declares both `loopback-forward-v1` and
//! `remote-egress-v1`, `loopback-open` may also connect to non-loopback
//! destinations resolved from this machine (SSH / remote browser egress).
//! Loopback, unspecified, multicast, and link-local / cloud-metadata addresses
//! are always refused here (loopback must be named literally via `LoopbackTarget`).

use std::net::{IpAddr, Ipv6Addr, SocketAddr, ToSocketAddrs};

/// Opt-in capability allowing a Unix control client to open TCP streams to
/// non-loopback destinations resolved from this machine.
pub const REMOTE_EGRESS_CAPABILITY: &str = "remote-egress-v1";

const MAX_HOST_BYTES: usize = 253;

/// Returns whether `address` is permitted for a `remote-egress-v1` connection.
pub(crate) fn egress_ip_allowed(address: IpAddr) -> bool {
    let canonical = address.to_canonical();
    if canonical.is_loopback() || canonical.is_unspecified() || canonical.is_multicast() {
        return false;
    }
    match canonical {
        IpAddr::V4(v4) => !v4.is_link_local(),
        IpAddr::V6(v6) => (v6.segments()[0] & 0xffc0) != 0xfe80,
    }
}

/// Validates a non-loopback host for `remote-egress-v1`.
pub(crate) fn classify_egress_host(host: &str) -> Option<String> {
    if host.is_empty() || host.len() > MAX_HOST_BYTES + 2 {
        return None;
    }
    if let Some(inner) = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')) {
        let addr: Ipv6Addr = inner.parse().ok()?;
        return egress_ip_allowed(IpAddr::V6(addr)).then(|| addr.to_string());
    }
    if let Ok(addr) = host.parse::<IpAddr>() {
        return egress_ip_allowed(addr).then(|| addr.to_canonical().to_string());
    }
    let name = host.strip_suffix('.').unwrap_or(host);
    if name.is_empty() || name.len() > MAX_HOST_BYTES {
        return None;
    }
    let valid = name.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    });
    valid.then(|| name.to_ascii_lowercase())
}

/// Resolves `remote_host:port` and verifies every candidate IP is allowed.
/// Returns `Err(())` when DNS resolves to a forbidden address (e.g. loopback rebinding).
pub(crate) fn resolve_egress_addrs(remote_host: &str, port: u16) -> Result<Vec<SocketAddr>, ()> {
    let Ok(resolved) = (remote_host, port).to_socket_addrs() else {
        return Ok(Vec::new());
    };
    let addrs: Vec<SocketAddr> = resolved.collect();
    if addrs.is_empty() || addrs.iter().any(|addr| !egress_ip_allowed(addr.ip())) {
        return Err(());
    }
    Ok(addrs)
}
