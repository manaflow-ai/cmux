//! A new terminal when the machine has no free PTY (the holder's `openpty`
//! fails, `CMUX_HOLDER_TEST_OPENPTY_FAILURES`). Ghostty keeps the surface and
//! prints why in it (ghostty-org/ghostty b87bbd55c546, `src/termio/Thread.zig`
//! `error.OpenptyFailed`); cmux dropped the tab and gave back a bare
//! "open a PTY" error that no client could tell from any other failure, so
//! the person saw nothing (Lawrence, 2026-12-04, with 527 PTYs open of 511).
//! The tab stays, dead, parked to start on its next need, and its end names
//! the cause (`launch_failure: pty_capacity_exhausted`) so the app can say
//! what the person can do. Part of `holder_terminals.rs`; it waits with that
//! file's helpers.

use super::*;

/// The first pane of workspace `name` and its tabs.
fn pane_named(socket: &Path, name: &str) -> (Value, Vec<Value>) {
    let tree = request(socket, json!({"cmd": "list-workspaces"}));
    tree["workspaces"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|workspace| workspace["name"] == name)
        .and_then(|workspace| {
            workspace["screens"].as_array()?.iter().find_map(|screen| {
                let pane = screen["panes"].as_array()?.first()?;
                Some((pane["id"].clone(), pane["tabs"].as_array()?.clone()))
            })
        })
        .unwrap_or_else(|| panic!("workspace {name} has no pane: {tree}"))
}

fn tab_named(socket: &Path, name: &str) -> Value {
    let (_, tabs) = pane_named(socket, name);
    tabs.into_iter().next().unwrap_or_else(|| panic!("workspace {name} has no tab"))
}

/// The reply to `body`, an error too.
fn reply(socket: &Path, mut body: Value) -> Value {
    let stream = UnixStream::connect(socket).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
    body["id"] = json!(1);
    (&stream).write_all(format!("{body}\n").as_bytes()).unwrap();
    let mut reader = BufReader::new(&stream);
    loop {
        let mut line = String::new();
        assert!(reader.read_line(&mut line).unwrap() > 0, "daemon closed the socket for {body}");
        let reply: Value = serde_json::from_str(&line).unwrap();
        if reply["id"] == json!(1) && reply.get("ok").is_some() {
            return reply;
        }
    }
}

/// A need of the tab whose last start found no free PTY (a read here; the
/// app's view re-attaching in the app) does not start it again: each try
/// would flip the tab to starting and back, the view would attach again, and
/// it would never settle on the end that says why (the notice). The PTYs are
/// free by now, so a try would start it.
fn assert_a_need_does_not_try_again(socket: &Path, workspace: &str, surface: u64) {
    let read = reply(socket, json!({"cmd": "read-screen", "surface": surface}));
    assert_eq!(read["ok"], false, "a need started the tab its failed start left: {read}");
    assert_kept_without_pty(&tab_named(socket, workspace));
}

/// Waits until the tab of `workspace` has ended its start (dead again).
fn start_ended(socket: &Path, workspace: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let tab = tab_named(socket, workspace);
        if tab["dead"] == true && tab["terminal_state"] == "exited" {
            return tab;
        }
        assert!(Instant::now() < deadline, "the start of {workspace} never ended: {tab}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// The tab reads dead, its end says the machine is out of PTYs, and it
/// starts on its next need.
fn assert_kept_without_pty(tab: &Value) {
    assert_eq!(tab["dead"], true, "a terminal with no PTY reads alive: {tab}");
    assert_eq!(
        tab["end"]["launch_failure"], "pty_capacity_exhausted",
        "the end does not say the machine is out of PTYs: {tab}"
    );
    assert_eq!(tab["relaunch"]["on_show"], true, "the tab does not start on its next need: {tab}");
}

#[test]
fn a_new_terminal_that_finds_no_free_pty_keeps_its_tab_names_the_cause_and_starts_later() {
    let mut daemon = Daemon::start_with_env(&[
        // The create launches at once, so it is the open that fails.
        ("CMUX_TUI_LAZY_START", Path::new("0")),
        (cmux_holder::TEST_OPENPTY_FAILURES_ENV, Path::new("1")),
    ]);
    let created = request(&daemon.socket, json!({"cmd": "new-workspace", "name": "no-free-pty"}));
    assert!(created["surface"].as_u64().is_some(), "{created}");

    let tab = tab_named(&daemon.socket, "no-free-pty");
    assert_kept_without_pty(&tab);

    // Its next need (a read, a line typed into it) starts its shell once a
    // PTY is free, in the same tab, with a clean screen.
    let surface = tab["surface"].as_u64().expect("the tab has a surface");
    request(&daemon.socket, json!({"cmd": "read-screen", "surface": surface}));
    let tab = tab_named(&daemon.socket, "no-free-pty");
    assert_eq!(tab["dead"], false, "the tab did not start once a PTY was free: {tab}");
    let surface = tab["surface"].as_u64().expect("the started tab has a surface");
    daemon.track(surface);
    send(&daemon.socket, surface, "echo started-$((40 + 2))");
    screen_contains(&daemon.socket, surface, "started-42");
}

/// The app's own new tab: it sends the terminal's environment and the shell
/// arguments of Ghostty's shell integration. With no free PTY it keeps its
/// tab as a bare shell does, and its first start runs the shell it asked
/// for, with that environment; the test's injected failures stay the
/// holder's and never reach the shell.
#[test]
fn an_app_tab_with_its_environment_that_finds_no_free_pty_keeps_it_for_its_start() {
    let mut daemon = Daemon::start_with_env(&[
        ("CMUX_TUI_LAZY_START", Path::new("0")),
        // The workspace's first tab, the app's tab, then the start the move
        // tries first.
        (cmux_holder::TEST_OPENPTY_FAILURES_ENV, Path::new("3")),
    ]);
    request(&daemon.socket, json!({"cmd": "new-workspace", "name": "app-tab"}));
    let (pane, _) = pane_named(&daemon.socket, "app-tab");
    let created = request(
        &daemon.socket,
        json!({
            "cmd": "new-tab",
            "pane": pane,
            "env": {"SHELL": "/bin/sh", "NO_PTY_MARK": "kept-env"},
            "shell_args": ["-i"],
        }),
    );
    assert!(created["surface"].as_u64().is_some(), "{created}");

    let (_, tabs) = pane_named(&daemon.socket, "app-tab");
    assert_eq!(tabs.len(), 2, "the app's tab was dropped: {tabs:?}");
    assert_kept_without_pty(&tabs[1]);

    // New Terminal in New Workspace makes the tab, then moves it: the move
    // tries to start it first, and with still no free PTY takes it dead.
    let surface = tabs[1]["surface"].as_u64().expect("the tab has a surface");
    request(
        &daemon.socket,
        json!({"cmd": "move-tab-to-new-workspace", "surface": surface, "name": "app-tab-moved"}),
    );
    assert_kept_without_pty(&tab_named(&daemon.socket, "app-tab-moved"));
    assert_a_need_does_not_try_again(&daemon.socket, "app-tab-moved", surface);

    // Restart (the notice's button) starts it.
    request(&daemon.socket, json!({"cmd": "restart-tab", "surface": surface}));
    request(&daemon.socket, json!({"cmd": "read-screen", "surface": surface}));
    let tab = tab_named(&daemon.socket, "app-tab-moved");
    assert_eq!(tab["dead"], false, "the tab did not start once a PTY was free: {tab}");
    let surface = tab["surface"].as_u64().expect("the started tab has a surface");
    daemon.track(surface);
    send(
        &daemon.socket,
        surface,
        "echo \"mark=$NO_PTY_MARK knob=${CMUX_HOLDER_TEST_OPENPTY_FAILURES:-none}\"",
    );
    screen_contains(&daemon.socket, surface, "mark=kept-env knob=none");
}

/// The app shows the workspace of a tab with no PTY (it asks `restart-tab`)
/// while the machine is still out of PTYs. The tab's view re-attaches when
/// the start ends; that attach must not try again, or view and daemon loop
/// (the view shows a spinner, never the notice). Restart tries again.
#[test]
fn a_failed_restart_with_no_free_pty_is_not_tried_again_by_the_next_need() {
    let mut daemon = Daemon::start_with_env(&[
        ("CMUX_TUI_LAZY_START", Path::new("0")),
        // The create, then the restart the workspace's show asks.
        (cmux_holder::TEST_OPENPTY_FAILURES_ENV, Path::new("2")),
    ]);
    request(&daemon.socket, json!({"cmd": "new-workspace", "name": "shown-full"}));
    let surface =
        tab_named(&daemon.socket, "shown-full")["surface"].as_u64().expect("the tab has a surface");
    request(&daemon.socket, json!({"cmd": "restart-tab", "surface": surface}));
    assert_kept_without_pty(&start_ended(&daemon.socket, "shown-full"));
    assert_a_need_does_not_try_again(&daemon.socket, "shown-full", surface);

    request(&daemon.socket, json!({"cmd": "restart-tab", "surface": surface}));
    request(&daemon.socket, json!({"cmd": "read-screen", "surface": surface}));
    let tab = tab_named(&daemon.socket, "shown-full");
    assert_eq!(tab["dead"], false, "Restart did not start the tab once a PTY was free: {tab}");
    let surface = tab["surface"].as_u64().expect("the started tab has a surface");
    daemon.track(surface);
    send(&daemon.socket, surface, "echo restarted-$((40 + 2))");
    screen_contains(&daemon.socket, surface, "restarted-42");
}
