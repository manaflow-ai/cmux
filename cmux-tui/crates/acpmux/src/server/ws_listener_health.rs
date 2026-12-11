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
            // Scope and flow as the bound address carries them (`TcpListener::local_addr`), so
            // a link-local listener's copy matches it.
            Some(SocketAddr::V6(std::net::SocketAddrV6::new(
                ip,
                u16::from_be(sin6.sin6_port),
                sin6.sin6_flowinfo,
                sin6.sin6_scope_id,
            )))
        }
        _ => None,
    }
}

/// The wait before bind attempt number `attempt` (0 first) of a replacement: a daemon that is
/// leaving may hold the dead socket a moment longer (a take-over's predecessor ends within its
/// shutdown budget), and its address is free once it closes.
pub(super) fn retry_delay(attempt: u32) -> Duration {
    const STEPS_MS: [u64; 7] = [100, 200, 400, 800, 1_600, 3_200, 5_000];
    let step = usize::try_from(attempt).unwrap_or(usize::MAX).min(STEPS_MS.len().saturating_sub(1));
    Duration::from_millis(STEPS_MS.get(step).copied().unwrap_or(5_000))
}

/// Bind `bound` again now, with no await: `SO_REUSEADDR` as the first bind had it (tokio's
/// `TcpListener::bind`), so the dead listener's connections still in `TIME_WAIT` do not hold the
/// address. The address passed the listener rule (`bind_ws_with`) when it was first bound.
fn bind_now(bound: SocketAddr) -> std::io::Result<tokio::net::TcpListener> {
    let socket = match bound {
        SocketAddr::V4(_) => tokio::net::TcpSocket::new_v4()?,
        SocketAddr::V6(_) => tokio::net::TcpSocket::new_v6()?,
    };
    socket.set_reuseaddr(true)?;
    socket.bind(bound)?;
    socket.listen(1024)
}

/// One attempt: close `dead`'s kept copies, bind its address again and keep the new listener in
/// their place, under the take-over offer's lock (`listener_handover::replace_ws`).
#[cfg(unix)]
fn attempt(bound: SocketAddr, restore: bool) -> (std::io::Result<tokio::net::TcpListener>, bool) {
    crate::daemon::listener_handover::replace_ws(bound, restore, || bind_now(bound))
}

#[cfg(not(unix))]
fn attempt(bound: SocketAddr, _restore: bool) -> (std::io::Result<tokio::net::TcpListener>, bool) {
    (bind_now(bound), false)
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
    let mut had_copies = false;
    let mut tries = 0u32;
    loop {
        let (bound_again, closed) = attempt(bound, had_copies);
        had_copies |= closed;
        tries = tries.saturating_add(1);
        match bound_again {
            Ok(fresh) => {
                tracing::info!(listener = %bound, attempts = tries, "the web listener is bound again");
                return Some(fresh);
            }
            Err(e) => {
                // Said on the first failure and every tenth after it: one line, not a flood.
                if tries % 10 == 1 {
                    tracing::warn!(listener = %bound, attempt = tries, "binding the web listener again failed: {e}");
                }
                tokio::select! {
                    biased;
                    () = shutdown.requested() => return None,
                    () = shutdown.normal() => return None,
                    () = tokio::time::sleep(retry_delay(tries.saturating_sub(1))) => {}
                }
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
