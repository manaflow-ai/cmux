//! PTYs ran out after an update (2026-12-06, Lawrence's Mac): a daemon that adopted the holder's
//! shells saw none of them at a prompt, so the PTY reclaim could park none (`NoPrompt`) and 434
//! shells of untouched tabs kept the machine's 511 PTYs. The holder hands a restarted daemon a
//! VT replay of each screen (its last snapshot) plus the output since; the replay carries no
//! OSC 133 marks, and a shell that printed 64 KiB since it drew its prompt has its snapshot past
//! the prompt's mark. The rule: a shell at its prompt is still at its prompt after a restart.
//! Part of `holder_terminals.rs`; it uses that file's helpers.

use super::exited_ptys::{find_terminal, v2};
use super::*;

/// One line of 80 digits, 1,000 times: 81 KiB, past the holder's idle snapshot threshold
/// (64 KiB), so the snapshot is past the prompt's mark however the reader cut the stream.
const BURST: &str = "i=0; while [ $i -lt 1000 ]; do printf '%080d\\n' 0; i=$((i+1)); done";

#[test]
fn a_shell_at_its_prompt_is_at_its_prompt_after_the_daemon_restarts() {
    let mut daemon = Daemon::start();
    let workspace = v2(
        &daemon.socket,
        "workspace.create",
        json!({"name": "adopted-prompt", "initial_content": "empty"}),
        "ap-workspace",
    )["value"]["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    // A shell with integration: a burst of output, its prompt (OSC 133 A), more output, then it
    // waits at that prompt.
    let script =
        format!("{BURST}; printf '\\033]133;A\\007$ '; {BURST}; printf 'AT-PROMPT'; read line");
    let run = v2(
        &daemon.socket,
        "workspace.run",
        json!({"workspace": workspace, "argv": ["/bin/sh", "-c", script], "on_exit": "keep"}),
        "ap-run",
    );
    let terminal = run["value"]["terminal_id"].as_str().unwrap().to_string();
    let surface = running_surface(&daemon.socket, &terminal);
    daemon.track(surface);
    screen_contains(&daemon.socket, surface, "AT-PROMPT");
    let prompt_of = |socket: &Path, key: &str| {
        let listed = v2(socket, "terminal.list", json!({"workspace": workspace}), key);
        find_terminal(&listed, &terminal)
            .unwrap_or_else(|| panic!("terminal {terminal} is not listed: {listed}"))["extra"]
            ["prompt"]
            .clone()
    };
    let before = prompt_of(&daemon.socket, "ap-list-before");
    assert!(!before.is_null(), "the shell drew its prompt, the daemon must see it");
    // The reader sends the holder its snapshot once the stream is idle; let it.
    std::thread::sleep(Duration::from_secs(2));

    daemon.sigkill();
    daemon.restart();
    let surface = running_surface(&daemon.socket, &terminal);
    screen_contains(&daemon.socket, surface, "AT-PROMPT");
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut after = Value::Null;
    for attempt in 0.. {
        after = prompt_of(&daemon.socket, &format!("ap-list-after-{attempt}"));
        if !after.is_null() || Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    eprintln!("prompt before the restart: {before}, after: {after}");
    assert!(
        !after.is_null(),
        "the adopted shell sits at its prompt, but the restarted daemon sees none \
         (before: {before}): the PTY reclaim can never park it"
    );
    assert_eq!(after, before, "the prompt keeps its time across the restart");
}
