#![cfg(acpmux_tests_server)]
//! A web listener that can no longer receive is bound again at the same address
//! (`ws_listener_health.rs`; Aziz's NIGHTLY, 2026-12-04: `127.0.0.1:47811` accepted every chat
//! pane's connection and closed it unread, through two daemon restarts).

use super::ws_listener_health::{FORCE_DEAD, listener_receive_shut, retry_delay};
use super::{WsAuth, bind_ws, serve_ws_with};
use crate::config::{Config, StoreMode};
use std::io::{Read, Write};
use std::net::SocketAddr;
use std::time::{Duration, Instant};

const TOKEN: &str = "0123456789abcdef";

fn hub() -> std::sync::Arc<crate::hub::Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    crate::hub::Hub::new(config, store)
}

/// One plain HTTP request to `addr`: the status line's bytes, or what went wrong.
fn ask(addr: SocketAddr) -> Result<String, String> {
    let mut stream = std::net::TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|e| format!("connect: {e}"))?;
    stream.set_read_timeout(Some(Duration::from_secs(2))).map_err(|e| e.to_string())?;
    write!(stream, "GET / HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n")
        .map_err(|e| format!("write: {e}"))?;
    let mut head = [0u8; 12];
    let n = stream.read(&mut head).map_err(|e| format!("read: {e}"))?;
    if n == 0 {
        return Err("EOF before any byte (the dead listener's answer)".into());
    }
    Ok(String::from_utf8_lossy(&head[..n]).into_owned())
}

/// `ask` until it answers, within `within`: the last failure otherwise.
async fn answered_within(addr: SocketAddr, within: Duration) -> Result<String, String> {
    let until = Instant::now() + within;
    loop {
        let answer = tokio::task::spawn_blocking(move || ask(addr)).await.unwrap();
        match answer {
            Ok(head) => return Ok(head),
            Err(e) if Instant::now() >= until => return Err(e),
            Err(_) => tokio::time::sleep(Duration::from_millis(50)).await,
        }
    }
}

#[tokio::test]
async fn a_bound_listener_receives() {
    let listener = bind_ws("127.0.0.1:0").await.unwrap();
    assert_eq!(listener_receive_shut(&listener), None);
}

#[cfg(unix)]
#[tokio::test]
async fn local_addr_names_the_listener_a_copy_is_of() {
    use std::os::fd::AsFd;
    let listener = bind_ws("127.0.0.1:0").await.unwrap();
    let copy = listener.as_fd().try_clone_to_owned().unwrap();
    assert_eq!(super::ws_listener_local_addr(copy.as_fd()), Some(listener.local_addr().unwrap()));
}

/// The kernel's own state, read where a process may make it (Linux stops a listening socket on a
/// receive-side shutdown).
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_listener_shut_for_reading_reads_dead() {
    use std::os::fd::AsRawFd;
    let listener = bind_ws("127.0.0.1:0").await.unwrap();
    // SAFETY: shutdown on the listener's own descriptor, open for the call.
    assert_eq!(unsafe { libc::shutdown(listener.as_raw_fd(), libc::SHUT_RD) }, 0);
    assert!(listener_receive_shut(&listener).is_some());
}

/// The regression: a dead listener's address answers again, the same address, without a restart.
/// Before, the loop served the dead socket for the daemon's whole life, and handed it on.
#[tokio::test]
async fn a_dead_listener_is_bound_again_at_its_address() {
    let listener = bind_ws("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let serving = tokio::spawn(serve_ws_with(hub(), listener, TOKEN.into(), WsAuth::default()));
    let first = answered_within(addr, Duration::from_secs(10)).await;
    assert!(
        first.as_deref().is_ok_and(|h| h.starts_with("HTTP/1.1")),
        "serves at first: {first:?}"
    );

    // Its next check reads dead, as the daemon's real listener did.
    FORCE_DEAD.lock().unwrap().push(addr);
    // That dial is accepted by the dead listener, which the loop then replaces.
    let _ = tokio::task::spawn_blocking(move || ask(addr)).await.unwrap();
    let again = answered_within(addr, Duration::from_secs(10)).await;
    assert!(
        again.as_deref().is_ok_and(|h| h.starts_with("HTTP/1.1")),
        "the same address answers again: {again:?}"
    );
    assert!(!FORCE_DEAD.lock().unwrap().contains(&addr), "the check saw the dead listener");
    serving.abort();
}

/// The kernel's dead state end to end, where a process can make it: the listener stops, the loop
/// sees it at its next accept and binds the address again.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_listener_the_kernel_shut_is_bound_again() {
    use std::os::fd::AsRawFd;
    let listener = bind_ws("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let fd = listener.as_raw_fd();
    let serving = tokio::spawn(serve_ws_with(hub(), listener, TOKEN.into(), WsAuth::default()));
    let first = answered_within(addr, Duration::from_secs(10)).await;
    assert!(first.is_ok(), "serves at first: {first:?}");
    // SAFETY: the serving loop owns `fd` and keeps it open while it runs; shutdown changes only
    // the socket's state.
    assert_eq!(unsafe { libc::shutdown(fd, libc::SHUT_RD) }, 0);
    let again = answered_within(addr, Duration::from_secs(10)).await;
    assert!(
        again.as_deref().is_ok_and(|h| h.starts_with("HTTP/1.1")),
        "the same address answers again: {again:?}"
    );
    serving.abort();
}

#[test]
fn rebind_retries_back_off_to_five_seconds() {
    assert_eq!(retry_delay(0), Duration::from_millis(100));
    assert_eq!(retry_delay(3), Duration::from_millis(800));
    assert_eq!(retry_delay(40), Duration::from_secs(5));
}
