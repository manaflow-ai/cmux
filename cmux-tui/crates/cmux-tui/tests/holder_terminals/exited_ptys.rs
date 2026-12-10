//! PTY LEAK (2026-12-04, Lawrence's Mac out of PTYs): a terminal on the holder whose process ended
//! while its tab stays (`on_exit: keep`, or a restored shell that exited) kept its PTY master in the
//! daemon. The holder let its copy go with the shell, but the daemon's local runtime held four
//! descriptors of the master (the custody dup, the adopted master, its writer and the input
//! writer's room probe) for as long as the tab showed the final screen. The Nightly daemon held 165
//! such dead PTYs next to 317 live ones, the machine's 511 (`kern.tty.ptmx_max`) ran out, and every
//! new terminal, in cmux and in any other app, was refused.
//!
//! The rule: once a terminal's process ended and its output drained, the daemon holds no PTY of it,
//! whether or not a tab still shows it. Part of `holder_terminals.rs`; it uses that file's helpers.

use super::*;

const ENDED: usize = 6;

/// PTY masters (`/dev/ptmx` opens) `pid` holds.
fn ptmx_handles(pid: u32) -> usize {
    #[cfg(target_os = "linux")]
    {
        let Ok(entries) = fs::read_dir(format!("/proc/{pid}/fd")) else { return 0 };
        entries
            .flatten()
            .filter_map(|entry| fs::read_link(entry.path()).ok())
            .filter(|target| target.to_string_lossy().ends_with("ptmx"))
            .count()
    }
    #[cfg(not(target_os = "linux"))]
    {
        let output = Command::new("lsof")
            .args(["-nP", "-a", "-p", &pid.to_string(), "-F", "n"])
            .output()
            .expect("run lsof");
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .filter(|line| line.starts_with('n') && line.ends_with("ptmx"))
            .count()
    }
}

/// A `cmux.protocol/2` request; its `result`, asserting `ok`.
pub(super) fn v2(socket: &Path, operation: &str, params: Value, key: &str) -> Value {
    let mut scoped = json!({"machine": "current", "session": "current"});
    for (name, value) in params.as_object().into_iter().flatten() {
        scoped[name] = value.clone();
    }
    let mut message = json!({"protocol": "cmux.protocol/2", "type": "request", "id": key,
        "operation": operation, "params": scoped});
    // The server takes an idempotency_key on mutations only.
    if !operation.ends_with(".wait_exit") && !operation.ends_with(".list") {
        message["idempotency_key"] = json!(key);
    }
    let stream = UnixStream::connect(socket).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
    (&stream).write_all(format!("{message}\n").as_bytes()).unwrap();
    let mut reader = BufReader::new(&stream);
    loop {
        let mut line = String::new();
        assert!(
            reader.read_line(&mut line).unwrap() > 0,
            "daemon closed the socket for {operation}"
        );
        let Ok(reply) = serde_json::from_str::<Value>(&line) else { continue };
        if reply["id"] == json!(key) {
            assert_eq!(reply["ok"], true, "{operation}: {reply}");
            return reply["result"].clone();
        }
    }
}

/// The record of `terminal` anywhere in a `terminal.list` answer.
pub(super) fn find_terminal<'a>(value: &'a Value, terminal: &str) -> Option<&'a Value> {
    match value {
        Value::Object(map) if map.get("id").and_then(Value::as_str) == Some(terminal) => {
            Some(value)
        }
        Value::Object(map) => map.values().find_map(|child| find_terminal(child, terminal)),
        Value::Array(items) => items.iter().find_map(|child| find_terminal(child, terminal)),
        _ => None,
    }
}

/// Waits until `pid` holds at most `want` PTY masters; returns the last count.
fn wait_for_handles_at_most(pid: u32, want: usize, within: Duration) -> usize {
    let deadline = Instant::now() + within;
    loop {
        let held = ptmx_handles(pid);
        if held <= want || Instant::now() >= deadline {
            return held;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[test]
fn a_kept_tab_of_an_ended_terminal_holds_no_pty_in_the_daemon() {
    let mut daemon = Daemon::start();
    let daemon_pid = daemon.child.as_ref().map(Child::id).unwrap();
    let workspace = v2(
        &daemon.socket,
        "workspace.create",
        json!({"name": "ended-ptys", "initial_content": "empty"}),
        "ep-workspace",
    )["value"]["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    let baseline = ptmx_handles(daemon_pid);

    // Each command waits for one line, so its PTY is open until the test ends it.
    let mut ended = Vec::with_capacity(ENDED);
    for index in 0..ENDED {
        let run = v2(
            &daemon.socket,
            "workspace.run",
            json!({"workspace": workspace, "argv": ["/bin/sh", "-c", "read line; exit 3"],
                "on_exit": "keep"}),
            &format!("ep-run-{index}"),
        );
        let terminal = run["value"]["terminal_id"].as_str().unwrap().to_string();
        let surface = running_surface(&daemon.socket, &terminal);
        daemon.track(surface);
        ended.push((terminal, surface));
    }
    let open = ptmx_handles(daemon_pid);
    eprintln!("daemon ptmx handles: {baseline} before, {open} with {ENDED} running terminals");
    assert!(open >= baseline + ENDED, "the terminals took no PTY in the daemon: {open}");

    for (terminal, surface) in &ended {
        send(&daemon.socket, *surface, "done");
        v2(
            &daemon.socket,
            "terminal.wait_exit",
            json!({"terminal": terminal, "timeout_ms": "20000"}),
            &format!("ep-wait-{terminal}"),
        );
    }
    // The tabs stay, with the final screen: only the PTY goes.
    let listed = v2(&daemon.socket, "terminal.list", json!({"workspace": workspace}), "ep-list");
    for (terminal, _) in &ended {
        let record = find_terminal(&listed, terminal)
            .unwrap_or_else(|| panic!("terminal {terminal} is not listed: {listed}"));
        assert_eq!(record["lifecycle"], "exited", "{record}");
        assert!(
            record["tab_ids"].as_array().is_some_and(|tabs| !tabs.is_empty()),
            "the kept tab went: {record}"
        );
    }
    let after = wait_for_handles_at_most(daemon_pid, baseline, Duration::from_secs(10));
    eprintln!("daemon ptmx handles after the {ENDED} processes ended: {after}");
    assert!(
        after <= baseline,
        "{ENDED} ended terminals with kept tabs still hold {} PTY handles in the daemon \
         ({baseline} before any terminal, {open} while they ran)",
        after - baseline
    );
}
