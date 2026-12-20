//! Antigravity (`agy`) child transcript reader and ACP replay.
//!
//! `agy` writes each conversation's live steps as JSON lines to
//! `<antigravity_home>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`.
//! Each line carries `step_index`, `source`, `type` (`SYSTEM_MESSAGE`, `USER_INPUT`,
//! `PLANNER_RESPONSE`, `GENERIC`), `status` (`DONE`, `RUNNING`, `ERROR`, `CANCELLED`),
//! `created_at` (RFC3339), and (on `PLANNER_RESPONSE`) `model`, `input_tokens`,
//! `cache_read_tokens`, `output_tokens`, `thinking`, `content`, and `tool_calls`.
//!
//! This module serves two consumers cleanly from the same format:
//! 1. [`TranscriptTail`]: incremental byte-offset tailer used by `hub/antigravity_subagents.rs` to
//!    surface live `action`, `toolUses`, `tokens`, `elapsedMs`, `model`, and real completion state.
//! 2. [`replay`]: converts a page of `transcript.jsonl` lines into standard ACP `sessionUpdate`
//!    objects for `_acpmux/subagent_transcript` readback.

use serde_json::{Map, Value, json};
use std::collections::{HashSet, VecDeque};
use std::io::{Read, Seek, SeekFrom};

/// Most bytes read in one incremental poll of a running child's transcript.
const MAX_POLL_BYTES: usize = 4 << 20;
/// Cap on a single parsed line in the live tailer (oversized lines are skipped, never stalled on).
const MAX_LINE_BYTES: usize = 2 << 20;
/// Cap on `action` label characters.
const ACTION_CHARS: usize = 60;
/// Cap on `lastMessage` characters.
const LAST_MESSAGE_CHARS: usize = 240;
/// Cap on full final `result` characters (matches `subagents.rs` `RESULT_CHARS`).
const RESULT_CHARS: usize = 32_000;
/// Cap on parent-targeted `send_message` replies retained per subagent snapshot.
const MAX_PARENT_MESSAGES: usize = 32;

/// Lifecycle state inferred from a child conversation's `transcript.jsonl`.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub enum ChildState {
    #[default]
    Running,
    Completed,
    Failed(Option<String>),
    Cancelled,
}

/// One `send_message` reply a child Antigravity subagent sent back to its parent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParentMessage {
    pub step: u64,
    pub call_index: usize,
    pub at_ms: Option<u64>,
    pub text: String,
}

/// Snapshot of a child Antigravity subagent's live progress and terminal state.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub state: ChildState,
    pub tokens: u64,
    pub tool_uses: u64,
    pub action: Option<String>,
    pub model: Option<String>,
    pub started_at_ms: Option<u64>,
    pub last_activity_ms: Option<u64>,
    pub last_message: Option<String>,
    pub result: Option<String>,
    pub parent_messages: Vec<ParentMessage>,
}

/// Incremental reader over one Antigravity child `transcript.jsonl`.
#[derive(Debug, Default, Clone)]
pub struct TranscriptTail {
    offset: u64,
    snapshot: Snapshot,
    open_tasks: HashSet<String>,
    pending_tool_results: usize,
    sent_to_parent: bool,
    used_async_waiter: bool,
    last_parent_message: Option<String>,
}

impl TranscriptTail {
    /// Current snapshot.
    pub fn snapshot(&self) -> &Snapshot {
        &self.snapshot
    }

    /// Whether the last complete line reached EOF, including any intervening writes.
    pub(crate) fn caught_up(&self, file: &std::fs::File) -> bool {
        file.metadata().is_ok_and(|meta| self.offset == meta.len())
    }

    /// Marks a previously settled child running again (e.g. after `send_message` woke it) while
    /// preserving `offset` past the already-read terminal entry so polling waits for new lines.
    pub fn mark_running(&mut self) {
        self.sent_to_parent = false;
        self.used_async_waiter = false;
        self.snapshot.state = ChildState::Running;
    }

    /// Reads any complete newly appended JSONL lines from `file`, updating state incrementally.
    /// Returns `true` when at least one new line was processed.
    pub fn poll_file(
        &mut self,
        file: &mut std::fs::File,
        parent_id: Option<&str>,
    ) -> std::io::Result<bool> {
        let len = file.metadata()?.len();
        if len < self.offset {
            // File was truncated/rewritten: start fresh from byte 0.
            *self = Self::default();
        }
        if len == self.offset {
            return Ok(false);
        }
        file.seek(SeekFrom::Start(self.offset))?;
        let to_read = (len - self.offset).min(MAX_POLL_BYTES as u64);
        let mut buf = Vec::with_capacity(usize::try_from(to_read).unwrap_or(MAX_POLL_BYTES));
        file.take(to_read).read_to_end(&mut buf)?;
        let Some(last_nl) = buf.iter().rposition(|b| *b == b'\n') else {
            // Single partial line longer than MAX_POLL_BYTES: skip ahead to its newline.
            if buf.len() >= MAX_POLL_BYTES {
                self.offset = self.offset.saturating_add(buf.len() as u64);
            }
            return Ok(false);
        };
        let mut processed = false;
        let mut start = 0usize;
        while start <= last_nl {
            let rel_end = buf
                .get(start..=last_nl)
                .and_then(|rest| rest.iter().position(|b| *b == b'\n'))
                .map_or(last_nl, |n| start + n);
            if let Some(raw) = buf.get(start..rel_end)
                && !raw.is_empty()
                && raw.len() <= MAX_LINE_BYTES
                && let Ok(val) = serde_json::from_slice::<Value>(raw)
            {
                self.ingest_line(&val, parent_id);
                processed = true;
            }
            start = rel_end + 1;
        }
        self.offset = self.offset.saturating_add((last_nl + 1) as u64);
        Ok(processed)
    }

    /// Feeds complete JSONL text into the incremental state machine.
    pub fn ingest_jsonl(&mut self, text: &str, parent_id: Option<&str>) {
        for raw in text.lines() {
            let trimmed = raw.trim();
            if trimmed.is_empty() || trimmed.len() > MAX_LINE_BYTES {
                continue;
            }
            if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                self.ingest_line(&val, parent_id);
            }
        }
    }

    /// Feeds one parsed JSON line from `transcript.jsonl` into the incremental state machine.
    pub fn ingest_line(&mut self, line: &Value, parent_id: Option<&str>) {
        let line_ts = line.get("created_at").and_then(Value::as_str).and_then(parse_rfc3339_ms);
        if let Some(ts) = line_ts {
            if self.snapshot.started_at_ms.is_none() {
                self.snapshot.started_at_ms = Some(ts);
            }
            self.snapshot.last_activity_ms = Some(ts);
        }
        let step_index = line
            .get("step_index")
            .and_then(Value::as_u64)
            .unwrap_or(self.snapshot.parent_messages.len() as u64);
        let kind = line.get("type").and_then(Value::as_str).unwrap_or("");
        let status = line.get("status").and_then(Value::as_str).unwrap_or("");
        match kind {
            "SYSTEM_MESSAGE" | "USER_INPUT" => {
                let content = line.get("content").and_then(Value::as_str).unwrap_or("");
                if let Some(done_task) = extract_finished_task_id(content) {
                    self.open_tasks.remove(&done_task);
                    // Background task wakeup: child is actively running again.
                    self.snapshot.state = ChildState::Running;
                } else if is_still_running_task_notice(content) {
                    // NotificationTimeoutSeconds wakeup while a background task is still running.
                    self.snapshot.state = ChildState::Running;
                } else if kind == "SYSTEM_MESSAGE"
                    && extract_message_sender(content)
                        .is_some_and(|sender| parent_id.is_some_and(|p| sender != p))
                {
                    // Message from a child/peer subagent (not a new prompt from parent): keep
                    // `used_async_waiter` set so waiting on remaining dependents stays Running.
                    self.sent_to_parent = false;
                    self.snapshot.state = ChildState::Running;
                } else {
                    // Initial prompt or follow-up message from parent/user resets completion.
                    self.sent_to_parent = false;
                    self.used_async_waiter = false;
                    self.snapshot.state = ChildState::Running;
                }
            }
            "ERROR_MESSAGE" => {
                if matches!(status, "CANCELLED" | "CANCELED") {
                    self.snapshot.state = ChildState::Cancelled;
                } else {
                    self.snapshot.state = ChildState::Failed(error_detail(line));
                }
            }
            "PLANNER_RESPONSE" => {
                if let Some(model) =
                    line.get("model").and_then(Value::as_str).filter(|s| !s.is_empty())
                {
                    self.snapshot.model = Some(model.to_owned());
                }
                let step_tokens = line
                    .get("input_tokens")
                    .and_then(Value::as_u64)
                    .unwrap_or(0)
                    .saturating_add(
                        line.get("cache_read_tokens").and_then(Value::as_u64).unwrap_or(0),
                    )
                    .saturating_add(line.get("output_tokens").and_then(Value::as_u64).unwrap_or(0));
                self.snapshot.tokens = self.snapshot.tokens.saturating_add(step_tokens);

                let calls = line
                    .get("tool_calls")
                    .and_then(Value::as_array)
                    .map(Vec::as_slice)
                    .unwrap_or(&[]);
                let content = line
                    .get("content")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());

                if !calls.is_empty() {
                    self.snapshot.tool_uses =
                        self.snapshot.tool_uses.saturating_add(calls.len() as u64);
                    for (call_index, tc) in calls.iter().enumerate() {
                        let name = tc
                            .get("name")
                            .or_else(|| tc.get("tool"))
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        let args = tc.get("args");
                        if let Some(action) = describe_tool_call(name, args) {
                            self.snapshot.action = Some(action);
                        }
                        if name == "send_message" {
                            let recipient =
                                arg_str(args, "Recipient").or_else(|| arg_str(args, "recipient"));
                            let targets_parent = match (parent_id, recipient.as_deref()) {
                                (Some(parent), Some(to)) => to == parent,
                                (None, Some(_)) => true,
                                _ => false,
                            };
                            if targets_parent {
                                self.sent_to_parent = true;
                                if let Some(msg) =
                                    arg_str(args, "Message").or_else(|| arg_str(args, "message"))
                                {
                                    let trimmed = msg.trim();
                                    if !trimmed.is_empty() {
                                        self.last_parent_message = Some(trimmed.to_owned());
                                        self.snapshot.last_message =
                                            Some(truncate_chars(trimmed, LAST_MESSAGE_CHARS));
                                        let entry = ParentMessage {
                                            step: step_index,
                                            call_index,
                                            at_ms: line_ts.or(self.snapshot.last_activity_ms),
                                            text: truncate_chars(trimmed, RESULT_CHARS),
                                        };
                                        if !self.snapshot.parent_messages.iter().any(|m| {
                                            m.step == entry.step && m.call_index == entry.call_index
                                        }) {
                                            if self.snapshot.parent_messages.len()
                                                >= MAX_PARENT_MESSAGES
                                            {
                                                self.snapshot.parent_messages.remove(0);
                                            }
                                            self.snapshot.parent_messages.push(entry);
                                        }
                                    }
                                }
                            }
                        } else if matches!(name, "invoke_subagent" | "schedule" | "run_workflow") {
                            self.used_async_waiter = true;
                            // Launching async work supersedes any prior/same-batch progress update
                            // sent to parent so the subagent stays Running while waiting on it.
                            self.sent_to_parent = false;
                        }
                    }
                }

                match status {
                    "ERROR" | "FAILED" => {
                        self.pending_tool_results = 0;
                        self.snapshot.state = ChildState::Failed(error_detail(line));
                    }
                    "CANCELLED" | "CANCELED" => {
                        self.pending_tool_results = 0;
                        self.snapshot.state = ChildState::Cancelled;
                    }
                    _ if !calls.is_empty() => {
                        self.pending_tool_results = calls.len();
                        self.snapshot.state = ChildState::Running;
                    }
                    _ => {
                        self.pending_tool_results = 0;
                        if let Some(text) = content
                            && !self.sent_to_parent
                        {
                            self.snapshot.last_message =
                                Some(truncate_chars(text, LAST_MESSAGE_CHARS));
                        }
                        if status == "DONE" {
                            let ready = self.open_tasks.is_empty()
                                && (self.sent_to_parent || !self.used_async_waiter);
                            if ready {
                                let final_text = self.last_parent_message.as_deref().or(content);
                                if let Some(text) = final_text {
                                    self.snapshot.last_message =
                                        Some(truncate_chars(text, LAST_MESSAGE_CHARS));
                                    self.snapshot.result = (text.chars().count() <= RESULT_CHARS)
                                        .then(|| text.to_owned());
                                }
                                self.snapshot.state = ChildState::Completed;
                            }
                        }
                    }
                }
            }
            "GENERIC" => {
                self.pending_tool_results = self.pending_tool_results.saturating_sub(1);
                let content = line.get("content").and_then(Value::as_str).unwrap_or("");
                if status == "RUNNING"
                    && let Some(task_id) = extract_running_task_id(content)
                {
                    self.open_tasks.insert(task_id);
                }
                let cancelled_task = extract_cancelled_task_id(content);
                if let Some(canceled_task) = &cancelled_task {
                    self.open_tasks.remove(canceled_task);
                }
                if matches!(status, "CANCELLED" | "CANCELED") && cancelled_task.is_none() {
                    self.snapshot.state = ChildState::Cancelled;
                }
            }
            _ => match status {
                "ERROR" | "FAILED" => {
                    self.snapshot.state = ChildState::Failed(error_detail(line));
                }
                "CANCELLED" | "CANCELED" => {
                    self.snapshot.state = ChildState::Cancelled;
                }
                _ => {}
            },
        }
    }
}

/// Converts Antigravity `transcript.jsonl` lines into standard ACP `sessionUpdate` objects,
/// returning one `Vec<Value>` per line in `lines[from..]`. Lines in `0..from` are walked first so
/// tool calls there pair with `GENERIC` results on the requested page.
pub fn replay(lines: &[Value], from: usize) -> Vec<Vec<Value>> {
    let mut pending: VecDeque<(String, String, String, &'static str)> = VecDeque::new();
    let mut out = Vec::with_capacity(lines.len().saturating_sub(from));
    for (at, line) in lines.iter().enumerate() {
        let mut updates = Vec::new();
        let kind = line.get("type").and_then(Value::as_str).unwrap_or("");
        let step_index = line.get("step_index").and_then(Value::as_u64).unwrap_or(at as u64);
        match kind {
            "USER_INPUT" | "SYSTEM_MESSAGE" => {
                if let Some(raw) = line.get("content").and_then(Value::as_str)
                    && let Some(text) = unwrap_prompt_message(raw)
                {
                    updates.push(json!({
                        "sessionUpdate": "user_message_chunk",
                        "content": {"type": "text", "text": text}
                    }));
                }
            }
            "PLANNER_RESPONSE" => {
                if let Some(thinking) =
                    line.get("thinking").and_then(Value::as_str).filter(|s| !s.trim().is_empty())
                {
                    updates.push(json!({
                        "sessionUpdate": "agent_thought_chunk",
                        "content": {"type": "text", "text": thinking}
                    }));
                }
                if let Some(content) =
                    line.get("content").and_then(Value::as_str).filter(|s| !s.trim().is_empty())
                {
                    updates.push(json!({
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": content}
                    }));
                }
                if let Some(calls) = line.get("tool_calls").and_then(Value::as_array) {
                    for (idx, tc) in calls.iter().enumerate() {
                        let name =
                            tc.get("name").and_then(Value::as_str).unwrap_or("tool").to_owned();
                        let args = tc.get("args");
                        let mut raw_input = decode_args(args);
                        if name == "run_command"
                            && let Some(obj) = raw_input.as_object_mut()
                            && !obj.contains_key("command")
                            && let Some(cmd) = obj.get("CommandLine").cloned()
                        {
                            obj.insert("command".into(), cmd);
                        }
                        let tool_kind = tool_acp_kind(&name);
                        let title = describe_tool_call(&name, args).unwrap_or_else(|| name.clone());
                        let call_id = format!("step-{step_index}-{idx}");
                        pending.push_back((
                            call_id.clone(),
                            name.clone(),
                            title.clone(),
                            tool_kind,
                        ));
                        let mut call_update = json!({
                            "sessionUpdate": "tool_call",
                            "toolCallId": call_id,
                            "name": name,
                            "title": title,
                            "kind": tool_kind,
                            "status": "in_progress",
                            "rawInput": raw_input,
                        });
                        if matches!(
                            name.as_str(),
                            "read_file"
                                | "view_file"
                                | "edit_file"
                                | "write_file"
                                | "replace_file_content"
                        ) && let Some(path) = call_update
                            .pointer("/rawInput/Path")
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                            .map(str::to_owned)
                            && let Some(obj) = call_update.as_object_mut()
                        {
                            obj.insert("locations".into(), json!([{"path": path}]));
                        }
                        updates.push(call_update);
                    }
                }
            }
            "GENERIC" => {
                let status = generic_status(line);
                let content = line.get("content").and_then(Value::as_str).unwrap_or("");
                let (call_id, name, title, tool_kind) = pending.pop_front().unwrap_or_else(|| {
                    (format!("step-{step_index}"), "tool".into(), "Tool result".into(), "other")
                });
                let mut update = Map::new();
                update.insert("sessionUpdate".into(), json!("tool_call_update"));
                update.insert("toolCallId".into(), json!(call_id));
                update.insert("name".into(), json!(name));
                update.insert("title".into(), json!(title));
                update.insert("kind".into(), json!(tool_kind));
                update.insert("status".into(), json!(status));
                if !content.is_empty() {
                    update.insert(
                        "content".into(),
                        json!([{"type": "content", "content": {"type": "text", "text": content}}]),
                    );
                }
                updates.push(Value::Object(update));
            }
            _ => {}
        }
        if at >= from {
            out.push(updates);
        }
    }
    out
}

fn generic_status(line: &Value) -> &'static str {
    let status = line.get("status").and_then(Value::as_str).unwrap_or("");
    if status == "RUNNING" {
        return "in_progress";
    }
    if matches!(status, "ERROR" | "FAILED") {
        return "failed";
    }
    if line.get("exit_code").and_then(Value::as_i64).is_some_and(|code| code != 0) {
        return "failed";
    }
    "completed"
}

fn tool_acp_kind(name: &str) -> &'static str {
    match name {
        "run_command" => "execute",
        "read_file" | "view_file" | "list_dir" => "read",
        "edit_file" | "write_file" | "replace_file_content" => "edit",
        "search_web" | "grep_search" | "find_by_name" => "search",
        _ => "other",
    }
}

/// Decodes Antigravity's `tool_calls[].args` map, where values are often JSON-encoded strings
/// (e.g. `"\"ls -la\""` or `"10000"`).
fn decode_args(args: Option<&Value>) -> Value {
    let Some(obj) = args.and_then(Value::as_object) else {
        return args.cloned().unwrap_or_else(|| json!({}));
    };
    let mut out = Map::with_capacity(obj.len());
    for (k, v) in obj {
        let decoded = match v.as_str() {
            Some(s) => serde_json::from_str::<Value>(s).unwrap_or_else(|_| v.clone()),
            None => v.clone(),
        };
        out.insert(k.clone(), decoded);
    }
    Value::Object(out)
}

/// Reads string key `key` from Antigravity's `tool_calls[].args`, unwrapping JSON-quoted strings.
fn arg_str(args: Option<&Value>, key: &str) -> Option<String> {
    let val = args?.get(key)?;
    if let Some(s) = val.as_str() {
        let unwrapped = serde_json::from_str::<String>(s).unwrap_or_else(|_| s.to_owned());
        (!unwrapped.is_empty()).then_some(unwrapped)
    } else {
        None
    }
}

/// Short human-readable description of a tool call for `subagent_progress.action` and replay title.
fn describe_tool_call(name: &str, args: Option<&Value>) -> Option<String> {
    let raw = match name {
        "run_command" => arg_str(args, "toolSummary")
            .or_else(|| arg_str(args, "CommandLine"))
            .unwrap_or_else(|| "Run command".into()),
        "read_file" => match arg_str(args, "Path").and_then(|p| basename(&p)) {
            Some(base) => format!("Read {base}"),
            None => "Read file".into(),
        },
        "edit_file" => match arg_str(args, "Path").and_then(|p| basename(&p)) {
            Some(base) => format!("Edit {base}"),
            None => "Edit file".into(),
        },
        "write_file" => match arg_str(args, "Path").and_then(|p| basename(&p)) {
            Some(base) => format!("Write {base}"),
            None => "Write file".into(),
        },
        "search_web" => match arg_str(args, "query") {
            Some(q) => format!("Search: {q}"),
            None => "Search web".into(),
        },
        "invoke_subagent" => match arg_str(args, "Role") {
            Some(role) => format!("Spawn {role}"),
            None => "Spawn subagent".into(),
        },
        "send_message" => "Send message".into(),
        "manage_subagents" => "Manage subagents".into(),
        "manage_task" => "Check background task".into(),
        "update_steps" => "Update checklist".into(),
        "" => return None,
        other => other.to_owned(),
    };
    let clean = crate::secret_scan::mask(&raw).split_whitespace().collect::<Vec<_>>().join(" ");
    (!clean.is_empty()).then(|| truncate_chars(&clean, ACTION_CHARS))
}

fn basename(path: &str) -> Option<String> {
    std::path::Path::new(path).file_name().and_then(|n| n.to_str()).map(str::to_owned)
}

/// Extracts `sender=<id>` from an Antigravity inter-agent `[Message]` system envelope.
pub(crate) fn extract_message_sender(raw: &str) -> Option<&str> {
    let (_, msg) = raw.split_once("[Message]")?;
    let head = msg.split_once("content=").map_or(msg, |(h, _)| h);
    let (_, rest) = head.split_once("sender=")?;
    let sender = rest.split_whitespace().next()?.trim();
    (!sender.is_empty()).then_some(sender)
}

pub(crate) fn unwrap_prompt_message(raw: &str) -> Option<String> {
    if let Some((_, rest)) = raw.split_once("<USER_REQUEST>")
        && let Some((inner, _)) = rest.split_once("</USER_REQUEST>")
    {
        let trimmed = inner.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_owned());
    }
    if let Some((_, msg)) = raw.split_once("[Message]")
        && let Some((_, rest)) = msg.split_once("content=")
    {
        let inner = rest.split_once("</SYSTEM_MESSAGE>").map_or(rest, |(body, _)| body).trim();
        return (!inner.is_empty()).then(|| inner.to_owned());
    }
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

fn extract_running_task_id(content: &str) -> Option<String> {
    let (_, rest) = content.split_once("task id: ")?;
    let id = rest.lines().next()?.trim();
    (!id.is_empty()).then(|| id.to_owned())
}

fn is_still_running_task_notice(content: &str) -> bool {
    content.split_once("Task id \"").is_some_and(|(_, rest)| {
        rest.split_once('"')
            .is_some_and(|(id, after)| !id.is_empty() && after.starts_with(" is still running"))
    })
}

fn extract_finished_task_id(content: &str) -> Option<String> {
    let (_, rest) = content.split_once("Task id \"")?;
    let (id, after) = rest.split_once('"')?;
    if (after.starts_with(" finished") || after.starts_with(" was canceled")) && !id.is_empty() {
        Some(id.to_owned())
    } else {
        None
    }
}

fn extract_cancelled_task_id(content: &str) -> Option<String> {
    let (_, rest) = content.split_once("Task \"")?;
    let (id, after) = rest.split_once('"')?;
    if (after.starts_with(" cancelled") || after.starts_with(" is not running")) && !id.is_empty() {
        Some(id.to_owned())
    } else {
        None
    }
}

fn error_detail(line: &Value) -> Option<String> {
    line.get("error")
        .and_then(Value::as_str)
        .or_else(|| line.get("content").and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| truncate_chars(s, LAST_MESSAGE_CHARS))
}

fn parse_rfc3339_ms(ts: &str) -> Option<u64> {
    let dt = chrono::DateTime::parse_from_rfc3339(ts).ok()?;
    u64::try_from(dt.timestamp_millis()).ok()
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let mut chars = text.chars();
    let head: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        let cut: String = head.chars().take(max_chars.saturating_sub(1)).collect();
        format!("{}…", cut.trim_end())
    } else {
        head
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "antigravity_transcript_tests.rs"]
mod tests;
