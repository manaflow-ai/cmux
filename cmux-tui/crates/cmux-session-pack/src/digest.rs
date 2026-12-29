//! A range of an acpmux log or a Claude Code transcript as text an agent can read: what was
//! asked, what the agent said, each tool call and the start of its result, with the command that
//! brings the whole result back (`session-pack seq` for an acpmux record, `session-pack range`
//! of the one line for a transcript's).
//!
//! This is what partial decompaction hands back by default. A compacted agent holds a summary
//! and the range names of the turns it summarized ([`outline`]); it asks for one and reads a few
//! kilobytes ([`digest`]) instead of the megabyte of records the turn is on disk, then pulls any
//! one tool result whole by its `seq`.

use crate::Result;
use crate::claude::{self, FieldStr};
use crate::manifest::RangeId;
use crate::read::Pack;
use serde::Deserialize;
use serde_json::Value;
use std::borrow::Cow;
use std::fmt::Write as _;

/// Preserves a present JSON `null` as `Some(Value::Null)` (absent keys default to `None`).
fn deserialize_opt_value<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<Value>, D::Error> {
    Value::deserialize(d).map(Some)
}

/// Zero-DOM borrowed representation of the common acpmux record kinds in [`digest`].
#[derive(Deserialize)]
struct AcpLine<'a> {
    #[serde(default)]
    seq: u64,
    #[serde(borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    msg: Option<AcpMsg<'a>>,
}

#[derive(Deserialize)]
struct AcpMsg<'a> {
    #[serde(rename = "promptLine", default, borrow)]
    prompt_line: FieldStr<'a>,
    #[serde(borrow)]
    prompt: Option<Cow<'a, str>>,
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
    #[serde(default, deserialize_with = "deserialize_opt_value")]
    status: Option<Value>,
    #[serde(rename = "modelCalls", default, deserialize_with = "deserialize_opt_value")]
    model_calls: Option<Value>,
    #[serde(rename = "outputTokens", default, deserialize_with = "deserialize_opt_value")]
    output_tokens: Option<Value>,
    #[serde(borrow)]
    params: Option<AcpParams<'a>>,
}

#[derive(Deserialize)]
struct AcpParams<'a> {
    #[serde(borrow)]
    update: Option<AcpUpdate<'a>>,
}

#[derive(Deserialize)]
struct AcpUpdate<'a> {
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
    #[serde(borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    status: Option<Cow<'a, str>>,
    #[serde(rename = "_meta", borrow)]
    meta: Option<AcpMeta<'a>>,
    #[serde(rename = "rawInput", default, deserialize_with = "deserialize_opt_value")]
    raw_input: Option<Value>,
    #[serde(borrow)]
    content: Option<AcpContent<'a>>,
}

#[derive(Deserialize)]
struct AcpMeta<'a> {
    #[serde(borrow)]
    claude: Option<AcpClaudeMeta<'a>>,
}

#[derive(Deserialize)]
struct AcpClaudeMeta<'a> {
    #[serde(default, borrow)]
    tool: FieldStr<'a>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum AcpContent<'a> {
    #[serde(borrow)]
    Obj(AcpContentObj<'a>),
    #[serde(borrow)]
    Arr(Vec<AcpContentItem<'a>>),
    Other(serde::de::IgnoredAny),
}

#[derive(Deserialize)]
struct AcpContentObj<'a> {
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
    #[serde(rename = "type", default, borrow)]
    kind: FieldStr<'a>,
}

#[derive(Deserialize)]
struct AcpContentItem<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    content: Option<AcpContentObj<'a>>,
}

/// How much of a prompt, a tool's input and a tool's result a digest shows.
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    /// Bytes of a person's message.
    pub prompt: usize,
    /// Bytes of a tool call's input.
    pub input: usize,
    /// Bytes of a tool call's result.
    pub result: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self { prompt: 4000, input: 400, result: 600 }
    }
}

fn cut(s: &str, max: usize) -> (&str, usize) {
    if s.len() <= max {
        return (s, 0);
    }
    // `s.get` is `Some` at a char boundary, and 0 is one.
    let mut end = max;
    loop {
        if let Some(head) = s.get(..end) {
            return (head, s.len().saturating_sub(end));
        }
        end = end.saturating_sub(1);
    }
}

fn flush(out: &mut String, say: &mut String, thought: &mut usize) {
    if *thought > 0 {
        let _ = writeln!(out, "(thinking: {thought} bytes, not shown)");
        *thought = 0;
    }
    if !say.trim().is_empty() {
        let _ = writeln!(out, "assistant: {}", say.trim());
    }
    say.clear();
}

/// The lines of `range` of `pack` as text. `name` is the session's name, for the commands the
/// text gives.
pub fn digest(pack: &Pack, range: &RangeId, limits: Limits) -> Result<String> {
    let lines = pack.read_lines(range.first..range.last.saturating_add(1))?;
    let name = &range.name;
    let mut out = String::new();
    let (mut say, mut thought) = (String::new(), 0usize);
    let _ = writeln!(out, "# {range}: {} records", lines.len());
    for (line_no, line) in (range.first..).zip(&lines) {
        // Fast path for acpmux records (`{"seq":...`): deserialize only the fields `digest` uses
        // with borrowed strings instead of building a full `serde_json::Value` DOM.
        if line.starts_with(b"{\"seq\":")
            && let Ok(rec) = serde_json::from_slice::<AcpLine<'_>>(line)
            && let Some(kind) = rec.kind.as_deref()
        {
            let seq = rec.seq;
            let msg = rec.msg.as_ref();
            let update = msg.and_then(|m| m.params.as_ref()).and_then(|p| p.update.as_ref());
            match kind {
                "turn_started" => {
                    let asked = msg
                        .and_then(|m| {
                            if m.prompt_line.is_present() {
                                m.prompt_line.as_str()
                            } else {
                                m.prompt.as_deref()
                            }
                        })
                        .unwrap_or("");
                    let (shown, _) = cut(asked, limits.prompt);
                    let _ = writeln!(out, "\nasked (seq {seq}): {shown}");
                }
                "agent_message_chunk" => {
                    if let Some(AcpContent::Obj(c)) = update.and_then(|u| u.content.as_ref())
                        && let Some(t) = c.text.as_deref()
                    {
                        say.push_str(t);
                    }
                }
                "agent_thought_chunk" => {
                    if let Some(AcpContent::Obj(c)) = update.and_then(|u| u.content.as_ref())
                        && let Some(t) = c.text.as_deref()
                    {
                        thought = thought.saturating_add(t.len());
                    }
                }
                "user_message" => {
                    flush(&mut out, &mut say, &mut thought);
                    let text = msg.and_then(|m| m.text.as_deref()).unwrap_or("");
                    let (shown, more) = cut(text, limits.prompt);
                    let _ = writeln!(out, "\nuser (seq {seq}): {shown}");
                    if more > 0 {
                        let _ =
                            writeln!(out, "  [{more} more bytes: session-pack seq {name} {seq}]");
                    }
                }
                "tool_call" | "tool_call_update" => {
                    let Some(u) = update else { continue };
                    if let Some(input) = u.raw_input.as_ref() {
                        flush(&mut out, &mut say, &mut thought);
                        let meta_tool =
                            u.meta.as_ref().and_then(|m| m.claude.as_ref()).map(|c| &c.tool);
                        let tool = match meta_tool {
                            Some(t) if t.is_present() => t.as_str(),
                            _ => u.kind.as_deref(),
                        }
                        .unwrap_or("tool");
                        let text = input.to_string();
                        let (shown, more) = cut(&text, limits.input);
                        if more > 0 {
                            let _ = writeln!(
                                out,
                                "tool {tool} (seq {seq}): {shown} [{more} more bytes]"
                            );
                        } else {
                            let _ = writeln!(out, "tool {tool} (seq {seq}): {shown}");
                        }
                    }
                    let status = u.status.as_deref().unwrap_or("");
                    if let Some(AcpContent::Arr(content)) = u.content.as_ref()
                        && matches!(status, "completed" | "failed")
                    {
                        flush(&mut out, &mut say, &mut thought);
                        let mut text = String::new();
                        for c in content {
                            match c.content.as_ref().and_then(|inner| inner.text.as_deref()) {
                                Some(t) => text.push_str(t),
                                None => {
                                    let inner_kind = c.content.as_ref().map(|inner| &inner.kind);
                                    let k = match inner_kind {
                                        Some(k) if k.is_present() => k.as_str(),
                                        _ => c.kind.as_deref(),
                                    }
                                    .unwrap_or("content");
                                    let _ = write!(text, "[{k}]");
                                }
                            }
                        }
                        let (shown, more) = cut(&text, limits.result);
                        let _ = writeln!(out, "  result ({status}, {} bytes): {shown}", text.len());
                        if more > 0 {
                            let _ = writeln!(
                                out,
                                "  [{more} more bytes: session-pack seq {name} {seq}]"
                            );
                        }
                    }
                }
                "compaction_summary" => {
                    flush(&mut out, &mut say, &mut thought);
                    let len = update.and_then(|u| u.text.as_deref()).map_or(0, str::len);
                    let _ = writeln!(
                        out,
                        "\n(context compacted here; its summary, {len} bytes: session-pack seq {name} {seq})"
                    );
                }
                "turn_result" => {
                    flush(&mut out, &mut say, &mut thought);
                    let status = msg
                        .and_then(|m| m.status.as_ref())
                        .map(Value::to_string)
                        .unwrap_or_default();
                    let calls = msg
                        .and_then(|m| m.model_calls.as_ref())
                        .map(Value::to_string)
                        .unwrap_or_default();
                    let tokens = msg
                        .and_then(|m| m.output_tokens.as_ref())
                        .map(Value::to_string)
                        .unwrap_or_default();
                    let _ = writeln!(
                        out,
                        "(turn ended: {status}, {calls} model calls, {tokens} output tokens)"
                    );
                }
                _ => {}
            }
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(line) else { continue };
        if v.get("kind").is_none() && v.get("type").is_some() {
            let at = Line { name, line: line_no, limits };
            transcript_line(&mut out, &mut say, &mut thought, &v, &at);
            continue;
        }
        let seq = v.get("seq").and_then(Value::as_u64).unwrap_or(0);
        let kind = v.get("kind").and_then(Value::as_str).unwrap_or("");
        let msg = v.get("msg");
        let update = msg.and_then(|m| m.get("params")).and_then(|p| p.get("update"));
        match kind {
            "turn_started" => {
                let asked = msg
                    .and_then(|m| m.get("promptLine").or_else(|| m.get("prompt")))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let (shown, _) = cut(asked, limits.prompt);
                let _ = writeln!(out, "\nasked (seq {seq}): {shown}");
            }
            "agent_message_chunk" => {
                say.push_str(
                    update
                        .and_then(|u| u.get("content"))
                        .and_then(|c| c.get("text"))
                        .and_then(Value::as_str)
                        .unwrap_or(""),
                );
            }
            "agent_thought_chunk" => {
                thought = thought.saturating_add(
                    update
                        .and_then(|u| u.get("content"))
                        .and_then(|c| c.get("text"))
                        .and_then(Value::as_str)
                        .map_or(0, str::len),
                );
            }
            "user_message" => {
                flush(&mut out, &mut say, &mut thought);
                let text = msg.and_then(|m| m.get("text")).and_then(Value::as_str).unwrap_or("");
                let (shown, more) = cut(text, limits.prompt);
                let _ = writeln!(out, "\nuser (seq {seq}): {shown}");
                if more > 0 {
                    let _ = writeln!(out, "  [{more} more bytes: session-pack seq {name} {seq}]");
                }
            }
            "tool_call" | "tool_call_update" => {
                let Some(u) = update else { continue };
                if let Some(input) = u.get("rawInput") {
                    flush(&mut out, &mut say, &mut thought);
                    let tool = u
                        .get("_meta")
                        .and_then(|m| m.get("claude"))
                        .and_then(|c| c.get("tool"))
                        .or_else(|| u.get("kind"))
                        .and_then(Value::as_str)
                        .unwrap_or("tool");
                    let text = input.to_string();
                    let (shown, more) = cut(&text, limits.input);
                    if more > 0 {
                        let _ =
                            writeln!(out, "tool {tool} (seq {seq}): {shown} [{more} more bytes]");
                    } else {
                        let _ = writeln!(out, "tool {tool} (seq {seq}): {shown}");
                    }
                }
                let status = u.get("status").and_then(Value::as_str).unwrap_or("");
                if let Some(content) = u.get("content").and_then(Value::as_array)
                    && matches!(status, "completed" | "failed")
                {
                    flush(&mut out, &mut say, &mut thought);
                    let mut text = String::new();
                    for c in content {
                        let inner = c.get("content");
                        match inner.and_then(|x| x.get("text")).and_then(Value::as_str) {
                            Some(t) => text.push_str(t),
                            None => {
                                let k = inner
                                    .and_then(|x| x.get("type"))
                                    .or_else(|| c.get("type"))
                                    .and_then(Value::as_str)
                                    .unwrap_or("content");
                                let _ = write!(text, "[{k}]");
                            }
                        }
                    }
                    let (shown, more) = cut(&text, limits.result);
                    let _ = writeln!(out, "  result ({status}, {} bytes): {shown}", text.len());
                    if more > 0 {
                        let _ =
                            writeln!(out, "  [{more} more bytes: session-pack seq {name} {seq}]");
                    }
                }
            }
            "compaction_summary" => {
                flush(&mut out, &mut say, &mut thought);
                let len =
                    update.and_then(|u| u.get("text")).and_then(Value::as_str).map_or(0, str::len);
                let _ = writeln!(
                    out,
                    "\n(context compacted here; its summary, {len} bytes: session-pack seq {name} {seq})"
                );
            }
            "turn_result" => {
                flush(&mut out, &mut say, &mut thought);
                let field =
                    |k: &str| msg.and_then(|m| m.get(k)).map(Value::to_string).unwrap_or_default();
                let _ = writeln!(
                    out,
                    "(turn ended: {}, {} model calls, {} output tokens)",
                    field("status"),
                    field("modelCalls"),
                    field("outputTokens")
                );
            }
            _ => {}
        }
    }
    flush(&mut out, &mut say, &mut thought);
    Ok(out)
}

/// Where a transcript line is, for the commands a digest gives.
struct Line<'a> {
    name: &'a str,
    line: u64,
    limits: Limits,
}

impl Line<'_> {
    /// The note under something cut short: how much was left out and the command that reads it.
    fn more(&self, out: &mut String, more: usize) {
        if more > 0 {
            let (n, l) = (self.name, self.line);
            let _ = writeln!(out, "  [{more} more bytes: session-pack range {n}@{l}-{l}]");
        }
    }
}

/// A text block list's text, with what is not text named in brackets.
fn blocks_text(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => {
            let mut text = String::new();
            for b in blocks {
                match b.get("text").and_then(Value::as_str) {
                    Some(t) => text.push_str(t),
                    None => {
                        let kind = b.get("type").and_then(Value::as_str).unwrap_or("content");
                        let _ = write!(text, "[{kind}]");
                    }
                }
            }
            text
        }
        _ => String::new(),
    }
}

/// One line of a Claude Code transcript: a person's prompt, the assistant's text, thinking and
/// tool calls, a tool's result, a compaction's summary, a notice the harness sent.
fn transcript_line(
    out: &mut String,
    say: &mut String,
    thought: &mut usize,
    v: &Value,
    at: &Line<'_>,
) {
    let set = |k: &str| v.get(k).and_then(Value::as_bool) == Some(true);
    // A subagent's lines are its own conversation; the parent's tool call and result hold what
    // it was asked and what it said.
    if set("isSidechain") {
        return;
    }
    let (n, l) = (at.name, at.line);
    let content = v.get("message").and_then(|m| m.get("content"));
    match v.get("type").and_then(Value::as_str).unwrap_or("") {
        "assistant" => {
            let Some(Value::Array(blocks)) = content else { return };
            for b in blocks {
                match b.get("type").and_then(Value::as_str).unwrap_or("") {
                    "text" => {
                        if !say.is_empty() {
                            say.push('\n');
                        }
                        say.push_str(b.get("text").and_then(Value::as_str).unwrap_or(""));
                    }
                    "thinking" | "redacted_thinking" => {
                        *thought = thought.saturating_add(
                            b.get("thinking")
                                .or_else(|| b.get("data"))
                                .and_then(Value::as_str)
                                .map_or(0, str::len),
                        );
                    }
                    "tool_use" => {
                        flush(out, say, thought);
                        let tool = b.get("name").and_then(Value::as_str).unwrap_or("tool");
                        let input = b.get("input").map(Value::to_string).unwrap_or_default();
                        let (shown, more) = cut(&input, at.limits.input);
                        let _ = writeln!(
                            out,
                            "tool {tool} (line {l}): {shown}{}",
                            if more > 0 { format!(" [{more} more bytes]") } else { String::new() }
                        );
                    }
                    _ => {}
                }
            }
        }
        "user" if set("isCompactSummary") => {
            flush(out, say, thought);
            let len = content.map_or(0, |c| blocks_text(c).len());
            let _ = writeln!(
                out,
                "\n(context compacted here; its summary, {len} bytes: session-pack range {n}@{l}-{l})"
            );
        }
        "user" if set("isMeta") => {}
        "user" => {
            let results: Vec<&Value> = match content {
                Some(Value::Array(blocks)) => blocks
                    .iter()
                    .filter(|b| b.get("type").and_then(Value::as_str) == Some("tool_result"))
                    .collect(),
                _ => Vec::new(),
            };
            if !results.is_empty() {
                flush(out, say, thought);
                for r in results {
                    let text = r.get("content").map(blocks_text).unwrap_or_default();
                    let status = if r.get("is_error").and_then(Value::as_bool) == Some(true) {
                        "error"
                    } else {
                        "ok"
                    };
                    let (shown, more) = cut(&text, at.limits.result);
                    let _ = writeln!(out, "  result ({status}, {} bytes): {shown}", text.len());
                    at.more(out, more);
                }
                return;
            }
            let text = content.map(blocks_text).unwrap_or_default();
            if text.is_empty() {
                return;
            }
            flush(out, say, thought);
            let (shown, more) = match claude::asked(v) {
                Some(asked) => {
                    let (shown, more) = cut(&asked, at.limits.prompt);
                    let _ = writeln!(out, "\nuser (line {l}): {shown}");
                    (String::new(), more)
                }
                // A notice the harness sent in the user's place (a background task's result, an
                // interrupt, a command's output).
                None => {
                    let (shown, more) = cut(&text, at.limits.input);
                    (format!("notice (line {l}): {shown}"), more)
                }
            };
            if !shown.is_empty() {
                let _ = writeln!(out, "{shown}");
            }
            at.more(out, more);
        }
        _ => {}
    }
}

/// `s` on one line: each run of whitespace a single space.
fn one_line(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for word in s.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

/// One turn of an outline: its range, when it started (ms since 1970), how many records it
/// holds, and the start of what was asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Turn {
    /// The turn's lines, `<session>@<first>-<last>`.
    pub range: RangeId,
    /// When its first record was written, ms since 1970 (0 when the record says none).
    pub at: u64,
    /// How many records it holds.
    pub records: u64,
    /// The first 160 bytes of what was asked (cut at a character).
    pub ask: String,
}

/// The turns of `pack`, in order ([`outline`] as data).
pub fn turns(pack: &Pack) -> Result<Vec<Turn>> {
    turns_window(pack, 0, usize::MAX)
}

/// Turns `from..to` (by their order in the pack) of `pack`: only those turns' first lines are
/// read, so a window of a long chat costs what the window does.
pub fn turns_window(pack: &Pack, from: usize, to: usize) -> Result<Vec<Turn>> {
    let m = &pack.manifest;
    let starts: Vec<u64> = m.marks().collect();
    let to = to.min(starts.len());
    let from = from.min(to);
    let window = starts.get(from..to).unwrap_or(&[]);
    // Long strings are left out, so no blob chunk is read. Rows whose prompt was
    // stored as a blob are read again with their blobs, and only those lines' blob
    // chunks are read.
    let all = pack.skim_lines(window)?;
    let mut rows = Vec::with_capacity(window.len());
    let mut again = Vec::new();
    for (i, line) in all.iter().enumerate() {
        let v: Value = serde_json::from_slice(line).unwrap_or(Value::Null);
        let row = if v.get("kind").is_none()
            && let Some(asked) = claude::asked(&v)
        {
            if asked.trim().is_empty() {
                again.push(i);
            }
            (claude::timestamp_ms(&v).unwrap_or(0), one_line(&asked))
        } else {
            let prompt = v
                .pointer("/msg/promptLine")
                .or_else(|| v.pointer("/msg/prompt"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let has_prompt_field = v
                .get("msg")
                .is_some_and(|m| m.get("promptLine").is_some() || m.get("prompt").is_some());
            if v.get("kind").is_some() && has_prompt_field && prompt.is_empty() {
                again.push(i);
            }
            (v.get("at").and_then(Value::as_u64).unwrap_or(0), prompt.to_owned())
        };
        rows.push(row);
    }
    let lines: Vec<u64> = again.iter().filter_map(|i| window.get(*i).copied()).collect();
    for (i, line) in again.iter().zip(pack.lines_at(&lines)?) {
        let v: Value = serde_json::from_slice(&line).unwrap_or(Value::Null);
        if let Some(row) = rows.get_mut(*i) {
            if v.get("kind").is_none() {
                if let Some(asked) = claude::asked(&v) {
                    row.1 = one_line(&asked);
                }
            } else {
                row.1 = v
                    .pointer("/msg/promptLine")
                    .or_else(|| v.pointer("/msg/prompt"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
            }
        }
    }
    let mut out = Vec::with_capacity(rows.len());
    for (i, (first, (at, prompt))) in window.iter().zip(rows).enumerate() {
        let next_idx = from.saturating_add(i).saturating_add(1);
        let last = starts.get(next_idx).copied().unwrap_or(m.lines).saturating_sub(1);
        out.push(Turn {
            range: RangeId { name: m.name.clone(), first: *first, last },
            at,
            records: last.saturating_sub(*first).saturating_add(1),
            ask: cut(&prompt, 160).0.to_owned(),
        });
    }
    Ok(out)
}

/// One line a turn: its range name, when it started (ms since 1970), how many records it holds,
/// and the start of what was asked.
pub fn outline(pack: &Pack) -> Result<String> {
    let mut out = String::new();
    for t in turns(pack)? {
        let _ = writeln!(out, "{}\t{}\t{}\t{}", t.range, t.at, t.records, t.ask);
    }
    Ok(out)
}

#[cfg(test)]
mod null_parity_tests {
    use super::*;
    use crate::store::Store;

    #[test]
    fn digest_preserves_present_null_fields() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().join("store"));
        let log = dir.path().join("session.jsonl");
        let lines = [
            r#"{"seq":1,"kind":"turn_started","msg":{"promptLine":null,"prompt":"fallback"}}"#,
            r#"{"seq":2,"kind":"tool_call","msg":{"params":{"update":{"_meta":{"claude":{"tool":null}},"kind":"bash","rawInput":null}}}}"#,
            r#"{"seq":3,"kind":"tool_call_update","msg":{"params":{"update":{"status":"completed","content":[{"type":"outer","content":{"type":null}}]}}}}"#,
            r#"{"seq":4,"kind":"turn_result","msg":{"status":null,"modelCalls":null,"outputTokens":null}}"#,
        ];
        std::fs::write(&log, lines.join("\n") + "\n").unwrap();
        let (m, _) = crate::pack(&store, "s", &[log], &crate::Params::default(), false).unwrap();
        let pack = Pack::with_manifest(&store, m);
        let got =
            digest(&pack, &RangeId { name: "s".into(), first: 0, last: 3 }, Limits::default())
                .unwrap();
        assert!(got.contains("asked (seq 1): \n"), "got: {got}");
        assert!(got.contains("tool tool (seq 2): null\n"), "got: {got}");
        assert!(got.contains("result (completed, 9 bytes): [content]\n"), "got: {got}");
        assert!(
            got.contains("(turn ended: null, null model calls, null output tokens)"),
            "got: {got}"
        );
    }
}
