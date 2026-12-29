//! A chat's past turns, read on demand from the harness's own store (never cached): each
//! person prompt and the assistant text that answered it, for a client to show a chat that has
//! no ACP resume above a fresh session (cx-5esm). Tool calls, tool results and context a
//! harness injects in `<tags>` are left out.

use std::borrow::Cow;
use std::collections::VecDeque;
use std::fmt;
use std::path::Path;
use std::sync::LazyLock;

use memchr::memmem;
use rusqlite::types::ValueRef;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

use crate::entry::AdapterKind;
use crate::json_scan::{
    OptCowStr, OptI64, OptObj, ScanFlow, ignore_json_variants, is_valid_simple_json_str,
    valid_unescaped_str, visit_top_level,
};
use crate::lines::{WHOLE_FILE_MAX, fold_newest_lines, read_whole_json};
use crate::sqlite::{columns, open_read_only};
use crate::time::parse_rfc3339_ms;

/// One past exchange: the person's prompt and the assistant's answer text.
#[derive(Debug, Clone, PartialEq, Eq, Default, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Turn {
    pub prompt: String,
    pub answer: String,
    /// When the prompt was sent and the answer last written (ms since the epoch), when recorded.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub answer_at: Option<u64>,
}

/// At most this many turns (the newest), and this much text per prompt and per answer.
pub const MAX_TURNS: usize = 200;
pub const MAX_TEXT: usize = 20_000;

/// A JSONL store is read from its newest this many bytes (as adopt's reader reads a Claude Code or
/// Codex transcript), so one read is bounded however large the file is or however fast it grows.
const LINES_MAX: u64 = 64 << 20;

static DROID_MESSAGE_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"message""#));
static TYPE_PREFIX_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":""#));

/// Why a chat's turns could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TranscriptError {
    /// No transcript reader for this harness yet.
    Unsupported,
    /// The store file is past the size a whole-file read takes.
    TooLarge,
    /// The file could not be read.
    Unreadable(String),
}

impl TranscriptError {
    /// A stable name for clients (`transcript.<code>`).
    pub fn code(&self) -> &'static str {
        match self {
            Self::Unsupported => "unsupported",
            Self::TooLarge => "too_large",
            Self::Unreadable(_) => "unreadable",
        }
    }
}

impl fmt::Display for TranscriptError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unsupported => f.write_str("this harness's chats have no transcript reader"),
            Self::TooLarge => f.write_str("the chat's file is too large to read"),
            Self::Unreadable(e) => write!(f, "the chat's file could not be read: {e}"),
        }
    }
}

impl std::error::Error for TranscriptError {}

/// Single-pass detector for Copilot CLI `"type":"user.message"` or `"type":"assistant.message"`.
/// Preserves exact precedence of `contains(user.message)` before `contains(assistant.message)`.
#[inline]
fn copilot_line_role(line: &[u8]) -> Option<&'static str> {
    let mut saw_assistant = false;
    let mut pos = 0usize;
    while let Some(rel) = TYPE_PREFIX_FINDER.find(line.get(pos..).unwrap_or_default()) {
        let after = pos.saturating_add(rel).saturating_add(8);
        let rest = line.get(after..).unwrap_or_default();
        if rest.starts_with(b"user.message\"") {
            return Some("user");
        }
        if rest.starts_with(b"assistant.message\"") {
            saw_assistant = true;
        }
        pos = pos.saturating_add(rel).saturating_add(7);
    }
    saw_assistant.then_some("assistant")
}

/// Zero-DOM borrowed representation of a message's `content` (string or parts array).
#[derive(Default)]
enum RawContent<'a> {
    #[default]
    Empty,
    ToolResult,
    Text(Cow<'a, str>),
    OnePart(Option<Cow<'a, str>>, Cow<'a, str>),
    ManyParts(Vec<(Option<Cow<'a, str>>, Cow<'a, str>)>),
}

impl<'a> RawContent<'a> {
    fn extract(&self, kinds: &[&str]) -> Option<Cow<'a, str>> {
        match self {
            Self::Empty | Self::ToolResult => None,
            Self::Text(text) => {
                let trimmed = text.trim();
                if trimmed.is_empty() {
                    return None;
                }
                match text {
                    Cow::Borrowed(s) => Some(Cow::Borrowed(s.trim())),
                    Cow::Owned(_) => Some(Cow::Owned(trimmed.to_owned())),
                }
            }
            Self::OnePart(kind, text) => {
                let allowed = kind.as_deref().is_none_or(|k| kinds.contains(&k));
                if !allowed {
                    return None;
                }
                let trimmed = text.trim();
                if trimmed.is_empty() {
                    return None;
                }
                match text {
                    Cow::Borrowed(s) => Some(Cow::Borrowed(s.trim())),
                    Cow::Owned(_) => Some(Cow::Owned(trimmed.to_owned())),
                }
            }
            Self::ManyParts(parts) => {
                let mut single: Option<&Cow<'a, str>> = None;
                let mut joined: Option<String> = None;
                for (kind, text) in parts {
                    if kind.as_deref().is_some_and(|k| !kinds.contains(&k)) {
                        continue;
                    }
                    if let Some(buf) = &mut joined {
                        buf.push('\n');
                        buf.push_str(text);
                    } else if let Some(first) = single {
                        let mut buf = String::with_capacity(
                            first.len().saturating_add(text.len()).saturating_add(1),
                        );
                        buf.push_str(first);
                        buf.push('\n');
                        buf.push_str(text);
                        joined = Some(buf);
                    } else {
                        single = Some(text);
                    }
                }
                if let Some(buf) = joined {
                    let trimmed = buf.trim();
                    (!trimmed.is_empty()).then(|| Cow::Owned(trimmed.to_owned()))
                } else if let Some(s) = single {
                    let trimmed = s.trim();
                    if trimmed.is_empty() {
                        return None;
                    }
                    match s {
                        Cow::Borrowed(b) => Some(Cow::Borrowed(b.trim())),
                        Cow::Owned(_) => Some(Cow::Owned(trimmed.to_owned())),
                    }
                } else {
                    None
                }
            }
        }
    }
}

struct RawPart<'a> {
    kind: Option<Cow<'a, str>>,
    text: Option<Cow<'a, str>>,
}

impl<'de> de::Deserialize<'de> for RawPart<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PartVisitor;
        impl<'de> Visitor<'de> for PartVisitor {
            type Value = RawPart<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a content part")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind = None;
                let mut text = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => kind = map.next_value::<OptCowStr<'de>>()?.0,
                        "text" => text = map.next_value::<OptCowStr<'de>>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(RawPart { kind, text })
            }
            ignore_json_variants!(non_map => RawPart { kind: None, text: None });
        }
        deserializer.deserialize_any(PartVisitor)
    }
}

impl<'de> de::Deserialize<'de> for RawContent<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ContentVisitor;
        impl<'de> Visitor<'de> for ContentVisitor {
            type Value = RawContent<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("message content")
            }
            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(RawContent::Text(Cow::Borrowed(v)))
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(RawContent::Text(Cow::Owned(v.to_owned())))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(RawContent::Text(Cow::Owned(v)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut state = RawContent::Empty;
                while let Some(part) = seq.next_element::<RawPart<'de>>()? {
                    if part.kind.as_deref() == Some("tool_result") {
                        state = RawContent::ToolResult;
                        continue;
                    }
                    if matches!(state, RawContent::ToolResult) {
                        continue;
                    }
                    let Some(text) = part.text else { continue };
                    state = match state {
                        RawContent::Empty => RawContent::OnePart(part.kind, text),
                        RawContent::OnePart(k0, t0) => {
                            RawContent::ManyParts(vec![(k0, t0), (part.kind, text)])
                        }
                        RawContent::ManyParts(mut v) => {
                            v.push((part.kind, text));
                            RawContent::ManyParts(v)
                        }
                        other => other,
                    };
                }
                Ok(state)
            }
            ignore_json_variants!(non_str_seq => RawContent::Empty);
        }
        deserializer.deserialize_any(ContentVisitor)
    }
}

#[derive(Default)]
struct RawMessage<'a> {
    role: Option<Cow<'a, str>>,
    content: RawContent<'a>,
    created: Option<i64>,
}

impl<'de> de::Deserialize<'de> for RawMessage<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MsgVisitor;
        impl<'de> Visitor<'de> for MsgVisitor {
            type Value = RawMessage<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("message object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = RawMessage::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "role" => out.role = map.next_value::<OptCowStr<'de>>()?.0,
                        "content" => out.content = map.next_value::<RawContent<'de>>()?,
                        "created" => out.created = map.next_value::<OptI64>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(MsgVisitor)
    }
}

#[derive(Default)]
struct DroidTranscriptLine<'a> {
    timestamp: Option<Cow<'a, str>>,
    message: Option<RawMessage<'a>>,
}

impl<'de> de::Deserialize<'de> for DroidTranscriptLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = DroidTranscriptLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("droid transcript line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = DroidTranscriptLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "timestamp" => out.timestamp = map.next_value::<OptCowStr<'de>>()?.0,
                        "message" => out.message = map.next_value::<OptObj<RawMessage<'de>>>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

#[derive(Default)]
struct CopilotData<'a> {
    content: RawContent<'a>,
}

impl<'de> de::Deserialize<'de> for CopilotData<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct DataVisitor;
        impl<'de> Visitor<'de> for DataVisitor {
            type Value = CopilotData<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot data object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut content = RawContent::Empty;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "content" {
                        content = map.next_value::<RawContent<'de>>()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(CopilotData { content })
            }
        }
        deserializer.deserialize_map(DataVisitor)
    }
}

#[derive(Default)]
struct CopilotTranscriptLine<'a> {
    timestamp: Option<Cow<'a, str>>,
    data: Option<CopilotData<'a>>,
}

impl<'de> de::Deserialize<'de> for CopilotTranscriptLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = CopilotTranscriptLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot transcript line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CopilotTranscriptLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "timestamp" => out.timestamp = map.next_value::<OptCowStr<'de>>()?.0,
                        "data" => out.data = map.next_value::<OptObj<CopilotData<'de>>>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

/// Fast SWAR-validated extractor for simple unescaped Copilot CLI JSONL lines
/// (`{"type":"...","timestamp":"...","data":{"content":"..."}}`).
/// Returns `None` on any escape, nested/array content, or unexpected field so the
/// caller falls back to full `serde_json::from_slice::<CopilotTranscriptLine>`.
fn parse_copilot_fast<'a>(line: &'a [u8]) -> Option<(Option<&'a str>, Option<&'a str>)> {
    let mut ts: Option<&'a str> = None;
    let mut data_slice: Option<&'a [u8]> = None;
    let fast = visit_top_level(line, |key, val| match key {
        b"timestamp" => {
            if let Some(s) = valid_unescaped_str(val) {
                ts = Some(s);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"data" => {
            if val.first() == Some(&b'{') {
                data_slice = Some(val);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"type" | b"id" | b"parentId" => {
            if is_valid_simple_json_str(val) || val == b"null" {
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        _ => ScanFlow::Fallback,
    });
    if fast != ScanFlow::Continue {
        return None;
    }
    let Some(data) = data_slice else {
        return Some((ts, None));
    };
    let mut content: Option<&'a str> = None;
    let dfast = visit_top_level(data, |key, val| match key {
        b"content" => {
            if let Some(s) = valid_unescaped_str(val) {
                content = Some(s);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        _ => ScanFlow::Fallback,
    });
    if dfast != ScanFlow::Continue {
        return None;
    }
    Some((ts, content))
}

/// Fast SWAR-validated extractor for simple Droid JSONL message lines with either
/// a plain string or single-part `[{"type":"text","text":"..."}]` content.
fn parse_droid_fast<'a>(line: &'a [u8]) -> Option<(Option<&'a str>, &'a str, Option<&'a str>)> {
    let mut ts: Option<&'a str> = None;
    let mut msg_slice: Option<&'a [u8]> = None;
    let fast = visit_top_level(line, |key, val| match key {
        b"timestamp" => {
            if let Some(s) = valid_unescaped_str(val) {
                ts = Some(s);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"message" => {
            if val.first() == Some(&b'{') {
                msg_slice = Some(val);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"type" | b"id" | b"parentId" => {
            if is_valid_simple_json_str(val) || val == b"null" {
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        _ => ScanFlow::Fallback,
    });
    if fast != ScanFlow::Continue {
        return None;
    }
    let msg = msg_slice?;
    let mut role: Option<&'a str> = None;
    let mut content_val: Option<&'a [u8]> = None;
    let mfast = visit_top_level(msg, |key, val| match key {
        b"role" => {
            if let Some(s) = valid_unescaped_str(val) {
                role = Some(s);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"content" => {
            content_val = Some(val);
            ScanFlow::Continue
        }
        _ => ScanFlow::Fallback,
    });
    if mfast != ScanFlow::Continue {
        return None;
    }
    let role = role?;
    let cval = content_val?;
    if let Some(s) = valid_unescaped_str(cval) {
        return Some((ts, role, Some(s)));
    }
    // Fast path for single-part array `[{"type":"text","text":"..."}]`.
    let inner = cval.strip_prefix(b"[")?.strip_suffix(b"]")?;
    let inner = inner.trim_ascii();
    if inner.first() != Some(&b'{') || inner.last() != Some(&b'}') {
        return None;
    }
    let mut kind: Option<&'a str> = None;
    let mut text: Option<&'a str> = None;
    let pfast = visit_top_level(inner, |key, val| match key {
        b"type" => {
            if let Some(s) = valid_unescaped_str(val) {
                kind = Some(s);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"text" => {
            if let Some(s) = valid_unescaped_str(val) {
                text = Some(s);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        _ => ScanFlow::Fallback,
    });
    if pfast != ScanFlow::Continue {
        return None;
    }
    if kind == Some("tool_result") {
        return Some((ts, role, None));
    }
    let allowed = match role {
        "user" => matches!(kind, None | Some("text" | "input_text")),
        "assistant" => matches!(kind, None | Some("text" | "output_text")),
        _ => false,
    };
    Some((ts, role, if allowed { text } else { None }))
}

/// The turns of the `kind` chat `session_id` stored at `path` (its `ChatEntry::source_path`; a
/// SQLite store holds many chats).
pub fn read_turns(
    kind: AdapterKind,
    path: &Path,
    session_id: &str,
) -> Result<Vec<Turn>, TranscriptError> {
    let unreadable = |e: std::io::Error| TranscriptError::Unreadable(e.to_string());
    let mut turns = Turns::default();
    match kind {
        // JSONL: `{type:"message", timestamp, message:{role, content}}` per line.
        AdapterKind::Droid => {
            fold_newest_lines(path, LINES_MAX, |line| {
                if DROID_MESSAGE_FINDER.find(line).is_none() {
                    return;
                }
                if let Some((ts, role, content)) = parse_droid_fast(line) {
                    let at = ts.and_then(parse_rfc3339_ms);
                    let trimmed =
                        content.map(str::trim).filter(|s| !s.is_empty()).map(Cow::Borrowed);
                    turns.add_text(role, trimmed, at);
                    return;
                }
                let Ok(record) = serde_json::from_slice::<DroidTranscriptLine<'_>>(line) else {
                    return;
                };
                if let Some(msg) = record.message {
                    let at = record.timestamp.as_deref().and_then(parse_rfc3339_ms);
                    turns.add_raw(msg.role.as_deref(), &msg.content, at);
                }
            })
            .map_err(unreadable)?;
        }
        // One JSON file: `history[].message{role, content}`.
        AdapterKind::Continue => {
            let session = whole_json(path)?;
            for item in session.get("history").and_then(Value::as_array).into_iter().flatten() {
                turns.add(item.get("message").unwrap_or(&Value::Null), None);
            }
        }
        // One JSON thread: `messages[]{role, content}`.
        AdapterKind::Amp => {
            let thread = whole_json(path)?;
            for message in thread.get("messages").and_then(Value::as_array).into_iter().flatten() {
                turns.add(message, None);
            }
        }
        // v1: one JSON object, `chatMessages[]{role, content}`. v2/v3: JSONL events
        // `{type, timestamp, data}`, the prompt in `user.message` and the answer in
        // `assistant.message` (`data.content`, empty beside tool requests).
        AdapterKind::CopilotCli if path.extension().is_some_and(|ext| ext == "json") => {
            let file = whole_json(path)?;
            for message in file.get("chatMessages").and_then(Value::as_array).into_iter().flatten()
            {
                turns.add(message, None);
            }
        }
        AdapterKind::CopilotCli => {
            fold_newest_lines(path, LINES_MAX, |line| {
                let Some(role) = copilot_line_role(line) else {
                    return;
                };
                if let Some((ts, content)) = parse_copilot_fast(line) {
                    let at = ts.and_then(parse_rfc3339_ms);
                    let trimmed =
                        content.map(str::trim).filter(|s| !s.is_empty()).map(Cow::Borrowed);
                    turns.add_text(role, trimmed, at);
                    return;
                }
                let Ok(record) = serde_json::from_slice::<CopilotTranscriptLine<'_>>(line) else {
                    return;
                };
                let at = record.timestamp.as_deref().and_then(parse_rfc3339_ms);
                let content = record.data.map(|d| d.content).unwrap_or(RawContent::Empty);
                turns.add_raw(Some(role), &content, at);
            })
            .map_err(unreadable)?;
        }
        // One JSON object: `chatHistory[]{exchange{request_message, response_text}, finishedAt}`;
        // a prompt may be only in its first text node (`request_nodes[type 0].text_node`). An
        // exchange with no prompt is skipped, so its answer never lands on the turn before.
        AdapterKind::Auggie => {
            let file = whole_json(path)?;
            for item in file.get("chatHistory").and_then(Value::as_array).into_iter().flatten() {
                let exchange = item.get("exchange").unwrap_or(&Value::Null);
                let at = item.get("finishedAt").and_then(Value::as_str).and_then(parse_rfc3339_ms);
                let Some(prompt) = auggie_prompt(exchange) else { continue };
                turns.add_text("user", Some(Cow::Owned(prompt)), at);
                let answer = exchange
                    .get("response_text")
                    .and_then(|v| message_text(v, &["text", "output_text"]))
                    .map(Cow::Owned);
                turns.add_text("assistant", answer, at);
            }
        }
        // `sessions.db`: `messages{session_id, role, content_json, created_timestamp,
        // metadata_json}`, hidden rows (`userVisible: false`) left out. Legacy `<id>.jsonl`: a
        // metadata line, then `{role, created, content}` messages.
        AdapterKind::Goose if path.file_name().is_some_and(|name| name == "sessions.db") => {
            let rows = sqlite_rows(path, session_id, "content_json", "created_timestamp")?;
            for Row { role, content, at, metadata } in rows {
                let hidden = metadata
                    .and_then(|m| serde_json::from_str::<Value>(&m).ok())
                    .is_some_and(|m| m.get("userVisible") == Some(&Value::Bool(false)));
                let Some(content) = content.and_then(|c| serde_json::from_str::<Value>(&c).ok())
                else {
                    continue;
                };
                if !hidden {
                    turns.add_role_content(&role, &content, at);
                }
            }
        }
        AdapterKind::Goose => {
            fold_newest_lines(path, LINES_MAX, |line| {
                let Ok(message) = serde_json::from_slice::<RawMessage<'_>>(line) else { return };
                let at = message.created.map(seconds_ms);
                turns.add_raw(message.role.as_deref(), &message.content, at);
            })
            .map_err(unreadable)?;
        }
        // `crush.db`: `messages{session_id, role, parts, created_at}`; a text part is
        // `{type:"text", data:{text, hidden?}}`.
        AdapterKind::Crush => {
            for Row { role, content: parts, at, .. } in
                sqlite_rows(path, session_id, "parts", "created_at")?
            {
                let parts: Value =
                    parts.and_then(|p| serde_json::from_str(&p).ok()).unwrap_or_default();
                let mut joined = String::new();
                for part in parts
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|part| part.get("type").and_then(Value::as_str) == Some("text"))
                    .filter(|part| part.pointer("/data/hidden") != Some(&Value::Bool(true)))
                {
                    if let Some(text) = part.pointer("/data/text").and_then(Value::as_str) {
                        if !joined.is_empty() {
                            joined.push('\n');
                        }
                        joined.push_str(text);
                    }
                }
                let trimmed = joined.trim();
                let text = (!trimmed.is_empty()).then(|| Cow::Owned(trimmed.to_owned()));
                turns.add_text(&role, text, at);
            }
        }
        _ => return Err(TranscriptError::Unsupported),
    }
    Ok(turns.done())
}

/// An Auggie exchange's prompt: `request_message`, else its first text node.
fn auggie_prompt(exchange: &Value) -> Option<String> {
    let text = |value: Option<&Value>| {
        value.and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty()).map(str::to_owned)
    };
    text(exchange.get("request_message")).or_else(|| {
        exchange
            .get("request_nodes")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter(|node| node.get("type").and_then(Value::as_i64) == Some(0))
            .find_map(|node| text(node.pointer("/text_node/content")))
    })
}

/// At most this many of a chat's newest rows are read from a SQLite store, and a cell larger
/// than `MAX_CELL` is read as NULL (only tool output or a giant paste gets there).
const MAX_ROWS: usize = 2_000;
const MAX_CELL: usize = 128 * 1024;

/// One `messages` row of a SQLite store.
struct Row {
    role: String,
    content: Option<String>,
    /// Created (ms since the epoch).
    at: Option<i64>,
    metadata: Option<String>,
}

/// A chat's rows from a SQLite store's `messages`, oldest first: `content` and `time` name its
/// columns, and `metadata_json` is read where it exists.
fn sqlite_rows(
    path: &Path,
    session_id: &str,
    content: &str,
    time: &str,
) -> Result<Vec<Row>, TranscriptError> {
    let unreadable = |e: rusqlite::Error| TranscriptError::Unreadable(e.to_string());
    let conn = open_read_only(path).map_err(unreadable)?;
    let cols = columns(&conn, "messages").map_err(unreadable)?;
    if !["session_id", "role", content].iter().all(|c| cols.contains(*c)) {
        return Err(TranscriptError::Unreadable(format!("no messages.{content} column")));
    }
    let time = if cols.contains(time) { time } else { "NULL" };
    let metadata = if cols.contains("metadata_json") { "metadata_json" } else { "NULL" };
    let order = if time == "NULL" { "rowid" } else { "2" };
    let sql = format!(
        "SELECT role, {time}, CASE WHEN length({content}) > {MAX_CELL} THEN NULL ELSE {content} END, \
         {metadata} FROM messages WHERE session_id = ?1 ORDER BY {order} DESC, rowid DESC LIMIT {MAX_ROWS}"
    );
    let mut stmt = conn.prepare(&sql).map_err(unreadable)?;
    let mut rows: Vec<_> = stmt
        .query_map([session_id], |row| {
            Ok(Row {
                role: row.get::<_, Option<String>>(0)?.unwrap_or_default(),
                content: row.get(2)?,
                at: match row.get_ref(1)? {
                    ValueRef::Integer(value) => Some(seconds_ms(value)),
                    ValueRef::Text(text) => {
                        std::str::from_utf8(text).ok().and_then(parse_rfc3339_ms)
                    }
                    _ => None,
                },
                metadata: row.get(3)?,
            })
        })
        .map_err(unreadable)?
        .collect::<rusqlite::Result<_>>()
        .map_err(unreadable)?;
    rows.reverse();
    Ok(rows)
}

/// Seconds to milliseconds; a value already in milliseconds is kept.
fn seconds_ms(value: i64) -> i64 {
    if value > 100_000_000_000 { value } else { value.saturating_mul(1000) }
}

/// A whole-file JSON store: too large past `WHOLE_FILE_MAX`, unreadable when it is not JSON
/// (cut short mid-write, say).
fn whole_json(path: &Path) -> Result<Value, TranscriptError> {
    let unreadable = |e: std::io::Error| TranscriptError::Unreadable(e.to_string());
    if std::fs::metadata(path).map_err(unreadable)?.len() > WHOLE_FILE_MAX {
        return Err(TranscriptError::TooLarge);
    }
    read_whole_json(path)
        .map_err(unreadable)?
        .ok_or_else(|| TranscriptError::Unreadable("not JSON".into()))
}

#[derive(Default)]
struct Turns {
    items: VecDeque<Turn>,
    last_answer_chars: usize,
    last_answer_capped: bool,
}

#[inline]
fn char_count(s: &str) -> usize {
    if s.is_ascii() { s.len() } else { s.chars().count() }
}

impl Turns {
    /// A `{role, content}` message: a person's prompt starts a turn; assistant text answers it.
    fn add(&mut self, message: &Value, at: Option<i64>) {
        let Some(role) = message.get("role").and_then(Value::as_str) else { return };
        let content = message.get("content").unwrap_or(&Value::Null);
        self.add_role_content(role, content, at);
    }

    fn add_role_content(&mut self, role: &str, content: &Value, at: Option<i64>) {
        match role {
            "user" => {
                let prompt = message_text(content, &["text", "input_text"]).map(Cow::Owned);
                self.add_text("user", prompt, at);
            }
            "assistant" => {
                let answer = message_text(content, &["text", "output_text"]).map(Cow::Owned);
                self.add_text("assistant", answer, at);
            }
            _ => {}
        }
    }

    fn add_raw(&mut self, role: Option<&str>, content: &RawContent<'_>, at: Option<i64>) {
        match role {
            Some("user") => {
                let prompt = content.extract(&["text", "input_text"]);
                self.add_text("user", prompt, at);
            }
            Some("assistant") => {
                let answer = content.extract(&["text", "output_text"]);
                self.add_text("assistant", answer, at);
            }
            _ => {}
        }
    }

    fn add_text(&mut self, role: &str, text: Option<Cow<'_, str>>, at: Option<i64>) {
        let at = at.and_then(|ms| u64::try_from(ms).ok());
        match role {
            "user" => {
                // Context a harness injects comes as a whole `<tag>…</tag>` block, not as the
                // person's words (which may still start with markup).
                let prompt =
                    text.filter(|prompt| !(prompt.starts_with('<') && prompt.ends_with('>')));
                if let Some(prompt) = prompt {
                    self.items.push_back(Turn {
                        prompt: capped(prompt.into_owned()),
                        prompt_at: at,
                        ..Turn::default()
                    });
                    self.last_answer_chars = 0;
                    self.last_answer_capped = false;
                    // Only the newest turns are kept.
                    if self.items.len() > MAX_TURNS {
                        self.items.pop_front();
                    }
                }
            }
            "assistant" => {
                let (Some(turn), Some(text)) = (self.items.back_mut(), text) else {
                    return;
                };
                if !self.last_answer_capped {
                    let had_sep = !turn.answer.is_empty();
                    let sep_chars: usize = if had_sep { 2 } else { 0 };
                    let remaining = MAX_TEXT.saturating_sub(self.last_answer_chars);
                    let text_str: &str = &text;
                    let added_chars = char_count(text_str);
                    let delta = sep_chars.saturating_add(added_chars);
                    if delta <= remaining {
                        if had_sep {
                            turn.answer.push_str("\n\n");
                        }
                        turn.answer.push_str(text_str);
                        self.last_answer_chars = self.last_answer_chars.saturating_add(delta);
                    } else {
                        // Overflow: take only up to `remaining` chars directly without
                        // allocating/copying an oversized tail only to truncate it.
                        if had_sep {
                            if remaining >= 2 {
                                turn.answer.push_str("\n\n");
                            } else if remaining == 1 {
                                turn.answer.push('\n');
                            }
                        }
                        let text_take = remaining.saturating_sub(sep_chars);
                        if text_take > 0 {
                            let cut = text_str
                                .char_indices()
                                .nth(text_take)
                                .map_or(text_str.len(), |(idx, _)| idx);
                            if let Some(prefix) = text_str.get(..cut) {
                                turn.answer.push_str(prefix);
                            }
                        }
                        turn.answer.push('…');
                        self.last_answer_chars = MAX_TEXT;
                        self.last_answer_capped = true;
                    }
                }
                turn.answer_at = at.or(turn.answer_at);
            }
            _ => {}
        }
    }

    fn done(self) -> Vec<Turn> {
        Vec::from(self.items)
    }
}

/// The whole text of a message: a string, or its parts of the `kinds` types (a part with no
/// type counts). None for tool results and empty text.
fn message_text(content: &Value, kinds: &[&str]) -> Option<String> {
    match content {
        Value::String(text) => {
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        }
        Value::Array(parts) => {
            let is =
                |part: &Value, kind: &str| part.get("type").and_then(Value::as_str) == Some(kind);
            if parts.iter().any(|part| is(part, "tool_result")) {
                return None;
            }
            let mut single: Option<&str> = None;
            let mut joined: Option<String> = None;
            for part in parts {
                if (part.get("type").is_none() || kinds.iter().any(|kind| is(part, kind)))
                    && let Some(text) = part.get("text").and_then(Value::as_str)
                {
                    if let Some(buf) = &mut joined {
                        buf.push('\n');
                        buf.push_str(text);
                    } else if let Some(first) = single {
                        let mut buf = String::with_capacity(
                            first.len().saturating_add(text.len()).saturating_add(1),
                        );
                        buf.push_str(first);
                        buf.push('\n');
                        buf.push_str(text);
                        joined = Some(buf);
                    } else {
                        single = Some(text);
                    }
                }
            }
            let text = joined.as_deref().or(single)?;
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        }
        _ => None,
    }
}

/// `text` cut to `MAX_TEXT` characters.
pub fn capped(mut text: String) -> String {
    if text.len() <= MAX_TEXT {
        return text;
    }
    if text.as_bytes().get(..MAX_TEXT).is_some_and(|head| head.is_ascii()) {
        text.truncate(MAX_TEXT);
        text.push('…');
        return text;
    }
    if let Some((at, _)) = text.char_indices().nth(MAX_TEXT) {
        text.truncate(at);
        text.push('…');
    }
    text
}
