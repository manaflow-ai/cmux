//! Information from a live prompt answer or its saved outcome.
use serde_json::Value;
use std::time::{Duration, Instant};

pub(super) fn deadline() -> Instant {
    // Give the newly subscribed link a chance to catch up on events.
    Instant::now() + crate::acpmux_daemon::ACTIVE_LINK_WAIT + Duration::from_secs(2)
}

/// A saved outcome can be for the preceding turn. A running session is
/// independent evidence of work even when the history RPC is unavailable.
pub(super) fn active(agents: &dyn crate::acpmux::AgentPort, session: &str) -> Result<bool, String> {
    use cmux_chief::acp::SessionStatus;
    agents.recovery_session(session).map(|row| {
        row.is_some_and(|s| matches!(s.status, SessionStatus::Running | SessionStatus::Waiting))
    })
}

/// A positive probe renews the wait across a gap. Neither a failed
/// connection nor a missing session may extend the handoff window.
pub(super) fn carry_deadline(
    agents: &dyn crate::acpmux::AgentPort,
    session: &str,
    readable: bool,
    by: Instant,
) -> Option<Instant> {
    match active(agents, session) {
        Err(_) => Some(by),
        Ok(true) if readable => None,
        Ok(true) => Some(deadline()),
        Ok(false) => Some(by.min(Instant::now() + Duration::from_secs(2))),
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
