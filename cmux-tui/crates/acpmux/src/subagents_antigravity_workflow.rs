//! Antigravity's dynamic workflows (`subagents.rs`): agy runs each Python orchestration script
//! through its `run_workflow` tool (`Description`, `Script` or `ScriptPath`, `Args`, `Cwd`,
//! `WaitMsBeforeAsync`) and reports it over ACP only as that tool call in the parent's session.
//! It sends no `subagent_spawned` or `workflow_progress` updates, and its child workflow worker
//! conversations stay hidden from the parent's ACP stream.
//!
//! By default (`WaitMsBeforeAsync` omitted / 0), the tool call completes immediately with
//! `"Tool is running as a background task with task id: ..."` while the workflow runs asynchronously
//! and later notifies the parent conversation; as with `invoke_subagent` (`subagents_antigravity.rs`),
//! that background-launch completion leaves the workflow `running` so its turn ends it cleanly
//! instead of marking it finished at launch or wedging a `background: true` entry forever. When
//! `WaitMsBeforeAsync` lets a short workflow finish synchronously, its `completed` update ends the
//! workflow `completed` with its output preview.
//!
//! Emitting `kind: "workflow"` and `toolCallId` lets the webview fold the raw `run_workflow` tool
//! call into its workflow card and Session Info workflow list.

use super::{SubagentTree, truncate_last_message};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::OnceLock;

/// agy's tool that runs a dynamic Python workflow.
const RUN_WORKFLOW: &str = "run_workflow";

/// Prefix agy emits when `run_workflow` exceeds `WaitMsBeforeAsync` (default 0) and backgrounds.
const BACKGROUND_TASK_MARKER: &str = "Tool is running as a background task";

impl SubagentTree {
    /// The workflow subagent events of one agy `run_workflow` tool call, or None for any other
    /// tool call.
    pub(super) fn antigravity_workflow(
        &mut self,
        update: &Value,
        owner: Option<&str>,
    ) -> Option<Vec<Value>> {
        let call = update.get("toolCallId").and_then(Value::as_str)?;
        match update.get("name").and_then(Value::as_str) {
            Some(RUN_WORKFLOW) => {}
            Some(_) => return None,
            None if self.antigravity.workflows.contains(call) => {}
            None => return None,
        }
        let input = update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"));
        let mut event = self.spawn(call, owner)?;
        self.antigravity.workflows.insert(call.to_owned());
        let status = update.get("status").and_then(Value::as_str);
        if !matches!(status, Some("failed" | "cancelled")) {
            self.note_spawned(call);
        }
        let output = output_text(update);

        let script_path = text(input, "ScriptPath");
        let description = text(input, "Description");
        let script = text(input, "Script");
        let script_name = script_path.and_then(script_stem);

        let task = description.or_else(|| script.and_then(first_script_line));

        event.insert("kind".into(), json!("workflow"));
        if let Some(name) = script_name.or(description) {
            event.insert("name".into(), json!(name));
        } else if !self.names.contains_key(call) {
            event.insert("name".into(), json!("Workflow"));
        }
        if let Some(task) = task {
            event.insert("task".into(), json!(task));
        }
        if let Some(path) = script_path {
            event.insert("scriptPath".into(), json!(path));
        }
        if let Some(digest) = input.and_then(|v| v.get("Args")).and_then(args_digest) {
            event.insert("argsDigest".into(), json!(digest));
        }

        let state = match status {
            Some("failed") => {
                if let Some(error) = output {
                    event.insert("error".into(), json!(truncate_last_message(error)));
                }
                "failed"
            }
            Some("cancelled") => "cancelled",
            Some("completed") => {
                if output.is_some_and(is_background_launch) {
                    "running"
                } else {
                    if let Some(reply) = output {
                        event.insert("lastMessage".into(), json!(truncate_last_message(reply)));
                    }
                    "completed"
                }
            }
            _ => "running",
        };

        event.insert("toolCallId".into(), json!(call));
        event.insert("state".into(), json!(state));
        self.remember_label(call, &event);
        self.label(call, &mut event);
        Some(vec![Value::Object(event)])
    }
}

/// `key`'s nonempty trimmed string in `v`.
fn text<'a>(v: Option<&'a Value>, key: &str) -> Option<&'a str> {
    v.and_then(|v| v.get(key)).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
}

/// The workflow file stem from `ScriptPath` (e.g. `/abs/path/audit_prs.py` -> `"audit_prs"`).
fn script_stem(path: &str) -> Option<&str> {
    Path::new(path).file_stem().and_then(|s| s.to_str()).map(str::trim).filter(|s| !s.is_empty())
}

/// First nonempty non-comment line of an inline workflow `Script`.
fn first_script_line(script: &str) -> Option<&str> {
    script.lines().map(str::trim).find(|line| !line.is_empty() && !line.starts_with('#'))
}

/// What a `run_workflow` tool call returned: its content text, else its string `rawOutput`.
fn output_text(update: &Value) -> Option<&str> {
    let said = update.get("content").and_then(Value::as_array).and_then(|parts| {
        parts.iter().find_map(|p| p.pointer("/content/text").and_then(Value::as_str))
    });
    said.or_else(|| update.get("rawOutput").and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// Whether `output` is agy's immediate background-launch receipt rather than final workflow output.
fn is_background_launch(output: &str) -> bool {
    output.contains(BACKGROUND_TASK_MARKER)
}

/// A digest of a `run_workflow` call's `Args`: the first 16 bytes of an HMAC-SHA-256 of their
/// JSON under a key drawn once per daemon process (`ARGS_KEY`), as hex. Never emits raw `Args`,
/// which may hold secrets (`claude_stdio/workflows.rs` `args_digest`).
fn args_digest(args: &Value) -> Option<String> {
    if args.is_null() {
        return None;
    }
    let key = ARGS_KEY.get_or_init(|| {
        let mut key = [0u8; 32];
        getrandom::fill(&mut key).ok().map(|()| key)
    });
    let mac =
        cmux_local_auth::frontend_proof::hmac_sha256(key.as_ref()?, args.to_string().as_bytes());
    Some(cmux_local_auth::frontend_proof::hex(mac.get(..16)?))
}

static ARGS_KEY: OnceLock<Option<[u8; 32]>> = OnceLock::new();

#[cfg(all(test, acpmux_tests_rest))]
#[path = "subagents_antigravity_workflow_tests.rs"]
mod tests;
