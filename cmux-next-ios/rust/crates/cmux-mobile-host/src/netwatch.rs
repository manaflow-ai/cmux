//! The Mac's own network changes: when its primary address changes (another
//! Wi-Fi, Ethernet unplugged, back from sleep on another network) every live
//! WireGuard session roams (cmux-mobile-link `dial::wireguard::network_changed`), so
//! phones keep their sessions.
//!
//! macOS reports address and interface changes on a routing socket
//! (`PF_ROUTE`): no polling. A burst of messages is coalesced over
//! [`SETTLE`], then judged: signaling and the live endpoints are refreshed
//! only when the change touched an interface the Mac's sessions use (the
//! primary one, or the one a session's direct path leaves from), even if
//! that interface's address is unchanged (its link flapped; the NAT may have
//! changed). A Mac sits beside many interfaces it never sends a session on
//! (utun tunnels of VPNs and the system, `awdl0` and `llw0` of AirDrop and
//! Sidecar, bridges of VMs and Thunderbolt), and they come and go every
//! minute or two: each used to roam every session onto a fresh socket and
//! TURN allocation and drop signaling (Leo's NIGHTLY, 2026-11-22: "Mac
//! network changed" every 1-2 min on a wired Mac, each one dropping the
//! phone's link to no path and back to TURN).

// The judge runs only on macOS (the routing socket); its tests run everywhere.
#![cfg_attr(not(target_os = "macos"), allow(dead_code))]

use std::collections::{BTreeSet, HashMap};
use std::net::{IpAddr, SocketAddr};
use std::sync::OnceLock;
use std::time::Duration;
use tokio::sync::watch;

static CHANGES: OnceLock<watch::Sender<u64>> = OnceLock::new();

/// Coalesced wake/network events. Retaining a generation also interrupts a retry delay.
pub fn changes() -> watch::Receiver<u64> {
    CHANGES.get_or_init(|| watch::channel(0).0).subscribe()
}

/// Called by the app on wake and by the routing socket's watch after a
/// change it judged relevant ([`resets`]).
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
        for (session, timeline) in cmux_mobile_link::dial::wireguard::network_changed().await {
            tracing::info!(session, timings = %timeline.summary(), "roamed");
        }
    }
}

/// How long a burst of routing messages may last before the change is
/// judged (an interface coming up adds and removes several addresses).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
const SETTLE: Duration = Duration::from_millis(400);

/// What the judge reads of this Mac: every interface address, the primary
/// (default-route) address, and the local addresses the live sessions'
/// plain UDP leaves from.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct View {
    pub networks: Vec<Network>,
    pub primary: Option<IpAddr>,
    pub sources: Vec<IpAddr>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Network {
    pub interface: String,
    pub address: IpAddr,
    pub prefix: u8,
}

impl View {
    /// This Mac now.
    pub fn now() -> Self {
        let networks = cmux_transport::local_networks()
            .into_iter()
            .map(|net| Network { interface: net.interface, address: net.address, prefix: net.prefix })
            .collect();
        let destinations: Vec<SocketAddr> = cmux_mobile_link::dial::wireguard::route_destinations();
        Self {
            networks,
            primary: cmux_mobile_link::dial::wireguard::primary_local_ip(),
            sources: destinations.iter().filter_map(|to| source_toward(*to)).collect(),
        }
    }

    fn interface_of(&self, ip: IpAddr) -> Option<&str> {
        self.networks.iter().find(|net| net.address == ip).map(|net| net.interface.as_str())
    }

    fn addresses_of(&self, interface: &str) -> BTreeSet<IpAddr> {
        self.networks.iter().filter(|net| net.interface == interface).map(|net| net.address).collect()
    }

    /// The interfaces a session is on: the primary one (signaling, TURN,
    /// every routed path) and the ones the sessions' plain UDP leaves from,
    /// as the OS routes it. A second interface on the same subnet (Leo's Mac:
    /// Ethernet en7 and Wi-Fi en0 both on 172.20.21.0/24) carries nothing
    /// while the routing table sends from the first, so it is not in use.
    fn in_use(&self) -> BTreeSet<String> {
        self.primary
            .iter()
            .chain(&self.sources)
            .filter_map(|ip| self.interface_of(*ip))
            .map(str::to_owned)
            .collect()
    }
}

/// The local address the OS sends from toward `to` (a connected UDP socket;
/// no packet is sent).
fn source_toward(to: SocketAddr) -> Option<IpAddr> {
    let bind = if to.is_ipv4() { "0.0.0.0:0" } else { "[::]:0" };
    let probe = std::net::UdpSocket::bind(bind).ok()?;
    probe.connect(to).ok()?;
    probe.local_addr().ok().map(|addr| addr.ip()).filter(|ip| !ip.is_unspecified())
}

/// Whether a settled burst of routing messages resets the sessions (a roam
/// onto a new socket and TURN allocation, a new signaling socket), and why.
/// `links` names the interfaces whose link (up and running) flipped in the
/// burst. A change on interfaces no session uses resets nothing.
pub(crate) fn resets(before: &View, after: &View, links: &BTreeSet<String>) -> Option<String> {
    if before.primary != after.primary {
        return Some(format!("primary address {:?} -> {:?}", before.primary, after.primary));
    }
    let used: BTreeSet<String> = before.in_use().union(&after.in_use()).cloned().collect();
    if used.is_empty() {
        // No route anywhere (no primary address either way): nothing to keep.
        return (before.networks != after.networks).then(|| "no interface in use".to_owned());
    }
    for interface in &used {
        if before.addresses_of(interface) != after.addresses_of(interface) {
            return Some(format!("addresses of {interface} changed"));
        }
        if links.contains(interface) {
            return Some(format!("link of {interface} changed"));
        }
    }
    None
}

/// What a burst changed, for the log: the primary (default-route) address
/// if it moved, each interface whose addresses changed (before -> after),
/// and each whose link flipped.
pub(crate) fn what_changed(before: &View, after: &View, links: &BTreeSet<String>) -> Vec<String> {
    let mut out = Vec::new();
    if before.primary != after.primary {
        out.push(format!("primary {} -> {}", show(before.primary), show(after.primary)));
    }
    let names: BTreeSet<&str> =
        before.networks.iter().chain(&after.networks).map(|net| net.interface.as_str()).collect();
    for name in names {
        let (was, is) = (before.addresses_of(name), after.addresses_of(name));
        if was != is {
            out.push(format!("{name} {} -> {}", list(&was), list(&is)));
        }
    }
    out.extend(links.iter().map(|name| format!("{name} link flipped")));
    out
}

fn show(ip: Option<IpAddr>) -> String {
    ip.map_or_else(|| "none".to_owned(), |ip| ip.to_string())
}

fn list(ips: &BTreeSet<IpAddr>) -> String {
    if ips.is_empty() {
        return "none".to_owned();
    }
    ips.iter().map(IpAddr::to_string).collect::<Vec<_>>().join(",")
}

/// Link state per interface index, from `RTM_IFINFO` messages: which ones
/// flipped up or down.
#[derive(Debug, Default)]
pub(crate) struct Links {
    flags: HashMap<u16, i32>,
}

/// `IFF_UP | IFF_RUNNING`: the bits that say a link carries traffic.
const LINK_BITS: i32 = 0x1 | 0x40;

impl Links {
    /// Record an `RTM_IFINFO` message; the interface index whose link flipped.
    pub fn record(&mut self, message: &[u8]) -> Option<u16> {
        let (index, flags) = ifinfo(message)?;
        let bits = flags & LINK_BITS;
        let old = self.flags.insert(index, bits);
        old.is_some_and(|old| old != bits).then_some(index)
    }
}

/// `if_msghdr`: msglen (2), version (1), type (1), addrs (4), flags (4),
/// index (2).
fn ifinfo(message: &[u8]) -> Option<(u16, i32)> {
    const RTM_IFINFO: u8 = 0xe;
    if message.len() < 14 || message[3] != RTM_IFINFO {
        return None;
    }
    let flags = i32::from_ne_bytes(message[8..12].try_into().ok()?);
    let index = u16::from_ne_bytes(message[12..14].try_into().ok()?);
    Some((index, flags))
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
    let mut seen = View::now();
    let mut links = Links::default();
    loop {
        let mut flipped = BTreeSet::new();
        let mut note = |message: &[u8], flipped: &mut BTreeSet<String>| {
            if let Some(index) = links.record(message) {
                flipped.insert(interface_name(index).unwrap_or_else(|| format!("index {index}")));
            }
        };
        // Wait for a message about addresses or interfaces.
        loop {
            let len = read(&socket, &mut buffer).await?;
            if relevant(&buffer[..len]) {
                note(&buffer[..len], &mut flipped);
                break;
            }
        }
        // Let the burst settle, draining what else arrives meanwhile.
        let settle = tokio::time::sleep(SETTLE);
        tokio::pin!(settle);
        loop {
            let len = tokio::select! {
                () = &mut settle => break,
                read = read(&socket, &mut buffer) => read?,
            };
            note(&buffer[..len], &mut flipped);
        }
        let now = View::now();
        let what = what_changed(&seen, &now, &flipped);
        let in_use = now.in_use();
        match resets(&seen, &now, &flipped) {
            Some(why) => {
                tracing::info!(
                    why,
                    ?what,
                    ?in_use,
                    "the Mac's network changed; refreshing signaling and endpoints"
                );
                changed();
            }
            None => {
                tracing::info!(?what, ?in_use, "network change on interfaces no session uses; nothing reset")
            }
        }
        seen = now;
    }
}

#[cfg(target_os = "macos")]
fn interface_name(index: u16) -> Option<String> {
    let mut name = [0 as libc::c_char; libc::IF_NAMESIZE];
    // SAFETY: if_indextoname writes at most IF_NAMESIZE bytes, NUL included.
    let found = unsafe { libc::if_indextoname(u32::from(index), name.as_mut_ptr()) };
    if found.is_null() {
        return None;
    }
    // SAFETY: on success the buffer holds a NUL-terminated name.
    let name = unsafe { std::ffi::CStr::from_ptr(name.as_ptr()) };
    name.to_str().ok().map(str::to_owned)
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
#[path = "netwatch_tests.rs"]
mod tests;
