//! What became of a tab close whose answer did not say. A `browser <tab> close`
//! that timed out or lost its answer printed only "The change may still apply.
//! To retry it safely, run the same command with --idempotency-key …", with no
//! outcome (2026-12-15). The CLI now asks the app, on a new connection (the
//! old one may still carry the late answer), whether the tab is there: gone is
//! the outcome the close wanted, so the command succeeds and says so; still
//! there is said beside the retry note; no answer leaves the note as it was.

use serde_json::{Value, json};

use super::{GlobalArgs, READ_TIMEOUT};

/// The tab's state after a close with no outcome.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum AfterClose {
    /// The app no longer has the tab: it closed.
    Closed,
    /// The app still has the tab.
    Open,
    /// The app did not say.
    Unknown,
}

/// Whether `method` closes the tab `params` names, so an unknown outcome is read back.
pub(super) fn closes_a_tab(method: &str, params: &Value) -> bool {
    method == "browser.page.close" && tab(params).is_some()
}

fn tab(params: &Value) -> Option<&str> {
    params.get("tab").and_then(Value::as_str).filter(|tab| !tab.is_empty())
}

/// Reads whether the tab `params` names is still there.
pub(super) fn read(global: &GlobalArgs, params: &Value) -> AfterClose {
    let Some(tab) = tab(params) else { return AfterClose::Unknown };
    let Ok(mut stream) = super::connect_command_or_wait(global) else { return AfterClose::Unknown };
    let answer = super::wait::request(
        global,
        &mut stream,
        "browser.page.state",
        &json!({ "tab": tab }),
        Some(READ_TIMEOUT),
    );
    classify(&answer)
}

/// The tab's state from the answer to `browser.page.state` (pure).
pub(super) fn classify(answer: &Result<Result<Value, Value>, Value>) -> AfterClose {
    match answer {
        Ok(Ok(_)) => AfterClose::Open,
        Ok(Err(error)) if error.get("code").and_then(Value::as_str) == Some("not_found") => {
            AfterClose::Closed
        }
        _ => AfterClose::Unknown,
    }
}

/// The answer printed for a close that did take: the tab and `closed: true`.
pub(super) fn closed_answer(params: &Value) -> Value {
    json!({ "tab": tab(params), "closed": true })
}

/// The line a person reads when the tab is still open after a close with no outcome.
pub(super) fn still_open_note(params: &Value) -> String {
    format!("The tab {} is still open.", tab(params).unwrap_or_default())
}
