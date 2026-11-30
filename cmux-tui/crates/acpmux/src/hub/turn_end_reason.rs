//! Why a turn ended, carried on its `turn_end` and `turn_result` as `endReason`, so the chat
//! never reads "You stopped" for a turn the person did not stop (Leo: "this wasn't an i
//! stopped case though"). The first cause noted for a turn wins:
//!
//! - `person_stop`: the person's Stop (`cancel.rs` `person_stop`).
//! - `message`: acpmux stopped the agent's step so it reads a message (`urgent_steer.rs`).
//! - `stop`: anything else that cancelled it (an agent, a route switch, a policy change).
//! - `capacity`: the model had no capacity: the turn failed for it, or it was waiting on a
//!   busy model (`turn_retrying` with the busy line) when it was cut for a message.
//! - `rate_limit`: the account's usage limit ended it.
//! - `error`: any other failure.
//! - `fork`: a fork's copy of the running turn (`fork.rs`).
//!
//! `completed` turns carry none.

use serde_json::Value;

use super::session::Session;

/// What one session knows about its running turn's end (module docs).
#[derive(Debug, Default)]
pub(crate) struct EndCause {
    /// The turn and the first cause noted for it.
    cause: Option<(String, &'static str)>,
    /// The turn last heard waiting on a busy model.
    busy: Option<String>,
}

/// Notes `cause` for `turn`, unless one is noted for it already.
pub(super) fn note(session: &Session, turn: &str, cause: &'static str) {
    let mut c = session.end_cause.lock().unwrap_or_else(|e| e.into_inner());
    if c.cause.as_ref().is_none_or(|(t, _)| t != turn) {
        c.cause = Some((turn.to_owned(), cause));
    }
}

/// Notes that `turn` waits on a busy model (`turn_retry.rs`).
pub(super) fn note_busy(session: &Session, turn: &str) {
    session.end_cause.lock().unwrap_or_else(|e| e.into_inner()).busy = Some(turn.to_owned());
}

/// The `endReason` of `msg`, a turn's `turn_result` (or `turn_end`): None for a completed turn.
/// Reads the notes for its turn without clearing them, so `turn_end` and `turn_result` agree.
pub(super) fn reason(session: &Session, msg: &Value) -> Option<&'static str> {
    let turn = msg.get("turnId").and_then(Value::as_str).unwrap_or_default();
    let c = session.end_cause.lock().unwrap_or_else(|e| e.into_inner());
    let noted = c.cause.as_ref().filter(|(t, _)| t == turn).map(|(_, r)| *r);
    let busy = !turn.is_empty() && c.busy.as_deref() == Some(turn);
    drop(c);
    judge(msg, noted, busy)
}

/// [`reason`]'s rule, apart from the session for its tests.
pub(super) fn judge(msg: &Value, noted: Option<&'static str>, busy: bool) -> Option<&'static str> {
    let status = msg.get("status").and_then(Value::as_str);
    let stop = msg.get("stopReason").and_then(Value::as_str);
    if status == Some("failed") {
        let error = msg
            .get("error")
            .and_then(|e| {
                e.as_str()
                    .map(str::to_owned)
                    .or_else(|| e.get("message").and_then(Value::as_str).map(str::to_owned))
            })
            .unwrap_or_default();
        return Some(failed_reason(&error, busy));
    }
    let cancelled = status == Some("cancelled") || (status.is_none() && stop == Some("cancelled"));
    if !cancelled {
        return None;
    }
    if msg.get("detail").and_then(Value::as_str) == Some("forked") {
        return Some("fork");
    }
    match noted {
        // The person's Stop is theirs even while the model was busy.
        Some("person_stop") => Some("person_stop"),
        Some(_) | None if busy => Some("capacity"),
        Some(cause) => Some(cause),
        // A step cut for a message that carried on into the next turn.
        None if msg.get("carriedTo").is_some_and(|v| !v.is_null()) => Some("message"),
        None => Some("stop"),
    }
}

fn failed_reason(error: &str, busy: bool) -> &'static str {
    // The gateway's spent pool ("no non-exhausted claude accounts") is capacity, not a limit.
    if crate::turn_errors::is_capacity_error(error) {
        "capacity"
    } else if crate::turn_errors::is_usage_limit_error(error) {
        "rate_limit"
    } else if busy {
        "capacity"
    } else {
        "error"
    }
}

/// Inserts `endReason` into `msg` when its turn has one.
pub(super) fn stamp(session: &Session, msg: &mut Value) {
    if let (Some(r), Some(o)) = (reason(session, msg), msg.as_object_mut()) {
        o.entry("endReason").or_insert(Value::from(r));
    }
}

#[cfg(test)]
mod tests {
    use super::judge;
    use serde_json::json;

    #[test]
    fn only_the_persons_stop_is_theirs() {
        let cut = json!({"status": "cancelled", "stopReason": "cancelled", "turnId": "t"});
        assert_eq!(judge(&cut, Some("person_stop"), false), Some("person_stop"));
        assert_eq!(judge(&cut, Some("person_stop"), true), Some("person_stop"));
        assert_eq!(judge(&cut, Some("message"), false), Some("message"));
        assert_eq!(judge(&cut, Some("message"), true), Some("capacity"));
        assert_eq!(judge(&cut, None, true), Some("capacity"));
        assert_eq!(judge(&cut, None, false), Some("stop"));
        let carried = json!({"status": "cancelled", "carriedTo": "p2", "turnId": "t"});
        assert_eq!(judge(&carried, None, false), Some("message"));
        let forked = json!({"status": "cancelled", "detail": "forked"});
        assert_eq!(judge(&forked, Some("person_stop"), false), Some("fork"));
    }

    #[test]
    fn failures_name_their_cause() {
        let busy =
            json!({"status": "failed", "error": "API Error: 529 {\"type\":\"overloaded_error\"}"});
        assert_eq!(judge(&busy, None, false), Some("capacity"));
        let other = json!({"status": "failed", "error": "tool exploded"});
        assert_eq!(judge(&other, None, false), Some("error"));
        assert_eq!(judge(&other, None, true), Some("capacity"));
        let done = json!({"status": "completed", "stopReason": "end_turn"});
        assert_eq!(judge(&done, Some("message"), true), None);
    }
}
