//! The resource matrix's terminal phase: quiet output, screen reads and
//! copying, notification and agent-state reporting, and key delivery.
//! Uses the existing terminal and its raw surface ID.

use super::{
    HeadlessServer, assert_success, cli, json_cli, json_output, raw_json, wait_for_screen,
};

pub(super) fn check(server: &HeadlessServer, terminal: &str, surface: u64) {
    let marker = format!("cmux_cli_marker_{}", std::process::id());
    let send = cli(
        server,
        &["--quiet", "terminal", terminal, "write", "--text", &format!("echo {marker}\r")],
    );
    assert_success(&send);
    assert!(send.stdout.is_empty(), "--quiet mutation wrote output");
    let screen = wait_for_screen(server, terminal, &marker);
    assert!(screen.contains(&marker), "screen did not contain marker; got {screen:?}");

    let ids =
        raw_json(server, serde_json::json!({"id":"surface-ids","cmd":"ids","kind":"surface"}));
    assert!(ids["ids"].as_array().unwrap().iter().any(|item| item["id"].as_u64() == Some(surface)));

    let copied = json_cli(server, &["terminal", terminal, "copy", "--mode", "screen"]);
    assert_success(&copied);
    assert!(json_output(&copied)["text"].as_str().unwrap().contains(&marker));

    let notify = json_cli(server, &["notification", "create", "--title", "Build", "--body", "ok"]);
    assert_success(&notify);
    assert!(json_output(&notify)["value"]["id"].as_str().unwrap().starts_with("notification_"));

    let report = json_cli(
        server,
        &[
            "agent",
            "report",
            "--terminal",
            terminal,
            "--state",
            "idle",
            "--source",
            "socket",
            "--source-session",
            "cli",
        ],
    );
    assert_success(&report);
    let agents = json_cli(server, &["agent", "list", "--terminal", terminal]);
    assert_success(&agents);
    let agents = json_output(&agents);
    assert_eq!(agents[0]["state"].as_str(), Some("idle"));
    let counted = json_cli(server, &["agent", "list", "--terminal", terminal, "--counts"]);
    assert_success(&counted);
    let counted = json_output(&counted);
    assert_eq!(counted["agents"][0]["state"].as_str(), Some("idle"));
    assert_eq!(counted["counts"]["idle"], 1);

    let send_key = cli(server, &["--quiet", "terminal", terminal, "keys", "enter"]);
    if !send_key.status.success() {
        assert_eq!(send_key.status.code(), Some(1));
        assert!(
            String::from_utf8_lossy(&send_key.stderr)
                .contains("the external effect may have run before its outcome was recorded"),
            "unexpected key delivery failure: {}",
            String::from_utf8_lossy(&send_key.stderr)
        );
    }
    assert!(send_key.stdout.is_empty(), "--quiet key delivery wrote output");
}
