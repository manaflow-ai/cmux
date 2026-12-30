//! Antigravity's subagents (`subagents.rs`): agy runs each one through its `invoke_subagent` tool,
//! in a conversation of its own, and sends no `subagent_spawned` (it does not take up
//! `nativeSubagentSessions`). Newer `agy acp` builds stream child tool calls directly on the
//! parent's ACP connection under the parent's `sessionId` with `toolCallId` prefixed by the child's
//! conversation UUID (`"<child_conversation_id>:<call_id>"`) and may omit `rawOutput`/`content` on
//! `invoke_subagent` completions; `antigravity_tool_call_owner` attributes those child updates to
//! their subagent so they stay out of the parent transcript and never split a streaming reply.
//!
//! - `invoke_subagent`: `rawInput`/`args` holds `Role`, `TypeName`, `Prompt` (and optional `Model`).
//!   Every non-failed `invoke_subagent` launches an independent background child conversation that
//!   outlives its parent turn, so we always mark it `background: true` immediately (even before a
//!   `conversationId` arrives or when newer `agy acp` builds omit `rawOutput`/`content` on call
//!   completion). When a real child `conversationId` is present or resolved from disk
//!   (`hub/antigravity_subagents.rs`), we record it as `agentId` (mapping
//!   `conversationId <-> toolCallId`) for live transcript tailing & reconciliation,
//!   `_acpmux/subagent_transcript`, `send_message`, and `manage_subagents`. A failed call ends
//!   failed immediately.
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

/// Metadata kept for a running `invoke_subagent` call whose child `conversationId` was omitted
/// from the ACP wire update, so disk resolution (`hub/antigravity_subagents.rs`) can match the
/// child conversation back to its spawning call id.
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub(super) struct PendingSpawn {
    pub(super) prompt: Option<String>,
    pub(super) role: Option<String>,
}

/// Antigravity-specific tracking state kept on [`SubagentTree`].
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub(super) struct State {
    #[serde(default)]
    pub(super) agents: HashSet<String>,
    #[serde(default)]
    pub(super) workflows: HashSet<String>,
    #[serde(skip)]
    pub(super) pending_manage: HashMap<String, Value>,
    #[serde(default)]
    pub(super) pending_spawns: HashMap<String, PendingSpawn>,
    #[serde(skip)]
    pub(super) brief_emitted: HashSet<String>,
}

impl State {
    pub(super) fn adopt(&mut self, other: Self) {
        self.agents.extend(other.agents);
        self.workflows.extend(other.workflows);
        for (call, pending) in other.pending_spawns {
            self.pending_spawns.entry(call).or_insert(pending);
        }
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
/// Cap on remembered unlinked `invoke_subagent` spawns awaiting `conversationId` binding.
const MAX_PENDING_SPAWNS: usize = 64;
/// Cap on remembered brief-emitted `invoke_subagent` calls.
const MAX_BRIEF_EMITTED: usize = 256;
/// Prefix length of an unlinked subagent's prompt kept for deterministic matching against its
/// `transcript.jsonl` opening `SYSTEM_MESSAGE`.
pub(crate) const PROMPT_MATCH_CHARS: usize = 2048;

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

    /// Attributes an Antigravity child-scoped update whose `toolCallId` carries the child
    /// conversation prefix (`"<child_conversation_id>:<call_id>"`) under the parent's ACP session.
    ///
    /// Returns the spawning `invoke_subagent` call id once bound, else the child UUID itself so
    /// pre-link, grandchild, or post-restart child tool calls still stay out of the parent
    /// transcript and never cut a streaming parent reply.
    /// Resolves the subagent that owns `params`: first by `params.sessionId` (native/Claude
    /// `<chat>/<child>`), then by Antigravity's child-prefixed `update.toolCallId`.
    pub(super) fn update_owner(&self, params: &Value) -> Option<String> {
        params
            .get("sessionId")
            .and_then(Value::as_str)
            .filter(|sid| {
                self.owns(sid)
                    || self.chat.as_deref().is_some_and(|chat| super::is_child_session(chat, sid))
            })
            .map(str::to_owned)
            .or_else(|| params.get("update").and_then(|u| self.antigravity_tool_call_owner(u)))
    }

    pub(super) fn antigravity_tool_call_owner(&self, update: &Value) -> Option<String> {
        let prefix = antigravity_tool_call_conversation(update)?;
        if self.own.as_deref() == Some(prefix)
            || self.is_root(prefix)
            || self.chat.as_deref() == Some(prefix)
        {
            return None;
        }
        if let Some(target) = self.antigravity_target(prefix) {
            return Some(target);
        }
        is_uuid(prefix).then(|| prefix.to_owned())
    }

    /// Running Antigravity `invoke_subagent` calls that do not yet have a bound child
    /// `conversationId`: `(call_id, prompt_prefix, role)`.
    pub(crate) fn antigravity_unlinked_running(
        &self,
    ) -> Vec<(String, Option<String>, Option<String>)> {
        self.running
            .iter()
            .filter(|(id, _)| {
                self.antigravity.agents.contains(id)
                    && self
                        .previews
                        .get(id)
                        .and_then(|p| p.agent_id.as_deref())
                        .filter(|cid| is_plain_id(cid))
                        .is_none()
            })
            .map(|(id, label)| {
                let pending = self.antigravity.pending_spawns.get(id);
                let prompt = pending.and_then(|p| p.prompt.clone());
                let role = pending.and_then(|p| p.role.clone()).or_else(|| label.clone());
                (id.clone(), prompt, role)
            })
            .collect()
    }

    /// Child `conversationId`s already bound to an Antigravity subagent in this tree.
    pub(crate) fn antigravity_bound_conversations(&self) -> HashSet<String> {
        self.antigravity
            .agents
            .iter()
            .filter_map(|call| {
                self.previews
                    .get(call)
                    .and_then(|p| p.agent_id.as_deref())
                    .filter(|cid| is_plain_id(cid))
                    .map(str::to_owned)
            })
            .collect()
    }

    /// Records an `invoke_subagent` update's call id and prompt/role ahead of disk resolution when
    /// `agy acp` emits a `completed` update without `rawOutput`/`content`.
    pub(crate) fn note_antigravity_pending(&mut self, update: &Value) {
        if update.get("name").and_then(Value::as_str) != Some(INVOKE_SUBAGENT)
            || update.get("status").and_then(Value::as_str) == Some("failed")
        {
            return;
        }
        let Some(call) = update.get("toolCallId").and_then(Value::as_str) else { return };
        self.antigravity.agents.insert(call.to_owned());
        if self.previews.get(call).and_then(|p| p.agent_id.as_deref()).is_some() {
            return;
        }
        let input = tool_input(update);
        self.remember_pending_spawn(call, text(input, "Prompt"), text(input, "Role"));
    }

    /// Binds a discovered Antigravity child `conversationId` to its spawning `invoke_subagent`
    /// `toolCallId`, promoting running children to background work so they survive parent turn end
    /// and are tailed/reconciled against their `transcript.jsonl`.
    pub(crate) fn bind_antigravity_conversation(&mut self, call_id: &str, conv_id: &str) -> bool {
        let conv_id = conv_id.trim();
        if !is_plain_id(conv_id) || !self.antigravity.agents.contains(call_id) {
            return false;
        }
        if self.antigravity_target(conv_id).is_some() {
            return false;
        }
        let preview = self.previews.entry(call_id.to_owned()).or_default();
        if preview.agent_id.as_deref() == Some(conv_id) {
            return false;
        }
        preview.agent_id = Some(conv_id.to_owned());
        self.antigravity.pending_spawns.remove(call_id);
        if self.running.iter().any(|(id, _)| id == call_id) {
            self.was_background.insert(call_id.to_owned());
            self.background.insert(call_id.to_owned());
        }
        true
    }

    /// Returns `(call_id, prompt)` once for a live `invoke_subagent` spawn that carries a `Prompt`
    /// so `hub/tap.rs` can record a subagent-scoped `user_message_chunk` brief for its tab.
    pub(crate) fn take_antigravity_brief(&mut self, update: &Value) -> Option<(String, String)> {
        if update.get("name").and_then(Value::as_str) != Some(INVOKE_SUBAGENT)
            || update.get("status").and_then(Value::as_str) == Some("failed")
        {
            return None;
        }
        let call = update.get("toolCallId").and_then(Value::as_str)?;
        if self.antigravity.brief_emitted.contains(call) {
            return None;
        }
        let prompt = text(tool_input(update), "Prompt")?;
        if self.antigravity.brief_emitted.len() >= MAX_BRIEF_EMITTED {
            self.antigravity.brief_emitted.clear();
        }
        self.antigravity.brief_emitted.insert(call.to_owned());
        Some((call.to_owned(), prompt.to_owned()))
    }

    /// Returns any in-progress `manage_subagents` input remembered for `call_id`.
    pub(crate) fn antigravity_pending_manage_input(&self, call_id: &str) -> Option<&Value> {
        self.antigravity.pending_manage.get(call_id)
    }

    /// Whether `id` (either a `conversationId` or spawning `toolCallId`) resolves to a known
    /// Antigravity subagent in this tree.
    pub(crate) fn has_antigravity_target(&self, id: &str) -> bool {
        self.antigravity_target(id).is_some()
    }

    fn remember_pending_spawn(&mut self, call: &str, prompt: Option<&str>, role: Option<&str>) {
        if self.antigravity.pending_spawns.len() >= MAX_PENDING_SPAWNS
            && !self.antigravity.pending_spawns.contains_key(call)
        {
            self.antigravity.pending_spawns.clear();
        }
        let entry = self.antigravity.pending_spawns.entry(call.to_owned()).or_default();
        if entry.prompt.is_none()
            && let Some(p) = prompt.map(str::trim).filter(|s| !s.is_empty())
        {
            entry.prompt = Some(p.chars().take(PROMPT_MATCH_CHARS).collect());
        }
        if entry.role.is_none()
            && let Some(r) = role.map(str::trim).filter(|s| !s.is_empty())
        {
            entry.role = Some(r.to_owned());
        }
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
        let cid = extract_conversation_id(update).or_else(|| {
            self.previews
                .get(call)
                .and_then(|p| p.agent_id.as_deref())
                .filter(|id| is_plain_id(id))
                .map(str::to_owned)
        });
        if !failed {
            // Antigravity's `invoke_subagent` always launches a background child conversation that
            // outlives its parent turn (even before `conversationId` arrives or when `agy acp`
            // omits `rawOutput`/`content` on call completion), so it must never be falsely marked
            // finished when the parent turn ends.
            event.insert("background".into(), json!(true));
        }
        if let Some(cid) = cid {
            self.antigravity.pending_spawns.remove(call);
            event.insert("agentId".into(), json!(cid));
        } else if failed {
            self.antigravity.pending_spawns.remove(call);
        } else {
            self.remember_pending_spawn(call, prompt, text(input, "Role"));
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

/// Extracts `<conversationId>` from an Antigravity child-scoped `toolCallId`
/// (`"<child_conversation_id>:<call_id>"`).
pub(crate) fn antigravity_tool_call_conversation(update: &Value) -> Option<&str> {
    let call = update.get("toolCallId").and_then(Value::as_str)?;
    let (prefix, rest) = call.split_once(':')?;
    if rest.is_empty() || !is_plain_id(prefix) {
        return None;
    }
    Some(prefix)
}

/// Whether `update` is an Antigravity child-scoped tool update (`"<child_uuid>:<call_id>"`) whose
/// prefix is a UUID distinct from `session_id`.
pub(crate) fn is_antigravity_child_tool_call(update: &Value, session_id: Option<&str>) -> bool {
    let Some(prefix) = antigravity_tool_call_conversation(update) else {
        return false;
    };
    is_uuid(prefix) && session_id != Some(prefix)
}

/// Whether `rec` is an Antigravity child-scoped bare tool update (`tool_call` / `tool_call_update`
/// with `<child_uuid>:<call_id>` tagged onto `_meta.acpmux.subagent` without any lifecycle change
/// in `_meta.acpmux.subagents`): the parent transcript ignores it and the child's own drawer pulls
/// its full transcript from `_acpmux/subagent_transcript`, so omitting it from parent `transcript`
/// pages keeps byte-bounded pages from filling with invisible child tool traffic.
pub(crate) fn is_ignored_child_tool_record(rec: &crate::store::EventRecord) -> bool {
    if rec.dir != "in"
        || !matches!(rec.kind.as_str(), "tool_call" | "tool_call_update")
        || rec.msg.get("method").and_then(Value::as_str) != Some(crate::rpc::method::SESSION_UPDATE)
    {
        return false;
    }
    let Some(params) = rec.msg.get("params") else { return false };
    let Some(mux) = params.pointer("/_meta/acpmux") else { return false };
    if mux.get("subagent").and_then(Value::as_str).is_none() {
        return false;
    }
    if mux.get("subagents").and_then(Value::as_array).is_some_and(|a| !a.is_empty()) {
        return false;
    }
    let Some(update) = params.get("update") else { return false };
    let sid = params.get("sessionId").and_then(Value::as_str);
    is_antigravity_child_tool_call(update, sid)
}

/// Standard 36-byte UUID (`8-4-4-4-12` hex digits), the format of Antigravity conversation ids.
fn is_uuid(id: &str) -> bool {
    let bytes = id.as_bytes();
    if bytes.len() != 36 {
        return false;
    }
    bytes.iter().enumerate().all(|(i, b)| match i {
        8 | 13 | 18 | 23 => *b == b'-',
        _ => b.is_ascii_hexdigit(),
    })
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

pub(crate) fn conversation_id_from_text(text: &str) -> Option<String> {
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

#[path = "subagents_antigravity_line.rs"]
mod line_filter;
pub(crate) use line_filter::is_ignored_child_tool_line;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "subagents_antigravity_tests.rs"]
mod tests;
