//! Information from a live prompt answer or its saved outcome.
use serde_json::Value;
use std::time::{Duration, Instant};

pub(super) fn deadline() -> Instant {
    // Give the newly subscribed link a chance to catch up on events.
    Instant::now() + crate::acpmux_daemon::ACTIVE_LINK_WAIT + Duration::from_secs(2)
}

/// Only a live carry with a readable event stream can resume the normal
/// wait for a long tool. A disconnected daemon may still come back. If
/// the replacement answered but lacked the session or its events, leave
/// a short grace period for any final notification already in flight.
pub(super) fn carry_deadline(
    agents: &dyn crate::acpmux::AgentPort,
    session: &str,
    readable: bool,
    by: Instant,
) -> Option<Instant> {
    use cmux_chief::acp::SessionStatus;
    match agents.session(session) {
        Err(_) => Some(by),
        Ok(Some(s))
            if readable && matches!(s.status, SessionStatus::Running | SessionStatus::Waiting) =>
        {
            None
        }
        Ok(_) => Some(by.min(Instant::now() + Duration::from_secs(2))),
    }
}

/// Whether a prompt's answer ended its turn while Claude Code runs on into
/// a carried turn with a message steered in after its last answer
/// (`_meta.claude.carried`, acpmux `carried_turn.rs`).
pub(super) fn carried(answer: &Value) -> bool {
    answer
        .pointer("/_meta/claude/carried")
        .is_some_and(|c| !c.is_null())
}

/// Whether a prompt's answer is the end acpmux gave a turn itself
/// (`hub/cancel.rs` `forced_answer`: `cancelForced`, `restarted`).
pub(super) fn acpmux_forced_end(answer: &Value) -> bool {
    let mux = answer.pointer("/_meta/acpmux");
    ["cancelForced", "restarted"]
        .iter()
        .any(|k| mux.and_then(|m| m.get(*k)) == Some(&Value::Bool(true)))
}

/// Even a successful receipt is no reason to repeat a command if the
/// final event read loses its connection. Keep explicit stop reasons.
pub(super) fn error(answer: Result<Value, String>, fetched: Result<(), String>) -> Option<String> {
    match answer {
        Err(reason) => Some(reason),
        Ok(value) => value
            .get("stopReason")
            .and_then(Value::as_str)
            .and_then(crate::fold::stop_error)
            .or_else(|| fetched.err().map(|_| crate::acpmux::UNCONFIRMED.to_owned())),
    }
}
