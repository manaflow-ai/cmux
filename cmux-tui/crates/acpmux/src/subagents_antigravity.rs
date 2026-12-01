//! Antigravity's subagents (`subagents.rs`): agy runs each one through its `invoke_subagent` tool,
//! in a conversation of its own, and reports it only as that tool call in the parent's session.
//! It sends no `subagent_spawned` (it does not take up `nativeSubagentSessions`), and no update of
//! the child's conversation reaches the parent's ACP connection. The call names the tool itself
//! (`name: "invoke_subagent"`, besides the title "Run invoke_subagent"), and its `rawInput` (also
//! `args`) holds the child's `Role` ("Workspace Explorer"), its `TypeName` ("research") and its
//! `Prompt`.
//!
//! The call completes once agy has started the child, about a second in, not when the child ends:
//! agy's turn goes on while the child works and takes its report as a message. So the call's end
//! leaves the subagent running, and it ends with its turn, as a client ends every foreground
//! subagent whose end never came (webviews `subagentsLeft`). Only a failed call ends it: the child
//! never started.
//!
//! The subagent's id is the tool call's id, the one id every update of it carries. Its own work
//! (its child conversation's tool calls and messages) is read once its turn ended
//! (`antigravity_children.rs`, `hub/antigravity_children.rs`).

use super::{SubagentTree, truncate_last_message};
use serde_json::{Value, json};

/// agy's tool that starts a subagent.
const INVOKE_SUBAGENT: &str = "invoke_subagent";
/// The most Antigravity subagents of one chat waiting for their child's work to be read.
const ANTIGRAVITY_UNREAD_MAX: usize = 64;

impl SubagentTree {
    /// The subagent events of one agy `invoke_subagent` tool call, or None for any other tool
    /// call.
    pub(super) fn antigravity_subagent(
        &mut self,
        update: &Value,
        owner: Option<&str>,
    ) -> Option<Vec<Value>> {
        let call = update.get("toolCallId").and_then(Value::as_str)?;
        if update.get("name").and_then(Value::as_str) != Some(INVOKE_SUBAGENT)
            && !self.antigravity_calls.contains(call)
        {
            return None;
        }
        // A replay (a resumed chat's `session/load`, a log read again) is history: its launch is
        // no news of a subagent running, and its end came with its turn.
        if self.replaying {
            return Some(vec![]);
        }
        let input = update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"));
        let mut event = self.spawn(call, owner)?;
        let first = self.antigravity_calls.insert(call.to_owned());
        let failed = update.get("status").and_then(Value::as_str) == Some("failed");
        if let Some(kind) = text(input, "TypeName") {
            event.insert("kind".into(), json!(kind));
        }
        let prompt = text(input, "Prompt");
        // Its role names it; with none, its prompt's first line.
        let task = text(input, "Role")
            .or_else(|| prompt.and_then(|p| p.lines().map(str::trim).find(|l| !l.is_empty())));
        if let Some(task) = task {
            event.insert("task".into(), json!(task));
        }
        if let Some(prompt) = prompt {
            event.insert("prompt".into(), json!(prompt));
        }
        if failed && let Some(error) = failure(update) {
            event.insert("error".into(), json!(truncate_last_message(error)));
        }
        event.insert("toolCallId".into(), json!(call));
        event.insert("state".into(), json!(if failed { "failed" } else { "running" }));
        // Read once: at its first update, never again after its turn's end took it. A failed
        // call started no child, and its end is its own.
        if failed {
            self.antigravity_unread.retain(|id| id != call);
        } else if first && self.antigravity_unread.len() < ANTIGRAVITY_UNREAD_MAX {
            self.antigravity_unread.push(call.to_owned());
        }
        self.remember_label(call, &event);
        self.label(call, &mut event);
        Some(vec![Value::Object(event)])
    }
}

impl SubagentTree {
    /// The Antigravity subagents whose child's work is not read yet, taken: the hub reads them
    /// once their turn ended (`hub/antigravity_children.rs`).
    pub fn take_antigravity_unread(&mut self) -> Vec<String> {
        std::mem::take(&mut self.antigravity_unread)
    }
}

/// `key`'s nonempty string in `v`.
fn text<'a>(v: Option<&'a Value>, key: &str) -> Option<&'a str> {
    v.and_then(|v| v.get(key)).and_then(Value::as_str).filter(|s| !s.is_empty())
}

/// What a failed call said: its content's text, else its raw output.
fn failure(update: &Value) -> Option<&str> {
    let said = update.get("content").and_then(Value::as_array).and_then(|parts| {
        parts.iter().find_map(|p| p.pointer("/content/text").and_then(Value::as_str))
    });
    said.or_else(|| update.get("rawOutput").and_then(Value::as_str)).filter(|s| !s.is_empty())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "subagents_antigravity_tests.rs"]
mod tests;
