//! `cmux cloud move` and `cmux cloud bring-back` wait for the move itself, not the app's 40 s
//! (`ActionDescriptor.resultDeadline`). A move copies the folder and the chat, and on a new Cloud
//! machine waits for it to boot: about 1.5 min on staging. Before, the CLI printed the app's
//! `timeout` (`state: in_progress`) at 40 s and exited 1 while the move went on and succeeded, so a
//! person or an agent ran the command again: a second move, and a stray Cloud workspace (the
//! first-time-user walk-through on staging, 2026-12-01).
//!
//! Now a run the app says is still going (`in_progress`, never `not_run`) is asked again under the
//! same idempotency key with `join_only` (`ControlRouter.keyed`): that joins the running move,
//! never starts a second one, and answers its end, or `in_progress` again after another 40 s.
//! The CLI says once on stderr that it waits, and ends with the move's own answer: its success
//! (exit 0) or its failure (exit 1), or [`MOVE_LIMIT`] with no end (the move goes on in the app; the
//! same command joins it again).

use serde_json::{Value, json};
use std::time::{Duration, Instant};

/// How long the CLI waits for a move the app has not finished. As `cmux move`'s wait
/// (`agent_move_cloud.rs` `ARRIVE_DEADLINE`).
pub(super) const MOVE_LIMIT: Duration = Duration::from_secs(20 * 60);
/// At most this many asks, whatever the clock says: each waits in the app up to 40 s, or
/// [`ASK_GAP`] when the app answers at once.
const MAX_ASKS: usize = 600;
/// The least time between two joins. A join the app answers at once (`in_progress` with no wait
/// of its own) is asked again only after this: 64 such answers used to end the wait in under a
/// second, and the CLI said the move was "still going after 20 minutes" 40 s after it began
/// (a Bring Back of a chat whose Cloud turn still ran, 2026-12-07).
pub(super) const ASK_GAP: Duration = Duration::from_secs(2);

/// The app's Move to Cloud and Bring Back Local, by their CLI and action names.
const MOVES: &[&str] = &["cloud move", "cloudMove", "cloud bring-back", "cloudBringBack"];

/// Whether `params` (an `action.run`) is a move this waits for: not already a join.
pub(super) fn waits(method: &str, params: &Value) -> bool {
    method == "action.run"
        && params
            .get("action")
            .and_then(Value::as_str)
            .is_some_and(|action| MOVES.contains(&action))
        && params.get("join_only") != Some(&Value::Bool(true))
        && params.get("idempotency_key").and_then(Value::as_str).is_some_and(|key| !key.is_empty())
}

/// Whether `error` says the run started and is still going (`in_progress`): a timeout of the
/// app's wait, never a refusal or a run that never started.
pub(super) fn still_going(error: &Value) -> bool {
    let data = error.get("data").unwrap_or(&Value::Null);
    if data.get("not_run") == Some(&Value::Bool(true))
        || data.get("state").and_then(Value::as_str) == Some("not_run")
    {
        return false;
    }
    data.get("state").and_then(Value::as_str) == Some("in_progress")
        || matches!(error.get("code").and_then(Value::as_str), Some("timeout" | "outcome_unknown"))
}

/// `params` as the join of its own run: the same key, `join_only`.
pub(super) fn join_params(params: &Value) -> Value {
    let mut again = params.clone();
    if let Some(fields) = again.as_object_mut() {
        fields.insert("join_only".to_owned(), json!(true));
    }
    again
}

/// The line said the moment a person's `cmux cloud move` or `cmux cloud bring-back` is sent, before the
/// app answers: a move is seconds to minutes, and a silent terminal reads as a hang (Leo: "it is
/// taking 40+ seconds with nothing happening"). Every route that starts a move says it started.
pub(super) fn start_note(params: &Value) -> String {
    let back = params
        .get("action")
        .and_then(Value::as_str)
        .is_some_and(|action| action.contains("bring") || action.contains("Bring"));
    let what = if back { "Bringing the chat back to this Mac" } else { "Moving the chat to Cloud" };
    format!("{what}: started; the app shows each step (Ctrl-C stops waiting, not the move).")
}

/// The note said once when the CLI starts waiting.
pub(super) fn note(params: &Value) -> String {
    let back = params
        .get("action")
        .and_then(Value::as_str)
        .is_some_and(|action| action.contains("bring") || action.contains("Bring"));
    let what = if back { "Bringing the chat back" } else { "Moving the chat to Cloud" };
    format!(
        "{what}: still going after the app's 40 s; waiting for it to finish (up to {} min). \
         Ctrl-C stops waiting, not the move.",
        MOVE_LIMIT.as_secs() / 60
    )
}

/// While `last` is a run still going, asks again (`ask`, a join) until it ends or `limit` passes.
/// `waiting` is called once, when the first answer is one still going. A join the app does not
/// know (an older app with no `join_only`, or a key it forgot) answers the first answer. `began`
/// is when the move was first asked for, so the unfinished answer names the real time it took;
/// `pause` waits out the rest of [`ASK_GAP`] after a join the app answered sooner.
pub(super) fn settle(
    first: Result<Value, Value>,
    limit: Duration,
    began: Instant,
    now: impl Fn() -> Instant,
    mut pause: impl FnMut(Duration),
    waiting: impl FnOnce(),
    mut ask: impl FnMut() -> Result<Result<Value, Value>, Value>,
) -> Result<Result<Value, Value>, Value> {
    let mut last = match first {
        Err(error) if still_going(&error) => error,
        other => return Ok(other),
    };
    waiting();
    let start = now();
    for _ in 0..MAX_ASKS {
        if now().saturating_duration_since(start) >= limit {
            break;
        }
        let asked = now();
        match ask()? {
            Ok(answer) => return Ok(Ok(answer)),
            Err(error) if still_going(&error) => last = error,
            Err(error) if unknown_join(&error) => return Ok(Err(last)),
            Err(error) => return Ok(Err(error)),
        }
        let took = now().saturating_duration_since(asked);
        let left = limit.saturating_sub(now().saturating_duration_since(start));
        let rest = ASK_GAP.saturating_sub(took).min(left);
        if !rest.is_zero() {
            pause(rest);
        }
    }
    Ok(Err(unfinished(&last, now().saturating_duration_since(began))))
}

/// The app does not know the join: no such keyed run, or no `join_only`.
fn unknown_join(error: &Value) -> bool {
    let code = error.get("code").and_then(Value::as_str);
    code == Some("idempotency_unknown")
        || (code == Some("invalid_params")
            && error
                .get("message")
                .and_then(Value::as_str)
                .is_some_and(|message| message.contains("join_only")))
}

/// How long `took` reads to a person: seconds under two minutes, else whole minutes.
fn spent(took: Duration) -> String {
    match took.as_secs() {
        secs @ 0..120 => format!("{secs} s"),
        secs => format!("{} min", secs / 60),
    }
}

/// The answer once the wait ends with the move still going: it goes on in the app. `took` is the
/// time since the move was asked for, as it really was, never the limit.
fn unfinished(last: &Value, took: Duration) -> Value {
    let key = last.pointer("/data/idempotency_key").cloned().unwrap_or(Value::Null);
    json!({
        "code": "cloud.move.unfinished",
        "message": format!(
            "the move is still going after {}; it goes on in cmux. Look at the chat, or run \
             the same command again to wait for it (it joins the same move, never a second one)",
            spent(took)
        ),
        "retryable": true,
        "data": {"state": "in_progress", "idempotency_key": key, "elapsedMs": took.as_millis() as u64},
    })
}

#[cfg(test)]
#[path = "move_wait_tests.rs"]
mod tests;
