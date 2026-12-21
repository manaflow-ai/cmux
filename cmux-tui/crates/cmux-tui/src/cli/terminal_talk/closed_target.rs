//! The send's terminal lookup, with the closed history behind it: a `term_` id no terminal has
//! any more says it was closed and names its reopen when the closed history has it, else the list
//! command (wire/closed_hint.rs). A failed lookup keeps the plain answer.

use serde_json::{Value, json};

use super::send::{Daemon, SendFailure, find_terminal as find_live, plan};
use cmux_json::JsonSet as _;

/// The terminal `target` names in `snapshot`, as [`find_live`]; a `selector.not_found` for a
/// `term_` id carries the closed-history hint.
pub(super) fn find<'a, B: Daemon + ?Sized>(
    backend: &B,
    session: Option<&str>,
    snapshot: &'a Value,
    target: &str,
) -> Result<&'a Value, SendFailure> {
    find_live(snapshot, target)
        .map_err(|failure| closed_terminal_hint(backend, session, target, failure))
}

fn closed_terminal_hint<B: Daemon + ?Sized>(
    backend: &B,
    session: Option<&str>,
    target: &str,
    mut failure: SendFailure,
) -> SendFailure {
    if failure.failure.error.get("code").and_then(Value::as_str) != Some("selector.not_found")
        || !target.starts_with("term_")
    {
        return failure;
    }
    let Ok(closed) = plan(&["closed", "list"]).and_then(|plan| Ok(backend.request(session, plan)?))
    else {
        return failure;
    };
    let items = closed.as_array().map(Vec::as_slice).unwrap_or_default();
    failure.failure.error.set(
        "message",
        json!(super::super::wire::closed_hint::not_found_message("terminal", target, items)),
    );
    failure
}
