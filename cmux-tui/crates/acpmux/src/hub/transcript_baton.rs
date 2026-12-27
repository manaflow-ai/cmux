//! Deterministic `<workspace_state>` episodic baton and streaming quota-spam collapsing for
//! restored transcripts.

use std::collections::{HashMap, HashSet, VecDeque};

use serde_json::Value;

use super::super::bounded::{Chars, TrimmedText};
use crate::store::EventRecord;

/// Bounds on the deterministic `<workspace_state>` ledger included in rehydrated transcripts.
const MAX_MODIFIED_FILES: usize = 40;
const MAX_READ_FILES: usize = 20;
const MAX_RECENT_COMMANDS: usize = 15;
const MAX_FAILED_COMMANDS: usize = 8;
const MAX_CMD_CHARS: usize = 140;
const MAX_TRACKED_CMD_IDS: usize = 512;
const MAX_WORKSPACE_STATE_CHARS: usize = 8_192;

/// Deterministic, bounded episodic state distilled from `tool_call` and `tool_call_update` records
/// without an LLM call. Contains no timestamps or random IDs so the rendered block forms a stable
/// KV-cache prefix across turns 2..N on the target session.
#[derive(Default)]
pub(super) struct WorkspaceState {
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
    pending_writes_by_id: HashMap<String, Vec<String>>,
    pending_write_order: VecDeque<String>,
}

impl WorkspaceState {
    pub(super) fn with_cwd(cwd: Option<std::path::PathBuf>) -> Self {
        let cwd_prefix = cwd
            .map(|p| p.to_string_lossy().trim_end_matches('/').to_owned())
            .filter(|s| !s.is_empty())
            .map(|s| format!("{s}/"));
        Self { cwd_prefix, ..Self::default() }
    }

    pub(super) fn is_empty(&self) -> bool {
        self.files_modified.is_empty()
            && self.files_read.is_empty()
            && self.recent_commands.is_empty()
            && self.failed_commands.is_empty()
    }

    /// On compaction, preserve cumulative modified files (so edits made earlier in the session are
    /// never forgotten across compaction boundaries) while clearing pre-compaction reads and
    /// commands to keep the ledger focused on post-compaction activity.
    pub(super) fn on_compaction(&mut self) {
        self.files_read.clear();
        self.read_set.clear();
        self.recent_commands.clear();
        self.failed_commands.clear();
        self.cmd_by_id.clear();
        self.cmd_id_order.clear();
        self.pending_writes_by_id.clear();
        self.pending_write_order.clear();
    }

    fn normalize_path(&self, raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        if trimmed.is_empty()
            || trimmed.contains("/tool-results/")
            || trimmed.contains("/tool_results/")
        {
            return None;
        }
        let mut rel = match self.cwd_prefix.as_deref() {
            Some(prefix) => trimmed.strip_prefix(prefix).unwrap_or(trimmed),
            None => trimmed,
        };
        while let Some(stripped) = rel.strip_prefix("./") {
            rel = stripped;
        }
        let clean: String = rel.chars().filter(|&c| c != '\n' && c != '\r' && c != '\t').collect();
        (!clean.is_empty()).then_some(clean)
    }

    fn note_modified(&mut self, raw: &str) {
        let Some(path) = self.normalize_path(raw) else { return };
        if self.read_set.remove(&path) {
            self.files_read.retain(|p| p != &path);
        }
        if self.modified_set.contains(&path) {
            return;
        }
        if self.files_modified.len() < MAX_MODIFIED_FILES {
            self.modified_set.insert(path.clone());
            self.files_modified.push(path);
        }
    }

    fn note_pending_write(&mut self, id: &str, raw: &str) {
        let Some(path) = self.normalize_path(raw) else { return };
        if !self.pending_writes_by_id.contains_key(id) {
            if self.pending_write_order.len() >= MAX_TRACKED_CMD_IDS
                && let Some(old) = self.pending_write_order.pop_front()
            {
                self.pending_writes_by_id.remove(&old);
            }
            self.pending_write_order.push_back(id.to_owned());
        }
        let entry = self.pending_writes_by_id.entry(id.to_owned()).or_default();
        if !entry.iter().any(|p| p == &path) {
            entry.push(path);
        }
    }

    fn commit_pending_write(&mut self, id: &str) {
        if let Some(paths) = self.pending_writes_by_id.remove(id) {
            for p in paths {
                self.note_modified(&p);
            }
        }
    }

    fn drop_pending_write(&mut self, id: &str) {
        self.pending_writes_by_id.remove(id);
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

    pub(super) fn record(&mut self, e: &EventRecord) {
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

        // Prefer `_meta.acpmux.canonicalPath` beside each location/input so raw spelling aliases
        // (e.g. `./notes.txt` alongside `/repo/notes.txt`) never occupy two slots in the ledger.
        fn push_unique<'a>(paths: &mut Vec<&'a str>, p: &'a str) {
            if !p.is_empty() && !paths.contains(&p) {
                paths.push(p);
            }
        }
        let mut paths: Vec<&str> = Vec::new();
        if let Some(locs) = upd.get("locations").and_then(Value::as_array) {
            for loc in locs {
                let p = loc
                    .pointer("/_meta/acpmux/canonicalPath")
                    .or_else(|| loc.get("path"))
                    .and_then(Value::as_str);
                if let Some(p) = p {
                    push_unique(&mut paths, p);
                }
            }
        }
        if let Some(canon) = upd.pointer("/_meta/acpmux/canonicalPath").and_then(Value::as_str) {
            push_unique(&mut paths, canon);
        } else if let Some(input) = raw_input.and_then(Value::as_object) {
            for key in [
                "file_path",
                "filePath",
                "path",
                "Path",
                "TargetFile",
                "AbsolutePath",
                "notebook_path",
            ] {
                if let Some(p) = input.get(key).and_then(Value::as_str) {
                    push_unique(&mut paths, p);
                }
            }
        }

        let tid = upd
            .get("toolCallId")
            .or_else(|| upd.get("id"))
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty());
        let status = upd.get("status").and_then(Value::as_str).unwrap_or("");
        let is_failed = matches!(status, "failed" | "error" | "cancelled" | "rejected");
        let is_pending = matches!(status, "in_progress" | "pending");

        if is_failed {
            if let Some(id) = tid {
                self.drop_pending_write(id);
            }
        } else if is_pending {
            if is_write && let Some(id) = tid {
                for p in &paths {
                    self.note_pending_write(id, p);
                }
            } else if is_read {
                for p in &paths {
                    self.note_read(p);
                }
            }
        } else {
            if let Some(id) = tid {
                self.commit_pending_write(id);
            }
            for p in &paths {
                if is_write {
                    self.note_modified(p);
                } else if is_read {
                    self.note_read(p);
                }
            }
        }

        let inline_cmd = raw_input.and_then(extract_command);
        if let Some(cmd) = inline_cmd.as_ref() {
            self.note_command(tid, cmd.clone());
        }

        let exit_code = upd
            .pointer("/rawOutput/exit_code")
            .or_else(|| upd.pointer("/rawOutput/exitCode"))
            .or_else(|| upd.pointer("/rawOutput/metadata/exit"))
            .or_else(|| upd.pointer("/_meta/terminal_exit/exit_code"))
            .and_then(Value::as_i64);
        if (matches!(status, "failed" | "error") || exit_code.is_some_and(|c| c != 0))
            && let Some(cmd) = tid.and_then(|id| self.cmd_by_id.get(id).cloned()).or(inline_cmd)
        {
            Self::push_ring(&mut self.failed_commands, MAX_FAILED_COMMANDS, cmd);
        }
    }

    pub(super) fn render(&self, budget: usize) -> Option<String> {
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
    let (kept, cut) = super::head(&flat, MAX_CMD_CHARS);
    Some(if cut { format!("{kept}…") } else { kept })
}

/// Only matches standalone quota-retry notices (never quoted string literals, comments, or lines
/// inside fenced code blocks).
fn is_standalone_quota_notice(line: &str) -> bool {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return false;
    }
    let body = trimmed
        .strip_prefix("⚠️")
        .or_else(|| trimmed.strip_prefix('⚠'))
        .map(str::trim_start)
        .unwrap_or(trimmed);
    let low = body.to_ascii_lowercase();
    let starts_as_notice = low.starts_with("individual quota reached")
        || low.starts_with("quota reached")
        || low.starts_with("error: individual quota reached")
        || low.starts_with("error: quota reached");
    starts_as_notice && (low.contains("resets in") || low.contains("upgrade your subscription"))
}

/// Streaming assistant-reply accumulator that collapses consecutive standalone quota-reached
/// notices *before* feeding [`TrimmedText`], so a long tail of retry notices cannot evict the real
/// answer from the bounded suffix while keeping memory strictly bounded even on huge single lines.
pub(super) struct AgentTextAccumulator {
    inner: TrimmedText<Chars>,
    line_buf: String,
    in_fence: bool,
    spam_run: usize,
    blank_after_spam: bool,
    /// When a single line exceeds `LINE_BUF_LIMIT` without a newline, stream its tail straight to
    /// `inner` until the next `\n` so memory never grows unboundedly.
    streaming_long_line: bool,
}

const LINE_BUF_LIMIT: usize = 1024;

impl AgentTextAccumulator {
    pub(super) fn new(max_chars: usize) -> Self {
        Self {
            inner: TrimmedText::new(max_chars),
            line_buf: String::new(),
            in_fence: false,
            spam_run: 0,
            blank_after_spam: false,
            streaming_long_line: false,
        }
    }

    pub(super) fn push_str(&mut self, text: &str) {
        let mut rest = text;
        while !rest.is_empty() {
            if self.streaming_long_line {
                match rest.find('\n') {
                    Some(idx) => {
                        self.inner.push_str(&rest[..=idx]);
                        rest = &rest[idx + 1..];
                        self.streaming_long_line = false;
                    }
                    None => {
                        self.inner.push_str(rest);
                        return;
                    }
                }
                continue;
            }
            match rest.find('\n') {
                Some(idx) => {
                    self.line_buf.push_str(&rest[..idx]);
                    let line = std::mem::take(&mut self.line_buf);
                    self.process_line(&line, true);
                    rest = &rest[idx + 1..];
                }
                None => {
                    self.line_buf.push_str(rest);
                    if self.line_buf.len() >= LINE_BUF_LIMIT {
                        self.flush_spam(true);
                        let chunk = std::mem::take(&mut self.line_buf);
                        self.inner.push_str(&chunk);
                        self.streaming_long_line = true;
                    }
                    return;
                }
            }
        }
    }

    fn flush_spam(&mut self, trailing_newline: bool) {
        if self.spam_run > 1 {
            let note = format!("[… {} repeated quota notices collapsed …]", self.spam_run - 1);
            self.inner.push_str(&note);
            if trailing_newline {
                self.inner.push_str("\n");
            }
        }
        if self.blank_after_spam && trailing_newline {
            self.inner.push_str("\n");
        }
        self.spam_run = 0;
        self.blank_after_spam = false;
    }

    fn process_line(&mut self, line: &str, has_newline: bool) {
        let trimmed = line.trim_start();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            self.flush_spam(true);
            self.in_fence = !self.in_fence;
            self.inner.push_str(line);
            if has_newline {
                self.inner.push_str("\n");
            }
            return;
        }
        if !self.in_fence && is_standalone_quota_notice(line) {
            if self.spam_run == 0 {
                self.inner.push_str(line);
                if has_newline {
                    self.inner.push_str("\n");
                }
            }
            self.spam_run += 1;
            self.blank_after_spam = false;
        } else if self.spam_run > 0 && line.trim().is_empty() {
            self.blank_after_spam = true;
        } else {
            self.flush_spam(true);
            self.inner.push_str(line);
            if has_newline {
                self.inner.push_str("\n");
            }
        }
    }

    pub(super) fn finish(&mut self) {
        if !self.line_buf.is_empty() {
            let line = std::mem::take(&mut self.line_buf);
            self.process_line(&line, false);
        }
        self.flush_spam(false);
        self.inner.finish();
    }

    pub(super) fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }

    pub(super) fn total(&self) -> usize {
        self.inner.total()
    }

    pub(super) fn string(&self) -> String {
        self.inner.string()
    }
}

#[cfg(test)]
pub(super) fn collapse_quota_spam(text: &str) -> String {
    let mut acc = AgentTextAccumulator::new(text.chars().count().saturating_add(128));
    acc.push_str(text);
    acc.finish();
    acc.string()
}
