//! Cmd-W on a tab running htop flashed after an update: the app took the tab out in the key's turn and
//! brought it back with its question, because the daemon that adopted the holder's shells saw no running
//! command. The holder hands a restarted daemon a VT replay of each screen plus the output since; the
//! replay carries no OSC 133 marks, so a command that drew more than the holder's ring since it started had
//! its `C` mark in neither. The rule: a running command is still running after a restart, with the same
//! start time. `adopted_prompt.rs` holds the same rule for a shell at its prompt. Part of
//! `holder_terminals.rs`; it uses that file's helpers.

use super::exited_ptys::{find_terminal, v2};
use super::*;

/// More than the holder's 1 MiB ring, drawn over one row as htop redraws its screen: a restart then starts
/// from the holder's replay, past the command's `C` mark.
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
    // A shell with integration: its prompt (OSC 133 A), the command it runs (OSC 133 C), then the
    // command's output, and it goes on running (`cat`).
    let script =
        format!("printf '\\033]133;A\\007$ htop\\r\\n\\033]133;C\\007'; {FLOOD}; exec cat");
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
    let busy_of = |socket: &Path, key: &str| {
        let listed = v2(socket, "terminal.list", json!({"workspace": workspace}), key);
        find_terminal(&listed, &terminal)
            .unwrap_or_else(|| panic!("terminal {terminal} is not listed: {listed}"))["extra"]
            ["busy"]
            .clone()
    };
    let before = busy_of(&daemon.socket, "ac-list-before");
    assert!(!before.is_null(), "the shell reported its command, the daemon must see it");
    // An echo after the output: the reader went idle and handed the holder its snapshot (the prologue a
    // restart replays) before it read this.
    send(&daemon.socket, surface, "synced");
    screen_contains(&daemon.socket, surface, "synced");

    daemon.sigkill();
    daemon.restart();
    let surface = running_surface(&daemon.socket, &terminal);
    screen_contains(&daemon.socket, surface, "DREW");
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut after = Value::Null;
    for attempt in 0.. {
        after = busy_of(&daemon.socket, &format!("ac-list-after-{attempt}"));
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
    assert_eq!(after, before, "the running command keeps its start time across the restart");
}
