//! Forced PTY exhaustion (`CMUX_HOLDER_TEST_OPENPTY_FAILURES`) on the real daemon + holder.
//!
//! Verifies that when `openpty` fails with `ENXIO` on a new terminal tab:
//! 1. The tab is kept alive (not rolled back or removed) with `dead: true`,
//!    `terminal_state: "exited"`, `end.kind: "host_lost"`, `end.reason: "restart_failed"`,
//!    and `end.launch_failure: "pty_capacity_exhausted"`.
//! 2. `attach-surface` on that dead tab does not trigger a respawn loop.
//! 3. `move-tab-to-new-workspace` succeeds on the kept dead tab.
//! 4. `restart-tab` starts the shell once a PTY is available, preserves the tab's requested
//!    environment, and does not leak `CMUX_HOLDER_TEST_OPENPTY_FAILURES` into the child shell.

use super::*;

fn raw_request(socket: &Path, mut body: Value) -> Value {
    let stream = UnixStream::connect(socket).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
    body["id"] = json!(1);
    (&stream).write_all(format!("{body}\n").as_bytes()).unwrap();
    let mut reader = BufReader::new(&stream);
    loop {
        let mut line = String::new();
        assert!(reader.read_line(&mut line).unwrap() > 0, "daemon closed socket for {body}");
        let reply: Value = serde_json::from_str(&line).unwrap();
        if reply["id"] == json!(1) && reply.get("ok").is_some() {
            return reply;
        }
    }
}

fn find_pane_of(socket: &Path, surface: u64) -> Option<u64> {
    let tree = request(socket, json!({"cmd": "list-workspaces"}));
    for ws in tree["workspaces"].as_array()? {
        for screen in ws["screens"].as_array()? {
            for pane in screen["panes"].as_array()? {
                for tab in pane["tabs"].as_array()? {
                    if tab["surface"].as_u64() == Some(surface) {
                        return pane["id"].as_u64();
                    }
                }
            }
        }
    }
    None
}

fn find_tab(socket: &Path, surface: u64) -> Option<Value> {
    let tree = request(socket, json!({"cmd": "list-workspaces"}));
    for ws in tree["workspaces"].as_array()? {
        for screen in ws["screens"].as_array()? {
            for pane in screen["panes"].as_array()? {
                for tab in pane["tabs"].as_array()? {
                    if tab["surface"].as_u64() == Some(surface) {
                        return Some(tab.clone());
                    }
                }
            }
        }
    }
    None
}

fn wait_for_tab(socket: &Path, surface: u64, pred: impl Fn(&Value) -> bool) -> Value {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        if let Some(tab) = find_tab(socket, surface)
            && pred(&tab)
        {
            return tab;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for tab {surface}; last={:?}",
            find_tab(socket, surface)
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn wait_for_screen(socket: &Path, surface: u64, needle: &str) {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let reply = raw_request(socket, json!({"cmd": "read-screen", "surface": surface}));
        if reply["ok"] == json!(true)
            && reply["data"]["text"].as_str().is_some_and(|text| text.contains(needle))
        {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for {needle:?} on surface {surface}; last={reply}"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn forced_openpty_failure_keeps_tab_with_pty_capacity_exhausted_and_restarts_cleanly() {
    let daemon = Daemon::start_with_env(&[
        ("CMUX_TUI_LAZY_START", Path::new("0")),
        ("CMUX_HOLDER_TEST_OPENPTY_FAILURES", Path::new("1")),
    ]);

    // 1. Initial create hits forced ENXIO: the tab stays with structured pty_capacity_exhausted end.
    let created = request(&daemon.socket, json!({"cmd": "new-workspace"}));
    let surface = created["surface"].as_u64().expect("surface id");
    let tab = wait_for_tab(&daemon.socket, surface, |t| {
        t["dead"] == json!(true) && t["end"]["launch_failure"] == json!("pty_capacity_exhausted")
    });
    assert_eq!(tab["terminal_state"], json!("exited"), "tab={tab}");
    assert_eq!(tab["end"]["kind"], json!("host_lost"), "tab={tab}");
    assert_eq!(tab["end"]["reason"], json!("restart_failed"), "tab={tab}");
    assert_eq!(tab["end"]["launch_failure"], json!("pty_capacity_exhausted"), "tab={tab}");

    // 2. Attaching a view must not auto-start the failed tab in a loop.
    let attach = raw_request(&daemon.socket, json!({"cmd": "attach-surface", "surface": surface}));
    assert_eq!(attach["ok"], json!(false), "dead failed tab must stay dead on attach: {attach}");
    let after_attach = find_tab(&daemon.socket, surface).expect("tab still exists");
    assert_eq!(after_attach["dead"], json!(true), "tab={after_attach}");

    // 3. Once a PTY is available (the 1 injected failure is spent), Restart starts the shell.
    request(&daemon.socket, json!({"cmd": "restart-tab", "surface": surface}));
    wait_for_tab(&daemon.socket, surface, |t| {
        t["dead"] == json!(false) && t["terminal_state"] == json!("running")
    });
    send(&daemon.socket, surface, "echo pty-recovered-ok");
    wait_for_screen(&daemon.socket, surface, "pty-recovered-ok");
}

#[test]
fn app_new_tab_with_env_keeps_tab_moves_workspace_and_restarts_without_leaking_knob() {
    // Inject 2 openpty failures: workspace 1 fails (1), new-tab fails (2), then restart succeeds.
    let daemon = Daemon::start_with_env(&[
        ("CMUX_TUI_LAZY_START", Path::new("0")),
        ("CMUX_HOLDER_TEST_OPENPTY_FAILURES", Path::new("2")),
    ]);
    let first = request(&daemon.socket, json!({"cmd": "new-workspace"}));
    let first_surface = first["surface"].as_u64().unwrap();
    wait_for_tab(&daemon.socket, first_surface, |t| t["dead"] == json!(true));

    // App-style new-tab with custom env: fails with ENXIO, keeps its tab.
    let created = request(
        &daemon.socket,
        json!({
            "cmd": "new-tab",
            "env": {"CMUX_TEST_KEEP_ENV": "preserved_77077"},
        }),
    );
    let surface = created["surface"].as_u64().expect("surface id");
    let tab = wait_for_tab(&daemon.socket, surface, |t| {
        t["dead"] == json!(true) && t["end"]["launch_failure"] == json!("pty_capacity_exhausted")
    });
    assert_eq!(tab["end"]["reason"], json!("restart_failed"), "tab={tab}");

    // Opening from Home's pinned dock moves the kept dead tab into a new column (`move-tab-to-column`).
    let first_pane = find_pane_of(&daemon.socket, first_surface).expect("pane id");
    let col_moved = request(
        &daemon.socket,
        json!({"cmd": "move-tab-to-column", "surface": surface, "pane": first_pane}),
    );
    assert_eq!(col_moved["surface"], json!(surface), "col_moved={col_moved}");

    // New Terminal in New Workspace also moves the kept dead tab to its own workspace.
    let moved =
        request(&daemon.socket, json!({"cmd": "move-tab-to-new-workspace", "surface": surface}));
    assert_eq!(moved["surface"], json!(surface), "moved={moved}");

    // Restart succeeds once PTYs are free, keeps the requested env, preserves shell integration,
    // and strips the test knob.
    request(&daemon.socket, json!({"cmd": "restart-tab", "surface": surface}));
    wait_for_tab(&daemon.socket, surface, |t| {
        t["dead"] == json!(false) && t["terminal_state"] == json!("running")
    });
    send(
        &daemon.socket,
        surface,
        "printf 'env=%s knob=%s\\n' \"$CMUX_TEST_KEEP_ENV\" \"${CMUX_HOLDER_TEST_OPENPTY_FAILURES:-none}\"",
    );
    wait_for_screen(&daemon.socket, surface, "env=preserved_77077 knob=none");
}
