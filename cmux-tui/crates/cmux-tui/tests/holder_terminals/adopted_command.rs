//! Cmd-W on a tab running htop flashed after an update: the app took the tab out in the key's turn and
//! brought it back with its question, because the daemon that adopted the holder's shells saw no running
//! command. The holder hands a restarted daemon a VT replay of each screen plus the output since; the
//! replay carries no OSC 133 marks, so a command that drew more than the holder's ring since it started had
//! its `C` mark in neither. The rule: a running command is still running after a restart, with the same
//! start time. `adopted_prompt.rs` holds the same rule for a shell at its prompt. Part of
//! `holder_terminals.rs`; it uses that file's helpers.

use super::exited_ptys::{find_terminal, v2};
use super::*;

/// More output than the holder's 1 MiB ring after the command's `C` mark, on rows 5 and 6: the reader
/// snapshots the screen for the holder after the mark, and the mark leaves the ring, so a restart starts
/// from a replay that holds no mark.
const FLOOD: &str = r#"yes "$(printf '\033[5;1H')bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" | head -c 2200000; printf '\033[6;1HDREW'"#;

#[test]
fn a_running_command_is_running_after_the_daemon_restarts() {
    let mut daemon = Daemon::start();
    let workspace = v2(
        &daemon.socket,
        "workspace.create",
        json!({"name": "adopted-command", "initial_content": "empty"}),
        "ac-workspace",
    )["value"]["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    // A shell with integration: its prompt (OSC 133 A), the command it runs (OSC 133 C), which takes
    // the alternate screen as htop does, draws, and goes on running (`cat`).
    let script = format!(
        "printf '\\033]133;A\\007$ htop\\r\\n\\033]133;C\\007\\033[?1049h'; {FLOOD}; exec cat"
    );
    let run = v2(
        &daemon.socket,
        "workspace.run",
        json!({"workspace": workspace, "argv": ["/bin/sh", "-c", script], "on_exit": "keep"}),
        "ac-run",
    );
    let terminal = run["value"]["terminal_id"].as_str().unwrap().to_string();
    let surface = running_surface(&daemon.socket, &terminal);
    daemon.track(surface);
    screen_contains(&daemon.socket, surface, "DREW");
    let activity_of = |socket: &Path, key: &str| {
        let listed = v2(socket, "terminal.list", json!({"workspace": workspace}), key);
        find_terminal(&listed, &terminal)
            .unwrap_or_else(|| panic!("terminal {terminal} is not listed: {listed}"))["extra"]
            ["activity"]
            .clone()
    };
    let before = activity_of(&daemon.socket, "ac-list-before");
    assert_eq!(before["state"], "in_use", "htop takes the terminal for interaction: {before}");
    // An echo after the output: a snapshot taken after the `C` mark reached the holder before the kill.
    send(&daemon.socket, surface, "synced");
    screen_contains(&daemon.socket, surface, "synced");

    daemon.sigkill();
    daemon.restart();
    let surface = running_surface(&daemon.socket, &terminal);
    screen_contains(&daemon.socket, surface, "DREW");
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut after = Value::Null;
    for attempt in 0.. {
        after = activity_of(&daemon.socket, &format!("ac-list-after-{attempt}"));
        if !after.is_null() || Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(100)); // test harness polling the daemon
    }
    assert!(
        !after.is_null(),
        "the adopted shell runs a command, but the restarted daemon sees none (before: {before}): \
         Cmd-W takes its tab out and brings it back with the question"
    );
    assert_eq!(
        after, before,
        "the running command keeps its state and start time across the restart"
    );
}
