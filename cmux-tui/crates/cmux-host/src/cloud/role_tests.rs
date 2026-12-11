//! The Linux worker's poll loop, driven for real under a temporary root.

use std::io::Write;
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::{Backoff, Worker, bind_retry_after_resume, bind_retry_wait};
use crate::cloud::wire::{AGENT_SOCKET, DAEMON_INFO_FILE, DESKTOP_CAPABILITY, DESKTOP_SOCKET_UNIT};
use crate::config::Paths;

#[test]
fn vm_receiver_client_socket_discards_reply_after_its_write_deadline() {
    use std::io::Read;
    let root = tempfile::tempdir().unwrap();
    let (_control, theirs) = UnixStream::pair().unwrap();
    let mut worker = Worker::new(
        Paths::new(root.path()),
        "vm-1".into(),
        None,
        theirs,
        Arc::default(),
        Arc::default(),
    )
    .unwrap();
    let (mut caller, stream) = UnixStream::pair().unwrap();
    stream.set_nonblocking(true).unwrap();
    caller.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    worker.clients.push(super::Client {
        stream,
        buf: Vec::new(),
        output: b"stale authority must not arrive\n".to_vec(),
        sent: 0,
        eof: false,
        write_deadline: Some(0),
    });
    assert!(!worker.read_clients(&[0]));
    assert!(worker.clients.is_empty());
    let mut bytes = Vec::new();
    caller.read_to_end(&mut bytes).unwrap();
    assert!(bytes.is_empty());
}

/// dev-e2e on sh-584ab926a57d (2026-10-08): the first client of the agent
/// socket killed the worker (`index out of bounds` in the poll loop: a client
/// accepted in this pass was read with the revents of the previous pass), so
/// no report followed the first one. The worker must take clients, read
/// their lines, and still stop cleanly.
#[test]
fn agent_socket_clients_never_stop_the_worker() {
    let root = tempfile::tempdir().unwrap();
    let paths = Paths::new(root.path());
    let (ours, theirs) = UnixStream::pair().unwrap();
    let worker_paths = paths.clone();
    let thread = std::thread::spawn(move || {
        let mut worker = Worker::new(
            worker_paths,
            "vm-1".to_owned(),
            None,
            theirs,
            Arc::default(),
            Arc::default(),
        )?;
        worker.run()
    });
    let socket = paths.at(AGENT_SOCKET);
    let deadline = Instant::now() + Duration::from_secs(10);
    while !socket.exists() {
        assert!(Instant::now() < deadline, "the agent socket never appeared");
        std::thread::sleep(Duration::from_millis(10));
    }
    for _ in 0..3 {
        let mut client = UnixStream::connect(&socket).unwrap();
        client.write_all(b"{\"activity\": {\"active_sessions\": 1}}\n").unwrap();
        drop(client);
        std::thread::sleep(Duration::from_millis(50));
    }
    let mut control = ours;
    control.write_all(b"stop\n").unwrap();
    let result = thread.join();
    assert!(result.is_ok(), "the worker thread panicked");
    result.unwrap().unwrap();
}

/// A `github_token` or `handoff_report` line is answered on its own connection; an unbound
/// machine and a malformed ask are refusals, and the worker keeps going.
#[test]
fn github_token_asks_get_one_reply_line() {
    use std::io::{BufRead, BufReader};
    let root = tempfile::tempdir().unwrap();
    let paths = Paths::new(root.path());
    let (ours, theirs) = UnixStream::pair().unwrap();
    let worker_paths = paths.clone();
    let thread = std::thread::spawn(move || {
        let mut worker = Worker::new(
            worker_paths,
            "vm-1".to_owned(),
            None,
            theirs,
            Arc::default(),
            Arc::default(),
        )?;
        worker.run()
    });
    let socket = paths.at(AGENT_SOCKET);
    let deadline = Instant::now() + Duration::from_secs(10);
    while !socket.exists() {
        assert!(Instant::now() < deadline, "the agent socket never appeared");
        std::thread::sleep(Duration::from_millis(10));
    }
    let ask = |line: &str| -> serde_json::Value {
        let mut client = UnixStream::connect(&socket).unwrap();
        client.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        client.write_all(line.as_bytes()).unwrap();
        let mut reply = String::new();
        BufReader::new(client).read_line(&mut reply).unwrap();
        serde_json::from_str(&reply).unwrap()
    };
    let unbound =
        ask("{\"github_token\": {\"repo\": \"o/r\", \"permissions\": {\"contents\": \"read\"}}}\n");
    assert_eq!(unbound["ok"], false);
    assert_eq!(unbound["error"]["code"], "vm.unbound");
    let invalid = ask(
        "{\"github_token\": {\"repo\": \"no-slash\", \"permissions\": {\"contents\": \"read\"}}}\n",
    );
    assert_eq!(invalid["error"]["code"], "request.invalid");
    let mut control = ours;
    control.write_all(b"stop\n").unwrap();
    let result = thread.join();
    assert!(result.is_ok(), "the worker thread panicked");
    result.unwrap().unwrap();
}

/// Every client of the agent socket is answered, however many hold it open (the old cap
/// answered the 17th "busy").
#[test]
fn every_agent_socket_client_is_answered_past_the_old_cap() {
    use std::io::{BufRead, BufReader};
    let root = tempfile::tempdir().unwrap();
    let paths = Paths::new(root.path());
    let (ours, theirs) = UnixStream::pair().unwrap();
    let worker_paths = paths.clone();
    let thread = std::thread::spawn(move || {
        let mut worker = Worker::new(
            worker_paths,
            "vm-1".to_owned(),
            None,
            theirs,
            Arc::default(),
            Arc::default(),
        )?;
        worker.run()
    });
    let socket = paths.at(AGENT_SOCKET);
    let deadline = Instant::now() + Duration::from_secs(10);
    while !socket.exists() {
        assert!(Instant::now() < deadline, "the agent socket never appeared");
        std::thread::sleep(Duration::from_millis(10));
    }
    let held: Vec<UnixStream> = (0..40).map(|_| UnixStream::connect(&socket).unwrap()).collect();
    std::thread::sleep(Duration::from_millis(100));
    for mut client in held {
        client.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        client
            .write_all(b"{\"github_token\": {\"repo\": \"o/r\", \"permissions\": {\"contents\": \"read\"}}}\n")
            .unwrap();
        let mut reply = String::new();
        BufReader::new(client).read_line(&mut reply).unwrap();
        let reply: serde_json::Value = serde_json::from_str(&reply).unwrap();
        assert_eq!(reply["error"]["code"], "vm.unbound", "{reply}");
    }
    let mut control = ours;
    control.write_all(b"stop\n").unwrap();
    let result = thread.join();
    assert!(result.is_ok(), "the worker thread panicked");
    result.unwrap().unwrap();
}

/// A fake daemon socket that answers `identify` with `reply` (one write per item,
/// `gap` apart), then holds the connection open for `hold`.
fn fake_daemon(
    replies: Vec<Vec<u8>>,
    gap: Duration,
    hold: Duration,
) -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("daemon.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    std::thread::spawn(move || {
        let Ok((mut stream, _)) = listener.accept() else { return };
        for reply in replies {
            if stream.write_all(&reply).is_err() {
                return;
            }
            std::thread::sleep(gap);
        }
        std::thread::sleep(hold);
    });
    (dir, socket)
}

/// HQ#5351 item 3: a byte every 100 ms beat the per-read timeout forever, so
/// the poll thread never got its answer. The whole identify keeps one deadline.
#[test]
fn identify_from_a_daemon_that_drips_bytes_ends_at_its_deadline() {
    let (_dir, socket) =
        fake_daemon(vec![b"{".to_vec(); 100], Duration::from_millis(100), Duration::ZERO);
    let (tx, rx) = std::sync::mpsc::channel();
    let started = Instant::now();
    std::thread::spawn(move || {
        let _ = tx.send(super::query_identify(&socket, Duration::from_millis(300)).is_err());
    });
    let refused = rx.recv_timeout(Duration::from_secs(3)).expect("identify outlived its deadline");
    assert!(refused);
    assert!(started.elapsed() < Duration::from_secs(2));
}

/// HQ#5351 item 3: a daemon line with no newline was read without a cap. The
/// identify gives up once the line is over `MAX_LINE`, not at its read timeout.
#[test]
fn identify_stops_reading_a_line_over_max_line() {
    let (_dir, socket) =
        fake_daemon(vec![vec![b'x'; 1024 * 1024]], Duration::ZERO, Duration::from_secs(6));
    let started = Instant::now();
    assert!(super::query_identify(&socket, Duration::from_secs(5)).is_err());
    // Without the cap the read waits out the whole 5 s timeout.
    let elapsed = started.elapsed();
    assert!(elapsed < Duration::from_millis(2500), "read past MAX_LINE: {elapsed:?}");
}

/// A complete, valid reply just over `MAX_LINE` is refused too, even when its
/// newline arrives in the read that crosses the cap.
#[test]
fn identify_refuses_a_whole_reply_over_max_line() {
    let head = b"{\"ok\":true,\"data\":{\"pad\":\"";
    let tail = b"\"}}\n";
    let mut reply = head.to_vec();
    reply.resize(super::MAX_LINE + 100 - tail.len(), b'x');
    reply.extend_from_slice(tail);
    let (_dir, socket) = fake_daemon(vec![reply], Duration::ZERO, Duration::from_secs(1));
    assert!(super::query_identify(&socket, Duration::from_secs(3)).is_err());
}

/// HQ#5351 item 3: the activity stream kept an unfinished line past `MAX_LINE`
/// and rescanned it on every read. Over the cap the stream counts as dropped.
#[test]
fn a_line_over_max_line_ends_the_stream() {
    let (mut ours, mut theirs) = UnixStream::pair().unwrap();
    theirs.set_nonblocking(true).unwrap();
    let mut buf = Vec::new();
    ours.write_all(b"{\"ok\":true}\nxx").unwrap();
    let (lines, open) = super::read_lines(&mut theirs, &mut buf);
    assert_eq!(lines, vec!["{\"ok\":true}".to_owned()]);
    assert!(open);
    let writer = std::thread::spawn(move || {
        let _ = ours.write_all(&vec![b'x'; 2 * super::MAX_LINE]);
        ours
    });
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let (lines, open) = super::read_lines(&mut theirs, &mut buf);
        assert!(lines.is_empty());
        if !open {
            break;
        }
        assert!(Instant::now() < deadline, "the stream stayed open past MAX_LINE");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(buf.len() <= 2 * super::MAX_LINE + 4096);
    drop(theirs);
    let _ = writer.join();
}

#[test]
fn the_desktop_capability_follows_the_images_socket_unit() {
    let root = tempfile::tempdir().unwrap();
    let paths = Paths::new(root.path());
    let recorded = paths.at(DAEMON_INFO_FILE);
    std::fs::create_dir_all(recorded.parent().unwrap()).unwrap();
    // A recorded block that claims the desktop does not decide it.
    std::fs::write(&recorded, r#"{"version":"v","capabilities":["fs-v1","link-desktop-v1"]}"#)
        .unwrap();
    let caps = || super::resolve_daemon_info(&paths).unwrap().capabilities;
    assert_eq!(caps(), ["fs-v1"]);
    let unit = paths.at(DESKTOP_SOCKET_UNIT);
    std::fs::create_dir_all(unit.parent().unwrap()).unwrap();
    std::fs::write(&unit, "[Socket]\n").unwrap();
    assert_eq!(caps(), ["fs-v1", DESKTOP_CAPABILITY]);
}

#[test]
fn a_bind_the_network_change_failed_retries_at_once_and_keeps_its_backoff() {
    let mut backoff = Backoff::new(2_000, 600_000);
    assert_eq!(bind_retry_wait(&mut backoff, true), 0);
    assert_eq!(bind_retry_wait(&mut backoff, true), 0);
    // The backoff did not grow: the first ordinary failure still waits about its 2 s base.
    let ordinary = bind_retry_wait(&mut backoff, false);
    assert!((1_000..=4_000).contains(&ordinary), "first ordinary wait {ordinary} ms");
}

/// A machine restored from a snapshot whose bind had failed (its clock was the snapshot's, or
/// its network was not up) slept the bind's backoff, up to ten minutes on the monotonic clock
/// the stop froze, until a person stepped its clock by hand. The resume retries it at once.
#[test]
fn a_resume_retries_a_waiting_bind_at_once() {
    assert_eq!(bind_retry_after_resume(false, Some(600_000), 1_000), Some(1_000));
    // Nothing waiting, a retry already due, or a bound machine: unchanged.
    assert_eq!(bind_retry_after_resume(false, None, 1_000), None);
    assert_eq!(bind_retry_after_resume(false, Some(1_000), 1_000), None);
    assert_eq!(bind_retry_after_resume(true, Some(600_000), 1_000), None);
}

/// A session host that answers `identify` with `vm-activity-v1` once `supports` is set, and
/// holds every `subscribe-activity` stream open. It counts both kinds of ask.
fn switchable_daemon(
    supports: Arc<std::sync::atomic::AtomicBool>,
    identifies: Arc<std::sync::atomic::AtomicUsize>,
    subscribes: Arc<std::sync::atomic::AtomicUsize>,
) -> (tempfile::TempDir, std::path::PathBuf) {
    use std::io::{BufRead, BufReader};
    use std::sync::atomic::Ordering;
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("daemon.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            let mut line = String::new();
            if BufReader::new(&stream).read_line(&mut line).is_err() {
                continue;
            }
            if line.contains("\"identify\"") {
                identifies.fetch_add(1, Ordering::SeqCst);
                let caps = if supports.load(Ordering::SeqCst) {
                    r#"["fs-v1","vm-activity-v1"]"#
                } else {
                    r#"["fs-v1"]"#
                };
                let reply = format!(
                    "{{\"id\":1,\"ok\":true,\"data\":{{\"version\":\"1.0.0\",\"capabilities\":{caps}}}}}\n"
                );
                let _ = stream.write_all(reply.as_bytes());
            } else if line.contains("\"subscribe-activity\"") {
                subscribes.fetch_add(1, Ordering::SeqCst);
                let _ = stream.write_all(b"{\"id\":1,\"ok\":true,\"data\":{\"activity\":{}}}\n");
                held.push(stream);
            }
        }
    });
    (dir, socket)
}

/// d788eb8c on 133 production machines (census 2026-11-28 23:2xZ, `no_stream`): one `identify`
/// without `vm-activity-v1` latched the activity stream off until the next session bind, so a
/// session host that came to serve it later left the machine `blind_report`, never paused. The
/// worker asks again on its retry deadline, within `ACTIVITY_UNSUPPORTED_RETRY_MS`, in the same
/// session, and subscribes once the host serves it.
#[test]
fn an_identify_without_subscribe_activity_is_asked_again_and_subscribes_once_served() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    let supports = Arc::new(AtomicBool::new(false));
    let identifies = Arc::new(AtomicUsize::new(0));
    let subscribes = Arc::new(AtomicUsize::new(0));
    let (_daemon_dir, socket) =
        switchable_daemon(supports.clone(), identifies.clone(), subscribes.clone());
    let root = tempfile::tempdir().unwrap();
    let paths = Paths::new(root.path());
    let socket_file = paths.at(crate::cloud::wire::DAEMON_SOCKET_FILE);
    std::fs::create_dir_all(socket_file.parent().unwrap()).unwrap();
    std::fs::write(&socket_file, socket.to_str().unwrap()).unwrap();
    let (_control, theirs) = UnixStream::pair().unwrap();
    let mut worker =
        Worker::new(paths, "vm-1".into(), None, theirs, Arc::default(), Arc::default()).unwrap();
    // One bound session whose daemon block matches what the host answers, so `identify` sends no
    // report (nothing here reaches the network).
    let daemon = crate::cloud::wire::daemon_info_from_identify(
        &serde_json::json!({"version": "1.0.0", "capabilities": ["fs-v1"]}),
        false,
    );
    let session = super::Session::new("vm_m0000000000000000004", daemon, 3_600_000);
    let http = super::PosterHttp(cmux_server::cloud_http::JsonPoster::new().unwrap());
    let bound = crate::cloud::wire::Bound {
        machine: "vm_m0000000000000000004".to_owned(),
        team: "team_t0000000000000000001".to_owned(),
        host: "host_h0000000000000000004".to_owned(),
        epoch: 1,
        install: "inst_v0000000000000000004".to_owned(),
        user: "user_u0000000000000000001".to_owned(),
        grant: "grant_v000000000000000004".to_owned(),
        env: crate::cloud::wire::Env::Dev,
        api_origin: "https://cmux-api-development.debussy.workers.dev".to_owned(),
        keyset: serde_json::Value::Null,
        bound_at: 1_790_000_000_000,
    };
    let key = cmux_server_core::install_key::InstallKey::generate(
        &cmux_server_core::install_key::SystemRandom::new(),
    )
    .unwrap();
    worker.live = Some(super::Live { client: super::CloudClient::new(http, bound, key), session });
    let session_ptr = |w: &Worker| std::ptr::from_ref(&w.live.as_ref().unwrap().session);
    let bound_session = session_ptr(&worker);

    worker.connect_activity();
    assert_eq!(identifies.load(Ordering::SeqCst), 1);
    assert!(worker.activity.stream.is_none());
    assert!(worker.activity.unsupported);
    let now = worker.now();
    let retry_at = worker.activity.retry_at.expect("no retry after an unsupported identify");
    assert!(
        retry_at > now && retry_at <= now + super::ACTIVITY_UNSUPPORTED_RETRY_MS,
        "retry at {retry_at} for now {now}"
    );

    // The host now serves it. Step the worker's clock past the deadline; `fire_deadlines` runs
    // exactly this when `activity.retry_at` is due.
    supports.store(true, Ordering::SeqCst);
    worker.epoch -= Duration::from_millis(super::ACTIVITY_UNSUPPORTED_RETRY_MS + 1);
    assert!(worker.activity.retry_at.is_some_and(|at| at <= worker.now()));
    worker.connect_activity();
    assert_eq!(identifies.load(Ordering::SeqCst), 2);
    assert!(worker.activity.stream.is_some(), "no stream once the host serves subscribe-activity");
    assert!(!worker.activity.unsupported);
    assert_eq!(worker.activity.retry_at, None);
    // Same session: no bind ran in between.
    assert_eq!(session_ptr(&worker), bound_session);
    assert_eq!(worker.bind_retry_at, None);
    let deadline = Instant::now() + Duration::from_secs(5);
    while subscribes.load(Ordering::SeqCst) == 0 {
        assert!(Instant::now() < deadline, "the host never saw subscribe-activity");
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn the_auto_mode_pre_pause_hook_quiets_every_cloud_pool() {
    // The pause notice's hook must be the gate that closes idle pools and holds new requests until the resume
    // (`cloud_http::pausing_now`, end to end in cmux-server `tests/pause_gate.rs`), not `network_changed`, which
    // fails only the requests in flight and leaves the idle keep-alives open for the far end to wake the VM on.
    assert!(std::ptr::fn_addr_eq(super::PAUSE_HOOK, cmux_server::cloud_http::pausing_now as fn()));
    assert!(!std::ptr::fn_addr_eq(
        super::PAUSE_HOOK,
        cmux_server::cloud_http::network_changed as fn()
    ));
}
