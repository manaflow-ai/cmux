//! Transcript parsing and per-session state machine for Antigravity (`agy acp`) subagents.
//!
//! `agy` writes every child conversation's lifecycle into the parent conversation's transcript at
//! `<gemini_home>/antigravity-cli/brain/<agent_session_id>/.system_generated/logs/transcript.jsonl`:
//! - `GENERIC` `"Created the following subagent:\n{ \"conversationId\": ... }"` pairs a pending
//!   `invoke_subagent` tool call with its Antigravity `conversationId`.
//! - `SYSTEM_MESSAGE` (`sender=system`) subagent errors mark the child `failed` immediately.
//! - `SYSTEM_MESSAGE` (`sender=<cid>`) messages mark the child `completed` with its summary.
//! - `SYSTEM_MESSAGE` (`sender=system`) force-cancellation notices mark all running children `cancelled`.
//! - `GENERIC` `manage_subagents` `list` snapshots reconcile `errored`/`idle`/`running` and
//!   cross-link unpaired calls by role.

use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::{Path, PathBuf};

/// Minimum gap between non-forced transcript reads on incoming ACP updates.
const SYNC_INTERVAL_MS: u64 = 500;
/// Tail window read when first attaching to an already-large transcript.
const INITIAL_TAIL_BYTES: u64 = 64 * 1024;
/// Maximum bytes read from `transcript.jsonl` in a single sync pass.
const MAX_READ_BYTES: u64 = 2 * 1024 * 1024;
/// Maximum tracked subagent calls kept per session.
const MAX_TRACKED_CALLS: usize = 256;
/// Maximum characters kept in `error` / `lastMessage` fields emitted on `subagent_state_update`.
const MAX_SUMMARY_CHARS: usize = 240;
/// Clock skew allowance when rejecting historical `"Created the following subagent:"` lines written
/// before a pending `invoke_subagent` call started.
const HISTORICAL_SKEW_MS: u64 = 30_000;

const INVOKE_SUBAGENT: &str = "invoke_subagent";
const SEND_MESSAGE: &str = "send_message";
const MANAGE_SUBAGENTS: &str = "manage_subagents";

const CREATED_MARKER: &str = "Created the following subagent:";
const ACTIVE_LIST_MARKER: &str = "active subagent(s):";
const FORCE_CANCEL_PREFIX: &str =
    "[Notice] All your subagents and background tasks have been stopped";
const ERROR_PREFIX: &str = "The subagent ";
const ERROR_ID_MARKER: &str = " with id \"";
const ERROR_DETAIL_MARKER: &str = "failed to start execution:";
const ERROR_FALLBACK_MARKER: &str = "encountered an error";

#[derive(Debug, Clone)]
struct PendingCall {
    call_id: String,
    role: Option<String>,
    started_at_ms: u64,
}

#[derive(Debug, Clone)]
struct TrackedCall {
    role: Option<String>,
    conversation_id: Option<String>,
    state: &'static str,
    started_at_ms: u64,
}

/// One live state transition discovered for an Antigravity subagent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SubagentChange {
    pub(super) call_id: String,
    pub(super) state: &'static str,
    pub(super) agent_id: Option<String>,
    pub(super) error: Option<String>,
    pub(super) last_message: Option<String>,
    pub(super) ended_at: Option<u64>,
    pub(super) started_at: Option<u64>,
    pub(super) reason: Option<&'static str>,
}

/// Outcome of observing a live ACP tool update on an Antigravity session.
#[derive(Debug, Default)]
pub(super) struct ObserveOutcome {
    pub(super) changes: Vec<SubagentChange>,
    pub(super) force_sync: bool,
    pub(super) should_watch: bool,
}

/// Per-session tracker for Antigravity subagent lifecycle state.
#[derive(Debug, Default)]
pub(super) struct Tracker {
    session_id: Option<String>,
    offset: u64,
    attached: bool,
    last_sync_ms: u64,
    pub(super) watcher_running: bool,
    pending: VecDeque<PendingCall>,
    pub(super) conv_to_call: HashMap<String, String>,
    calls: HashMap<String, TrackedCall>,
    seen_conversations: HashSet<String>,
}

impl Tracker {
    /// Whether any Antigravity subagent is currently running or awaiting conversation-id pairing.
    pub(super) fn has_active(&self) -> bool {
        !self.pending.is_empty() || self.calls.values().any(|c| c.state == "running")
    }

    /// Marks any foreground subagents left running from an earlier turn as inactive while keeping
    /// `conv_to_call`, `offset`, and `seen_conversations` so a later turn can still revive a prior
    /// subagent via `send_message` without re-reading old transcript history.
    pub(super) fn clear_active(&mut self) {
        self.pending.clear();
        for call in self.calls.values_mut() {
            if call.state == "running" {
                call.state = "cancelled";
            }
        }
    }

    /// Observes one live `tool_call` or `tool_call_update` on an Antigravity session.
    pub(super) fn observe_tool_call(&mut self, update: &Value, now_ms: u64) -> ObserveOutcome {
        let mut out = ObserveOutcome::default();
        let kind = update.get("sessionUpdate").and_then(Value::as_str);
        if !matches!(kind, Some("tool_call" | "tool_call_update")) {
            return out;
        }
        let Some(name) = update.get("name").and_then(Value::as_str) else {
            return out;
        };
        let status = update.get("status").and_then(Value::as_str);
        let input = update.get("rawInput").filter(|v| v.is_object()).or_else(|| update.get("args"));

        match name {
            INVOKE_SUBAGENT => self.observe_invoke(update, input, status, now_ms, &mut out),
            SEND_MESSAGE => self.observe_send_message(input, status, &mut out),
            MANAGE_SUBAGENTS if status == Some("completed") => {
                self.observe_manage(update, input, now_ms, &mut out);
            }
            _ => {}
        }
        out
    }

    fn observe_invoke(
        &mut self,
        update: &Value,
        input: Option<&Value>,
        status: Option<&str>,
        now_ms: u64,
        out: &mut ObserveOutcome,
    ) {
        let Some(call_id) = update.get("toolCallId").and_then(Value::as_str) else {
            return;
        };
        let role = non_empty_str(input, "Role").map(str::to_owned);
        if status == Some("failed") {
            self.pending.retain(|p| p.call_id != call_id);
            if let Some(tracked) = self.calls.get_mut(call_id) {
                tracked.state = "failed";
            }
            return;
        }
        if !self.calls.contains_key(call_id) {
            self.prune_if_needed();
            self.calls.insert(
                call_id.to_owned(),
                TrackedCall {
                    role: role.clone(),
                    conversation_id: None,
                    state: "running",
                    started_at_ms: now_ms,
                },
            );
            self.pending.push_back(PendingCall {
                call_id: call_id.to_owned(),
                role,
                started_at_ms: now_ms,
            });
        } else if let Some(tracked) = self.calls.get_mut(call_id)
            && tracked.role.is_none()
            && role.is_some()
        {
            tracked.role = role;
        }
        // If a future `agy` release includes `conversationId` in ACP tool output, bind it directly.
        if let Some(cid) =
            tool_output_text(update).and_then(|t| extract_created_conversation_id(&t))
        {
            self.bind_call(call_id, &cid);
        }
        if status == Some("completed") {
            out.force_sync = true;
        }
        out.should_watch = true;
    }

    fn observe_send_message(
        &mut self,
        input: Option<&Value>,
        status: Option<&str>,
        out: &mut ObserveOutcome,
    ) {
        if status == Some("failed") {
            return;
        }
        let Some(recipient) = non_empty_str(input, "Recipient") else {
            return;
        };
        if let Some(call_id) = self.conv_to_call.get(recipient).cloned()
            && let Some(tracked) = self.calls.get_mut(&call_id)
            && tracked.state != "running"
        {
            tracked.state = "running";
            out.changes.push(SubagentChange {
                call_id,
                state: "running",
                agent_id: Some(recipient.to_owned()),
                error: None,
                last_message: None,
                ended_at: None,
                started_at: Some(tracked.started_at_ms),
                reason: None,
            });
            out.should_watch = true;
        }
    }

    fn observe_manage(
        &mut self,
        update: &Value,
        input: Option<&Value>,
        now_ms: u64,
        out: &mut ObserveOutcome,
    ) {
        match non_empty_str(input, "Action") {
            Some("kill") => {
                if let Some(ids) =
                    input.and_then(|v| v.get("ConversationIds")).and_then(Value::as_array)
                {
                    for cid in ids.iter().filter_map(Value::as_str) {
                        if let Some(call_id) = self.conv_to_call.get(cid).cloned() {
                            self.transition(
                                &call_id,
                                "cancelled",
                                None,
                                None,
                                Some(now_ms),
                                Some("killed"),
                                &mut out.changes,
                            );
                        }
                    }
                }
            }
            Some("kill_all") => {
                self.cancel_all_running(Some(now_ms), Some("killed"), &mut out.changes);
            }
            Some("list") => {
                if let Some(text) = tool_output_text(update) {
                    self.apply_listing_text(&text, Some(now_ms), &mut out.changes);
                }
                out.force_sync = true;
            }
            _ => {}
        }
    }

    /// Reads newly appended lines from `agent_session_id`'s `transcript.jsonl` under `homes` and
    /// returns any live subagent state changes.
    pub(super) fn sync_with_homes(
        &mut self,
        agent_session_id: &str,
        homes: &[PathBuf],
        force: bool,
        now_ms: u64,
    ) -> Vec<SubagentChange> {
        if !valid_session_id(agent_session_id) {
            return Vec::new();
        }
        if !force && now_ms.saturating_sub(self.last_sync_ms) < SYNC_INTERVAL_MS {
            return Vec::new();
        }
        if self.session_id.as_deref() != Some(agent_session_id) {
            self.session_id = Some(agent_session_id.to_owned());
            self.offset = 0;
            self.attached = false;
        }
        let Some(mut file) = open_transcript(homes, agent_session_id) else {
            self.last_sync_ms = now_ms;
            return Vec::new();
        };
        let Ok(meta) = file.metadata() else {
            self.last_sync_ms = now_ms;
            return Vec::new();
        };
        if !meta.is_file() {
            self.last_sync_ms = now_ms;
            return Vec::new();
        }
        let len = meta.len();

        if !self.attached {
            self.attached = true;
            if len > INITIAL_TAIL_BYTES {
                let start = len.saturating_sub(INITIAL_TAIL_BYTES);
                if file.seek(SeekFrom::Start(start)).is_ok() {
                    let mut probe = Vec::new();
                    if (&file).take(INITIAL_TAIL_BYTES).read_to_end(&mut probe).is_ok() {
                        self.offset = probe
                            .iter()
                            .position(|&b| b == b'\n')
                            .map_or(len, |nl| start.saturating_add((nl + 1) as u64));
                    }
                }
            }
        }

        if len < self.offset {
            self.offset = 0;
        }
        if len == self.offset || file.seek(SeekFrom::Start(self.offset)).is_err() {
            self.last_sync_ms = now_ms;
            return Vec::new();
        }

        let mut buf = Vec::new();
        if file.take(MAX_READ_BYTES).read_to_end(&mut buf).is_err() {
            self.last_sync_ms = now_ms;
            return Vec::new();
        }
        self.last_sync_ms = now_ms;

        // Only advance past the final newline so a line still being flushed is read whole later.
        let Some(last_nl) = buf.iter().rposition(|&b| b == b'\n') else {
            return Vec::new();
        };
        let Some(complete) = buf.get(..=last_nl) else {
            return Vec::new();
        };
        self.offset = self.offset.saturating_add((last_nl + 1) as u64);

        let mut changes = Vec::new();
        for raw_line in complete.split(|&b| b == b'\n') {
            if let Ok(line) = std::str::from_utf8(raw_line) {
                let trimmed = line.trim();
                if !trimmed.is_empty() {
                    self.process_line(trimmed, &mut changes);
                }
            }
        }
        changes
    }

    fn process_line(&mut self, line: &str, changes: &mut Vec<SubagentChange>) {
        if !line.contains("SYSTEM_MESSAGE")
            && !line.contains(CREATED_MARKER)
            && !line.contains(ACTIVE_LIST_MARKER)
        {
            return;
        }
        let Ok(entry) = serde_json::from_str::<Value>(line) else {
            return;
        };
        let entry_ts =
            entry.get("created_at").and_then(Value::as_str).and_then(crate::clock_text::rfc3339_ms);
        let Some(content) = entry.get("content").and_then(Value::as_str) else {
            return;
        };
        match entry.get("type").and_then(Value::as_str) {
            Some("GENERIC") => {
                if entry.get("status").and_then(Value::as_str) == Some("RUNNING") {
                    return;
                }
                if let Some(cid) = extract_created_conversation_id(content) {
                    self.pair_created(&cid, entry_ts);
                }
                if content.contains(ACTIVE_LIST_MARKER) {
                    self.apply_listing_text(content, entry_ts, changes);
                }
            }
            Some("SYSTEM_MESSAGE") => self.process_system_message(content, entry_ts, changes),
            _ => {}
        }
    }

    fn pair_created(&mut self, cid: &str, entry_ts: Option<u64>) {
        if self.seen_conversations.contains(cid) {
            return;
        }
        if let Some(front) = self.pending.front() {
            if let Some(ts) = entry_ts
                && ts.saturating_add(HISTORICAL_SKEW_MS) < front.started_at_ms
            {
                self.seen_conversations.insert(cid.to_owned());
                return;
            }
            if let Some(popped) = self.pending.pop_front() {
                self.bind_call(&popped.call_id, cid);
            }
        } else {
            self.seen_conversations.insert(cid.to_owned());
        }
    }

    fn bind_call(&mut self, call_id: &str, cid: &str) {
        self.seen_conversations.insert(cid.to_owned());
        self.pending.retain(|p| p.call_id != call_id);
        self.conv_to_call.insert(cid.to_owned(), call_id.to_owned());
        if let Some(tracked) = self.calls.get_mut(call_id) {
            tracked.conversation_id = Some(cid.to_owned());
        }
    }

    /// Resolves `cid` to its tracked `tool_call_id`, swapping out-of-order parallel pairings when
    /// `role` identifies the actual call, or cross-linking an unpaired pending call by `role`.
    fn resolve_or_reconcile(
        &mut self,
        cid: &str,
        role: Option<&str>,
        event_ts: Option<u64>,
    ) -> Option<String> {
        if let Some(existing_call) = self.conv_to_call.get(cid).cloned() {
            if let Some(reported_role) = role
                && self
                    .calls
                    .get(&existing_call)
                    .and_then(|c| c.role.as_deref())
                    .is_some_and(|r| r != reported_role)
            {
                let better = self
                    .calls
                    .iter()
                    .find(|(id, c)| {
                        id.as_str() != existing_call.as_str()
                            && c.state == "running"
                            && c.role.as_deref() == Some(reported_role)
                            && c.conversation_id.as_deref() != Some(cid)
                    })
                    .map(|(id, c)| (id.clone(), c.conversation_id.clone()));
                if let Some((other_call, other_cid)) = better {
                    self.conv_to_call.insert(cid.to_owned(), other_call.clone());
                    if let Some(c) = self.calls.get_mut(&other_call) {
                        c.conversation_id = Some(cid.to_owned());
                    }
                    if let Some(prev_cid) = other_cid {
                        self.conv_to_call.insert(prev_cid.clone(), existing_call.clone());
                        if let Some(c) = self.calls.get_mut(&existing_call) {
                            c.conversation_id = Some(prev_cid);
                        }
                    } else if let Some(c) = self.calls.get_mut(&existing_call) {
                        c.conversation_id = None;
                    }
                    self.pending.retain(|p| p.call_id != other_call);
                    return Some(other_call);
                }
            }
            return Some(existing_call);
        }

        if self.seen_conversations.contains(cid) {
            return None;
        }
        let reported_role = role?;
        let idx = self.pending.iter().position(|p| {
            p.role.as_deref() == Some(reported_role)
                && event_ts
                    .is_none_or(|ts| ts.saturating_add(HISTORICAL_SKEW_MS) >= p.started_at_ms)
        })?;
        let matched = self.pending.remove(idx)?;
        self.bind_call(&matched.call_id, cid);
        Some(matched.call_id)
    }

    fn process_system_message(
        &mut self,
        content: &str,
        entry_ts: Option<u64>,
        changes: &mut Vec<SubagentChange>,
    ) {
        let Some(msg) = parse_system_message(content) else {
            return;
        };
        let ts = msg.timestamp_ms.or(entry_ts);
        if msg.sender == "system" {
            if msg.body.starts_with(FORCE_CANCEL_PREFIX) {
                self.cancel_all_running(ts, Some("force_cancelled"), changes);
                return;
            }
            if let Some(err) = parse_subagent_error(msg.body)
                && let Some(call_id) = self.resolve_or_reconcile(err.cid, err.role, ts)
            {
                let summary = truncate_summary(err.detail);
                self.transition(
                    &call_id,
                    "failed",
                    (!summary.is_empty()).then_some(summary),
                    None,
                    ts,
                    None,
                    changes,
                );
            }
            return;
        }

        if let Some(call_id) = self.conv_to_call.get(msg.sender).cloned() {
            let summary = truncate_summary(msg.body);
            self.transition(
                &call_id,
                "completed",
                None,
                (!summary.is_empty()).then_some(summary),
                ts,
                None,
                changes,
            );
        }
    }

    fn apply_listing_text(
        &mut self,
        content: &str,
        entry_ts: Option<u64>,
        changes: &mut Vec<SubagentChange>,
    ) {
        let Some(items) = extract_active_subagent_list(content) else {
            return;
        };
        for item in items {
            let Some(cid) = item.get("conversationId").and_then(Value::as_str) else {
                continue;
            };
            let role = item.get("role").and_then(Value::as_str).filter(|s| !s.is_empty());
            let state = item.get("state").and_then(Value::as_str);
            let detail = item.get("stateDetail").and_then(Value::as_str).filter(|s| !s.is_empty());
            let last_step_ts = item
                .get("lastStepTime")
                .and_then(Value::as_str)
                .and_then(crate::clock_text::rfc3339_ms);
            let Some(call_id) = self.resolve_or_reconcile(cid, role, last_step_ts.or(entry_ts))
            else {
                continue;
            };
            match state {
                Some("errored") => {
                    let err = detail.map(truncate_summary).filter(|s| !s.is_empty());
                    self.transition(
                        &call_id,
                        "failed",
                        err,
                        None,
                        last_step_ts.or(entry_ts),
                        None,
                        changes,
                    );
                }
                Some("idle") => {
                    self.transition(
                        &call_id,
                        "completed",
                        None,
                        None,
                        last_step_ts.or(entry_ts),
                        None,
                        changes,
                    );
                }
                Some("running") => {
                    if let Some(tracked) = self.calls.get_mut(&call_id)
                        && matches!(tracked.state, "completed" | "cancelled")
                    {
                        tracked.state = "running";
                        changes.push(SubagentChange {
                            call_id,
                            state: "running",
                            agent_id: tracked.conversation_id.clone(),
                            error: None,
                            last_message: None,
                            ended_at: None,
                            started_at: Some(tracked.started_at_ms),
                            reason: None,
                        });
                    }
                }
                _ => {}
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn transition(
        &mut self,
        call_id: &str,
        next_state: &'static str,
        error: Option<String>,
        last_message: Option<String>,
        ended_at: Option<u64>,
        reason: Option<&'static str>,
        changes: &mut Vec<SubagentChange>,
    ) {
        let Some(tracked) = self.calls.get_mut(call_id) else {
            return;
        };
        if tracked.state != "running" {
            return;
        }
        tracked.state = next_state;
        let agent_id = tracked.conversation_id.clone();
        let started_at = Some(tracked.started_at_ms);
        self.pending.retain(|p| p.call_id != call_id);
        changes.push(SubagentChange {
            call_id: call_id.to_owned(),
            state: next_state,
            agent_id,
            error,
            last_message,
            ended_at,
            started_at,
            reason,
        });
    }

    fn cancel_all_running(
        &mut self,
        ended_at: Option<u64>,
        reason: Option<&'static str>,
        changes: &mut Vec<SubagentChange>,
    ) {
        let mut running: Vec<(u64, String)> = self
            .calls
            .iter()
            .filter(|(_, c)| c.state == "running")
            .map(|(id, c)| (c.started_at_ms, id.clone()))
            .collect();
        running.sort();
        self.pending.clear();
        for (_, call_id) in running {
            self.transition(&call_id, "cancelled", None, None, ended_at, reason, changes);
        }
    }

    fn prune_if_needed(&mut self) {
        if self.calls.len() < MAX_TRACKED_CALLS {
            return;
        }
        let mut ended: Vec<(u64, String)> = self
            .calls
            .iter()
            .filter(|(_, c)| c.state != "running")
            .map(|(id, c)| (c.started_at_ms, id.clone()))
            .collect();
        ended.sort();
        for (_, id) in ended.into_iter().take(MAX_TRACKED_CALLS / 2) {
            if let Some(removed) = self.calls.remove(&id)
                && let Some(cid) = removed.conversation_id
            {
                self.conv_to_call.remove(&cid);
            }
        }
    }
}

struct ParsedSystemMessage<'a> {
    timestamp_ms: Option<u64>,
    sender: &'a str,
    body: &'a str,
}

struct ParsedSubagentError<'a> {
    role: Option<&'a str>,
    cid: &'a str,
    detail: &'a str,
}

fn parse_system_message(content: &str) -> Option<ParsedSystemMessage<'_>> {
    let (_, after_prefix) = content.split_once("[Message] ")?;
    let trimmed_end = after_prefix
        .split_once("\n</SYSTEM_MESSAGE>")
        .or_else(|| after_prefix.split_once("</SYSTEM_MESSAGE>"))
        .map_or(after_prefix, |(head, _)| head);
    let (header, body) = trimmed_end.split_once(" content=")?;
    let mut timestamp_ms = None;
    let mut sender = None;
    for token in header.split_whitespace() {
        if let Some(ts) = token.strip_prefix("timestamp=") {
            timestamp_ms = crate::clock_text::rfc3339_ms(ts);
        } else if let Some(s) = token.strip_prefix("sender=") {
            sender = Some(s);
        }
    }
    let sender = sender.filter(|s| !s.is_empty())?;
    Some(ParsedSystemMessage { timestamp_ms, sender, body: body.trim() })
}

fn parse_subagent_error(body: &str) -> Option<ParsedSubagentError<'_>> {
    let rest = body.strip_prefix(ERROR_PREFIX)?;
    let (before_id, after_id) = rest.split_once(ERROR_ID_MARKER)?;
    let (cid, after_cid) = after_id.split_once('"')?;
    if cid.is_empty() || !after_cid.contains(ERROR_FALLBACK_MARKER) {
        return None;
    }
    let role = before_id.rsplit_once(" (").map(|(r, _)| r.trim()).filter(|r| !r.is_empty());
    let detail = after_cid
        .split_once(ERROR_DETAIL_MARKER)
        .map(|(_, d)| d.trim())
        .or_else(|| after_cid.split_once(ERROR_FALLBACK_MARKER).map(|(_, d)| d.trim()))
        .filter(|d| !d.is_empty())
        .unwrap_or(body);
    Some(ParsedSubagentError { role, cid, detail })
}

fn extract_created_conversation_id(content: &str) -> Option<String> {
    let (_, after_marker) = content.split_once(CREATED_MARKER)?;
    let tail = after_marker.get(after_marker.find('{')?..)?;
    let obj = serde_json::Deserializer::from_str(tail).into_iter::<Value>().next()?.ok()?;
    obj.get("conversationId").and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
}

fn extract_active_subagent_list(content: &str) -> Option<Vec<Value>> {
    let (_, after_marker) = content.split_once(ACTIVE_LIST_MARKER)?;
    let tail = after_marker.get(after_marker.find('[')?..)?;
    let val = serde_json::Deserializer::from_str(tail).into_iter::<Value>().next()?.ok()?;
    val.as_array().cloned()
}

fn non_empty_str<'a>(v: Option<&'a Value>, key: &str) -> Option<&'a str> {
    v.and_then(|obj| obj.get(key)).and_then(Value::as_str).filter(|s| !s.is_empty())
}

fn tool_output_text(update: &Value) -> Option<String> {
    if let Some(parts) = update.get("content").and_then(Value::as_array) {
        for part in parts {
            if let Some(text) = part.pointer("/content/text").and_then(Value::as_str)
                && !text.is_empty()
            {
                return Some(text.to_owned());
            }
        }
    }
    update.get("rawOutput").and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
}

fn truncate_summary(text: &str) -> String {
    let normalized = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut chars = normalized.chars();
    let head: String = chars.by_ref().take(MAX_SUMMARY_CHARS).collect();
    if chars.next().is_some() {
        format!("{}…", head.chars().take(MAX_SUMMARY_CHARS - 1).collect::<String>().trim_end())
    } else {
        head
    }
}

/// Validates an Antigravity `agent_session_id` before joining it into a filesystem path: strictly
/// ASCII alphanumeric, `-`, or `_` (blocks path traversal, separators, and NUL bytes).
pub(super) fn valid_session_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

/// Candidate Gemini / Antigravity home folders where `antigravity-cli/brain/` lives.
pub(super) fn antigravity_homes(launch_env: Option<&BTreeMap<String, String>>) -> Vec<PathBuf> {
    let env_path = |key: &str| {
        launch_env
            .and_then(|m| m.get(key))
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .or_else(|| std::env::var_os(key).filter(|v| !v.is_empty()).map(PathBuf::from))
    };
    let mut out = Vec::new();
    let mut push_unique = |path: PathBuf| {
        if !out.contains(&path) {
            out.push(path);
        }
    };
    if let Some(gh) = env_path("GEMINI_HOME") {
        push_unique(gh);
    }
    if let Some(gch) = env_path("GEMINI_CLI_HOME") {
        push_unique(gch.join(".gemini"));
    }
    if let Some(home) = env_path("HOME").or_else(dirs::home_dir) {
        push_unique(home.join(".gemini"));
        push_unique(home.join(".cache").join(".gemini"));
    }
    out
}

#[cfg(unix)]
fn open_folder(root: &Path) -> Option<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt as _;
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(root)
        .ok()
}

#[cfg(unix)]
fn open_at(dir: &std::fs::File, parts: &[&std::ffi::OsStr]) -> Option<std::fs::File> {
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::os::unix::ffi::OsStrExt as _;
    let dir_flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let file_flags = libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;
    let at = |dir: &std::fs::File, name: &std::ffi::OsStr, flags: libc::c_int| {
        let name = std::ffi::CString::new(name.as_bytes()).ok()?;
        // SAFETY: `dir` is open for this call and `name` is NUL-terminated; the returned fd is
        // immediately owned by `OwnedFd`.
        let fd = unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), flags) };
        (fd >= 0).then(|| std::fs::File::from(unsafe { OwnedFd::from_raw_fd(fd) }))
    };
    let (last, folders) = parts.split_last()?;
    let mut held: Option<std::fs::File> = None;
    for name in folders {
        held = Some(at(held.as_ref().unwrap_or(dir), name, dir_flags)?);
    }
    at(held.as_ref().unwrap_or(dir), last, file_flags)
}

#[cfg(unix)]
pub(super) fn open_transcript(homes: &[PathBuf], session_id: &str) -> Option<std::fs::File> {
    use std::ffi::OsStr;
    if !valid_session_id(session_id) {
        return None;
    }
    let parts = [
        OsStr::new(session_id),
        OsStr::new(".system_generated"),
        OsStr::new("logs"),
        OsStr::new("transcript.jsonl"),
    ];
    homes.iter().find_map(|home| {
        let brain = std::fs::canonicalize(home.join("antigravity-cli").join("brain")).ok()?;
        let root = open_folder(&brain)?;
        let file = open_at(&root, &parts)?;
        file.metadata().ok()?.is_file().then_some(file)
    })
}

#[cfg(not(unix))]
pub(super) fn open_transcript(homes: &[PathBuf], session_id: &str) -> Option<std::fs::File> {
    if !valid_session_id(session_id) {
        return None;
    }
    homes.iter().find_map(|home| {
        let path = home
            .join("antigravity-cli")
            .join("brain")
            .join(session_id)
            .join(".system_generated")
            .join("logs")
            .join("transcript.jsonl");
        let meta = std::fs::symlink_metadata(&path).ok()?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return None;
        }
        std::fs::OpenOptions::new().read(true).open(&path).ok()
    })
}
