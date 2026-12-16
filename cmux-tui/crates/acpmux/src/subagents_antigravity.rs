//! Antigravity's subagents (`subagents.rs`): agy runs each one through its `invoke_subagent` tool,
//! in a conversation of its own, and reports it only as that tool call in the parent's session.
//! It sends no `subagent_spawned` (it does not take up `nativeSubagentSessions`), and no update of
//! the child's conversation reaches the parent's ACP connection. The call names the tool itself
//! (`name: "invoke_subagent"`, besides the title "Run invoke_subagent"), and its `rawInput` (also
//! `args`) holds the child's `Role` ("Workspace Explorer"), its `TypeName` ("research") and its
//! `Prompt`.
//!
//! The call completes once agy has started the child, about a second in, not when the child ends:
//! agy's turn goes on while the child works and takes its report as a message. When the call
//! returns the child's `conversationId`, acpmux records it as `agentId` and marks the subagent
//! `background: true` so it stays live across parent turns while `hub/antigravity_subagents.rs`
//! tracks its real lifecycle from its conversation transcript. Calls without a `conversationId`
//! stay foreground and end with the parent turn, and a failed call ends failed immediately.
//!
//! The subagent's id is the tool call's id, the one id every update of it carries.

use super::{SubagentTree, truncate_last_message};
use serde_json::{Value, json};

/// agy's tool that starts a subagent.
const INVOKE_SUBAGENT: &str = "invoke_subagent";

impl SubagentTree {
    /// The subagent events of one agy `invoke_subagent` tool call, or None for any other tool
    /// call.
    pub(super) fn antigravity_subagent(
        &mut self,
        update: &Value,
        owner: Option<&str>,
    ) -> Option<Vec<Value>> {
        let name = update.get("name").and_then(Value::as_str);
        let call = update.get("toolCallId").and_then(Value::as_str)?;
        let known_running = self.running.iter().any(|(id, _)| id == call);
        if name != Some(INVOKE_SUBAGENT) && !known_running {
            return None;
        }
        let input = update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"));
        let mut event = self.spawn(call, owner)?;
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
        if let Some(conv_id) = conversation_id(update) {
            event.insert("agentId".into(), json!(conv_id));
            if !failed {
                // With a real child conversation id, acpmux reconciles completion from the
                // child's transcript (`hub/antigravity_subagents.rs`), so it survives parent
                // turn end instead of being falsely marked done when the parent turn finishes.
                event.insert("background".into(), json!(true));
            }
        }
        if failed && let Some(error) = failure(update) {
            event.insert("error".into(), json!(truncate_last_message(error)));
        }
        event.insert("toolCallId".into(), json!(call));
        event.insert("state".into(), json!(if failed { "failed" } else { "running" }));
        self.remember_label(call, &event);
        self.label(call, &mut event);
        Some(vec![Value::Object(event)])
    }

    /// Currently-running background Antigravity subagents that carry a child `conversationId`
    /// (`agentId`), as `(subagent_id, conversation_id, started_at)` tuples.
    pub(crate) fn running_antigravity_children(&self) -> Vec<(String, String, Option<u64>)> {
        self.running
            .iter()
            .filter(|(id, _)| self.background.contains(id))
            .filter_map(|(id, _)| {
                let preview = self.previews.get(id)?;
                let conv_id = preview.agent_id.as_deref().filter(|s| !s.is_empty())?;
                Some((id.clone(), conv_id.to_owned(), preview.started_at))
            })
            .collect()
    }
}

/// `key`'s nonempty string in `v`.
fn text<'a>(v: Option<&'a Value>, key: &str) -> Option<&'a str> {
    v.and_then(|v| v.get(key)).and_then(Value::as_str).filter(|s| !s.is_empty())
}

/// Extracts the child `conversationId` returned by `invoke_subagent`, whether carried directly on
/// `rawOutput` (structured JSON) or inside a text content block (`conversationId: <id>`).
fn conversation_id(update: &Value) -> Option<String> {
    let raw = update.get("rawOutput");
    if let Some(id) = raw
        .and_then(|v| v.get("conversationId").or_else(|| v.get("conversation_id")))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(id.to_owned());
    }
    let text_from_raw = raw.and_then(Value::as_str);
    let text_from_content = update.get("content").and_then(Value::as_array).and_then(|parts| {
        parts.iter().find_map(|p| {
            p.pointer("/content/text").or_else(|| p.get("text")).and_then(Value::as_str)
        })
    });
    for blob in text_from_raw.into_iter().chain(text_from_content) {
        if let Ok(parsed) = serde_json::from_str::<Value>(blob)
            && let Some(id) = parsed
                .get("conversationId")
                .or_else(|| parsed.get("conversation_id"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            return Some(id.to_owned());
        }
        for key in ["conversationId:", "conversation_id:", "conversationId="] {
            if let Some((_, rest)) = blob.split_once(key) {
                let id = rest
                    .trim_start()
                    .trim_start_matches(['"', '\''])
                    .split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'))
                    .next()
                    .unwrap_or("");
                if !id.is_empty() {
                    return Some(id.to_owned());
                }
            }
        }
    }
    None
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
