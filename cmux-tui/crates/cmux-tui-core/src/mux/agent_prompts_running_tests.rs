//! `extra.agent_running` of a public terminal value.

use super::*;
use serde_json::json;

const TERMINAL: &str = "term_a";

fn shown(terminal: Value, listed: bool) -> Value {
    let last =
        LastSession { session: "5b0e7c1e-0d6c".into(), harness: Some("claude".into()), listed };
    with_agent_session(terminal, &HashMap::from([(TERMINAL.to_string(), last)]))
}

/// 2026-12-24: terminals at a bare shell prompt still said `"agent": "claude"`, and nothing in
/// the value told a dead agent from a running one.
#[test]
fn a_terminal_whose_agent_ended_keeps_its_session_and_says_it_does_not_run() {
    let ended = shown(json!({"id": TERMINAL, "running": true}), false);
    assert_eq!(ended["extra"]["agent_running"], false);
    assert_eq!(ended["extra"]["agent"], "claude");
    assert_eq!(ended["extra"]["agent_session_id"], "5b0e7c1e-0d6c");
    assert_eq!(
        shown(json!({"id": TERMINAL, "running": true}), true)["extra"]["agent_running"],
        true
    );
}

#[test]
fn a_killed_agent_the_roster_still_lists_does_not_run_once_its_shell_waits() {
    let at_prompt =
        json!({"id": TERMINAL, "running": true, "extra": {"prompt": {"since_ms": "7"}}});
    assert_eq!(shown(at_prompt, true)["extra"]["agent_running"], false);
    let exited = json!({"id": TERMINAL, "running": false});
    assert_eq!(shown(exited, true)["extra"]["agent_running"], false);
}

#[test]
fn a_terminal_that_never_ran_an_agent_says_nothing() {
    let plain = with_agent_session(json!({"id": TERMINAL, "running": true}), &HashMap::new());
    assert_eq!(plain, json!({"id": TERMINAL, "running": true}));
}
