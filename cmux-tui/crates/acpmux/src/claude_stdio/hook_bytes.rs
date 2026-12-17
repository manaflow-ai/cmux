//! Hook bytes per turn (RFD 0179 build 10): how much text hooks put in the model's context
//! during a turn, by hook event, on the prompt result's `_meta.claude.hookBytes` and from there
//! on the turn's `turn_result` (`hub/turn_usage.rs`). Every byte a hook adds is paid for on each
//! later call that reads the context again, so this is the session's overhead as a ledger line.
//!
//! Two sources, the same rule for both: what a hook hands back as
//! `hookSpecificOutput.additionalContext`, and for `UserPromptSubmit` and `SessionStart` a plain
//! (non-JSON) stdout, which Claude Code also adds to the context.
//! - Command hooks (the person's and the fleet's `settings.json`): Claude Code reports each run as
//!   a `system/hook_response` line, which it streams only under `--include-hook-events`
//!   (`spawn_plan`). Those lines and their `hook_started` are counted here and left out of the
//!   session's log and the client stream ([`unlogged`]): a PreToolUse with ten hooks would add
//!   twenty lines to every tool call, each carrying the hook's whole output.
//! - acpmux's own callback hooks (path rules, dir rules, dedupe, the session tools): their
//!   answers go to Claude's stdin as `control_response` lines, counted as they are taken
//!   (`Translator::take_stdin_replies`) under the event they answered.
//!
//! A `SessionStart` hook runs before the first prompt: its bytes go on the first turn. A turn
//! that no hook added to records nothing.

use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::sync::Mutex;

/// The events whose plain stdout Claude Code adds to the context (its hooks docs: "stdout is
/// added as context" for these two; for the rest it shows only in the transcript view).
const PLAIN_STDOUT_EVENTS: &[&str] = &["UserPromptSubmit", "SessionStart"];

/// The source name for acpmux's own callback hooks, beside Claude Code's event names.
pub(super) const ACPMUX_SOURCE: &str = "acpmux";

/// Whether a raw Claude line is a hook-run report (`system/hook_*`), which the log and the
/// client stream leave out: what matters of it is counted here.
pub fn unlogged(raw: &Value) -> bool {
    raw.get("type").and_then(Value::as_str) == Some("system")
        && raw.get("subtype").and_then(Value::as_str).is_some_and(|s| s.starts_with("hook_"))
}

/// The bytes a `system/hook_response` put in the context, and its event.
pub(super) fn response_bytes(line: &Value) -> Option<(String, u64)> {
    if line.get("subtype").and_then(Value::as_str) != Some("hook_response") {
        return None;
    }
    // A failed or blocking hook's output is not context (a block's reason is the refusal).
    if line.get("exit_code").and_then(Value::as_i64).is_some_and(|c| c != 0) {
        return None;
    }
    let event = line.get("hook_event").and_then(Value::as_str).unwrap_or("?").to_owned();
    let stdout = line.get("stdout").or_else(|| line.get("output")).and_then(Value::as_str)?;
    let stdout = stdout.trim();
    if stdout.is_empty() {
        return None;
    }
    let bytes = match serde_json::from_str::<Value>(stdout) {
        Ok(Value::Object(output)) => context_len(&Value::Object(output)),
        // Plain text: context only for the events that take it.
        _ if PLAIN_STDOUT_EVENTS.contains(&event.as_str()) => stdout.len() as u64,
        _ => 0,
    };
    (bytes > 0).then_some((event, bytes))
}

/// The bytes an acpmux callback answer (a `control_response` to a `hook_callback`) adds, and the
/// event it names.
pub(super) fn reply_bytes(reply: &Value) -> Option<(String, u64)> {
    if reply.get("type").and_then(Value::as_str) != Some("control_response") {
        return None;
    }
    let output = reply.pointer("/response/response")?;
    let bytes = context_len(output);
    let event = output
        .pointer("/hookSpecificOutput/hookEventName")
        .and_then(Value::as_str)
        .unwrap_or(ACPMUX_SOURCE);
    (bytes > 0).then(|| (format!("{ACPMUX_SOURCE}:{event}"), bytes))
}

fn context_len(output: &Value) -> u64 {
    output
        .pointer("/hookSpecificOutput/additionalContext")
        .and_then(Value::as_str)
        .map_or(0, |text| text.len() as u64)
}

/// This turn's hook bytes so far, by source.
#[derive(Default)]
pub(super) struct HookBytes {
    turn: Mutex<BTreeMap<String, u64>>,
    pub(super) failures: super::hook_runs::HookFailureDeduper,
}

impl HookBytes {
    pub(super) fn add(&self, (source, bytes): (String, u64)) {
        if let Ok(mut turn) = self.turn.lock() {
            let n = turn.entry(source).or_default();
            *n = n.saturating_add(bytes);
        }
    }

    /// The turn's count, `{"total": N, "byEvent": {...}}`, and a fresh one for the next turn;
    /// None when no hook added to this one.
    pub(super) fn turn_ended(&self) -> Option<Value> {
        let turn = self.turn.lock().map(|mut t| std::mem::take(&mut *t)).unwrap_or_default();
        if turn.is_empty() {
            return None;
        }
        let total = turn.values().fold(0u64, |a, b| a.saturating_add(*b));
        let by: Map<String, Value> = turn.into_iter().map(|(k, v)| (k, json!(v))).collect();
        Some(json!({"total": total, "byEvent": by}))
    }
}
