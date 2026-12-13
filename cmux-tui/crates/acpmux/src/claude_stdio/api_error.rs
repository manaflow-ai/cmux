//! A turn Claude Code ends with its own API error as the reply.
//!
//! Claude Code reports a request it gave up on as an assistant line of its own
//! (`"is_api_error_message": true`, model `<synthetic>`, text "API Error: ..."), then a result.
//! Usually that result says `is_error: true` and acpmux fails the turn, so the capacity resume
//! continues it (`hub/auto_resume.rs`). Some results say `is_error: false`, `subtype: success`:
//! the turn then read as an answer, and a chat whose last words were "API Error: Repeated 529
//! Overloaded errors" sat idle with nothing to wake it (gcp-agent-lane-13, 2026-11-24 22:05Z and
//! 22:10Z; Leo: "i wonder what will happen with claudes on vms... do they get stranded!?").
//! Such a result is the turn's failure, with the error's text, whatever its flags say.

use serde_json::Value;

/// The text of `line` when it is Claude Code's own API error line on the chat's main loop: an
/// assistant line marked `is_api_error_message`, or a `<synthetic>` one whose text starts with
/// "API Error". None for any other line, a subagent's included (its own turn handles it).
pub(crate) fn text(line: &Value) -> Option<String> {
    if line.get("parent_tool_use_id").and_then(Value::as_str).is_some() {
        return None;
    }
    assistant_text(line)
}

/// An explicitly synthetic API error, before routing it to its own main or helper turn.
pub(super) fn assistant_text(line: &Value) -> Option<String> {
    if line.get("type").and_then(Value::as_str) != Some("assistant") {
        return None;
    }
    let said: String = line
        .pointer("/message/content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|c| c.get("type").and_then(Value::as_str) == Some("text"))
        .filter_map(|c| c.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("");
    let said = said.trim();
    let flagged = line.get("is_api_error_message").and_then(Value::as_bool) == Some(true);
    let synthetic = line.pointer("/message/model").and_then(Value::as_str) == Some("<synthetic>");
    if !(flagged || (synthetic && said.starts_with("API Error"))) {
        return None;
    }
    if !said.is_empty() {
        return Some(said.to_owned());
    }
    // A line whose text was left out: what its fields still say.
    let status = line.get("api_error_status").and_then(Value::as_u64);
    let kind = line.get("error").and_then(Value::as_str);
    Some(match (status, kind) {
        (Some(status), Some(kind)) => format!("API Error: {status} {kind}"),
        (Some(status), None) => format!("API Error: {status}"),
        (None, Some(kind)) => format!("API Error: {kind}"),
        (None, None) => "API Error".to_owned(),
    })
}

/// A generic task end must not erase that same helper's explicit upstream error. A new
/// diagnostic always wins; neither the parent's error nor another helper's is consulted.
pub(super) fn subagent_failure<'a>(summary: &'a str, last: Option<&'a str>) -> &'a str {
    let generic = summary.trim().trim_end_matches('.').to_ascii_lowercase();
    if matches!(
        generic.as_str(),
        "" | "agent terminated" | "agent terminated early" | "subagent failed"
    ) {
        last.unwrap_or(summary)
    } else {
        summary
    }
}

/// The error a result ends its turn with, if it fails it: `None` when the result says nothing
/// went wrong and the turn's last assistant line (`last`, [`text`]) was not an API error.
/// A result's own text wins when it names the error (Claude Code puts it there too).
pub(super) fn failure(result: &Value, last: Option<String>) -> Option<String> {
    let own = result.get("result").and_then(Value::as_str).map(str::trim).unwrap_or("");
    if own.starts_with("API Error") {
        return Some(own.to_owned());
    }
    last
}

/// The error codes Claude Code ends a finished turn with that fail none of it: auto mode did not
/// run a call it could not check (`[auto_mode_unchecked]`, 2.1.337). The call's own row already
/// says it was refused, and the agent read why and answered after it.
const SOFT_CODES: [&str; 1] = ["[auto_mode_unchecked]"];

/// The `errors` of a result that says `is_error` on a turn that still ended as an answer: a
/// `success` that stopped at `end_turn`, each of whose errors is one of [`SOFT_CODES`]. None for
/// any other result. Such a turn is the reply, not a failure: read as one, the pane drew "ran into
/// a problem and stopped" with the reply itself as the error, and Continue told the agent its
/// turn was cut off (2026-12-06, a background Bash call acpmux's own hook rewrote).
pub(crate) fn soft_errors(result: &Value) -> Option<Vec<String>> {
    let said = |key: &str| result.get(key).and_then(Value::as_str);
    if result.get("is_error").and_then(Value::as_bool) != Some(true)
        || said("subtype") != Some("success")
        || said("stop_reason") != Some("end_turn")
    {
        return None;
    }
    let errors: Vec<String> = result
        .get("errors")?
        .as_array()?
        .iter()
        .map(|e| e.as_str().map(str::to_owned))
        .collect::<Option<_>>()?;
    let soft = |e: &String| SOFT_CODES.iter().any(|code| e.trim_end().ends_with(code));
    (!errors.is_empty() && errors.iter().all(soft)).then_some(errors)
}

/// What a result says of its turn: the API error it fails with ([`failure`]), whether it fails
/// at all, and the soft errors of a turn that ended as its reply ([`soft_errors`]). `is_error`
/// with a success subtype is how Claude reports a usage limit or an API refusal: a failed turn,
/// not a reply. So is a "success" right after Claude Code's own API error line (`last`, [`text`]).
/// A finished turn whose only errors are soft is its reply; they go with the answer's `_meta`.
pub(super) fn verdict(
    result: &Value,
    last: Option<String>,
) -> (Option<String>, bool, Option<Vec<String>>) {
    let api_failure = failure(result, last);
    let soft = api_failure.is_none().then(|| soft_errors(result)).flatten();
    let flagged = result.get("is_error").and_then(Value::as_bool).unwrap_or(false);
    let is_error = (flagged && soft.is_none()) || api_failure.is_some();
    (api_failure, is_error, soft)
}
