use super::*;

#[cfg(any(target_os = "linux", target_os = "android", target_os = "macos"))]
#[tokio::test]
async fn fresh_dials_never_go_to_a_retained_copy_and_the_old_queue_is_served() {
    use std::os::unix::fs::PermissionsExt;
    let dir = cmux_unix_socket::short_test_dir("lhn");
    let path = dir.path().join("acpmux.sock");
    let retained = UnixListener::bind(&path).unwrap();
    let handed = retained.try_clone().unwrap();
    let mut queued = UnixStream::connect(&path).unwrap();
    std::io::Write::write_all(&mut queued, b"Q").unwrap();
    let (new, pending) = activate(&path, None, Some(handed)).await.unwrap();
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let mut fresh = UnixStream::connect(&path).unwrap();
    std::io::Write::write_all(&mut fresh, b"F").unwrap();
    let mut drained = Vec::new();
    drain(pending.unwrap(), |s| drained.push(s));
    assert_eq!(drained.len(), 1);
    assert_eq!(retained.accept().unwrap_err().kind(), io::ErrorKind::WouldBlock);
    let mut byte = [0u8];
    let mut old = drained.pop().unwrap().into_std().unwrap();
    std::io::Read::read_exact(&mut old, &mut byte).unwrap();
    assert_eq!(&byte, b"Q");
    let (mut current, _) = new.into_std().unwrap().accept().unwrap();
    std::io::Read::read_exact(&mut current, &mut byte).unwrap();
    assert_eq!(&byte, b"F");
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test]
async fn a_full_queue_is_served_before_the_ownership_probe() {
    let dir = cmux_unix_socket::short_test_dir("lhf");
    let path = dir.path().join("s.sock");
    let socket = tokio::net::UnixSocket::new_stream().unwrap();
    socket.bind(&path).unwrap();
    let listener = socket.listen(1).unwrap().into_std().unwrap();
    let mut clients = Vec::new();
    for _ in 0..16 {
        let client = tokio::net::UnixSocket::new_stream().unwrap();
        match client.connect(&path).await {
            Ok(stream) => clients.push(stream),
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::ConnectionRefused
                ) =>
            {
                break;
            }
            Err(e) => panic!("filling listener backlog: {e}"),
        }
    }
    assert!(!clients.is_empty() && clients.len() < 16);
    let (_new, pending) = activate(&path, None, Some(listener)).await.unwrap();
    let mut drained = Vec::new();
    drain(pending.unwrap(), |s| drained.push(s));
    assert_eq!(drained.len(), clients.len());
}

#[tokio::test]
async fn a_path_too_long_to_stage_never_loses_the_handed_listener() {
    let dir = cmux_unix_socket::short_test_dir("lhp");
    let padding = cmux_unix_socket::MAX_PATH_BYTES - dir.path().as_os_str().len() - 3;
    let parent = dir.path().join("x".repeat(padding));
    std::fs::create_dir(&parent).unwrap();
    let path = parent.join("s");
    let handed = UnixListener::bind(&path).unwrap();
    let _queued = UnixStream::connect(&path).unwrap();
    let (listener, pending) = activate(&path, None, Some(handed)).await.unwrap();
    assert!(pending.is_none());
    let _fresh = UnixStream::connect(&path).unwrap();
    let listener = listener.into_std().unwrap();
    listener.accept().unwrap();
    listener.accept().unwrap();
}

#[cfg(any(target_os = "linux", target_os = "android", target_os = "macos"))]
#[tokio::test]
async fn a_handed_descriptor_cannot_replace_another_live_socket() {
    use std::io::Read;
    for staged in [false, true] {
        let dir = cmux_unix_socket::short_test_dir("lhr");
        let path = dir.path().join("b.sock");
        let old = if staged {
            // A keeper for socket A and a launch configured for B in the same folder.
            let stage = dir.path().join(".b123");
            std::fs::create_dir(&stage).unwrap();
            let old = UnixListener::bind(stage.join("s")).unwrap();
            std::fs::rename(stage.join("s"), dir.path().join("a.sock")).unwrap();
            old
        } else {
            // The same socket path was replaced before activation.
            let old = UnixListener::bind(&path).unwrap();
            std::fs::remove_file(&path).unwrap();
            old
        };
        let other = UnixListener::bind(&path).unwrap();
        other.set_nonblocking(true).unwrap();
        assert!(activate(&path, None, Some(old)).await.is_err());
        let mut fresh = UnixStream::connect(&path).unwrap();
        std::io::Write::write_all(&mut fresh, b"B").unwrap();
        let mut received = Vec::new();
        drop(fresh);
        while let Ok((mut stream, _)) = other.accept() {
            stream.read_to_end(&mut received).unwrap();
        }
        assert_eq!(received, b"B");
    }
}

thread_local! {
    /// The probe's answer is held back in this test's thread ([`super::late_for_test`]).
    pub(super) static LATE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// The word of the probe's connection comes too late, and the connection is in our queue: the
/// start serves the path, and keeps the client that waited.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test]
async fn a_late_probe_is_found_in_the_handed_queue() {
    LATE.set(true);
    let dir = cmux_unix_socket::short_test_dir("lhl");
    let path = dir.path().join("s.sock");
    let handed = UnixListener::bind(&path).unwrap();
    let _queued = UnixStream::connect(&path).unwrap();
    let (new, pending) = activate(&path, None, Some(handed)).await.unwrap();
    let mut drained = Vec::new();
    drain(pending.unwrap(), |s| drained.push(s));
    assert_eq!(drained.len(), 1);
    let _fresh = UnixStream::connect(&path).unwrap();
    new.into_std().unwrap().accept().unwrap();
}

/// The handed listener lives, but the path leads to a socket nobody serves, or to another
/// process's whose queue is full. macOS refuses both, as it does a full queue of our own. No
/// client could reach a daemon that stayed, and it would hold the lock.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test]
async fn a_start_never_stays_behind_a_path_that_leads_elsewhere() {
    for (dead, late) in [(true, false), (true, true), (false, false), (false, true)] {
        LATE.set(late);
        let dir = cmux_unix_socket::short_test_dir("lhd");
        let path = dir.path().join("s.sock");
        let handed = UnixListener::bind(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        let other = tokio::net::UnixSocket::new_stream().unwrap();
        other.bind(&path).unwrap();
        let other = other.listen(1).unwrap();
        let mut clients = Vec::new();
        let other = if dead {
            drop(other);
            None
        } else {
            for _ in 0..16 {
                match tokio::net::UnixSocket::new_stream().unwrap().connect(&path).await {
                    Ok(stream) => clients.push(stream),
                    Err(_) => break,
                }
            }
            assert!(!clients.is_empty() && clients.len() < 16);
            Some(other)
        };
        assert!(path.exists());
        let started = std::time::Instant::now();
        assert!(activate(&path, None, Some(handed)).await.is_err(), "dead {dead}, late {late}");
        // Refused at once, on every system: no limit has to pass.
        assert!(started.elapsed() < SIDE_WITHIN, "dead {dead}, late {late}");
        drop(other);
    }
}

#[cfg(any(target_os = "linux", target_os = "android", target_os = "macos"))]
#[tokio::test]
async fn a_replaced_socket_path_is_never_overwritten_by_a_handover() {
    let dir = cmux_unix_socket::short_test_dir("lhg");
    let path = dir.path().join("acpmux.sock");
    let handed = UnixListener::bind(&path).unwrap();
    std::fs::remove_file(&path).unwrap();
    std::fs::write(&path, b"new file").unwrap();
    assert!(activate(&path, None, Some(handed)).await.is_err());
    assert_eq!(std::fs::read(&path).unwrap(), b"new file");
}

/// One process stands in for both daemons: the listeners it offers come back through the side
/// socket as the same sockets (a connect to the original path is accepted by the copy).
#[test]
fn listeners_go_through_the_side_socket() {
    let dir = cmux_unix_socket::short_test_dir("lho");
    let home = dir.path().to_path_buf();
    let sock = home.join("a.sock");
    let unix = UnixListener::bind(&sock).unwrap();
    let tcp = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = tcp.local_addr().unwrap();
    offer(unix.as_fd(), Some(tcp.as_fd()));
    // `hand` sets process-wide marks; a failed assert below must not leave them for other tests.
    struct Reset;
    impl Drop for Reset {
        fn drop(&mut self) {
            HANDED_TO.store(0, Ordering::SeqCst);
            SUCCESSOR.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
            RECEIVED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
        }
    }
    let _reset = Reset;
    let side = Side::open(&home).unwrap();
    let path = side.path().to_path_buf();
    assert!(hand(&home, &home.join("elsewhere.sock"), std::process::id(), false).is_err());
    // As every take-over start asks: the connections too, so the sender's end stays open while
    // this side reads it (macOS reads the peer pid only then).
    let sent = hand(&home, &path, std::process::id(), true).unwrap();
    // The lib tests share one process: a gateway or egress test running beside this one may have
    // offered its listener too, and `hand` sends it after these two.
    assert_eq!(sent[..2], ["unix", "ws"], "{sent:?}");
    let kinds: Vec<String> = sent.iter().map(|k| (*k).to_owned()).collect();
    side.receive(&kinds, Some(std::process::id()));
    assert!(!path.exists(), "the side socket is removed once used");
    let got = take_received();
    drop((unix, tcp));
    let got_unix = got.unix.unwrap();
    assert!(serves_path(&got_unix, &sock));
    let _c = UnixStream::connect(&sock).unwrap();
    got_unix.accept().unwrap();
    let _t = std::net::TcpStream::connect(port).unwrap();
    got.ws.unwrap().accept().unwrap();
}

/// update_handoff: a listener bound at `server/unix_bind.rs`'s staged name and moved into place
/// serves the socket it was moved to; a listener elsewhere does not.
#[test]
fn update_handoff_a_staged_listener_serves_its_socket() {
    let dir = cmux_unix_socket::short_test_dir("lhs");
    let home = dir.path().to_path_buf();
    let sock = home.join("acpmux.sock");
    let stage = home.join(".b1f0");
    std::fs::create_dir(&stage).unwrap();
    let staged = UnixListener::bind(stage.join("s")).unwrap();
    std::fs::rename(stage.join("s"), &sock).unwrap();
    assert!(serves_path(&staged, &sock));
    let other = UnixListener::bind(home.join("other.sock")).unwrap();
    assert!(!serves_path(&other, &sock));
    let odd = home.join(".bzz");
    std::fs::create_dir(&odd).unwrap();
    let odd_listener = UnixListener::bind(odd.join("s")).unwrap();
    assert!(!serves_path(&odd_listener, &sock));
}

/// The daemon binds its socket at a staging name and renames it into place
/// (`server::bind_unix`), and the kernel keeps the staging name: a handed listener bound that way
/// still serves the socket. Comparing only the bound name refused every one, and the start that
/// took over died binding again.
#[tokio::test]
async fn a_listener_bound_at_a_staging_name_serves_its_socket() {
    let dir = cmux_unix_socket::short_test_dir("lhs");
    let sock = dir.path().join("a.sock");
    let listener = crate::server::bind_unix(&sock).await.unwrap();
    let std_listener = listener.into_std().unwrap();
    let bound = std_listener.local_addr().unwrap().as_pathname().map(Path::to_path_buf).unwrap();
    assert_ne!(bound, sock, "bound at its staging name: {}", bound.display());
    assert!(serves_path(&std_listener, &sock));
    assert!(!serves_path(&std_listener, &dir.path().join("b").join("a.sock")));
    assert!(!staged_for(Path::new("/x/.bzz/s"), Path::new("/x/a.sock")));
    assert!(!staged_for(Path::new("/x/.b12/t"), Path::new("/x/a.sock")));
    assert!(staged_for(Path::new("/x/.b1f2/s"), Path::new("/x/a.sock")));
}
