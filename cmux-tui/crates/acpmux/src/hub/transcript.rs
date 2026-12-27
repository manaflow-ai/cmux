//! The bounded plain-text transcript a fresh agent session is seeded with.

use super::bounded::{BoundedSuffix, Chars, TrimmedText};
use super::*;
use std::collections::{HashMap, HashSet, VecDeque};

const KINDS: &[&str] = &["user_message", "agent_message_chunk", "compaction_summary"];

/// Kinds scanned when building a full rehydration transcript (`Hub::transcript`): dialogue,
/// compaction summaries, and tool calls/updates so the fresh session receives a compact,
/// deterministic `<workspace_state>` ledger of modified files, inspected files, and commands.
const TRANSCRIPT_KINDS: &[&str] =
    &["user_message", "agent_message_chunk", "compaction_summary", "tool_call", "tool_call_update"];

/// The most characters a replay into an agent session carries (a fork's or a refused resume's
/// whole transcript, an older agent session's missed turns): a long chat whole, about 50K tokens.
/// A longer one keeps its first prompt and newest messages word for word and shortens the ones
/// between (`TranscriptBuilder`): the agent holds every turn the chat shows, and is told which it
/// holds only in part (#50094).
pub(super) const REPLAY_CHARS: usize = 200_000;

/// Bounds on the deterministic `<workspace_state>` ledger included in rehydrated transcripts.
const MAX_MODIFIED_FILES: usize = 40;
const MAX_READ_FILES: usize = 20;
const MAX_RECENT_COMMANDS: usize = 15;
const MAX_FAILED_COMMANDS: usize = 8;
const MAX_CMD_CHARS: usize = 140;
const MAX_TRACKED_CMD_IDS: usize = 512;
const MAX_WORKSPACE_STATE_CHARS: usize = 8_192;

/// A receipt settles the echo that preceded it, never a later
/// admission of the same prompt. Old logs only name the prompt and turn.
#[derive(Default)]
pub(super) struct SteerHistory {
    latest: HashMap<String, (u64, Option<String>)>,
    discarded: HashSet<u64>,
}

impl SteerHistory {
    pub(super) fn record(&mut self, e: &EventRecord, stopped: bool) {
        if e.dir != "mux" {
            return;
        }
        let field = |key: &str| e.msg.get(key).and_then(Value::as_str);
        let Some(id) = field("promptId") else { return };
        let turn = field("steerTurnId").or_else(|| field("turnId"));
        if e.kind == "user_message" && e.msg.get("steer") == Some(&Value::Bool(true)) {
            self.latest.insert(id.to_owned(), (e.seq, turn.map(str::to_owned)));
            if stopped {
                self.discarded.insert(e.seq);
            }
        } else if matches!(e.kind.as_str(), "steer_read" | "steer_withdrawn" | "prompt_refused") {
            let seq = e.msg.get("steerSeq").and_then(Value::as_u64).or_else(|| {
                let (seq, prior_turn) = self.latest.get(id)?;
                (turn.is_some() && turn == prior_turn.as_deref()
                    || turn.is_none() && e.kind != "prompt_refused")
                    .then_some(*seq)
            });
            if let Some(seq) = seq.filter(|seq| *seq < e.seq) {
                if e.kind == "steer_read" {
                    // A Stop cannot take back words already read.
                    self.discarded.remove(&seq);
                } else {
                    self.discarded.insert(seq);
                }
            }
        }
    }

    pub(super) fn discarded(&self, seq: u64) -> bool {
        self.discarded.contains(&seq)
    }
}

impl Hub {
    // Refusals are indexed, including in old logs. Collect just the
    // rejected echo sequences before reducing text: the id can be used
    // again by a successful resend and the original may already have
    // become the first prompt or a shortened excerpt.
    fn refused_echoes(&self, id: &str, after: u64) -> anyhow::Result<HashSet<u64>> {
        let mut history = SteerHistory::default();
        let mut legacy = HashSet::new();
        let mut stopped = HashSet::new();
        let mut replaced = HashMap::new();
        // A targeted Stop may be in the restored prefix even if the
        // correction raced it and the echo only exists in the tail.
        self.store.scan_kinds_after_strict(
            id,
            0,
            &[
                "prompt_refused",
                "steer_withdrawn",
                "prompt_stop_requested",
                "queue_removed",
                "queue_updated",
            ],
            &mut |e| {
                if e.dir != "mux" {
                    return true;
                }
                let field = |k: &str| e.msg.get(k).and_then(Value::as_str);
                if e.kind == "prompt_stop_requested" {
                    if let Some(prompt) = field("promptId") {
                        stopped.insert(super::auto_resume::split_attempt(prompt).0.to_owned());
                    }
                } else if e.seq > after
                    && matches!(e.kind.as_str(), "queue_removed" | "queue_updated")
                {
                    if let (Some(turn), Some(prompt)) = (field("turnId"), field("promptId")) {
                        replaced.insert((turn.to_owned(), prompt.to_owned()), e.seq);
                    }
                } else if e.seq > after {
                    if let Some(seq) = e.msg.get("steerSeq").and_then(Value::as_u64) {
                        if seq > after && seq < e.seq {
                            history.discarded.insert(seq);
                        }
                    } else if let Some(prompt) = field("promptId") {
                        legacy.insert(prompt.to_owned());
                    }
                }
                true
            },
        )?;
        // A fallback row owns exactly one earlier echo. Its removal or
        // edit retires that echo. Send now may put the same prompt back
        // through steering any number of times. Each committed replacement
        // supersedes the prior echo, even if this one is later withdrawn.
        // A dequeue alone is insufficient: the daemon can quit before
        // recording a replacement. A fresh send may reuse the prompt ID.
        let mut pending = HashMap::new();
        self.store.scan_kinds_after_strict(id, after, &["queued"], &mut |e| {
            if e.dir == "mux"
                && let Some(seq) = e
                    .msg
                    .get("recoveredSteerSeq")
                    .or_else(|| e.msg.get("fallbackSteerSeq"))
                    .and_then(Value::as_u64)
                && seq > after
                && seq < e.seq
                && let Some(turn) = e.msg.get("turnId").and_then(Value::as_str)
                && let Some(prompt) = e.msg.get("promptId").and_then(Value::as_str)
            {
                let key = (turn.to_owned(), prompt.to_owned());
                if replaced.get(&key).is_some_and(|end| *end > e.seq) {
                    history.discarded.insert(seq);
                } else {
                    pending.insert(key, (seq, e.seq));
                }
            }
            true
        })?;
        if let Some(start) = pending.values().map(|(_, seq)| *seq).min() {
            self.store.scan_kinds_after_strict(id, start, &["user_message"], &mut |e| {
                if e.dir == "mux"
                    && let Some(prompt) = e.msg.get("promptId").and_then(Value::as_str)
                    && let Some(turn) = e
                        .msg
                        .get("fromQueueTurn")
                        .or_else(|| e.msg.get("turnId"))
                        .and_then(Value::as_str)
                    && let Some((seq, queued)) = pending.get(&(turn.to_owned(), prompt.to_owned()))
                    && e.seq > *queued
                {
                    history.discarded.insert(*seq);
                }
                true
            })?;
        }
        // Only legacy receipts and targeted stops need to find the
        // original echo. Keep the ordinary case on the indexed path.
        if !stopped.is_empty() || !legacy.is_empty() {
            self.store.scan_kinds_after_strict(
                id,
                after,
                &["user_message", "steer_read", "steer_withdrawn", "prompt_refused"],
                &mut |e| {
                    if let Some(prompt) = e.msg.get("promptId").and_then(Value::as_str) {
                        let stopped = stopped.contains(super::auto_resume::split_attempt(prompt).0);
                        if stopped || legacy.contains(prompt) {
                            history.record(&e, stopped);
                        }
                    }
                    true
                },
            )?;
        }
        Ok(history.discarded)
    }

    /// Build a plain-text transcript from the log for rehydration: the chat's first prompt, a
    /// compact deterministic `<workspace_state>` ledger of files modified/inspected and commands
    /// run (when tool calls were recorded), and after a compaction the latest compaction summary
    /// and the messages since, fit to `max_chars` as [`TranscriptBuilder`] says.
    ///
    /// `prompt_id` is the turn the transcript is sent with. Its prompt is logged before the
    /// transcript is built and goes to the agent right after it, so the transcript leaves it
    /// out: sent in both, a restored chat's prompt reached the agent twice.
    pub(super) fn transcript(
        &self,
        session: &Session,
        max_chars: usize,
        prompt_id: &str,
    ) -> Option<String> {
        let cwd = session.read_meta(|m| m.cwd.clone());
        let mut transcript = TranscriptBuilder::with_cwd(max_chars, Some(cwd));
        // Unindexed kinds: the whole log, off the runtime's workers (`qos::off_worker`).
        crate::qos::off_worker(|| {
            let refused = self.refused_echoes(&session.id, 0)?;
            self.store.scan_kinds(&session.id, TRANSCRIPT_KINDS, &mut |e: EventRecord| {
                if e.kind == "user_message" && refused.contains(&e.seq) {
                    return true;
                }
                // The turn's own prompt goes to the agent right after the transcript.
                if e.kind == "user_message"
                    && e.msg.get("promptId").and_then(Value::as_str) == Some(prompt_id)
                {
                    return true;
                }
                transcript.read(&e)
            })
        })
        .ok()?;
        transcript.finish()
    }

    /// The turns the agent's own session lacks (`SessionMeta::agent_behind_seq`), as the block
    /// its next prompt starts with, and the mark goes: the transcript of the records past that
    /// seq, within `max_chars` as [`Self::transcript`]. None when there is no mark, or nothing
    /// past it to tell.
    pub(super) fn missed_turns(&self, session: &Session, max_chars: usize) -> Option<Value> {
        let after =
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).agent_behind_seq.take()?;
        self.save_meta(session);
        let mut transcript = TranscriptBuilder::new(max_chars);
        // Only the records past the mark, and of those only the transcript's kinds are parsed:
        // the agent output's tool updates and the mux's own records are passed on their heads.
        // Off the runtime's workers (`qos::off_worker`).
        let read = crate::qos::off_worker(|| {
            let refused = self.refused_echoes(&session.id, after)?;
            self.store.scan_kinds_after(&session.id, after, KINDS, &mut |e| {
                if e.kind != "user_message" || !refused.contains(&e.seq) {
                    transcript.read(&e);
                }
                true
            })
        });
        read.ok()?;
        let text = transcript.finish()?;
        Some(
            json!({"type": "text", "text": format!("<restored_transcript note=\"acpmux restored the turns this agent session did not see (it resumed from an older copy of itself); tool state was not restored\">\n{text}\n</restored_transcript>\n")}),
        )
    }
}

/// Deterministic, bounded episodic state distilled from `tool_call` and `tool_call_update` records
/// without an LLM call. Contains no timestamps or random IDs so the rendered block forms a stable
/// KV-cache prefix across turns 2..N on the target session.
#[derive(Default)]
struct WorkspaceState {
    cwd_prefix: Option<String>,
    tool_calls: usize,
    files_modified: Vec<String>,
    modified_set: HashSet<String>,
    files_read: Vec<String>,
    read_set: HashSet<String>,
    recent_commands: VecDeque<String>,
    failed_commands: VecDeque<String>,
    cmd_by_id: HashMap<String, String>,
    cmd_id_order: VecDeque<String>,
}

impl WorkspaceState {
    fn with_cwd(cwd: Option<std::path::PathBuf>) -> Self {
        let cwd_prefix = cwd
            .map(|p| p.to_string_lossy().trim_end_matches('/').to_owned())
            .filter(|s| !s.is_empty())
            .map(|s| format!("{s}/"));
        Self { cwd_prefix, ..Self::default() }
    }

    fn is_empty(&self) -> bool {
        self.files_modified.is_empty()
            && self.files_read.is_empty()
            && self.recent_commands.is_empty()
            && self.failed_commands.is_empty()
    }

    /// On compaction, preserve cumulative modified files (so edits made earlier in the session are
    /// never forgotten across compaction boundaries) while clearing pre-compaction reads and
    /// commands to keep the ledger focused on post-compaction activity.
    fn on_compaction(&mut self) {
        self.files_read.clear();
        self.read_set.clear();
        self.recent_commands.clear();
        self.failed_commands.clear();
        self.cmd_by_id.clear();
        self.cmd_id_order.clear();
    }

    fn normalize_path(&self, raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        if trimmed.is_empty()
            || trimmed.contains("/tool-results/")
            || trimmed.contains("/tool_results/")
        {
            return None;
        }
        let rel = match self.cwd_prefix.as_deref() {
            Some(prefix) => trimmed.strip_prefix(prefix).unwrap_or(trimmed),
            None => trimmed,
        };
        let clean: String = rel.chars().filter(|&c| c != '\n' && c != '\r' && c != '\t').collect();
        (!clean.is_empty()).then_some(clean)
    }

    fn note_modified(&mut self, raw: &str) {
        let Some(path) = self.normalize_path(raw) else { return };
        if self.modified_set.contains(&path) {
            return;
        }
        if self.files_modified.len() < MAX_MODIFIED_FILES {
            self.modified_set.insert(path.clone());
            self.files_modified.push(path);
        }
    }

    fn note_read(&mut self, raw: &str) {
        let Some(path) = self.normalize_path(raw) else { return };
        if self.modified_set.contains(&path) || self.read_set.contains(&path) {
            return;
        }
        if self.files_read.len() < MAX_READ_FILES {
            self.read_set.insert(path.clone());
            self.files_read.push(path);
        }
    }

    fn push_ring(ring: &mut VecDeque<String>, max: usize, cmd: String) {
        if let Some(pos) = ring.iter().position(|c| c == &cmd) {
            ring.remove(pos);
        }
        if ring.len() >= max {
            ring.pop_front();
        }
        ring.push_back(cmd);
    }

    fn note_command(&mut self, tid: Option<&str>, cmd: String) {
        if let Some(id) = tid.filter(|id| !id.is_empty()) {
            if !self.cmd_by_id.contains_key(id) {
                if self.cmd_id_order.len() >= MAX_TRACKED_CMD_IDS
                    && let Some(old) = self.cmd_id_order.pop_front()
                {
                    self.cmd_by_id.remove(&old);
                }
                self.cmd_id_order.push_back(id.to_owned());
            }
            self.cmd_by_id.insert(id.to_owned(), cmd.clone());
        }
        Self::push_ring(&mut self.recent_commands, MAX_RECENT_COMMANDS, cmd);
    }

    fn record(&mut self, e: &EventRecord) {
        let params = e.msg.get("params");
        if params.is_some_and(crate::subagents::is_subagents) {
            return;
        }
        if e.kind == "tool_call" {
            self.tool_calls = self.tool_calls.saturating_add(1);
        }
        let upd = params.and_then(|p| p.get("update")).unwrap_or(&e.msg);
        let ukind = upd.get("kind").and_then(Value::as_str).unwrap_or("");
        let claude_tool = upd.pointer("/_meta/claude/tool").and_then(Value::as_str).unwrap_or("");
        let name =
            upd.get("name").or_else(|| upd.get("title")).and_then(Value::as_str).unwrap_or("");
        let low_ukind = ukind.to_ascii_lowercase();
        let low_claude = claude_tool.to_ascii_lowercase();
        let low_name = name.to_ascii_lowercase();

        let is_write = matches!(low_ukind.as_str(), "edit" | "write" | "delete")
            || matches!(low_claude.as_str(), "edit" | "write" | "multiedit" | "notebookedit")
            || [
                "edit_file",
                "write_file",
                "write_to_file",
                "replace_file",
                "multi_replace",
                "apply_patch",
            ]
            .iter()
            .any(|k| low_name.contains(k))
            || low_name.starts_with("edit ")
            || low_name.starts_with("write ")
            || low_name.starts_with("create ")
            || low_name.starts_with("delete ");

        let is_read = !is_write
            && (low_ukind == "read"
                || low_claude == "read"
                || low_name.contains("read_file")
                || low_name.contains("view_file")
                || low_name.starts_with("read ")
                || low_name.starts_with("view "));

        let raw_input =
            upd.get("rawInput").or_else(|| upd.get("args")).or_else(|| upd.get("input"));

        let mut paths: Vec<&str> = Vec::new();
        if let Some(p) = upd.pointer("/_meta/acpmux/canonicalPath").and_then(Value::as_str) {
            paths.push(p);
        }
        if let Some(locs) = upd.get("locations").and_then(Value::as_array) {
            for loc in locs {
                if let Some(p) = loc.get("path").and_then(Value::as_str) {
                    paths.push(p);
                }
            }
        }
        if let Some(input) = raw_input.and_then(Value::as_object) {
            for key in ["file_path", "path", "Path", "TargetFile", "AbsolutePath", "notebook_path"]
            {
                if let Some(p) = input.get(key).and_then(Value::as_str) {
                    paths.push(p);
                }
            }
        }
        for p in paths {
            if is_write {
                self.note_modified(p);
            } else if is_read {
                self.note_read(p);
            }
        }

        let tid = upd.get("toolCallId").or_else(|| upd.get("id")).and_then(Value::as_str);
        if let Some(cmd) = raw_input.and_then(extract_command) {
            self.note_command(tid, cmd);
        }

        let status = upd.get("status").and_then(Value::as_str).unwrap_or("");
        if matches!(status, "failed" | "error")
            && let Some(id) = tid
            && let Some(cmd) = self.cmd_by_id.get(id).cloned()
        {
            Self::push_ring(&mut self.failed_commands, MAX_FAILED_COMMANDS, cmd);
        }
    }

    fn render(&self, budget: usize) -> Option<String> {
        let cap = budget.min(MAX_WORKSPACE_STATE_CHARS);
        if self.is_empty() || cap < 64 {
            return None;
        }
        const OPEN: &str = "<workspace_state>\n";
        const CLOSE: &str = "</workspace_state>";
        let limit = cap.saturating_sub(CLOSE.len());
        let mut out = String::from(OPEN);
        let mut out_chars = out.chars().count();

        let push_line = |out: &mut String, out_chars: &mut usize, line: &str| -> bool {
            let need = line.chars().count() + 1;
            if *out_chars + need > limit {
                return false;
            }
            out.push_str(line);
            out.push('\n');
            *out_chars += need;
            true
        };

        if self.tool_calls > 0 {
            let _ =
                push_line(&mut out, &mut out_chars, &format!("tool_calls: {}", self.tool_calls));
        }
        if !self.files_modified.is_empty() && push_line(&mut out, &mut out_chars, "files_modified:")
        {
            for path in &self.files_modified {
                if !push_line(&mut out, &mut out_chars, &format!("- {path}")) {
                    break;
                }
            }
        }
        let reads: Vec<&String> =
            self.files_read.iter().filter(|p| !self.modified_set.contains(*p)).collect();
        if !reads.is_empty() && push_line(&mut out, &mut out_chars, "files_read:") {
            for path in reads {
                if !push_line(&mut out, &mut out_chars, &format!("- {path}")) {
                    break;
                }
            }
        }
        if !self.recent_commands.is_empty()
            && push_line(&mut out, &mut out_chars, "recent_commands:")
        {
            for cmd in &self.recent_commands {
                if !push_line(&mut out, &mut out_chars, &format!("- {cmd}")) {
                    break;
                }
            }
        }
        if !self.failed_commands.is_empty()
            && push_line(&mut out, &mut out_chars, "failed_commands:")
        {
            for cmd in &self.failed_commands {
                if !push_line(&mut out, &mut out_chars, &format!("- {cmd}")) {
                    break;
                }
            }
        }
        if out.len() == OPEN.len() {
            return None;
        }
        out.push_str(CLOSE);
        Some(out)
    }
}

fn extract_command(input: &Value) -> Option<String> {
    let raw =
        input.get("command").or_else(|| input.get("cmd")).or_else(|| input.get("CommandLine"))?;
    let line = match raw {
        Value::String(s) => s.lines().find(|l| !l.trim().is_empty())?.trim().to_owned(),
        Value::Array(arr) => {
            let parts: Vec<&str> = arr.iter().filter_map(Value::as_str).collect();
            if parts.is_empty() {
                return None;
            }
            parts.join(" ")
        }
        _ => return None,
    };
    let flat: String = line.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.is_empty() {
        return None;
    }
    let (kept, cut) = head(&flat, MAX_CMD_CHARS);
    Some(if cut { format!("{kept}…") } else { kept })
}

fn is_quota_spam_line(line: &str) -> bool {
    let low = line.to_ascii_lowercase();
    (low.contains("individual quota reached") || low.contains("quota reached"))
        && (low.contains("resets in") || low.contains("upgrade your subscription"))
}

/// Collapse runs of consecutive quota-reached retry notices in assistant replies so they do not
/// crowd out real conversation context at the tail of a restored transcript.
fn collapse_quota_spam(text: &str) -> String {
    if !text.contains("quota reached") && !text.contains("Quota reached") {
        return text.to_owned();
    }
    let mut out: Vec<String> = Vec::new();
    let mut spam_run = 0usize;
    let flush_run = |out: &mut Vec<String>, spam_run: &mut usize| {
        if *spam_run > 1 {
            out.push(format!("[… {} repeated quota notices collapsed …]", *spam_run - 1));
        }
        *spam_run = 0;
    };
    for line in text.lines() {
        if line.trim().is_empty() {
            if spam_run == 0 {
                out.push(String::new());
            }
            continue;
        }
        if is_quota_spam_line(line) {
            if spam_run == 0 {
                out.push(line.to_owned());
            }
            spam_run += 1;
        } else {
            flush_run(&mut out, &mut spam_run);
            out.push(line.to_owned());
        }
    }
    flush_run(&mut out, &mut spam_run);
    out.join("\n")
}

/// One message of the transcript: its role, its text as kept, and its whole length in chars.
struct Message {
    user: bool,
    text: String,
    chars: usize,
}

impl Message {
    fn line(&self) -> String {
        format!("{}{}", if self.user { "user: " } else { "assistant: " }, self.text)
    }

    fn kept(&self) -> usize {
        self.text.chars().count() + if self.user { 6 } else { 11 } + SEPARATOR_CHARS
    }

    /// The message as its opening words, one line.
    fn excerpt(&self) -> Message {
        let flat: String = self.text.split_whitespace().collect::<Vec<_>>().join(" ");
        let mut text: String = flat.chars().take(EXCERPT_CHARS).collect();
        if text.chars().count() < flat.chars().count() {
            text.push('…');
        }
        Message { user: self.user, text, chars: self.chars }
    }
}

const SEPARATOR_CHARS: usize = 2;

/// The first `max` chars of `text`, and whether that cut it.
fn head(text: &str, max: usize) -> (String, bool) {
    match text.char_indices().nth(max) {
        Some((at, _)) => (text.get(..at).unwrap_or(text).to_owned(), true),
        None => (text.to_owned(), false),
    }
}

/// The transcript a fresh agent session reads, built as the log streams by (`read`), within
/// `max_chars`. Small enough, it is every message word for word. Past that it keeps what the fork
/// or restore must not lose: the chat's first prompt, a compact `<workspace_state>` ledger of
/// files and commands when tool calls were recorded, and its newest messages word for word, the
/// messages between as their opening words, and a line that says which were shortened, so the
/// agent knows what it holds of what the chat shows. The latest compaction summary stands in for
/// everything before it except the first prompt and modified-file list. Memory is bounded by
/// `max_chars` however long the log.
struct TranscriptBuilder {
    max_chars: usize,
    summary: Option<BoundedSuffix<Chars>>,
    /// The chat's first prompt (cut to `max_chars / 8`), kept through compactions.
    first: Option<Message>,
    /// Deterministic episodic file/command state distilled from tool calls.
    workspace: WorkspaceState,
    /// Messages read, the first prompt included: a message's number.
    count: usize,
    /// The newest messages word for word, by number, within `max_chars`.
    recent: VecDeque<(usize, Message)>,
    recent_chars: usize,
    /// Messages pushed out of `recent`, as their opening words, within `max_chars / 4`.
    shortened: VecDeque<(usize, Message)>,
    shortened_chars: usize,
    /// The first and last number of the messages shortened, how many and their whole length.
    shortened_from: Option<usize>,
    shortened_to: usize,
    shortened_count: usize,
    shortened_total: usize,
    /// Shortened messages whose opening words did not fit either.
    left_out: usize,
    agent: TrimmedText<Chars>,
}

const EXCERPT_CHARS: usize = 160;

impl TranscriptBuilder {
    /// One record of the log, of [`KINDS`] or [`TRANSCRIPT_KINDS`]; always goes on.
    fn read(&mut self, e: &EventRecord) -> bool {
        match e.kind.as_str() {
            "user_message" => self.user(e.msg.get("text").and_then(Value::as_str)),
            "agent_message_chunk" => {
                if let Some(text) = e
                    .msg
                    .get("params")
                    .filter(|p| !crate::subagents::is_subagents(p))
                    .and_then(|p| p.pointer("/update/content/text"))
                    .and_then(Value::as_str)
                {
                    self.agent_chunk(text);
                }
            }
            "compaction_summary" => {
                if let Some(text) = e.msg.pointer("/params/update/text").and_then(Value::as_str) {
                    self.compaction_summary(text);
                }
            }
            "tool_call" | "tool_call_update" => self.workspace.record(e),
            _ => {}
        }
        true
    }

    fn new(max_chars: usize) -> Self {
        Self::with_cwd(max_chars, None)
    }

    fn with_cwd(max_chars: usize, cwd: Option<std::path::PathBuf>) -> Self {
        Self {
            max_chars,
            summary: None,
            first: None,
            workspace: WorkspaceState::with_cwd(cwd),
            count: 0,
            recent: Default::default(),
            recent_chars: 0,
            shortened: Default::default(),
            shortened_chars: 0,
            shortened_from: None,
            shortened_to: 0,
            shortened_count: 0,
            shortened_total: 0,
            left_out: 0,
            agent: TrimmedText::new(max_chars),
        }
    }

    fn user(&mut self, text: Option<&str>) {
        self.flush_agent();
        if let Some(text) = text {
            let chars = text.chars().count();
            if self.first.is_none() {
                let (mut kept, cut) = head(text, self.max_chars / 8);
                if cut {
                    kept.push_str(&format!(
                        " [… {} more characters of this prompt cut …]",
                        chars - kept.chars().count()
                    ));
                }
                self.count += 1;
                self.first = Some(Message { user: true, text: kept, chars });
                return;
            }
            let (kept, _) = head(text, self.max_chars);
            self.push(Message { user: true, text: kept, chars });
        }
    }

    fn agent_chunk(&mut self, text: &str) {
        self.agent.push_str(text);
    }

    fn compaction_summary(&mut self, text: &str) {
        // The summary covers every message before it but the first prompt and cumulative
        // modified files, which stay.
        self.agent = TrimmedText::new(self.max_chars);
        self.recent.clear();
        self.recent_chars = 0;
        self.shortened.clear();
        self.shortened_chars = 0;
        self.shortened_from = None;
        self.shortened_to = 0;
        self.shortened_count = 0;
        self.shortened_total = 0;
        self.left_out = 0;
        self.workspace.on_compaction();
        let mut summary = BoundedSuffix::new(self.max_chars / 2);
        summary.push_str(text);
        self.summary = Some(summary);
    }

    fn push(&mut self, message: Message) {
        self.count += 1;
        self.recent_chars += message.kept();
        self.recent.push_back((self.count, message));
        while self.recent_chars > self.max_chars && self.recent.len() > 1 {
            self.shorten_oldest();
        }
    }

    /// The oldest of the newest messages becomes its opening words.
    fn shorten_oldest(&mut self) {
        let Some((n, message)) = self.recent.pop_front() else { return };
        self.recent_chars -= message.kept();
        self.shortened_from.get_or_insert(n);
        self.shortened_to = n;
        self.shortened_count += 1;
        self.shortened_total += message.chars;
        let excerpt = message.excerpt();
        self.shortened_chars += excerpt.kept();
        self.shortened.push_back((n, excerpt));
        while self.shortened_chars > self.max_chars / 4 {
            let Some((_, gone)) = self.shortened.pop_front() else { break };
            self.shortened_chars -= gone.kept();
            self.left_out += 1;
        }
    }

    fn finish(mut self) -> Option<String> {
        self.flush_agent();
        if self.first.is_none()
            && self.recent.is_empty()
            && self.summary.is_none()
            && self.workspace.is_empty()
        {
            return None;
        }
        // The summary keeps at most half the room (its end, where Claude writes the current
        // work and next step), the first prompt and workspace state up to an eighth each; the
        // messages since get the rest, the newest word for word.
        let head = self.summary.as_ref().map(|summary| {
            let text = summary.string();
            format!("<compaction_summary>\n{text}\n</compaction_summary>")
        });
        let first = self.first.as_ref().map(Message::line);
        let workspace = self.workspace.render(self.max_chars / 8);
        let fixed = head.as_ref().map_or(0, |h| h.chars().count())
            + first.as_ref().map_or(0, |f| f.chars().count())
            + workspace.as_ref().map_or(0, |w| w.chars().count() + SEPARATOR_CHARS);
        let room = self.max_chars.saturating_sub(fixed);
        while self.recent.len() > 1 && self.recent_chars + self.shortened_chars > room {
            self.shorten_oldest();
        }
        let mut parts: Vec<String> = Vec::new();
        parts.extend(first);
        parts.extend(workspace);
        parts.extend(head);
        if let Some(from) = self.shortened_from {
            let total = self.count;
            let (to, n, chars) = (self.shortened_to, self.shortened_count, self.shortened_total);
            let left_out = if self.left_out > 0 {
                format!("; the oldest {} of them are left out entirely", self.left_out)
            } else {
                String::new()
            };
            parts.push(format!(
                "[acpmux shortened messages {from} to {to} of {total} ({n} messages, {chars} characters) to their opening words to fit{left_out}; the chat itself still shows them in full]"
            ));
            parts.extend(self.shortened.iter().map(|(_, m)| m.line()));
            parts.push(format!("[the messages from {} on are word for word]", to + 1));
        }
        let budget = room.saturating_sub(self.shortened_chars);
        for (_, message) in &self.recent {
            let line = message.line();
            let len = line.chars().count();
            if len > budget && self.recent.len() == 1 {
                // One message over the whole room: its end, as the chat's newest words.
                let cut = len - budget;
                parts.push(format!(
                    "[… {cut} earlier characters omitted …]\n{}",
                    <Chars as super::bounded::SuffixMetric>::tail(&line, budget)
                ));
            } else {
                parts.push(line);
            }
        }
        Some(parts.join("\n\n"))
    }

    fn flush_agent(&mut self) {
        self.agent.finish();
        if self.agent.is_empty() {
            return;
        }
        let raw = self.agent.string();
        let text = collapse_quota_spam(&raw);
        let logical = self.agent.total();
        let retained = raw.chars().count();
        let text = if logical > retained {
            format!("[… {} earlier characters of this reply omitted …]{text}", logical - retained)
        } else {
            text
        };
        self.agent = TrimmedText::new(self.max_chars);
        self.push(Message { user: false, text, chars: logical });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transcript_tests.rs"]
mod tests;
