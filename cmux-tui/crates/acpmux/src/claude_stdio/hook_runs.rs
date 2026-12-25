//! Hook runs in the transcript (Leo, 2026-12-03: "why dont we have verbose mode for claude
//! code/the transcript"): what Claude Code's verbose view (ctrl+o) shows of a hook, one bounded
//! `hook_run` session update per run that said something.
//!
//! Claude Code reports each command hook's run as a `system/hook_response` line under
//! `--include-hook-events` (`hook_bytes.rs`). Those raw lines stay out of the log and the client
//! stream: a PreToolUse with ten hooks would add twenty lines to every tool call, each carrying the
//! hook's whole output. This keeps that rule and adds one record for each run that matters to a
//! reader: what the hook put in the model's context (its `additionalContext`, or the plain stdout
//! of `UserPromptSubmit` and `SessionStart`), what it printed for the transcript only, its stderr,
//! and a failed or blocking exit. A silent successful run (most of them) records nothing, and
//! every text is cut at [`MAX_TEXT_BYTES`] with its whole size kept, so a chatty hook costs the log
//! a bounded line per run.
//!
//! Failed hooks carry a structured [`HookFailureDiagnostic`] (`hookName`, `phase`, `exitCode`)
//! separate from any tool command's own outcome, and [`HookFailureDeduper`] deduplicates repeated
//! identical hook failures per session so a persistently broken hook does not flood the transcript.
//!
//! The chat draws these rows only at the Verbose detail level, folded to one line.

use std::collections::HashMap;
use std::sync::Mutex;

use serde::Serialize;
use serde_json::{Map, Value, json};

/// The most of one text a `hook_run` keeps; `fullBytes` says how much there was.
pub(super) const MAX_TEXT_BYTES: usize = 4096;

/// The events whose plain stdout Claude Code adds to the context (as in `hook_bytes.rs`).
const PLAIN_STDOUT_EVENTS: &[&str] = &["UserPromptSubmit", "SessionStart"];

/// Structured diagnostic for a failed hook execution, emitted separately from any tool command's
/// own outcome so a failing hook (for example, exit 127) never alters or masks a succeeded command.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct HookFailureDiagnostic {
    pub(super) hook_name: String,
    pub(super) phase: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) exit_code: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct FailureKey {
    session_id: String,
    diagnostic: HookFailureDiagnostic,
    outcome: String,
    detail: String,
}

/// Deduplicates identical failed hook diagnostics within a session so a persistently failing user
/// hook (for example, a PostToolUse hook exiting 127 on every tool call) surfaces once instead of
/// repeating on every command.
#[derive(Default)]
pub(super) struct HookFailureDeduper {
    seen: Mutex<HashMap<FailureKey, u64>>,
}

impl HookFailureDeduper {
    /// Returns the `hook_run` update to emit for `line` in `session_id`, or `None` when the line
    /// records nothing or duplicates an already-surfaced identical hook failure in this session.
    pub(super) fn accept(&self, session_id: &str, line: &Value) -> Option<Value> {
        let run = update(line)?;
        if run.get("failed").and_then(Value::as_bool) != Some(true) {
            return Some(run);
        }
        let key = FailureKey {
            session_id: session_id.to_owned(),
            diagnostic: HookFailureDiagnostic {
                hook_name: run.get("hookName").and_then(Value::as_str).unwrap_or("?").to_owned(),
                phase: run
                    .get("phase")
                    .or_else(|| run.get("event"))
                    .and_then(Value::as_str)
                    .unwrap_or("?")
                    .to_owned(),
                exit_code: run.get("exitCode").and_then(Value::as_i64),
            },
            outcome: run.get("outcome").and_then(Value::as_str).unwrap_or("").to_owned(),
            detail: failure_detail(&run),
        };
        let mut seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        let count = seen.entry(key).or_insert(0);
        *count = count.saturating_add(1);
        if *count > 1 {
            return None;
        }
        Some(run)
    }

    /// Total number of duplicate failed hook diagnostics suppressed so far.
    #[cfg(all(test, acpmux_tests_rest))]
    pub(super) fn suppressed_count(&self) -> u64 {
        self.seen.lock().map(|seen| seen.values().map(|n| n.saturating_sub(1)).sum()).unwrap_or(0)
    }
}

fn failure_detail(run: &Value) -> String {
    let mut parts = Vec::new();
    for key in ["stderr", "reason", "message", "output"] {
        if let Some(text) = run.get(key).and_then(|v| v.get("text")).and_then(Value::as_str) {
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                parts.push(format!("{key}:{trimmed}"));
            }
        }
    }
    parts.join("\n")
}

/// The `hook_run` session update for one `system/hook_response` line, or None for a line that is
/// not one or a run that said nothing and succeeded.
pub(super) fn update(line: &Value) -> Option<Value> {
    if line.get("type").and_then(Value::as_str) != Some("system")
        || line.get("subtype").and_then(Value::as_str) != Some("hook_response")
    {
        return None;
    }
    let text = |key: &str| line.get(key).and_then(Value::as_str).map(str::trim).unwrap_or("");
    let event = text("hook_event");
    let event = if event.is_empty() { "?" } else { event };
    let name = text("hook_name");
    let hook_name = if name.is_empty() { event } else { name };
    let stdout = match text("stdout") {
        "" => text("output"),
        out => out,
    };
    let stderr = text("stderr");
    let exit_code = line.get("exit_code").and_then(Value::as_i64);
    let outcome = text("outcome");
    let failed = exit_code.is_some_and(|c| c != 0) || matches!(outcome, "error" | "blocked");

    // What the run put in the model's context, and what it printed only for the transcript.
    let parsed = serde_json::from_str::<Value>(stdout).ok().filter(Value::is_object);
    let (context, decision, reason, message) = match &parsed {
        Some(output) => (
            output.pointer("/hookSpecificOutput/additionalContext").and_then(Value::as_str),
            decision_of(output),
            output
                .pointer("/hookSpecificOutput/permissionDecisionReason")
                .or_else(|| output.get("reason"))
                .or_else(|| output.get("stopReason"))
                .and_then(Value::as_str),
            output.get("systemMessage").and_then(Value::as_str),
        ),
        None if PLAIN_STDOUT_EVENTS.contains(&event) && !failed => {
            (Some(stdout).filter(|s| !s.is_empty()), None, None, None)
        }
        None => (None, None, None, None),
    };
    let context = context.map(str::trim).filter(|s| !s.is_empty());
    // Plain stdout that was not context: Claude Code shows it only in its transcript view. A JSON
    // answer says what it says in the fields read above.
    let output = Some(stdout).filter(|s| parsed.is_none() && !s.is_empty() && Some(*s) != context);
    if context.is_none()
        && output.is_none()
        && message.is_none()
        && stderr.is_empty()
        && !failed
        && decision.is_none()
    {
        return None;
    }

    let mut run = Map::new();
    run.insert("sessionUpdate".into(), json!("hook_run"));
    run.insert("event".into(), json!(event));
    run.insert("hookName".into(), json!(hook_name));
    run.insert("phase".into(), json!(event));
    // Claude Code names a tool hook `PreToolUse:Bash`; the matcher alone is the part worth showing.
    let matcher = name.strip_prefix(event).and_then(|m| m.strip_prefix(':')).unwrap_or("");
    if !matcher.is_empty() {
        run.insert("matcher".into(), json!(matcher));
    }
    if let Some(code) = exit_code {
        run.insert("exitCode".into(), json!(code));
    }
    if !outcome.is_empty() {
        run.insert("outcome".into(), json!(outcome));
    }
    if failed {
        run.insert("failed".into(), json!(true));
        let diagnostic = HookFailureDiagnostic {
            hook_name: hook_name.to_owned(),
            phase: event.to_owned(),
            exit_code,
        };
        if let Ok(value) = serde_json::to_value(&diagnostic) {
            run.insert("diagnostic".into(), value);
        }
    }
    if let Some(decision) = decision {
        run.insert("decision".into(), json!(decision));
    }
    for (key, value) in [
        ("context", context),
        ("reason", reason),
        ("message", message),
        ("output", output),
        ("stderr", Some(stderr)),
    ] {
        if let Some(value) = value.map(str::trim).filter(|s| !s.is_empty()) {
            run.insert(key.into(), clipped(value));
        }
    }
    Some(Value::Object(run))
}

/// A hook's verdict when its JSON gives one: `block`, `deny`, `ask`, `allow`, or `stop` for
/// `continue: false`.
fn decision_of(output: &Value) -> Option<String> {
    if output.get("continue").and_then(Value::as_bool) == Some(false) {
        return Some("stop".into());
    }
    output
        .pointer("/hookSpecificOutput/permissionDecision")
        .or_else(|| output.get("decision"))
        .and_then(Value::as_str)
        .filter(|d| !d.is_empty())
        .map(str::to_owned)
}

/// `{"text", "fullBytes"}`, the text cut on a character at [`MAX_TEXT_BYTES`]; `fullBytes` only
/// when it was cut.
fn clipped(text: &str) -> Value {
    if text.len() <= MAX_TEXT_BYTES {
        return json!({"text": text});
    }
    let head = text.get(..text.floor_char_boundary(MAX_TEXT_BYTES)).unwrap_or_default();
    json!({"text": head, "fullBytes": text.len()})
}
