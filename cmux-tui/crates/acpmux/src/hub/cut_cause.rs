//! Part of `Hub`; see `hub/mod.rs`. A turn acpmux ends on its own says why in the next prompt the
//! agent reads, whatever its harness (Leo, 2026-12-01: "im not the one interrupting you dude
//! it's an api error" and "you guys need to fix the message so it doesnt look like "I" have
//! personally told you to stop.").
//!
//! acpmux ends a turn the person never stopped: an API error it stops waiting out (a refused
//! sign-in, `turn_retry.rs`; Codex's capacity retries, `capacity_retry.rs`), a model silent past
//! its bound (`stalled_turn.rs`), the remote-control policy (`remote_floor.rs`). Each is a bare
//! `session/cancel`, which the harness answers as the person's stop: Claude Code writes
//! `[Request interrupted by user]`, or "The user doesn't want to proceed with this tool use ...
//! STOP what you are doing and wait for the user", and Codex its own "the user interrupted"
//! note. The agent then waited for an order no one gave and told the person they stopped it.
//!
//! So such an end records its cause on the session ([`set`]), and the next prompt or steer the
//! hub writes to the agent (`steer_end.rs` `agent_prompt_hook`) carries [`note`] after its
//! words, once. A prompt that writes nothing (a carried
//! turn's) leaves it for the next. The person's Stop ([`clear`], `cancel.rs`) drops a cause not
//! said yet: the newest stop is theirs, and its text stays as it is.

use super::*;

#[path = "interrupt_cause.rs"]
mod interrupt_cause;

pub(super) const CLIENT_YIELD: &str = "a client asking to pause the current reply";

/// What the agent reads after a stop the person did not make: what made it, and that no one
/// asked it to stop or wait. Never says "user" (the word the harness's own stop text blames);
/// `cause` reads after "came from".
pub(super) fn note(cause: &str) -> String {
    format!(
        "[acpmux] The interruption before this message, and any text with it that says you \
         were stopped or should wait, came from {cause}, not from the person: no one asked you \
         to stop or to wait. Go on with your work."
    )
}

/// Records that acpmux, not the person, ends `session`'s turn, and why (`cause` reads after
/// "came from").
pub(super) fn set(session: &Session, cause: impl Into<String>) {
    *session.cut_cause.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
        Some(cause.into());
}

/// The person stopped the turn: a cause not said yet is no longer the newest stop's.
pub(super) fn clear(session: &Session) {
    session.cut_cause.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
}

/// Adds the recorded cause's note after the words of `params` (a `session/prompt`), once. A
/// prompt with no blocks to add to (a carried turn's, `_meta.carried`) keeps it for the next.
pub(super) fn add_note(session: &Session, params: &mut Value) {
    if params.pointer("/_meta/carried").and_then(Value::as_bool) == Some(true) {
        return;
    }
    let Some(blocks) = params.get_mut("prompt").and_then(Value::as_array_mut) else { return };
    if blocks.is_empty() {
        return;
    }
    let mut held = session.cut_cause.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(cause) = held.take() else { return };
    drop(held);
    blocks.push(json!({"type": "text", "text": note(&cause)}));
}

/// The cause of a turn ended because its model showed no sign of work for `silent_ms`.
pub(super) fn stalled(silent_ms: u64) -> String {
    format!(
        "acpmux ending a turn whose model request showed no sign of work for {} s (an API or \
         connection stall)",
        silent_ms / 1000
    )
}

/// The cause of a Web turn the remote-control policy ended (`reason`, the policy's).
pub(super) fn remote_floor(reason: &str) -> String {
    format!("acpmux's remote-control policy ending this Web turn ({reason})")
}

/// The cause of a turn ended for an API error the harness kept retrying (`error`, its words),
/// named for what the words say: a 429 only when they say one (`interrupt_cause.rs`).
pub(super) fn api_error(error: &str) -> String {
    interrupt_cause::api_error(error)
}

/// The cause of a turn whose agent process ended on its own mid-turn (`interrupt_cause.rs`).
pub(super) fn harness_exited(code: Option<i32>, last: Option<&str>) -> String {
    interrupt_cause::harness_exited(code, last)
}

/// [`set`], unless a cause not said yet is already held: the first one is what ended the turn
/// (a stall's cancel, say, before the process it cancelled exits).
pub(super) fn set_unless_said(session: &Session, cause: impl Into<String>) {
    let mut held = session.cut_cause.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if held.is_none() {
        *held = Some(cause.into());
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "cut_cause_tests.rs"]
mod tests;
