//! A connection accepted before a takeover must keep its first request and
//! any pipelined bytes when the new daemon takes ownership of the listener.

use super::*;

/// The old daemon is outside RecoveryHarness while its replacement runs.
/// Reap it on assertion failure as well as on success.
struct PreviousOwner(Child);

impl Drop for PreviousOwner {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn response(reader: &mut BufReader<Box<dyn transport::Stream>>, id: u64, pid: u64) {
    let mut line = String::new();
    assert!(reader.read_line(&mut line).expect("the accepted socket stopped answering") > 0);
    let reply: serde_json::Value = serde_json::from_str(&line).expect("identify response");
    assert_eq!(reply["id"], id, "lost, duplicated, or reordered response: {reply}");
    assert_eq!(reply["ok"], true, "first request was refused during takeover: {reply}");
    assert_eq!(reply["data"]["pid"], pid, "the previous owner answered: {reply}");
}

#[test]
fn handoff_gap_path4_preserves_delayed_first_request_and_pipelined_bytes() {
    let mut harness = RecoveryHarness::start_unstarted("handoff-delayed-first-request");
    let trace = harness.dir.join("takeover.log");
    harness.stderr_path = Some(trace.clone());
    harness.restart();

    // A persistent observer proves the delayed socket was accepted without
    // sending any bytes on that socket or relying on a scheduling sleep.
    let mut observer = transport::connect(&harness.socket).unwrap();
    observer.set_read_timeout(Some(test_timeout(Duration::from_secs(5)))).unwrap();
    let mut observer_reader = BufReader::new(observer.try_clone_box().unwrap());
    let owner = stream_request(
        &mut observer,
        &mut observer_reader,
        serde_json::json!({"id": 1, "cmd": "identify"}),
    );
    let stats = stream_request(
        &mut observer,
        &mut observer_reader,
        serde_json::json!({"id": 2, "cmd": "server-stats", "include": []}),
    );
    let accepted = stats["connections"]["accepted"].as_u64().unwrap();

    let mut delayed = transport::connect(&harness.socket).unwrap();
    delayed.set_read_timeout(Some(test_timeout(Duration::from_secs(10)))).unwrap();
    delayed.set_write_timeout(Some(test_timeout(Duration::from_secs(5)))).unwrap();
    let mut delayed_reader = BufReader::new(delayed.try_clone_box().unwrap());
    let accepted_by = Instant::now() + test_timeout(Duration::from_secs(5));
    loop {
        let stats = stream_request(
            &mut observer,
            &mut observer_reader,
            serde_json::json!({"id": 3, "cmd": "server-stats", "include": []}),
        );
        if stats["connections"]["accepted"].as_u64().unwrap() > accepted {
            break;
        }
        assert!(Instant::now() < accepted_by, "the old owner never accepted the delayed socket");
        std::thread::sleep(Duration::from_millis(1));
    }
    drop(observer_reader);
    drop(observer);

    let mut previous = PreviousOwner(harness.child.take().unwrap());
    let mut replacement = harness.daemon_command();
    replacement.arg("--take-over-from").arg(format!(
        "{}:{}",
        owner["pid"].as_u64().unwrap(),
        owner["generation"].as_str().unwrap(),
    ));
    harness.child = Some(replacement.spawn().unwrap());
    let replacement_pid = u64::from(harness.child.as_ref().unwrap().id());

    // Wait for the actual listener transfer, not for the old process to
    // exit: it must preserve this socket until its first request is handed.
    let received_by = Instant::now() + test_timeout(Duration::from_secs(30));
    loop {
        if fs::read_to_string(&trace)
            .unwrap_or_default()
            .lines()
            .any(|line| line.starts_with("cmux-tui: takeover-phase listener-received "))
        {
            break;
        }
        assert!(
            harness.child.as_mut().unwrap().try_wait().unwrap().is_none(),
            "the replacement exited before receiving the listener: {}",
            fs::read_to_string(&trace).unwrap_or_default(),
        );
        assert!(
            Instant::now() < received_by,
            "the replacement never received the listener: {}",
            fs::read_to_string(&trace).unwrap_or_default(),
        );
        std::thread::sleep(Duration::from_millis(1));
    }

    // Both lines go in one write so the first reader can prefetch the
    // second. Neither request may be retried on a fresh connection.
    delayed
        .write_all(b"{\"id\":101,\"cmd\":\"identify\"}\n{\"id\":102,\"cmd\":\"identify\"}\n")
        .unwrap();
    response(&mut delayed_reader, 101, replacement_pid);
    response(&mut delayed_reader, 102, replacement_pid);

    // A later request also detects a duplicate of either pipelined reply.
    delayed.write_all(b"{\"id\":103,\"cmd\":\"identify\"}\n").unwrap();
    response(&mut delayed_reader, 103, replacement_pid);
    drop(delayed_reader);
    drop(delayed);

    let exited_by = Instant::now() + test_timeout(Duration::from_secs(10));
    while previous.0.try_wait().unwrap().is_none() {
        assert!(Instant::now() < exited_by, "the previous owner did not exit after forwarding");
        std::thread::sleep(Duration::from_millis(1));
    }
}
