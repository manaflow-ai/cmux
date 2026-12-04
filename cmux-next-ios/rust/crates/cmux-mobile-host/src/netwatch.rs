//! The Mac's own network changes: when its primary address changes (another
//! Wi-Fi, Ethernet unplugged, back from sleep on another network) every live
//! WireGuard session roams (cmux-mobile-link `dial::wireguard::network_changed`), so
//! phones keep their sessions.
//!
//! macOS reports address and interface changes on a routing socket
//! (`PF_ROUTE`): no polling. A burst of messages is coalesced over
//! [`SETTLE`], then signaling and the live endpoints are refreshed, even if the local
//! address is unchanged (the NAT or interface may have changed).

use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::watch;

static CHANGES: OnceLock<watch::Sender<u64>> = OnceLock::new();
static ROAM_COUNT: AtomicU64 = AtomicU64::new(0);

/// Total WireGuard roam refreshes executed since hostd started (diagnostics / `health` op).
pub fn roam_count() -> u64 {
    ROAM_COUNT.load(Ordering::Relaxed)
}

/// Coalesced wake/network events. Retaining a generation also interrupts a retry delay.
pub fn changes() -> watch::Receiver<u64> {
    CHANGES.get_or_init(|| watch::channel(0).0).subscribe()
}

/// Called by the app on wake and the routing socket after network changes.
pub fn changed() {
    CHANGES
        .get_or_init(|| watch::channel(0).0)
        .send_modify(|generation| *generation = generation.wrapping_add(1));
}

/// One refresh at a time; events during a refresh coalesce into the next turn.
/// The host loop owns and aborts this task on removal/shutdown. It does not wait
/// for signaling, so a backend outage cannot prevent live tunnels from roaming.
pub async fn refresh_endpoints(mut events: watch::Receiver<u64>) {
    while events.changed().await.is_ok() {
        ROAM_COUNT.fetch_add(1, Ordering::Relaxed);
        for (session, timeline) in cmux_mobile_link::dial::wireguard::network_changed().await {
            tracing::info!(session, timings = %timeline.summary(), "roamed");
        }
    }
}

/// Sliding settle window after a relevant routing message before comparing the
/// active interface snapshot (and maximum total wait during a burst).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
const SETTLE_SLIDING: Duration = Duration::from_millis(600);
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
const SETTLE_MAX: Duration = Duration::from_secs(3);

/// Interfaces whose address/link churn on macOS (AirDrop/AWDL, Continuity,
/// Apple internal bridges, loopback) does not change the Mac's internet/LAN route.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn is_ignored_interface(name: &str) -> bool {
    const PREFIXES: [&str; 9] = ["awdl", "llw", "anpi", "ap", "bridge", "gif", "stf", "lo", "XHC"];
    PREFIXES.iter().any(|prefix| name.starts_with(prefix))
}

#[cfg(target_os = "macos")]
fn interface_snapshot() -> Vec<(String, std::net::IpAddr)> {
    use std::ffi::CStr;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

    let mut out = Vec::new();
    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: getifaddrs writes a valid linked list freed by freeifaddrs below.
    if unsafe { libc::getifaddrs(&mut head) } != 0 {
        return out;
    }
    let mut cursor = head;
    while !cursor.is_null() {
        // SAFETY: cursor is a valid node in the list returned by getifaddrs.
        let ifa = unsafe { &*cursor };
        cursor = ifa.ifa_next;
        let flags = ifa.ifa_flags as i32;
        if (flags & libc::IFF_UP) == 0
            || (flags & libc::IFF_RUNNING) == 0
            || ifa.ifa_addr.is_null()
            || ifa.ifa_name.is_null()
        {
            continue;
        }
        // SAFETY: ifa_name is a non-null C string from the kernel.
        let Ok(name) = unsafe { CStr::from_ptr(ifa.ifa_name) }.to_str() else { continue };
        if is_ignored_interface(name) {
            continue;
        }
        // SAFETY: ifa_addr is non-null; sa_family identifies its layout.
        let family = unsafe { (*ifa.ifa_addr).sa_family as i32 };
        let ip = match family {
            libc::AF_INET => {
                // SAFETY: family == AF_INET guarantees sockaddr_in layout.
                let sin = unsafe { &*(ifa.ifa_addr.cast::<libc::sockaddr_in>()) };
                let v4 = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                if v4.is_loopback() || v4.is_link_local() {
                    continue;
                }
                IpAddr::V4(v4)
            }
            libc::AF_INET6 => {
                // SAFETY: family == AF_INET6 guarantees sockaddr_in6 layout.
                let sin6 = unsafe { &*(ifa.ifa_addr.cast::<libc::sockaddr_in6>()) };
                let v6 = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
                if v6.is_loopback() || (v6.segments()[0] & 0xffc0) == 0xfe80 {
                    continue;
                }
                IpAddr::V6(v6)
            }
            _ => continue,
        };
        out.push((name.to_owned(), ip));
    }
    // SAFETY: head was allocated by getifaddrs above.
    unsafe { libc::freeifaddrs(head) };
    out.sort();
    out.dedup();
    out
}

/// Watch until the process stops. Does nothing where there is no routing
/// socket.
pub async fn run() {
    #[cfg(target_os = "macos")]
    if let Err(error) = watch().await {
        tracing::warn!(%error, "network watcher stopped; WireGuard sessions roam only when the phone moves");
    }
}

#[cfg(target_os = "macos")]
async fn watch() -> std::io::Result<()> {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use tokio::io::Interest;
    use tokio::io::unix::AsyncFd;

    // SAFETY: plain socket(2); the descriptor is owned right below.
    let fd = unsafe { libc::socket(libc::PF_ROUTE, libc::SOCK_RAW, libc::AF_UNSPEC) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `fd` is a fresh descriptor nobody else owns.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    // SAFETY: fcntl on our own descriptor.
    unsafe {
        let flags = libc::fcntl(fd.as_raw_fd(), libc::F_GETFL);
        libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK);
    }
    let socket = AsyncFd::with_interest(fd, Interest::READABLE)?;
    let mut buffer = vec![0u8; 2048];
    let mut last_snapshot = interface_snapshot();
    loop {
        // Wait for a message about addresses or interfaces.
        loop {
            match read(&socket, &mut buffer).await {
                Ok(len) if relevant(&buffer[..len]) => break,
                Ok(_) => {}
                Err(error) if error.raw_os_error() == Some(libc::ENOBUFS) => {
                    // Kernel dropped PF_ROUTE overflow: treat as possible change and continue watching.
                    tracing::debug!("PF_ROUTE ENOBUFS; re-evaluating interface snapshot");
                    break;
                }
                Err(error) => return Err(error),
            }
        }
        // Sliding settle window bounded by SETTLE_MAX so multi-step Wi-Fi/DHCP/VPN
        // transitions coalesce into a single roam.
        let started = tokio::time::Instant::now();
        let max_deadline = started + SETTLE_MAX;
        let settle = tokio::time::sleep(SETTLE_SLIDING);
        tokio::pin!(settle);
        loop {
            tokio::select! {
                () = &mut settle => break,
                res = read(&socket, &mut buffer) => {
                    match res {
                        Ok(len) => {
                            if relevant(&buffer[..len]) {
                                let next = (tokio::time::Instant::now() + SETTLE_SLIDING).min(max_deadline);
                                settle.as_mut().reset(next);
                            }
                        }
                        Err(error) if error.raw_os_error() == Some(libc::ENOBUFS) => {}
                        Err(error) => return Err(error),
                    }
                }
            }
        }
        let next_snapshot = interface_snapshot();
        if next_snapshot == last_snapshot {
            tracing::debug!("ignoring PF_ROUTE churn with unchanged active interfaces");
            continue;
        }
        last_snapshot = next_snapshot;
        tracing::info!("the Mac's network changed; refreshing signaling and endpoints");
        changed();
    }
}

#[cfg(target_os = "macos")]
async fn read(
    socket: &tokio::io::unix::AsyncFd<std::os::fd::OwnedFd>,
    buffer: &mut [u8],
) -> std::io::Result<usize> {
    use std::os::fd::AsRawFd;
    loop {
        let mut guard = socket.readable().await?;
        let result = guard.try_io(|fd| {
            // SAFETY: reading into our own buffer from our own descriptor.
            let n = unsafe { libc::read(fd.as_raw_fd(), buffer.as_mut_ptr().cast(), buffer.len()) };
            if n < 0 { Err(std::io::Error::last_os_error()) } else { Ok(n as usize) }
        });
        match result {
            Ok(read) => return read,
            Err(_would_block) => continue,
        }
    }
}

/// Whether a routing message is about addresses or interfaces (`rtm_type`
/// is the fourth byte of every routing message header).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn relevant(message: &[u8]) -> bool {
    #[cfg(target_os = "macos")]
    const TYPES: [u8; 3] = [libc::RTM_NEWADDR as u8, libc::RTM_DELADDR as u8, libc::RTM_IFINFO as u8];
    #[cfg(not(target_os = "macos"))]
    const TYPES: [u8; 3] = [0xc, 0xd, 0xe];
    message.len() >= 4 && TYPES.contains(&message[3])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn address_and_interface_messages_are_relevant() {
        // msglen (2), version (1), type (1).
        assert!(relevant(&[0x40, 0, 5, 0xc]));
        assert!(relevant(&[0x40, 0, 5, 0xd]));
        assert!(relevant(&[0x40, 0, 5, 0xe]));
        // RTM_ADD, RTM_MISS: route churn, not a network change.
        assert!(!relevant(&[0x40, 0, 5, 0x1]));
        assert!(!relevant(&[0x40, 0, 5, 0x7]));
        assert!(!relevant(&[0x40, 0]));
    }
}
