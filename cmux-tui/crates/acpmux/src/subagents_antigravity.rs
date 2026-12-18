//! Antigravity's subagents (`subagents.rs`): agy runs each one through its `invoke_subagent` tool,
//! in a conversation of its own, and reports it only as tool calls in the parent's session. It
//! sends no `subagent_spawned` (it does not take up `nativeSubagentSessions`), and no update of the
//! child's conversation reaches the parent's ACP connection.
//!
//! - `invoke_subagent`: `rawInput`/`args` holds `Role`, `TypeName`, `Prompt` (and optional `Model`).
//!   The call completes once agy has started the child (~1 s in) and its output (`content` /
//!   `rawOutput`) carries a JSON block with `conversationId` and `logAbsoluteUri`. When a real
//!   child `conversationId` is present, we record it as `agentId` (mapping
//!   `conversationId <-> toolCallId`) and mark the subagent `background: true` so it survives
//!   parent turn end while live transcript tailing & reconciliation (`hub/antigravity_subagents.rs`),
//!   `_acpmux/subagent_transcript`, `send_message`, and `manage_subagents` all resolve back to the
//!   same subagent. Calls without a `conversationId` stay foreground and end with the parent turn,
//!   and a failed call ends failed immediately.
//! - `send_message`: targeting a known subagent's `conversationId` marks it `running` again and
//!   updates its `action` preview (and populates `_meta.acpmux.recipient`).
//! - `manage_subagents`: completed `kill` / `kill_all` transitions the targeted running Antigravity
//!   subagents to `cancelled`; `list` and failed calls leave states untouched.
//!
//! The subagent's id is the spawning `invoke_subagent` tool call's id, the one id every update of
//! it carries.

use super::{SubagentTree, truncate_label, truncate_last_message};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

/// Antigravity-specific tracking state kept on [`SubagentTree`].
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub(super) struct State {
    #[serde(default)]
    pub(super) agents: HashSet<String>,
    #[serde(default)]
    pub(super) workflows: HashSet<String>,
    #[serde(skip)]
    pub(super) pending_manage: HashMap<String, Value>,
}

impl State {
    pub(super) fn adopt(&mut self, other: Self) {
        self.agents.extend(other.agents);
        self.workflows.extend(other.workflows);
    }
}

/// agy's tool that starts a subagent.
const INVOKE_SUBAGENT: &str = "invoke_subagent";
/// agy's tool that sends a message to a subagent (or parent).
const SEND_MESSAGE: &str = "send_message";
/// agy's tool that lists or kills direct subagents.
const MANAGE_SUBAGENTS: &str = "manage_subagents";
/// Cap on remembered in-progress `manage_subagents` inputs.
const MAX_PENDING_MANAGE: usize = 64;

impl SubagentTree {
    /// The subagent events of one agy `invoke_subagent`, `send_message`, or `manage_subagents`
    /// tool call (including follow-up `tool_call_update`s that omit `name` and carry only
    /// `toolCallId`), or `None` for any other tool call.
    pub(super) fn antigravity_subagent(
        &mut self,
        update: &Value,
        owner: Option<&str>,
    ) -> Option<Vec<Value>> {
        match update.get("name").and_then(Value::as_str) {
            Some(INVOKE_SUBAGENT) => self.antigravity_invoke(update, owner),
            Some(SEND_MESSAGE) => self.antigravity_send_message(update, owner),
            Some(MANAGE_SUBAGENTS) => self.antigravity_manage(update, owner),
            Some(_) => None,
            None => {
                let call = update.get("toolCallId").and_then(Value::as_str)?;
                if self.antigravity.pending_manage.contains_key(call) {
                    self.antigravity_manage(update, owner)
                } else if self.antigravity.agents.contains(call)
                    && (self.running.iter().any(|(id, _)| id == call)
                        || self.previews.get(call).and_then(|p| p.agent_id.as_deref()).is_none())
                {
                    self.antigravity_invoke(update, owner)
                } else {
                    None
                }
            }
        }
    }

    /// Currently running Antigravity subagents that have a known `conversationId` (`agentId`):
    /// pairs of `(subagent_id, conversation_id)`.
    pub fn antigravity_running(&self) -> Vec<(String, String)> {
        self.running
            .iter()
            .filter(|(id, _)| self.antigravity.agents.contains(id))
            .filter_map(|(id, _)| {
                let cid = self
                    .previews
                    .get(id)
                    .and_then(|p| p.agent_id.as_deref())
                    .filter(|cid| is_plain_id(cid))?;
                Some((id.clone(), cid.to_owned()))
            })
            .collect()
    }

    /// Currently-running background Antigravity subagents that carry a child `conversationId`
    /// (`agentId`), as `(subagent_id, conversation_id, started_at)` tuples.
    pub(crate) fn running_antigravity_children(&self) -> Vec<(String, String, Option<u64>)> {
        self.running
            .iter()
            .filter(|(id, _)| self.background.contains(id) && self.antigravity.agents.contains(id))
            .filter_map(|(id, _)| {
                let preview = self.previews.get(id)?;
                let conv_id = preview.agent_id.as_deref().filter(|s| is_plain_id(s))?;
                Some((id.clone(), conv_id.to_owned(), preview.started_at))
            })
            .collect()
    }

    /// Resolves a plain Antigravity child `conversationId` owned by this chat from either
    /// `agent_id` (the child's `conversationId`) or `tool_use_id` (the spawning `invoke_subagent`
    /// `toolCallId`). Returns `None` when this chat owns no such Antigravity subagent.
    pub fn antigravity_conversation_for(
        &self,
        agent_id: Option<&str>,
        tool_use_id: Option<&str>,
    ) -> Option<String> {
        if let Some(agent_id) = agent_id.filter(|id| is_plain_id(id))
            && let Some(target) = self.antigravity_target(agent_id)
            && let Some(cid) = self
                .previews
                .get(&target)
                .and_then(|p| p.agent_id.as_deref())
                .filter(|cid| is_plain_id(cid))
        {
            return Some(cid.to_owned());
        }
        if let Some(call) = tool_use_id
            && self.antigravity.agents.contains(call)
            && let Some(cid) = self
                .previews
                .get(call)
                .and_then(|p| p.agent_id.as_deref())
                .filter(|cid| is_plain_id(cid))
        {
            return Some(cid.to_owned());
        }
        None
    }

    /// The recipient a Claude Code `SendMessage` or Antigravity `send_message` call names, for
    /// `_meta.acpmux.recipient`.
    pub(super) fn send_recipient(&self, update: &Value) -> Option<String> {
        if !matches!(
            update.get("sessionUpdate").and_then(Value::as_str),
            Some("tool_call" | "tool_call_update")
        ) {
            return None;
        }
        if update.pointer("/_meta/claude/tool").and_then(Value::as_str) == Some("SendMessage") {
            return self.recipient(update.pointer("/rawInput/to").and_then(Value::as_str)?);
        }
        if update.get("name").and_then(Value::as_str) == Some(SEND_MESSAGE) {
            let input = tool_input(update);
            let recipient = text(input, "Recipient").or_else(|| text(input, "recipient"))?;
            return self.recipient(recipient);
        }
        None
    }

    fn antigravity_invoke(&mut self, update: &Value, owner: Option<&str>) -> Option<Vec<Value>> {
        let call = update.get("toolCallId").and_then(Value::as_str)?;
        let input = tool_input(update);
        let mut event = self.spawn(call, owner)?;
        self.antigravity.agents.insert(call.to_owned());
        let failed = update.get("status").and_then(Value::as_str) == Some("failed");
        if !failed {
            self.note_spawned(call);
        }
        if let Some(kind) = text(input, "TypeName") {
            event.insert("kind".into(), json!(kind));
        }
        if let Some(model) = text(input, "Model").filter(|m| !m.eq_ignore_ascii_case("inherit")) {
            event.insert("model".into(), json!(model));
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
        if let Some(cid) = extract_conversation_id(update) {
            event.insert("agentId".into(), json!(cid));
            if !failed {
                // With a real child conversation id, acpmux tracks and reconciles completion from
                // the child's transcript (`hub/antigravity_subagents.rs`), so it survives parent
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

    fn antigravity_send_message(
        &mut self,
        update: &Value,
        owner: Option<&str>,
    ) -> Option<Vec<Value>> {
        if update.get("status").and_then(Value::as_str) == Some("failed") {
            return None;
        }
        let input = tool_input(update);
        let recipient = text(input, "Recipient").or_else(|| text(input, "recipient"))?;
        let target = self.antigravity_target(recipient)?;
        let mut event = self.spawn(&target, owner)?;
        event.insert("state".into(), json!("running"));
        let agent_id = self
            .previews
            .get(&target)
            .and_then(|p| p.agent_id.clone())
            .unwrap_or_else(|| recipient.to_owned());
        event.insert("agentId".into(), json!(agent_id));
        if let Some(message) = text(input, "Message").or_else(|| text(input, "message"))
            && let Some(action) = message_action(message)
        {
            event.insert("action".into(), json!(action));
        }
        self.remember_label(&target, &event);
        self.label(&target, &mut event);
        Some(vec![Value::Object(event)])
    }

    fn antigravity_manage(&mut self, update: &Value, owner: Option<&str>) -> Option<Vec<Value>> {
        let call = update.get("toolCallId").and_then(Value::as_str);
        let status = update.get("status").and_then(Value::as_str);
        let input = tool_input(update);
        if matches!(status, Some("in_progress" | "pending")) {
            if let (Some(call), Some(input)) = (call, input) {
                if self.antigravity.pending_manage.len() >= MAX_PENDING_MANAGE
                    && !self.antigravity.pending_manage.contains_key(call)
                {
                    self.antigravity.pending_manage.clear();
                }
                self.antigravity.pending_manage.insert(call.to_owned(), input.clone());
            }
            return None;
        }
        if status == Some("failed") {
            if let Some(call) = call {
                self.antigravity.pending_manage.remove(call);
            }
            return None;
        }
        if status != Some("completed") {
            return None;
        }
        let saved = call.and_then(|c| self.antigravity.pending_manage.remove(c));
        let input = input.or(saved.as_ref());
        let action = text(input, "Action").or_else(|| text(input, "action"))?;
        let targets: Vec<String> = match action {
            "kill" => {
                let ids = input
                    .and_then(|v| v.get("ConversationIds").or_else(|| v.get("conversationIds")))
                    .and_then(Value::as_array)?;
                let mut seen = HashSet::new();
                let mut matched = Vec::new();
                for cid in ids.iter().filter_map(Value::as_str) {
                    if let Some(target) = self.antigravity_target(cid)
                        && seen.insert(target.clone())
                    {
                        matched.push(target);
                    }
                }
                matched
            }
            "kill_all" => self
                .running
                .iter()
                .filter(|(id, _)| self.antigravity.agents.contains(id))
                .map(|(id, _)| id.clone())
                .collect(),
            _ => return None,
        };
        let mut events = Vec::with_capacity(targets.len());
        for target in targets {
            let Some(mut event) = self.spawn(&target, owner) else { continue };
            event.insert("state".into(), json!("cancelled"));
            self.label(&target, &mut event);
            events.push(Value::Object(event));
        }
        (!events.is_empty()).then_some(events)
    }

    /// Maps an Antigravity `conversationId` (or spawning `toolCallId`) to the subagent's id in
    /// this tree (`toolCallId`).
    fn antigravity_target(&self, id: &str) -> Option<String> {
        let id = id.trim();
        if id.is_empty() {
            return None;
        }
        if self.antigravity.agents.contains(id) {
            return Some(id.to_owned());
        }
        self.antigravity
            .agents
            .iter()
            .find(|call| {
                self.previews.get(call.as_str()).and_then(|p| p.agent_id.as_deref()) == Some(id)
            })
            .cloned()
    }
}

/// An id that names one folder or file and nothing else: ASCII letters, digits, `-` and `_`.
pub(crate) fn is_plain_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// `rawInput` (when an object), else `args`.
fn tool_input(update: &Value) -> Option<&Value> {
    update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"))
}

/// `key`'s nonempty string in `v`.
fn text<'a>(v: Option<&'a Value>, key: &str) -> Option<&'a str> {
    v.and_then(|v| v.get(key)).and_then(Value::as_str).filter(|s| !s.is_empty())
}

/// First non-empty line of a `send_message` payload, masked and capped for `action`.
fn message_action(message: &str) -> Option<String> {
    let first = message.lines().map(str::trim).find(|line| !line.is_empty())?;
    let clean = crate::secret_scan::mask(first).split_whitespace().collect::<Vec<_>>().join(" ");
    (!clean.is_empty()).then(|| truncate_label(&clean))
}

/// Extracts the child's plain `conversationId` from an `invoke_subagent` tool result (`rawOutput`
/// or `content`). Handles structured JSON objects, agy's prose-wrapped JSON output
/// (`Created the following subagent:\n{"conversationId": "...", "logAbsoluteUri": "file://..."}`),
/// plain `conversationId: <id>` text, and `logAbsoluteUri` paths.
pub(crate) fn extract_conversation_id(update: &Value) -> Option<String> {
    if let Some(raw) = update.get("rawOutput") {
        if let Some(cid) = conversation_id_from_value(raw) {
            return Some(cid);
        }
        if let Some(s) = raw.as_str()
            && let Some(cid) = conversation_id_from_text(s)
        {
            return Some(cid);
        }
    }
    if let Some(parts) = update.get("content").and_then(Value::as_array) {
        for part in parts {
            let text = part
                .pointer("/content/text")
                .and_then(Value::as_str)
                .or_else(|| part.get("text").and_then(Value::as_str));
            if let Some(text) = text
                && let Some(cid) = conversation_id_from_text(text)
            {
                return Some(cid);
            }
        }
    }
    None
}

fn conversation_id_from_value(value: &Value) -> Option<String> {
    if let Some(cid) = value
        .get("conversationId")
        .or_else(|| value.get("conversation_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| is_plain_id(id))
    {
        return Some(cid.to_owned());
    }
    if let Some(uri) = value
        .get("logAbsoluteUri")
        .or_else(|| value.get("log_absolute_uri"))
        .and_then(Value::as_str)
        && let Some(cid) = conversation_id_from_uri(uri)
    {
        return Some(cid);
    }
    None
}

fn conversation_id_from_text(text: &str) -> Option<String> {
    for (idx, _) in text.match_indices('{') {
        let Some(slice) = text.get(idx..) else { continue };
        let mut de = serde_json::Deserializer::from_str(slice).into_iter::<Value>();
        if let Some(Ok(val)) = de.next()
            && let Some(cid) = conversation_id_from_value(&val)
        {
            return Some(cid);
        }
    }
    for key in ["conversationId:", "conversation_id:", "conversationId="] {
        if let Some((_, rest)) = text.split_once(key) {
            let cid = rest
                .trim_start()
                .trim_start_matches(['"', '\''])
                .split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'))
                .next()
                .unwrap_or("");
            if is_plain_id(cid) {
                return Some(cid.to_owned());
            }
        }
    }
    conversation_id_from_uri(text)
}

/// Fallback: extracts `<id>` from `.../brain/<id>/.system_generated/logs/transcript.jsonl`.
fn conversation_id_from_uri(text: &str) -> Option<String> {
    let (_, rest) = text.split_once("/brain/")?;
    let (cid, after) = rest.split_once('/')?;
    if !after.starts_with(".system_generated/logs/transcript.jsonl") {
        return None;
    }
    is_plain_id(cid).then(|| cid.to_owned())
}

/// Extracts a local `transcript.jsonl` path from `logAbsoluteUri` / `log_absolute_uri` in an
/// `invoke_subagent` tool result (`rawOutput` or `content`), if reported.
pub(crate) fn extract_log_path(update: &Value) -> Option<std::path::PathBuf> {
    if let Some(raw) = update.get("rawOutput") {
        if let Some(path) = log_path_from_value(raw) {
            return Some(path);
        }
        if let Some(s) = raw.as_str()
            && let Some(path) = log_path_from_text(s)
        {
            return Some(path);
        }
    }
    if let Some(parts) = update.get("content").and_then(Value::as_array) {
        for part in parts {
            let text = part
                .pointer("/content/text")
                .and_then(Value::as_str)
                .or_else(|| part.get("text").and_then(Value::as_str));
            if let Some(text) = text
                && let Some(path) = log_path_from_text(text)
            {
                return Some(path);
            }
        }
    }
    None
}

fn log_path_from_value(value: &Value) -> Option<std::path::PathBuf> {
    let uri = value
        .get("logAbsoluteUri")
        .or_else(|| value.get("log_absolute_uri"))
        .and_then(Value::as_str)?;
    parse_log_uri(uri)
}

fn log_path_from_text(text: &str) -> Option<std::path::PathBuf> {
    for (idx, _) in text.match_indices('{') {
        let Some(slice) = text.get(idx..) else { continue };
        let mut de = serde_json::Deserializer::from_str(slice).into_iter::<Value>();
        if let Some(Ok(val)) = de.next()
            && let Some(path) = log_path_from_value(&val)
        {
            return Some(path);
        }
    }
    None
}

fn parse_log_uri(uri: &str) -> Option<std::path::PathBuf> {
    let trimmed = uri.trim();
    let path_str = trimmed.strip_prefix("file://").unwrap_or(trimmed);
    let path = std::path::PathBuf::from(path_str);
    (path.is_absolute() && path.file_name().is_some_and(|f| f == "transcript.jsonl"))
        .then_some(path)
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
