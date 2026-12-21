//! A Chief host ends its own idle turn sessions that no turn holds when it
//! connects (2026-12-14: a lane host listed 27 idle `optchat-*` turn
//! sessions of one Chief, each left by an update's handoff, all counted
//! against the host's session cap). It never ends a busy or closed one, the
//! kept one, another Chief's or a compactor's.

use crate::common;

use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::brain::Input;
use serde_json::json;

fn row(id: &str, status: &str, chief: &str, role: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(json!({
        "sessionId": id, "name": format!("optchat-{chief}-{id}"), "status": status,
        "harness": "claude", "tags": {"cmux.chief": chief, "cmux.chief.role": role}
    }))
    .unwrap()
}

#[test]
fn connecting_ends_only_this_chiefs_idle_turn_sessions_no_turn_holds() {
    let mut h = Harness::new(default_script());
    // `common::settings` names this Chief `h0me`.
    h.brain.step(Input::from(AgentEvent::Up(vec![
        row("left-1", "idle", "h0me", "turn"),
        row("left-2", "idle", "h0me", "turn"),
        row("busy", "running", "h0me", "turn"),
        row("asking", "waiting", "h0me", "turn"),
        row("closed", "closed", "h0me", "turn"),
        row("other", "idle", "0ther", "turn"),
        row("compactor", "idle", "h0me", "compactor"),
    ])));
    let ended = h.agents.inner.lock().unwrap().ended.clone();
    assert_eq!(ended, vec!["left-1".to_owned(), "left-2".to_owned()]);
}
