//! Gemini CLI's subagents (`subagents.rs`): Gemini CLI runs specialist subagents through tools
//! such as `delegate_to_agent`, `codebase_investigator`, `generalist_agent` and `generalist`,
//! reporting each only as a `tool_call` / `tool_call_update` in the parent's ACP session (no
//! `subagent_spawned` or child session updates).
//!
//! Gemini CLI's ACP bridge may identify the tool by `name`, `_meta.gemini.tool`, or a `toolCallId`
//! prefix (`<tool_name>-<id>`), and follow-up `tool_call_update` frames may omit both `name` and
//! `rawInput`. Once a call is recognized, its `toolCallId` is remembered in `gemini_calls` so
//! completion, failure and cancellation updates still transition the subagent cleanly.

use super::{SubagentTree, truncate_last_message};
use serde_json::{Value, json};

/// Gemini CLI tool names that delegate work to a subagent.
const SUBAGENT_TOOLS: &[&str] =
    &["delegate_to_agent", "codebase_investigator", "generalist_agent", "generalist"];

impl SubagentTree {
    /// The subagent events of one Gemini CLI subagent tool call, or None for any other call.
    pub(super) fn gemini_subagent(
        &mut self,
        update: &Value,
        owner: Option<&str>,
    ) -> Option<Vec<Value>> {
        let meta = update.get("_meta");
        if meta.is_some_and(|m| m.get("claude").is_some() || m.get("codex").is_some()) {
            return None;
        }
        let call = update.get("toolCallId").and_then(Value::as_str)?;
        if self.antigravity.agents.contains(call) {
            return None;
        }
        let matched = matched_tool(update, call);
        if matched.is_none() && !self.gemini_calls.contains(call) {
            return None;
        }
        let mut event = self.spawn(call, owner)?;
        self.gemini_calls.insert(call.to_owned());

        let input = update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"));
        let state = match update.get("status").and_then(Value::as_str) {
            Some("completed") => "completed",
            Some("failed") => "failed",
            Some("cancelled") => "cancelled",
            _ => "running",
        };
        let kind = first_text(input, &["agent_name", "subagent_name", "agent", "subagent_type"])
            .or_else(|| matched.filter(|&tool| tool != "delegate_to_agent"));
        if let Some(kind) = kind {
            event.insert("kind".into(), json!(kind));
        }
        let prompt = first_text(input, &["query", "objective", "task", "prompt", "request"]);
        let task = first_text(input, &["description", "objective", "task"])
            .or_else(|| prompt.and_then(first_line))
            .or_else(|| {
                update
                    .get("title")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|t| !t.is_empty() && !SUBAGENT_TOOLS.contains(t))
            });
        if let Some(task) = task {
            event.insert("task".into(), json!(task));
        }
        if let Some(prompt) = prompt {
            event.insert("prompt".into(), json!(prompt));
        }
        if state != "running"
            && let Some(reply) = output_text(update)
        {
            let key = if state == "failed" { "error" } else { "lastMessage" };
            event.insert(key.into(), json!(truncate_last_message(reply)));
        }
        event.insert("toolCallId".into(), json!(call));
        event.insert("state".into(), json!(state));
        self.remember_label(call, &event);
        self.label(call, &mut event);
        Some(vec![Value::Object(event)])
    }
}

fn matched_tool(update: &Value, call: &str) -> Option<&'static str> {
    let explicit = update
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| update.pointer("/_meta/gemini/tool").and_then(Value::as_str));
    if let Some(name) = explicit {
        return SUBAGENT_TOOLS.iter().copied().find(|&tool| tool == name);
    }
    SUBAGENT_TOOLS.iter().copied().find(|&tool| {
        call.strip_prefix(tool).is_some_and(|rest| rest.starts_with('-') || rest.starts_with(':'))
    })
}

fn first_text<'a>(v: Option<&'a Value>, keys: &[&str]) -> Option<&'a str> {
    let v = v?;
    keys.iter().find_map(|key| {
        v.get(*key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
    })
}

fn first_line(s: &str) -> Option<&str> {
    s.lines().map(str::trim).find(|l| !l.is_empty())
}

fn output_text(update: &Value) -> Option<&str> {
    let content = update.get("content").and_then(Value::as_array).and_then(|parts| {
        parts.iter().find_map(|p| {
            p.pointer("/content/text")
                .or_else(|| p.get("text"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
    });
    if content.is_some() {
        return content;
    }
    let raw = update.get("rawOutput")?;
    if let Some(s) = raw.as_str().map(str::trim).filter(|s| !s.is_empty()) {
        return Some(s);
    }
    ["summary", "result", "output", "text", "error", "message"]
        .iter()
        .find_map(|k| raw.get(*k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "subagents_gemini_tests.rs"]
mod tests;
