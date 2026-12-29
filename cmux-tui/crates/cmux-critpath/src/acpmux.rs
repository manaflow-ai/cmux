//! acpmux's per-session event logs (`~/.acpmux/sessions/<id>/events/*.ndjson`) as runs: one graph
//! per turn, from the prompt's arrival to its turn's end.
//!
//! A turn's chain, each step following the one before:
//!
//! | category | from | to | state |
//! | --- | --- | --- | --- |
//! | `acpmux:queue` | `queued` | `dequeued` | wait (behind the session's running turn) |
//! | `acpmux:dispatch` | `dequeued` | `turn_started` | ours |
//! | `acpmux:prompt-write` | `turn_started` | `session/prompt` written to the harness | ours |
//! | `acpmux:harness-busy` | the same window, while the harness still sends events (an earlier turn's tail) | | wait |
//! | `acpmux:stall` | the same window, when nothing at all happened for [`STALL_MS`] before the write | | wait |
//! | `model:first-token` | `session/prompt` | the harness's first event | model |
//! | `model` | between tool calls | | model |
//! | `tool:<Tool>[:<command>]` | `tool_call` | its `completed`/`failed` update | tool |
//!
//! Tool calls that overlap (one assistant message, several calls) are parallel branches: each
//! follows the model step before them, and the next model step follows all of them. So a short
//! call beside a long one has no drag.
//!
//! A stall is what Rewind's wakeup attribution finds: the prompt sat unwritten while nothing ran,
//! and the event just before the write is what woke it ([`Stall::waker`]).

use crate::json_scan::Scanner;
use crate::{Graph, Node, State, quantiles};
use serde_json::{Value, json};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// Quiet before a prompt write that makes it a stall, not our own write time.
pub const STALL_MS: i64 = 1000;

/// Speed of light of our own stages, in ms: what the step costs with nothing in its way. A
/// dispatch is a queue pop and a journal append (group commit, no sync wait on the path); a
/// prompt write is one pipe write to a harness already waiting for it. See the RFD's table.
pub const SOL_DISPATCH_MS: i64 = 1;
pub const SOL_PROMPT_WRITE_MS: i64 = 1;

const FIRST_IN: &[&str] = &[
    "agent_message_chunk",
    "agent_thought_chunk",
    "tool_call",
    "claude.stream_event",
    "claude.assistant",
    "plan",
];

#[derive(Clone, Debug, PartialEq)]
pub struct Stall {
    pub session: String,
    pub prompt_id: String,
    /// When the turn started (epoch ms).
    pub at: i64,
    pub ms: i64,
    /// The event just before the write (`dir:kind`): what woke the prompt.
    pub waker: String,
    /// `event` when the write came within [`RELEASE_MS`] of the waker (the waker released it: a
    /// wake the prompt should not have needed), `timer` when it came later (a poll or timeout
    /// released it), `none` when nothing at all happened in the turn before the write.
    pub released_by: &'static str,
}

/// A write this soon after the event before it was released by that event.
pub const RELEASE_MS: i64 = 250;

#[derive(Debug, Default)]
pub struct Report {
    pub graphs: Vec<Graph>,
    /// Stage samples (ms) by stage name.
    pub stages: BTreeMap<&'static str, Vec<i64>>,
    pub stalls: Vec<Stall>,
    pub sessions_read: usize,
    pub files_read: usize,
    pub bad_lines: usize,
}

#[derive(Default)]
struct Turn {
    session: String,
    prompt_id: String,
    queued: Option<i64>,
    dequeued: Option<i64>,
    started: i64,
    last_in: Option<i64>,
    prev_at: Option<i64>,
    prev_waker: String,
    waker: Option<(i64, String)>,
    out: Option<i64>,
    first_in: Option<i64>,
    tools: Vec<Tool>,
    tool_index: HashMap<String, usize>,
}

struct Tool {
    name: String,
    detail: Option<String>,
    start: i64,
    end: Option<i64>,
}

#[inline]
fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let nlen = needle.len();
    let first = *needle.first()?;
    if haystack.len() < nlen {
        return None;
    }
    let mut offset = 0usize;
    while let Some(slice) = haystack.get(offset..) {
        if slice.len() < nlen {
            return None;
        }
        let rel = slice.iter().position(|&b| b == first)?;
        let at = offset.saturating_add(rel);
        if haystack.get(at..at.saturating_add(nlen)) == Some(needle) {
            return Some(at);
        }
        offset = at.saturating_add(1);
    }
    None
}

#[inline]
fn find_quote(bytes: &[u8]) -> Option<usize> {
    bytes.iter().position(|&b| b == b'"')
}

/// `{"seq":N,"at":N,"dir":"D","kind":"K"` without a full parse: most lines are streamed chunks
/// whose bodies the analysis never reads.
fn header(line: &str) -> Option<(i64, &str, &str)> {
    let bytes = line.as_bytes();
    if bytes.len() < 64 {
        return None;
    }
    let prefix = bytes.get(..64)?;
    let at_idx = find_bytes(prefix, b"\"at\":")?;
    let mut pos = at_idx.saturating_add(5);
    let mut at: i64 = 0;
    let mut digits = 0usize;
    while let Some(&b) = bytes.get(pos) {
        if !b.is_ascii_digit() {
            break;
        }
        at = at.checked_mul(10)?.checked_add(i64::from(b.saturating_sub(b'0')))?;
        digits = digits.saturating_add(1);
        pos = pos.saturating_add(1);
    }
    if digits == 0 || pos >= bytes.len() {
        return None;
    }
    let rest = bytes.get(pos..)?;
    let dir_rel = find_bytes(rest, b"\"dir\":\"")?;
    let dir_start = pos.saturating_add(dir_rel).saturating_add(7);
    let dir_len = find_quote(bytes.get(dir_start..)?)?;
    let dir_end = dir_start.saturating_add(dir_len);
    let dir = line.get(dir_start..dir_end)?;
    let after_dir_pos = dir_end.saturating_add(1);
    let kind_rel = find_bytes(bytes.get(after_dir_pos..)?, b"\"kind\":\"")?;
    let kind_start = after_dir_pos.saturating_add(kind_rel).saturating_add(8);
    let kind_len = find_quote(bytes.get(kind_start..)?)?;
    let kind_end = kind_start.saturating_add(kind_len);
    let kind = line.get(kind_start..kind_end)?;
    Some((at, dir, kind))
}

fn extract_prompt_id(line: &str) -> Option<Cow<'_, str>> {
    let mut sc = Scanner::new(line);
    let mut prompt_id: Option<Cow<'_, str>> = None;
    let ok = sc.scan_object(0, |s, key| {
        if key.as_ref() == "msg" {
            prompt_id = None;
            s.skip_ws();
            if s.peek() == Some(b'{') {
                s.scan_object(1, |ms, mkey| {
                    if mkey.as_ref() == "promptId" {
                        match ms.parse_opt_str(2) {
                            Ok(v) => {
                                prompt_id = v;
                                true
                            }
                            Err(()) => false,
                        }
                    } else {
                        ms.skip_value(2)
                    }
                })
            } else {
                s.skip_value(1)
            }
        } else {
            s.skip_value(1)
        }
    });
    if ok && sc.is_eof() {
        return prompt_id;
    }
    serde_json::from_str::<Value>(line).ok().and_then(|v| {
        v.pointer("/msg/promptId").and_then(Value::as_str).map(|s| Cow::Owned(s.to_string()))
    })
}

#[derive(Default)]
struct ToolUpdate<'a> {
    tool_call_id: Option<Cow<'a, str>>,
    meta_tool: Option<Cow<'a, str>>,
    title: Option<Cow<'a, str>>,
    command: Option<Cow<'a, str>>,
    status_done: bool,
}

fn extract_tool_update(line: &str) -> Option<ToolUpdate<'_>> {
    let mut sc = Scanner::new(line);
    let mut upd = ToolUpdate::default();
    let ok = sc.scan_object(0, |s, key| {
        if key.as_ref() != "msg" {
            return s.skip_value(1);
        }
        upd = ToolUpdate::default();
        s.skip_ws();
        if s.peek() != Some(b'{') {
            return s.skip_value(1);
        }
        s.scan_object(1, |ms, mkey| {
            if mkey.as_ref() != "params" {
                return ms.skip_value(2);
            }
            upd = ToolUpdate::default();
            ms.skip_ws();
            if ms.peek() != Some(b'{') {
                return ms.skip_value(2);
            }
            ms.scan_object(2, |ps, pkey| {
                if pkey.as_ref() != "update" {
                    return ps.skip_value(3);
                }
                upd = ToolUpdate::default();
                ps.skip_ws();
                if ps.peek() != Some(b'{') {
                    return ps.skip_value(3);
                }
                ps.scan_object(3, |us, ukey| match ukey.as_ref() {
                    "toolCallId" => match us.parse_opt_str(4) {
                        Ok(v) => {
                            upd.tool_call_id = v;
                            true
                        }
                        Err(()) => false,
                    },
                    "title" => match us.parse_opt_str(4) {
                        Ok(v) => {
                            upd.title = v;
                            true
                        }
                        Err(()) => false,
                    },
                    "status" => match us.parse_opt_str(4) {
                        Ok(v) => {
                            upd.status_done = matches!(v.as_deref(), Some("completed" | "failed"));
                            true
                        }
                        Err(()) => false,
                    },
                    "_meta" => {
                        upd.meta_tool = None;
                        us.skip_ws();
                        if us.peek() != Some(b'{') {
                            return us.skip_value(4);
                        }
                        us.scan_object(4, |mts, mtkey| {
                            if mtkey.as_ref() != "claude" {
                                return mts.skip_value(5);
                            }
                            upd.meta_tool = None;
                            mts.skip_ws();
                            if mts.peek() != Some(b'{') {
                                return mts.skip_value(5);
                            }
                            mts.scan_object(5, |cs, ckey| {
                                if ckey.as_ref() == "tool" {
                                    match cs.parse_opt_str(6) {
                                        Ok(v) => {
                                            upd.meta_tool = v;
                                            true
                                        }
                                        Err(()) => false,
                                    }
                                } else {
                                    cs.skip_value(6)
                                }
                            })
                        })
                    }
                    "rawInput" => {
                        upd.command = None;
                        us.skip_ws();
                        if us.peek() != Some(b'{') {
                            return us.skip_value(4);
                        }
                        us.scan_object(4, |rs, rkey| {
                            if rkey.as_ref() == "command" {
                                match rs.parse_opt_str(5) {
                                    Ok(v) => {
                                        upd.command = v;
                                        true
                                    }
                                    Err(()) => false,
                                }
                            } else {
                                rs.skip_value(5)
                            }
                        })
                    }
                    _ => us.skip_value(4),
                })
            })
        })
    });
    if ok && sc.is_eof() {
        return Some(upd);
    }
    let v = serde_json::from_str::<Value>(line).ok()?;
    let u = v.pointer("/msg/params/update").unwrap_or(&Value::Null);
    Some(ToolUpdate {
        tool_call_id: u
            .get("toolCallId")
            .and_then(Value::as_str)
            .map(|s| Cow::Owned(s.to_string())),
        meta_tool: u
            .pointer("/_meta/claude/tool")
            .and_then(Value::as_str)
            .map(|s| Cow::Owned(s.to_string())),
        title: u.get("title").and_then(Value::as_str).map(|s| Cow::Owned(s.to_string())),
        command: u
            .pointer("/rawInput/command")
            .and_then(Value::as_str)
            .map(|s| Cow::Owned(s.to_string())),
        status_done: matches!(
            u.get("status").and_then(Value::as_str),
            Some("completed" | "failed")
        ),
    })
}

fn extract_session_name(bytes: &[u8]) -> Option<String> {
    let text = std::str::from_utf8(bytes).ok()?;
    let mut sc = Scanner::new(text);
    let mut name: Option<Cow<'_, str>> = None;
    let ok = sc.scan_object(0, |s, key| {
        if key.as_ref() == "name" {
            match s.parse_opt_str(1) {
                Ok(v) => {
                    name = v;
                    true
                }
                Err(()) => false,
            }
        } else {
            s.skip_value(1)
        }
    });
    if ok && sc.is_eof() {
        return name.map(Cow::into_owned);
    }
    serde_json::from_slice::<Value>(bytes)
        .ok()
        .and_then(|v| v.get("name").and_then(Value::as_str).map(str::to_string))
}

/// The command a shell call ran, as one word: the first program past `cd`, env assignments and
/// paths (`cargo`, `glaeda-gh`, `gh`).
pub fn command_word(command: &str) -> Option<String> {
    for part in command.split(['\n', ';', '|', '&']) {
        let words = part
            .split_whitespace()
            .map(|w| w.trim_matches(|c| c == '"' || c == '\'' || c == '(' || c == ')' || c == '{'))
            .filter(|w| !w.is_empty() && !w.contains('='));
        for word in words {
            // Wrappers and their arguments: the program they run is the word.
            if matches!(
                word,
                "time"
                    | "env"
                    | "nice"
                    | "nohup"
                    | "sudo"
                    | "exec"
                    | "command"
                    | "timeout"
                    | "then"
                    | "do"
            ) || word.starts_with('-')
                || word.chars().all(|c| c.is_ascii_digit() || c == '.' || c == 's' || c == 'm')
            {
                continue;
            }
            if matches!(
                word,
                "cd" | "export"
                    | "set"
                    | "if"
                    | "for"
                    | "while"
                    | "echo"
                    | "true"
                    | "done"
                    | "fi"
                    | "else"
            ) {
                break;
            }
            let base = word.rsplit('/').next().unwrap_or(word);
            if !base.is_empty() {
                return Some(base.chars().take(32).collect());
            }
        }
    }
    None
}

impl Turn {
    fn finish(mut self, end: i64, report: &mut Report) {
        let label =
            format!("{} {}", self.session.get(..8).unwrap_or(&self.session), self.prompt_id);
        let mut g = Graph {
            label,
            nodes: Vec::with_capacity(self.tools.len().saturating_mul(2).saturating_add(6)),
        };
        let mut prev: Option<usize> = None;
        let chain = |g: &mut Graph,
                     prev: &mut Option<usize>,
                     name: &str,
                     cat: &str,
                     state: State,
                     s: i64,
                     e: i64| {
            if e < s {
                return;
            }
            let at = g.push(Node {
                name: name.to_string(),
                cat: cat.to_string(),
                state,
                start: s,
                end: e,
                deps: prev.iter().copied().collect(),
            });
            *prev = Some(at);
        };
        if let (Some(q), Some(d)) = (self.queued, self.dequeued) {
            chain(&mut g, &mut prev, "queued", "acpmux:queue", State::Wait, q, d);
            report.stages.entry("queue").or_default().push(d - q);
        }
        if let Some(d) = self.dequeued {
            chain(&mut g, &mut prev, "dispatch", "acpmux:dispatch", State::Ours, d, self.started);
            report.stages.entry("dispatch").or_default().push(self.started - d);
        }
        let Some(out) = self.out else {
            return;
        };
        let written = out - self.started;
        report.stages.entry("prompt_write").or_default().push(written);
        let quiet_from = self.last_in.unwrap_or(self.started).max(self.started);
        let quiet = out - quiet_from;
        if quiet >= STALL_MS {
            if quiet_from > self.started {
                chain(
                    &mut g,
                    &mut prev,
                    "harness busy",
                    "acpmux:harness-busy",
                    State::Wait,
                    self.started,
                    quiet_from,
                );
            }
            chain(&mut g, &mut prev, "stall", "acpmux:stall", State::Wait, quiet_from, out);
            report.stalls.push(Stall {
                session: self.session.clone(),
                prompt_id: self.prompt_id.clone(),
                at: self.started,
                ms: quiet,
                waker: self.waker.as_ref().map(|w| w.1.clone()).unwrap_or_else(|| "-".into()),
                released_by: match &self.waker {
                    Some((at, _)) if out - at <= RELEASE_MS => "event",
                    Some(_) => "timer",
                    None => "none",
                },
            });
        } else if self.last_in.is_some_and(|l| l > self.started) && written >= STALL_MS {
            chain(
                &mut g,
                &mut prev,
                "harness busy",
                "acpmux:harness-busy",
                State::Wait,
                self.started,
                out,
            );
        } else {
            chain(
                &mut g,
                &mut prev,
                "prompt write",
                "acpmux:prompt-write",
                State::Ours,
                self.started,
                out,
            );
        }
        let first = self.first_in.unwrap_or(end).min(end);
        chain(&mut g, &mut prev, "first token", "model:first-token", State::Model, out, first);
        report.stages.entry("first_token").or_default().push(first - out);
        let arrival = self.queued.or(self.dequeued).unwrap_or(self.started);
        report.stages.entry("arrival_to_first_token").or_default().push(first - arrival);
        report.stages.entry("turn").or_default().push(end - self.started);

        // The body: model steps between clusters of overlapping tool calls.
        self.tools.retain(|t| t.start >= first && t.start <= end);
        self.tools.sort_by_key(|t| t.start);
        let mut cursor = first;
        let mut joins: Vec<usize> = prev.into_iter().collect();
        let mut rest = self.tools.as_slice();
        while let Some(first_tool) = rest.first() {
            let c_start = first_tool.start;
            let mut c_end = first_tool.end.unwrap_or(end).min(end).max(c_start);
            let mut j = 1;
            while let Some(next) = rest.get(j).filter(|t| t.start < c_end) {
                c_end = c_end.max(next.end.unwrap_or(end).min(end));
                j += 1;
            }
            let (cluster, after) = rest.split_at(j);
            let model = g.push(Node {
                name: "model".into(),
                cat: "model".into(),
                state: State::Model,
                start: cursor,
                end: c_start.max(cursor),
                deps: std::mem::take(&mut joins),
            });
            joins.reserve(cluster.len());
            for t in cluster {
                let cat = match &t.detail {
                    Some(d) => {
                        let mut s = String::with_capacity(
                            6usize.saturating_add(t.name.len()).saturating_add(d.len()),
                        );
                        s.push_str("tool:");
                        s.push_str(&t.name);
                        s.push(':');
                        s.push_str(d);
                        s
                    }
                    None => {
                        let mut s = String::with_capacity(5usize.saturating_add(t.name.len()));
                        s.push_str("tool:");
                        s.push_str(&t.name);
                        s
                    }
                };
                let name = t.detail.clone().unwrap_or_else(|| t.name.clone());
                let t_end = t.end.unwrap_or(end).min(end).max(t.start);
                joins.push(g.push(Node {
                    name,
                    cat,
                    state: State::Tool,
                    start: t.start.max(c_start),
                    end: t_end,
                    deps: vec![model],
                }));
            }
            cursor = c_end.max(cursor);
            rest = after;
        }
        g.push(Node {
            name: "model".into(),
            cat: "model".into(),
            state: State::Model,
            start: cursor,
            end: end.max(cursor),
            deps: joins,
        });
        report.graphs.push(g);
    }
}

fn read_session(
    dir: &Path,
    session: &str,
    since_ms: i64,
    since: SystemTime,
    line_buf: &mut Vec<u8>,
    report: &mut Report,
) {
    let Ok(entries) = fs::read_dir(dir.join("events")) else { return };
    let mut files: Vec<(PathBuf, u64)> = entries
        .filter_map(Result::ok)
        .filter(|e| e.file_name().as_encoded_bytes().ends_with(b".ndjson"))
        .filter_map(|e| {
            let meta = e.metadata().ok()?;
            let modified = meta.modified().ok()?;
            (modified >= since).then(|| (e.path(), meta.len()))
        })
        .collect();
    if files.is_empty() {
        return;
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    report.sessions_read += 1;
    let mut queued: HashMap<String, i64> = HashMap::new();
    let mut dequeued: Option<(String, i64)> = None;
    let mut turn: Option<Turn> = None;
    const WHOLE_FILE_LIMIT: u64 = 64 * 1024 * 1024;
    let mut process_line = |line: &str, report: &mut Report| {
        let Some((at, dir, kind)) = header(line) else {
            report.bad_lines += 1;
            return;
        };
        if at < since_ms {
            return;
        }
        match (dir, kind) {
            ("mux", "queued") => {
                if let Some(id) = extract_prompt_id(line) {
                    queued.insert(id.into_owned(), at);
                }
            }
            ("mux", "dequeued") => {
                let id = extract_prompt_id(line).map(Cow::into_owned).unwrap_or_default();
                dequeued = Some((id, at));
            }
            ("mux", "turn_started") => {
                let id = extract_prompt_id(line).map(Cow::into_owned).unwrap_or_default();
                let deq =
                    dequeued.take().filter(|(d, _)| d == &id || id.is_empty()).map(|(_, t)| t);
                turn = Some(Turn {
                    session: session.to_string(),
                    queued: queued.remove(&id),
                    prompt_id: id,
                    dequeued: deq,
                    started: at,
                    ..Turn::default()
                });
            }
            ("mux", "turn_end") => {
                if let Some(t) = turn.take() {
                    t.finish(at, report);
                }
            }
            _ => {
                let Some(t) = turn.as_mut() else { return };
                if t.out.is_none() {
                    if dir == "out" && kind == "session/prompt" {
                        t.out = Some(at);
                        t.waker = t
                            .prev_at
                            .take()
                            .map(|prev_at| (prev_at, std::mem::take(&mut t.prev_waker)));
                    } else {
                        if dir == "in" {
                            t.last_in = Some(at);
                        }
                        // Our own write's receipts (`_acpmux/host_queued`, `claude.stdin`) are the
                        // write, not what woke it.
                        if kind != "status" && dir != "out" {
                            t.prev_at = Some(at);
                            t.prev_waker.clear();
                            t.prev_waker.push_str(dir);
                            t.prev_waker.push(':');
                            t.prev_waker.push_str(kind);
                        }
                    }
                    return;
                }
                if dir != "in" {
                    return;
                }
                if t.first_in.is_none() && FIRST_IN.contains(&kind) {
                    t.first_in = Some(at);
                }
                if kind == "tool_call" || kind == "tool_call_update" {
                    let Some(u) = extract_tool_update(line) else { return };
                    let Some(id) = u.tool_call_id.as_deref() else {
                        return;
                    };
                    let at_index = match t.tool_index.get(id) {
                        Some(&i) => i,
                        None => {
                            let name =
                                u.meta_tool.as_deref().or(u.title.as_deref()).unwrap_or("tool");
                            let idx = t.tools.len();
                            t.tools.push(Tool {
                                name: name.chars().take(40).collect(),
                                detail: None,
                                start: at,
                                end: None,
                            });
                            t.tool_index.insert(id.to_string(), idx);
                            idx
                        }
                    };
                    let Some(tool) = t.tools.get_mut(at_index) else { return };
                    if tool.detail.is_none()
                        && let Some(cmd) = u.command.as_deref()
                    {
                        tool.detail = command_word(cmd);
                    }
                    if u.status_done && tool.end.is_none() {
                        tool.end = Some(at);
                    }
                }
            }
        }
    };
    for (path, file_len) in files {
        let Ok(mut file) = fs::File::open(&path) else { continue };
        report.files_read += 1;
        if file_len <= WHOLE_FILE_LIMIT {
            line_buf.clear();
            line_buf.reserve((file_len as usize).saturating_add(1));
            if file.read_to_end(line_buf).is_err() {
                report.bad_lines += 1;
                continue;
            }
            if let Ok(text) = std::str::from_utf8(line_buf) {
                for line in text.lines() {
                    process_line(line, report);
                }
            } else {
                let body = line_buf.strip_suffix(b"\n").unwrap_or(line_buf);
                for raw in body.split(|&b| b == b'\n') {
                    let raw = raw.strip_suffix(b"\r").unwrap_or(raw);
                    match std::str::from_utf8(raw) {
                        Ok(line) => process_line(line, report),
                        Err(_) => report.bad_lines += 1,
                    }
                }
            }
        } else {
            let mut reader = BufReader::with_capacity(256 * 1024, file);
            loop {
                line_buf.clear();
                match reader.read_until(b'\n', line_buf) {
                    Ok(0) => break,
                    Ok(_) => {}
                    Err(_) => {
                        report.bad_lines += 1;
                        break;
                    }
                }
                if line_buf.last() == Some(&b'\n') {
                    line_buf.pop();
                    if line_buf.last() == Some(&b'\r') {
                        line_buf.pop();
                    }
                }
                match std::str::from_utf8(line_buf) {
                    Ok(line) => process_line(line, report),
                    Err(_) => report.bad_lines += 1,
                }
            }
        }
    }
}

/// Every session's turns that started in the last `hours`, read from `root` (`~/.acpmux/sessions`).
pub fn read(root: &Path, hours: f64, now: SystemTime) -> Report {
    let since = now - Duration::from_secs_f64(hours * 3600.0);
    let since_ms =
        since.duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
    let mut report = Report::default();
    let Ok(entries) = fs::read_dir(root) else { return report };
    let mut dirs: Vec<(String, PathBuf)> = entries
        .filter_map(Result::ok)
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir() || t.is_symlink()))
        .map(|e| (e.file_name().to_string_lossy().into_owned(), e.path()))
        .collect();
    dirs.sort();
    let mut line_buf = Vec::with_capacity(4096);
    for (session, dir) in dirs {
        read_session(&dir, &session, since_ms, since, &mut line_buf, &mut report);
    }
    report
}

/// A session's name from its `session.json`, else its id's first 8.
pub fn session_name(root: &Path, session: &str) -> String {
    fs::read(root.join(session).join("session.json"))
        .ok()
        .and_then(|b| extract_session_name(&b))
        .unwrap_or_else(|| session.chars().take(8).collect())
}

/// The `critpath/v1` reading NOW publishes (`acpmux` block): stages against their speed of light,
/// what drags turns most, and the stalls with their wakers.
pub fn summary(report: &Report, root: &Path, host: &str, hours: f64, at_ms: i64) -> Value {
    let mut stages = serde_json::Map::new();
    let mut scratch: Vec<i64> = Vec::new();
    for (name, raw_values) in &report.stages {
        scratch.clear();
        scratch.extend_from_slice(raw_values);
        let values = scratch.as_mut_slice();
        let n = values.len();
        let sum: i64 = values.iter().sum();
        let (p50, p90, p99, max) = quantiles(values);
        let floor = values.get(n / 20).copied().unwrap_or(0);
        let sol = match *name {
            "dispatch" => Some(SOL_DISPATCH_MS),
            "prompt_write" => Some(SOL_PROMPT_WRITE_MS),
            "first_token" | "arrival_to_first_token" => Some(floor),
            _ => None,
        };
        stages.insert(
            name.to_string(),
            json!({"n": n, "p50_ms": p50, "p90_ms": p90, "p99_ms": p99, "max_ms": max, "sum_s": sum / 1000,
                   "sol_ms": sol, "sol_basis": match *name {
                       "dispatch" | "prompt_write" => "one local IPC step",
                       "first_token" | "arrival_to_first_token" => "p5 of the window (the measured floor)",
                       _ => "none: waiting behind a busy turn is by design",
                   },
                   "excess_over_sol_s": sol.map(|s| values.iter().map(|v| (v - s).max(0)).sum::<i64>() / 1000)}),
        );
    }
    let mut rollup = crate::Rollup::default();
    for g in &report.graphs {
        rollup.add(g);
    }
    let drag: Vec<Value> = rollup
        .top()
        .into_iter()
        .take(12)
        .map(|(cat, d, p, n)| json!({"cat": cat, "drag_s": d / 1000, "path_s": p / 1000, "turns": n}))
        .collect();
    let mut wakers: BTreeMap<&str, (usize, i64)> = BTreeMap::new();
    let mut released: BTreeMap<&str, (usize, i64)> = BTreeMap::new();
    for s in &report.stalls {
        for (map, key) in [(&mut wakers, s.waker.as_str()), (&mut released, s.released_by)] {
            let e = map.entry(key).or_default();
            e.0 += 1;
            e.1 += s.ms;
        }
    }
    let count_sum = |m: &BTreeMap<&str, (usize, i64)>| {
        m.iter()
            .map(|(w, (n, ms))| (w.to_string(), json!({"count": n, "sum_s": ms / 1000})))
            .collect::<serde_json::Map<_, _>>()
    };
    let (by_event, by_event_ms) = released.get("event").copied().unwrap_or_default();
    let mut stall_order: Vec<usize> = (0..report.stalls.len()).collect();
    stall_order.sort_by_key(|&i| report.stalls.get(i).map_or(0, |s| s.ms.saturating_neg()));
    let stall_sum: i64 = report.stalls.iter().map(|s| s.ms).sum();
    let top: Vec<Value> = stall_order
        .iter()
        .take(5)
        .filter_map(|&i| report.stalls.get(i))
        .map(|s| json!({"session": session_name(root, &s.session), "prompt": s.prompt_id, "at": s.at, "ms": s.ms, "waker": s.waker, "released_by": s.released_by}))
        .collect();
    let pw = stages.get("prompt_write").unwrap_or(&Value::Null);
    let longest_stall_s =
        stall_order.first().and_then(|&i| report.stalls.get(i)).map_or(0, |s| s.ms / 1000);
    let finding = format!(
        "acpmux prompt write (turn_started -> session/prompt): speed of light {SOL_PROMPT_WRITE_MS} ms, measured p50 {} ms, p99 {} ms, max {} s. {} stalls (>= {} s with nothing running) held prompts {} s in {:.0} h, longest {} s; {} of them ({} s) were released within {RELEASE_MS} ms of an unrelated event (a lost wakeup)",
        crate::field(pw, "p50_ms"),
        crate::field(pw, "p99_ms"),
        crate::field(pw, "max_ms").as_i64().unwrap_or(0) / 1000,
        report.stalls.len(),
        STALL_MS / 1000,
        stall_sum / 1000,
        hours,
        longest_stall_s,
        by_event,
        by_event_ms / 1000,
    );
    json!({
        "schema": "critpath/v1", "host": host, "at": at_ms, "window_h": hours,
        "source": "acpmux session events", "sessions": report.sessions_read, "turns": report.graphs.len(),
        "elapsed_s": rollup.elapsed_ms / 1000,
        "path_by_state_s": rollup.states.iter().map(|(s, ms)| (s.as_str().to_string(), json!(ms / 1000))).collect::<serde_json::Map<_, _>>(),
        "stages": stages, "drag": drag,
        "stalls": {"count": report.stalls.len(), "sum_s": stall_sum / 1000, "threshold_ms": STALL_MS, "top": top,
                   "wakers": count_sum(&wakers), "released_by": count_sum(&released)},
        "finding": finding,
    })
}
