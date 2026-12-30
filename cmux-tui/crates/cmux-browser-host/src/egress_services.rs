//! Which loopback ports belong to cmux's own services (crate::egress_scope):
//! an isolated machine's browsers may reach its loopback dev servers, never
//! the daemon, acpmux, this host's listener or another cmux service.
//!
//! cmux service ports are mostly chosen at run time (the daemon's WebSocket
//! control port, acpmux's web port, the egress listener), so a fixed port
//! list would go stale. The check asks the kernel instead (Linux): the
//! listening sockets on the port (`/proc/net/tcp`, `/proc/net/tcp6`), the
//! processes that hold them (`/proc/<pid>/fd`), and their executables
//! (`/proc/<pid>/exe`); on macOS the kernel socket table and libproc
//! (crate::egress_listeners). A port held by
//! a cmux executable is refused; a port
//! whose holder cannot be read is refused too (fail closed); a port nobody
//! listens on is allowed (the dial fails by itself).

use std::net::SocketAddr;
use std::sync::Arc;

/// Why a loopback address is a cmux service's (`Some`), or `None`.
pub type ServiceCheck = Arc<dyn Fn(SocketAddr) -> Option<String> + Send + Sync>;

/// The DevTools probe (crate::egress_devtools), on a connected peer only
/// (a pre-dial probe would take a one-shot server's single request, an
/// OAuth callback for one) and only for node, bun and deno holders.
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn probe(
    addr: SocketAddr,
    connected: bool,
    holders: &[crate::egress_holders::Holder],
) -> Option<String> {
    if !connected || !crate::egress_devtools::wants_probe(holders) {
        return None;
    }
    let pids: Vec<i32> = holders.iter().map(|holder| holder.pid).collect();
    crate::egress_devtools::refusal(addr, &pids)
}

/// Whether an address belongs to this machine (one of its interfaces).
pub type OwnAddresses = Arc<dyn Fn(std::net::IpAddr) -> bool + Send + Sync>;

/// This machine's interface addresses, read per check (`getifaddrs`, no
/// process spawn) so a new interface counts at once. When the list cannot be
/// read, every address counts as this machine's: the service check runs,
/// which refuses what it cannot see (fail closed).
pub fn system_own_addresses() -> OwnAddresses {
    Arc::new(|ip| interface_addresses().is_none_or(|ips| ips.contains(&ip)))
}

/// The addresses of this machine's interfaces (IPv4-mapped IPv6 as IPv4);
/// `None` when they cannot be read.
#[cfg(unix)]
fn interface_addresses() -> Option<Vec<std::net::IpAddr>> {
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: `list` is a valid out pointer; freed below.
    if unsafe { libc::getifaddrs(&mut list) } != 0 {
        return None;
    }
    let mut out = Vec::new();
    let mut at = list;
    while !at.is_null() {
        // SAFETY: a non-null node of the list getifaddrs returned.
        let entry = unsafe { &*at };
        at = entry.ifa_next;
        if entry.ifa_addr.is_null() {
            continue;
        }
        // SAFETY: ifa_addr is non-null and points to a sockaddr whose family
        // tells its real type.
        let family = i32::from(unsafe { (*entry.ifa_addr).sa_family });
        if family == libc::AF_INET {
            // SAFETY: an AF_INET address is a sockaddr_in.
            let sin = unsafe { &*entry.ifa_addr.cast::<libc::sockaddr_in>() };
            out.push(IpAddr::V4(Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr))));
        } else if family == libc::AF_INET6 {
            // SAFETY: an AF_INET6 address is a sockaddr_in6.
            let sin6 = unsafe { &*entry.ifa_addr.cast::<libc::sockaddr_in6>() };
            let v6 = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
            out.push(v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4));
        }
    }
    // SAFETY: the list getifaddrs returned, freed once.
    unsafe { libc::freeifaddrs(list) };
    Some(out)
}

#[cfg(not(unix))]
fn interface_addresses() -> Option<Vec<std::net::IpAddr>> {
    None
}

/// Executable names of cmux services. Anything named `cmux-*` counts too.
/// Chrome counts: cmux launches no Chrome with a DevTools port (cx-2u5k),
/// but an agent's own automation does (agent-browser, Playwright,
/// Puppeteer: `--remote-debugging-port`), and a page that reaches that port
/// could read or drive that browser. An agent's dev servers are never Chrome.
const SERVICE_NAMES: &[&str] = &[
    "cmux",
    "acpmux",
    "chatmux-relay",
    "chrome",
    "chromium",
    "chromium-browser",
    "chrome-headless-shell",
    "headless_shell",
    "msedge",
    "brave",
    "electron",
];

/// Whether an executable file name is a cmux service.
pub fn is_service_name(name: &str) -> bool {
    let name = name.strip_suffix(" (deleted)").unwrap_or(name);
    SERVICE_NAMES.contains(&name) || name.starts_with("cmux-") || name.starts_with("cmuxd")
}

/// This machine's check before a dial (a listener may not exist yet).
pub fn system_check() -> ServiceCheck {
    Arc::new(|addr| twice(|| service_refusal(addr, false)))
}

/// A refusal is checked once more on a fresh snapshot, and stands only if
/// that check refuses too: a process that starts, execs or exits while the
/// check reads it can read as an unidentified or unreadable holder (seen as
/// rare refusals of live test listeners under a busy test run). A real
/// refusal (a cmux service, a debugger port) refuses both times; the second
/// check is a full check, so this is no weaker than one.
fn twice(check: impl Fn() -> Option<String>) -> Option<String> {
    check().and_then(|_| check())
}

/// This machine's check of a connected peer: a listener exists, so one
/// this host cannot see refuses the port (fail closed).
pub fn system_connected_check() -> ServiceCheck {
    Arc::new(|addr| twice(|| service_refusal(addr, true)))
}

#[cfg(target_os = "linux")]
fn service_refusal(addr: SocketAddr, connected: bool) -> Option<String> {
    let port = addr.port();
    let Some(inodes) = listening_inodes(port) else {
        return Some(format!(
            "loopback port {port} cannot be checked: the kernel's socket tables are unreadable"
        ));
    };
    if inodes.is_empty() {
        // A connect proved a listener: one the tables do not show refuses.
        return connected
            .then(|| format!("loopback port {port} is held by a socket this host cannot see"));
    }
    let (held, holders) = holders(&inodes);
    for (holder, family) in holders.iter().flatten() {
        if let Some(why) = crate::egress_holders::holder_refusal(holder, port, *family) {
            return Some(why);
        }
    }
    if held < inodes.len() || holders.iter().any(Option::is_none) {
        return Some(format!(
            "the process that listens on loopback port {port} cannot be identified"
        ));
    }
    let holders: Vec<_> = holders.into_iter().flatten().map(|(holder, _)| holder).collect();
    probe(addr, connected, &holders)
}

/// App bundle executable names (macOS names them with spaces): cmux
/// (`cmux DEV <tag>`), Chrome, Chromium, other Chromium-based browsers and
/// Electron, and their helpers: any of them can serve a DevTools port.
pub(crate) fn is_app_service_name(name: &str) -> bool {
    name == "cmux"
        || name.starts_with("cmux ")
        || ["Google Chrome", "Chromium", "Microsoft Edge", "Brave Browser", "Electron"]
            .iter()
            .any(|prefix| name.starts_with(prefix))
}

/// macOS: the listeners that cover the target address come from the kernel's
/// socket table, their holders from libproc, with no process spawn
/// (crate::egress_listeners).
#[cfg(target_os = "macos")]
fn service_refusal(addr: SocketAddr, connected: bool) -> Option<String> {
    use crate::egress_listeners::{fill_holders, system_listeners, system_own_listeners, verdict};
    // SAFETY: geteuid has no preconditions.
    let own_uid = unsafe { libc::geteuid() };
    let (Some(table), Some(mut own)) = (system_listeners(), system_own_listeners(own_uid)) else {
        return Some(format!(
            "loopback {addr} cannot be checked: the socket tables are unreadable"
        ));
    };
    fill_holders(&mut own, addr);
    if let Some(why) = verdict(addr, &table, &own, own_uid, connected) {
        return Some(why);
    }
    let holders: Vec<_> = own
        .into_iter()
        .filter(|held| crate::egress_listeners::covers(&held.listener, addr))
        .filter_map(|held| {
            held.holder.map(|holder| crate::egress_holders::Holder { pid: held.pid, ..holder })
        })
        .collect();
    probe(addr, connected, &holders)
}

#[cfg(target_os = "macos")]
pub(crate) fn executable_path(pid: i32) -> Option<String> {
    let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let size = buffer.len() as u32;
    // SAFETY: the buffer is writable for its whole length, which is passed.
    let written = unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), size) };
    if written <= 0 {
        return None;
    }
    buffer.truncate(written as usize);
    String::from_utf8(buffer).ok()
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn service_refusal(addr: SocketAddr, _connected: bool) -> Option<String> {
    let port = addr.port();
    // The holder cannot be read here, so the port is refused (fail closed).
    Some(format!("loopback port {port} cannot be checked on this system"))
}

/// The inodes of TCP sockets in LISTEN on `port` (any address); `None`
/// when neither table can be read (the caller refuses: fail closed).
#[cfg(target_os = "linux")]
fn listening_inodes(port: u16) -> Option<Vec<u64>> {
    let mut inodes = Vec::new();
    let mut read = false;
    for table in ["/proc/net/tcp", "/proc/net/tcp6"] {
        let Ok(text) = std::fs::read_to_string(table) else { continue };
        read = true;
        inodes.extend(parse_listening(&text, port));
    }
    inodes.sort_unstable();
    inodes.dedup();
    read.then_some(inodes)
}

/// `/proc/net/tcp{,6}` rows in LISTEN (`0A`) whose local port is `port`.
pub fn parse_listening(table: &str, port: u16) -> Vec<u64> {
    table
        .lines()
        .skip(1)
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let local = fields.nth(1)?;
            let local_port = u16::from_str_radix(local.rsplit(':').next()?, 16).ok()?;
            if local_port != port || fields.nth(1)? != "0A" {
                return None;
            }
            fields.nth(5)?.parse().ok()
        })
        .collect()
}

/// The holders of `inodes`: how many of the inodes some readable process
/// holds, and each holder (`None`: unreadable).
#[cfg(target_os = "linux")]
fn holders(inodes: &[u64]) -> (usize, Vec<Option<(crate::egress_holders::Holder, bool)>>) {
    let wanted: Vec<String> = inodes.iter().map(|inode| format!("socket:[{inode}]")).collect();
    let mut held = vec![false; wanted.len()];
    let mut exes = Vec::new();
    let Ok(procs) = std::fs::read_dir("/proc") else { return (0, exes) };
    for entry in procs.flatten() {
        let pid = entry.file_name();
        let Some(pid) = pid.to_str().filter(|p| p.bytes().all(|b| b.is_ascii_digit())) else {
            continue;
        };
        let Ok(fds) = std::fs::read_dir(format!("/proc/{pid}/fd")) else { continue };
        let mut holds = false;
        for fd in fds.flatten() {
            let Ok(link) = std::fs::read_link(fd.path()) else { continue };
            if let Some(at) = wanted.iter().position(|w| link.as_os_str() == w.as_str()) {
                if let Some(slot) = held.get_mut(at) {
                    *slot = true;
                }
                holds = true;
            }
        }
        if holds {
            // The executable path is in the process's mount namespace
            // (snap, Flatpak): look beside it through its root.
            exes.push(crate::egress_holders::system_holder(pid).map(|holder| {
                let seen = format!("/proc/{pid}/root{}", holder.path);
                let family = crate::egress_holders::dir_is_chromium_family(&seen)
                    || crate::egress_holders::dir_is_chromium_family(&holder.path);
                (holder, family)
            }));
        }
    }
    (held.iter().filter(|h| **h).count(), exes)
}

#[cfg(test)]
#[path = "egress_services_tests.rs"]
mod tests;
