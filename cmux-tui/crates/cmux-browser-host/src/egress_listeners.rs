//! Which processes listen on a loopback address (macOS), for the egress
//! service check (crate::egress_services), without spawning a process. Two
//! sources, each matched by address AND port (a listener counts only when
//! its address covers the target: the same address, or the wildcard of its
//! family; a dual-stack IPv6 wildcard covers IPv4 too):
//!
//! - libproc gives this user's LISTEN sockets with their holders
//!   (`proc_listpids` for the effective uid, `PROC_PIDLISTFDS`,
//!   `PROC_PIDFDSOCKETINFO`, `proc_pidpath`). A covering listener held by a
//!   cmux service, Chrome or another Chromium-based browser refuses, and so
//!   does one whose holder cannot be read.
//! - `net.inet.tcp.pcblist64` (sysctl) gives TCP sockets of every user. The
//!   kernel can filter it to the caller's own sockets (a sandboxed or
//!   app-launched process sees one record of many), so it only adds
//!   refusals: a covering listener of another user refuses (this host
//!   cannot inspect its process), and so does a covering listener of this
//!   user that libproc does not find.
//! - No covering listener: allowed before a dial (nobody listens, or only a
//!   listener the table hides; the dial fails by itself or connects), and
//!   refused after a connect (a listener exists that neither source showed).
//!
//! Any libproc error other than an exited process (`ESRCH`, `EBADF`) makes
//! the sweep unreadable, and the caller refuses (fail closed).
//!
//! The struct offsets are `offsetof` values from the SDK headers
//! (`netinet/tcp_var.h` `xtcpcb64`, `sys/proc_info.h` `socket_fdinfo`),
//! measured equal on macOS 26.5 and 27.0.1; a table of another layout is
//! unreadable, and a live test checks the offsets on the running OS.

use std::net::{IpAddr, SocketAddr};

// The pcblist64 reader lives in cmux-tcp-listeners (acpmux's port
// inventory reads the same table); the tests build records with its offsets.
pub(crate) use cmux_tcp_listeners::Listener;
#[cfg(target_os = "macos")]
pub(crate) use cmux_tcp_listeners::system_listeners;
#[allow(unused_imports)]
pub(crate) use cmux_tcp_listeners::{
    IN6P_IPV6_V6ONLY, INP_IPV4, INP_IPV6, TCPS_LISTEN, XINPGEN_SIZE, XT_FLAGS, XT_LADDR, XT_LPORT,
    XT_STATE, XT_UID, XT_VFLAG, XTCPCB64_SIZE, local_addr, parse_pcblist64, u32_at,
};

/// A LISTEN socket of this user and a process that holds it (`None`:
/// unreadable or not read yet); `family`: that process is Chromium-based.
/// `fill_holders` reads the holders of the listeners that matter.
#[derive(Clone, Debug)]
pub(crate) struct Held {
    pub(crate) listener: Listener,
    pub(crate) pid: i32,
    pub(crate) holder: Option<crate::egress_holders::Holder>,
    pub(crate) family: bool,
}

/// Whether a connection to `target` can reach `listener`.
pub(crate) fn covers(listener: &Listener, target: SocketAddr) -> bool {
    if listener.port != target.port() {
        return false;
    }
    match (listener.addr, target.ip()) {
        (a, b) if a == b => true,
        (IpAddr::V4(a), IpAddr::V4(_)) => a.is_unspecified(),
        (IpAddr::V6(a), IpAddr::V6(_)) => a.is_unspecified(),
        (IpAddr::V6(a), IpAddr::V4(_)) => a.is_unspecified() && listener.v4_too,
        _ => false,
    }
}

/// Why `target` is refused, or `None` (see the module docs). `table` comes
/// from pcblist64 (maybe filtered), `own` from libproc.
pub(crate) fn verdict(
    target: SocketAddr,
    table: &[Listener],
    own: &[Held],
    own_uid: u32,
    connected: bool,
) -> Option<String> {
    if let Some(other) = table.iter().find(|l| l.uid != own_uid && covers(l, target)) {
        return Some(format!(
            "loopback {target} is held by a process of uid {}, which this host cannot inspect",
            other.uid
        ));
    }
    // A covering listener of this user that libproc did not find: the
    // kernel may give it the connection, and its holder is unknown.
    let found =
        |l: &Listener| own.iter().any(|h| (h.listener.addr, h.listener.port) == (l.addr, l.port));
    if table.iter().any(|l| covers(l, target) && !found(l)) {
        return Some(format!("the process that listens on loopback {target} cannot be identified"));
    }
    let mine: Vec<&Held> = own.iter().filter(|h| covers(&h.listener, target)).collect();
    for held in &mine {
        let Some(holder) = &held.holder else {
            return Some(format!("the holder of loopback {target} cannot be read"));
        };
        if let Some(why) = crate::egress_holders::holder_refusal(holder, target.port(), held.family)
        {
            return Some(why);
        }
    }
    (mine.is_empty() && connected)
        .then(|| format!("loopback {target} is held by a socket this host cannot see"))
}

/// This user's LISTEN sockets and their holders (libproc, through
/// cmux-tcp-listeners); `None` when the sweep cannot be read.
#[cfg(target_os = "macos")]
pub(crate) fn system_own_listeners(uid: u32) -> Option<Vec<Held>> {
    Some(
        cmux_tcp_listeners::own_listeners(uid)?
            .into_iter()
            .map(|own| Held { listener: own.listener, pid: own.pid, holder: None, family: false })
            .collect(),
    )
}

/// Reads the holders of the listeners that cover `target` (arguments,
/// environment and bundle cost a sysctl and a few stats each, so only
/// these).
#[cfg(target_os = "macos")]
pub(crate) fn fill_holders(own: &mut [Held], target: SocketAddr) {
    for held in own.iter_mut().filter(|h| covers(&h.listener, target)) {
        held.holder = crate::egress_holders::system_holder(held.pid);
        held.family = held
            .holder
            .as_ref()
            .is_some_and(|h| crate::egress_holders::bundle_is_chromium_family(&h.path));
    }
}

#[cfg(test)]
#[path = "egress_listeners_tests.rs"]
mod tests;
