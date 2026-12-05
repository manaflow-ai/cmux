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

fn tab_named(socket: &Path, name: &str) -> Value {
    let tree = request(socket, json!({"cmd": "list-workspaces"}));
    tree["workspaces"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|workspace| workspace["name"] == name)
        .and_then(|workspace| {
            workspace["screens"].as_array()?.iter().find_map(|screen| {
                screen["panes"].as_array()?.iter().find_map(|pane| pane["tabs"].get(0).cloned())
            })
        })
        .unwrap_or_else(|| panic!("workspace {name} has no tab: {tree}"))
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
    assert_eq!(tab["dead"], true, "a terminal with no PTY reads alive: {tab}");
    assert_eq!(
        tab["end"]["launch_failure"], "pty_capacity_exhausted",
        "the end does not say the machine is out of PTYs: {tab}"
    );
    assert_eq!(tab["relaunch"]["on_show"], true, "the tab does not start on its next need: {tab}");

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
