//! A web listener that can no longer receive is bound again (`serve_ws_gated`).
//!
//! Aziz's NIGHTLY, 2026-12-04: every GUI chat read "Reconnecting to Aziz's MacBook Pro…", prompts
//! went nowhere and new chats never started, through two NIGHTLY updates. The app's agent pane
//! logged `agent pane transport socket failed error=NSURLErrorDomain -1005` about 300 times in 30
//! minutes; the daemon logged nothing. Its listener `127.0.0.1:47811` accepted every connection
//! and closed it before reading a byte. `lsof -T fqs` showed that socket with `RCVBUF=0` and
//! state `0x120` (non-blocking, can't receive more), while the daemon's freshly bound listeners
//! read `RCVBUF=1048576` and `0x100`. Something outside acpmux had shut the receive side of the
//! listening socket. XNU copies a listener's state into each connection it accepts, so every
//! accepted socket was born unable to receive: its first read is EOF, `ws_peek::request` reads
//! that as a client that left (`Gone`), and the connection is dropped silently.
//!
//! The listener is one kernel socket that every take-over (`daemon/listener_handover.rs`),
//! restart exec (`daemon/handoff.rs`) and keeper (`daemon/listener_keeper.rs`) hands to the next
//! daemon, so a restart or an update served the same dead socket again: the outage outlived every
//! daemon. Now the accept loop checks its listener when it starts and after each accept; one that
//! can no longer receive is closed, with every copy this daemon keeps of it, and the same address
//! is bound again. Clients, the hub carrier and paired peers keep the address they know.

use std::net::SocketAddr;
#[cfg(unix)]
use std::os::fd::{AsRawFd, BorrowedFd};
use std::time::Duration;

/// Why the listening socket `fd` can no longer hand a connection a byte, or `None` while it can
/// (and whenever the kernel does not say).
///
/// - Linux: a receive-side shutdown stops a listening socket (`SO_ACCEPTCONN` reads 0).
/// - macOS: the listener keeps listening, but the shutdown releases its receive buffer
///   (`SO_RCVBUF` reads 0). No setting gives 0 (`setsockopt(SO_RCVBUF, 0)` is `EINVAL`), so 0 is
///   that shutdown and nothing else.
#[cfg(unix)]
pub(crate) fn receive_shut(fd: BorrowedFd<'_>) -> Option<&'static str> {
    #[cfg(target_os = "linux")]
    if int_option(fd, libc::SO_ACCEPTCONN) == Some(0) {
        return Some("it stopped listening (SO_ACCEPTCONN 0)");
    }
    if int_option(fd, libc::SO_RCVBUF) == Some(0) {
        return Some(
            "its receive side was shut (SO_RCVBUF 0): every connection it accepts reads EOF",
        );
    }
    None
}

/// [`receive_shut`] of the accept loop's listener; never on systems without the check.
pub(super) fn listener_receive_shut(listener: &tokio::net::TcpListener) -> Option<&'static str> {
    #[cfg(test)]
    if forced_dead(listener) {
        return Some("a test shut it");
    }
    #[cfg(unix)]
    {
        use std::os::fd::AsFd;
        receive_shut(listener.as_fd())
    }
    #[cfg(not(unix))]
    {
        let _ = listener;
        None
    }
}

/// One `SOL_SOCKET` integer option of `fd`; `None` when the kernel refuses to say.
#[cfg(unix)]
fn int_option(fd: BorrowedFd<'_>, name: libc::c_int) -> Option<libc::c_int> {
    let mut value: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
    // SAFETY: getsockopt writes at most `len` bytes into `value`, a c_int that lives for the
    // call, on a descriptor the caller borrows open for the call.
    let rc = unsafe {
        libc::getsockopt(
            fd.as_raw_fd(),
            libc::SOL_SOCKET,
            name,
            std::ptr::from_mut(&mut value).cast(),
            &mut len,
        )
    };
    (rc == 0).then_some(value)
}

/// The address the socket `fd` is bound to, to match a kept copy to the listener it copies.
#[cfg(unix)]
pub(crate) fn local_addr(fd: BorrowedFd<'_>) -> Option<SocketAddr> {
    // SAFETY: an all-zero sockaddr_storage is a valid value of that plain C struct.
    let mut storage: libc::sockaddr_storage = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::sockaddr_storage>() as libc::socklen_t;
    // SAFETY: getsockname writes at most `len` bytes into `storage`, which lives for the call, on
    // a descriptor the caller borrows open for the call.
    let rc = unsafe {
        libc::getsockname(fd.as_raw_fd(), std::ptr::from_mut(&mut storage).cast(), &mut len)
    };
    if rc != 0 {
        return None;
    }
    match libc::c_int::from(storage.ss_family) {
        libc::AF_INET => {
            // SAFETY: the kernel wrote a sockaddr_in (ss_family AF_INET) into the storage, which
            // is large enough and aligned for every sockaddr.
            let sin: libc::sockaddr_in =
                unsafe { std::ptr::read(std::ptr::from_ref(&storage).cast()) };
            let ip = std::net::Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
            Some(SocketAddr::new(ip.into(), u16::from_be(sin.sin_port)))
        }
        libc::AF_INET6 => {
            // SAFETY: as above, a sockaddr_in6 for AF_INET6.
            let sin6: libc::sockaddr_in6 =
                unsafe { std::ptr::read(std::ptr::from_ref(&storage).cast()) };
            let ip = std::net::Ipv6Addr::from(sin6.sin6_addr.s6_addr);
            Some(SocketAddr::new(ip.into(), u16::from_be(sin6.sin6_port)))
        }
        _ => None,
    }
}

/// The wait before bind attempt number `attempt` (0 first) of a replacement: a daemon that is
/// leaving may hold the dead socket a moment longer (a take-over's predecessor ends within its
/// shutdown budget), and its address is free once it closes.
pub(super) fn retry_delay(attempt: u32) -> Duration {
    Duration::from_millis(100u64.saturating_mul(1 << attempt.min(6))).min(Duration::from_secs(5))
}

/// Close every copy of the listener at `bound` this daemon keeps for a successor (the take-over's
/// offer, a restart exec's kept descriptor), so the kernel socket closes when the serving copy
/// does. `true` when there was one, so its replacement is offered and kept in its place.
#[cfg(unix)]
pub(super) fn forget_copies(bound: SocketAddr) -> bool {
    let offered = crate::daemon::listener_handover::replace_ws_copy(bound, None);
    let kept = crate::daemon::handoff::replace_ws_copy(bound, None);
    offered || kept
}

#[cfg(not(unix))]
pub(super) fn forget_copies(_bound: SocketAddr) -> bool {
    false
}

/// Offer and keep `listener` as the copies [`forget_copies`] closed.
#[cfg(unix)]
pub(super) fn keep_copies(bound: SocketAddr, listener: &tokio::net::TcpListener) {
    use std::os::fd::AsFd;
    crate::daemon::listener_handover::replace_ws_copy(bound, Some(listener.as_fd()));
    crate::daemon::handoff::replace_ws_copy(bound, Some(listener.as_fd()));
}

#[cfg(not(unix))]
pub(super) fn keep_copies(_bound: SocketAddr, _listener: &tokio::net::TcpListener) {}

/// Bind `bound` again in place of a listener that can no longer receive. A network address was
/// the person's opt-in when it was first bound (`bind_ws_with`), so it is allowed again here.
pub(super) async fn bind_again(bound: SocketAddr) -> anyhow::Result<tokio::net::TcpListener> {
    let allow_network = !crate::ws_auth::is_loopback(&bound);
    super::bind_ws_with(&bound.to_string(), allow_network).await
}

/// Close `dead`, which can no longer receive (`why`), with every copy kept of it, and bind its
/// address `bound` again, retrying with [`retry_delay`] until it binds. `None` when the daemon
/// stops first: there is no listener left to close.
pub(super) async fn replace(
    dead: tokio::net::TcpListener,
    bound: SocketAddr,
    why: &str,
    shutdown: &super::WsShutdown,
) -> Option<tokio::net::TcpListener> {
    tracing::error!(listener = %bound, "the web listener can no longer receive: {why}; binding it again");
    drop(dead);
    let had_copies = forget_copies(bound);
    let mut attempt = 0u32;
    loop {
        match bind_again(bound).await {
            Ok(fresh) => {
                if had_copies {
                    keep_copies(bound, &fresh);
                }
                tracing::info!(listener = %bound, attempts = attempt + 1, "the web listener is bound again");
                return Some(fresh);
            }
            Err(e) => {
                // Said on the first failure and every tenth after it: one line, not a flood.
                if attempt % 10 == 0 {
                    tracing::warn!(listener = %bound, attempt = attempt + 1, "binding the web listener again failed: {e:#}");
                }
                tokio::select! {
                    biased;
                    () = shutdown.requested() => return None,
                    () = shutdown.normal() => return None,
                    () = tokio::time::sleep(retry_delay(attempt)) => {}
                }
                attempt = attempt.saturating_add(1);
            }
        }
    }
}

/// Tests only: the addresses whose next check reads dead. A receive-side shutdown of a listener
/// is the kernel's to make on macOS (a process's own `shutdown` of a listener is refused there,
/// `ENOTCONN`), so the loop's replacement is driven through this on every system, and the real
/// check through `shutdown(2)` where the kernel takes it (Linux).
#[cfg(test)]
pub(super) static FORCE_DEAD: std::sync::Mutex<Vec<SocketAddr>> = std::sync::Mutex::new(Vec::new());

#[cfg(test)]
fn forced_dead(listener: &tokio::net::TcpListener) -> bool {
    let Ok(addr) = listener.local_addr() else { return false };
    let mut forced = FORCE_DEAD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(at) = forced.iter().position(|a| *a == addr) else { return false };
    forced.swap_remove(at);
    true
}
