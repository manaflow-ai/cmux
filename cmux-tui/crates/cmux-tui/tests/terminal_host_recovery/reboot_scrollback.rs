//! Scrollback across a real reboot (a1408, 2026-12-02: "The app relaunch
//! after the 12:41 reboot wiped terminal scrollback").
//!
//! A reboot does not stop the daemon before the terminal hosts: every
//! process gets SIGTERM at about the same time. A host can die while the
//! daemon still runs; the daemon then respawns that terminal at once (or
//! parks a hidden plain shell), and only after that does the daemon stop.
//! The next daemon must still restore the screen and scrollback the
//! terminal had before the reboot. The kill-all tests stop the daemon
//! first, so none of them covered this order.

use super::kill_all_restore::{
    RESPAWN_MARKER, production_harness, respawned_surface, start_shell_in, transcript,
};
use super::pty_custody::{kill_shell_then_host, send_line};
use super::*;
use cmux_tui_core::terminal_host_runtime::request_terminal_host_pty_custody;

/// The host record of `terminal_id` whose incarnation is not `old`.
fn host_record_of(
    harness: &RecoveryHarness,
    terminal_id: &str,
    old: Option<&str>,
) -> (PathBuf, TerminalHostRecord) {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let found = load_terminal_host_records(&harness.host_root())
            .unwrap_or_default()
            .into_iter()
            .find(|(_, record)| {
                record.terminal_id == terminal_id && Some(record.incarnation.as_str()) != old
            });
        if let Some(found) = found {
            return found;
        }
        assert!(Instant::now() < deadline, "{terminal_id} has no host record");
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// The id the host records carry for `terminal_id` (the resolved one).
fn internal_id(harness: &RecoveryHarness, terminal_id: &str) -> String {
    let resolved = request(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
    );
    resolved["terminal_id"].as_str().unwrap_or(terminal_id).to_string()
}

/// The resolved incarnation of `terminal_id` ("" when it has none).
fn incarnation_of(harness: &RecoveryHarness, terminal_id: &str) -> String {
    request(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
    )["terminal_incarnation"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

/// Kill every terminal host left (the shells first when a host still
/// answers), with no daemon.
fn kill_every_host(harness: &RecoveryHarness) {
    for (record_path, record) in
        load_terminal_host_records(&harness.host_root()).unwrap_or_default()
    {
        if let Ok(custody) = request_terminal_host_pty_custody(&record, &record_path) {
            // SAFETY: the shell of a harness-owned terminal host.
            unsafe { libc::kill(custody.child_pid as libc::pid_t, libc::SIGKILL) };
        }
        // SAFETY: the record PID is a harness-owned terminal host.
        unsafe { libc::kill(record.host_pid as libc::pid_t, libc::SIGKILL) };
    }
}

/// The lines of `before` that `after` does not hold in the same order.
fn missing_lines(before: &[String], after: &[String]) -> Vec<String> {
    let mut rest = after.iter();
    before
        .iter()
        .filter(|line| !line.is_empty())
        .filter(|line| !rest.any(|seen| seen == *line))
        .cloned()
        .collect()
}

/// Reboot order: the shell's host dies while the daemon runs, the daemon
/// respawns it, then the daemon and the new host die before the next
/// snapshot interval. The second respawn keeps every line of the first
/// screen and its scrollback.
#[test]
fn a_reboot_that_kills_the_host_before_the_daemon_keeps_the_scrollback() {
    let _exclusive = exclusive_process_test();
    let mut harness = production_harness("reboot-host-first");
    let home = harness.dir.clone();
    let (terminal_id, incarnation, surface) = start_shell_in(&harness, "reboot", &home);
    send_line(
        &harness.socket,
        surface,
        "seq -f 'reboot-line-%g' 1 400; printf 'reboot-%s\\n' done",
    );
    wait_for_screen(&harness.socket, surface, "reboot-done\n");
    std::thread::sleep(Duration::from_secs(2));
    let before = transcript(&harness, surface);
    assert!(before.iter().any(|line| line == "reboot-line-1"), "{before:#?}");

    // The host dies first; the daemon still runs and respawns it.
    let internal = internal_id(&harness, &terminal_id);
    let (record_path, record) = host_record_of(&harness, &internal, None);
    kill_shell_then_host(&record_path, &record);
    let respawned = respawned_surface(&harness, &terminal_id, &incarnation);
    wait_for_screen(&harness.socket, respawned, RESPAWN_MARKER);
    let second = incarnation_of(&harness, &terminal_id);
    let first_respawn = transcript(&harness, respawned);
    let lost_first = missing_lines(&before, &first_respawn);
    assert!(lost_first.is_empty(), "the first respawn lost {} lines", lost_first.len());

    // Then the daemon stops (SIGTERM) and the new host dies with it.
    host_record_of(&harness, &internal, Some(&record.incarnation));
    harness.terminate();
    kill_every_host(&harness);
    harness.restart();

    let surface = respawned_surface(&harness, &terminal_id, &second);
    wait_for_screen(&harness.socket, surface, RESPAWN_MARKER);
    let after = transcript(&harness, surface);
    let lost = missing_lines(&before, &after);
    assert!(
        lost.is_empty(),
        "after the reboot the terminal lost {} of {} lines (first lost: {:?}); after: {} lines",
        lost.len(),
        before.len(),
        lost.first(),
        after.len()
    );
}

fn workspace_tab(harness: &RecoveryHarness, name: &str) -> serde_json::Value {
    request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}))["workspaces"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|workspace| workspace["name"] == name)
        .and_then(first_tab)
        .cloned()
        .unwrap_or_else(|| panic!("workspace {name} has no tab"))
}

/// A default shell in a new workspace, started: (terminal id, surface).
fn new_default_shell(harness: &RecoveryHarness, name: &str) -> (String, u64) {
    let created = request(&harness.socket, serde_json::json!({"cmd":"new-workspace","name":name}));
    let surface = created["surface"].as_u64().expect("new-workspace returned no surface");
    request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}));
    let tab = workspace_tab(harness, name);
    let terminal_id = tab["terminal_id"].as_str().expect("the tab has no terminal id").to_string();
    (terminal_id, surface)
}

/// Reboot order for a hidden plain shell: its host dies while the daemon
/// runs (the daemon parks it), then the daemon stops and starts again. Its
/// first need after that shows every line it had.
#[test]
fn a_hidden_shell_parked_during_a_reboot_keeps_its_scrollback() {
    let _exclusive = exclusive_process_test();
    let mut harness = production_harness("reboot-hidden");
    let (hidden, surface) = new_default_shell(&harness, "hidden");
    send_line(
        &harness.socket,
        surface,
        "seq -f 'hidden-line-%g' 1 300; printf 'hidden-%s\\n' done",
    );
    wait_for_screen(&harness.socket, surface, "hidden-done\n");
    let (_front, _) = new_default_shell(&harness, "front");
    let index =
        request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}))["workspaces"]
            .as_array()
            .and_then(|all| all.iter().position(|workspace| workspace["name"] == "front"))
            .expect("no front workspace");
    request(&harness.socket, serde_json::json!({"cmd":"select-workspace","index":index}));
    std::thread::sleep(Duration::from_secs(2));
    let before = transcript(&harness, surface);
    assert!(before.iter().any(|line| line == "hidden-line-1"), "{before:#?}");

    let internal = internal_id(&harness, &hidden);
    let (record_path, record) = host_record_of(&harness, &internal, None);
    kill_shell_then_host(&record_path, &record);
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let tab = workspace_tab(&harness, "hidden");
        if tab["dead"] == true && tab["relaunch"]["on_show"] == true {
            break;
        }
        assert!(Instant::now() < deadline, "the hidden shell was not parked: {tab}");
        std::thread::sleep(Duration::from_millis(25));
    }
    harness.terminate();
    kill_every_host(&harness);
    harness.restart();

    let tab = workspace_tab(&harness, "hidden");
    let parked = tab["surface"].as_u64().expect("the parked tab has no surface");
    // Its first need (a scrollback read) starts it with its previous screen.
    let after = transcript(&harness, parked);
    let lost = missing_lines(&before, &after);
    assert!(
        lost.is_empty(),
        "the parked shell lost {} of {} lines (first lost: {:?}); after: {} lines",
        lost.len(),
        before.len(),
        lost.first(),
        after.len()
    );
}
