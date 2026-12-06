use super::*;
use serde_json::json;

#[test]
fn the_flag_is_on_by_default_and_off_values_disable_it() {
    assert!(enabled(&|_| None));
    assert!(enabled(&|key| (key == FLAG).then(|| "1".into())));
    assert!(enabled(&|key| (key == FLAG).then(|| "true".into())));
    for off in ["0", "off", "false", "FALSE", " 0 "] {
        assert!(!enabled(&|key| (key == FLAG).then(|| off.into())), "{off}");
    }
}

#[test]
fn only_a_record_of_this_machine_that_settles_ends_the_wait() {
    let record = |machine: &str, status: &str| json!({"event": EVENT, "machine": machine, "kind": "record", "record": {"id": machine, "status": status}});
    assert_eq!(settled(&record("m1", "running"), "m1").as_deref(), Some("running"));
    assert_eq!(settled(&record("m1", "failed"), "m1").as_deref(), Some("failed"));
    assert_eq!(settled(&record("m1", "starting"), "m1"), None);
    assert_eq!(settled(&record("m2", "running"), "m1"), None);
}

/// The fallback: a platform the sockets refuse (not https) is an Err at once, and one that never answers
/// (a closed loopback port) waits out `max` with nothing, so the list read goes on either way. (With the
/// id `m1`, which has no state socket, until 2026-12-03, both held without a socket ever being tried.)
#[test]
fn a_socket_that_fails_falls_back_to_the_poll() {
    const MACHINE: &str = "vm_0123456789abcdefghij";
    let mut refused = StateWait::with("ftp://example.com".into(), Zeroizing::new("t".into()));
    assert!(refused.wait(MACHINE, None, Duration::from_millis(50)).is_err());

    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .and_then(|l| l.local_addr())
        .map(|a| a.port());
    let mut silent = StateWait::with(
        format!("http://127.0.0.1:{}", port.unwrap_or(9)),
        Zeroizing::new("t".into()),
    );
    let started = Instant::now();
    assert_eq!(silent.wait(MACHINE, None, Duration::from_millis(200)), Ok(None));
    assert!(started.elapsed() >= Duration::from_millis(200));
}
/// The pushed wait: a loopback platform pushes `starting`, then `running` 200 ms later, and the wait ends
/// on that push, not at its deadline (it has no poll: at the deadline it is None), for 16 machines, one
/// socket each. The poll it replaces returned up to 3 s after (1.5 s on average); `--nocapture` prints the
/// 16 times from the push to the wait's return. The test named the machine `m` until 2026-12-03, an id
/// with no state socket (`vm_` and 20 characters, cmux-cloud-machine push::valid_id), so no socket ever
/// opened and it failed every run since #69476 added it.
#[test]
fn a_pushed_running_ends_the_wait_on_the_push() {
    use tokio_tungstenite::tungstenite::{Message, accept};
    const MACHINE: &str = "vm_0123456789abcdefghij";
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let platform = format!("http://{}", listener.local_addr().unwrap());
    let (pushed, at) = mpsc::channel::<Instant>();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let pushed = pushed.clone();
            std::thread::spawn(move || {
                let Ok(mut socket) = accept(stream) else { return };
                let frame = |status: &str| {
                    serde_json::json!({"v": 1, "t": "state", "machine": MACHINE, "revision": 1,
                        "state": {"record": {"id": MACHINE, "status": status, "revision": status}}})
                    .to_string()
                };
                let _ = socket.send(Message::text(frame("starting")));
                std::thread::sleep(Duration::from_millis(200));
                let _ = pushed.send(Instant::now());
                let _ = socket.send(Message::text(frame("running")));
                while socket.read().is_ok() {}
            });
        }
    });
    let mut took = Vec::new();
    for _ in 0..16 {
        let mut state = StateWait::with(platform.clone(), Zeroizing::new("t".into()));
        // A deadline no loaded host reaches: only the push ends this wait with "running".
        assert_eq!(
            state.wait(MACHINE, None, Duration::from_secs(120)),
            Ok(Some("running".into()))
        );
        let returned = Instant::now();
        let sent = at.try_recv().expect("the wait ended before the platform pushed running");
        took.push(returned.saturating_duration_since(sent));
    }
    took.sort();
    eprintln!("pushed running -> wait returned, n=16: {took:?}");
}

/// An id that is not a machine's has no state socket: an Err at once, so the caller goes back to the list
/// read, never a wait for a socket that `watch` did not open.
#[test]
fn an_id_with_no_state_socket_is_an_err_at_once() {
    let mut state = StateWait::with("http://127.0.0.1:9".into(), Zeroizing::new("t".into()));
    assert!(state.wait("m", None, Duration::from_secs(120)).is_err());
}
