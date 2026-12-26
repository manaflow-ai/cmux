//! Qwen Code (`<QWEN_HOME|~/.qwen>`, session data under the runtime base).
//!
//! v2 (v0.5.0+): `projects/<sanitized cwd>/chats/<uuid>.jsonl`, archived
//! sessions in `chats/archive/`. Each line is a `ChatRecord` `{uuid,
//! parentUuid, sessionId, timestamp, type: user|assistant|tool_result|system,
//! subtype?, cwd, message?: {role, parts}, systemPayload?}`; a `system` /
//! `custom_title` record names the chat (re-appended, so the tail has it).
//!
//! v1 (v0.1-v0.3, inherited from Gemini CLI): `tmp/<sha256 cwd>/chats/
//! session-*.json`, read by the Gemini adapter. Current Qwen ignores these
//! files and never migrates them.

use std::borrow::Cow;
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use memchr::memmem;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::Value;

use super::{PathRole, argv, file_stem, role, whole};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{OptObj, OptStr, ScanFlow, unescaped_str, visit_top_level};
use crate::lines::OpenedSession;
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::{prompt_str, prompt_text, title_line};
use crate::time::parse_rfc3339_ms;

const ARCHIVE: &str = "archive";

static USER_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"user""#));
static ASSISTANT_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"assistant""#));

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    if let Ok(projects) = fs::read_dir(root.join("projects")) {
        for project in projects.flatten() {
            let chats = project.path().join("chats");
            push_files(&chats, is_v2_name, &mut out);
            push_files(&chats.join(ARCHIVE), is_v2_name, &mut out);
        }
    }
    if let Ok(projects) = fs::read_dir(root.join("tmp")) {
        for project in projects.flatten() {
            push_files(&project.path().join("chats"), is_v1_name, &mut out);
        }
    }
    Ok(out)
}

fn push_files(dir: &Path, keep: fn(&str) -> bool, out: &mut Vec<PathBuf>) {
    let Ok(children) = fs::read_dir(dir) else { return };
    for child in children.flatten() {
        if child.file_type().is_ok_and(|kind| kind.is_file())
            && child.file_name().to_str().is_some_and(keep)
        {
            out.push(child.path());
        }
    }
}

/// `<uuid>.jsonl`: 32-36 hex digits and dashes.
fn is_v2_name(name: &str) -> bool {
    name.strip_suffix(".jsonl").is_some_and(|stem| {
        (32..=36).contains(&stem.len()) && stem.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
    })
}

fn is_v1_name(name: &str) -> bool {
    name.starts_with("session-") && name.ends_with(".json")
}

#[derive(Default)]
struct QwenFirstLine {
    session_id: Option<String>,
    cwd: Option<String>,
    timestamp: Option<String>,
}

impl<'de> de::Deserialize<'de> for QwenFirstLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = QwenFirstLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen first line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenFirstLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "sessionId" => out.session_id = map.next_value::<OptStr>()?.0,
                        "cwd" => out.cwd = map.next_value::<OptStr>()?.0,
                        "timestamp" => out.timestamp = map.next_value::<OptStr>()?.0,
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
struct NonNullPresence(bool);

impl<'de> de::Deserialize<'de> for NonNullPresence {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PresenceVisitor;
        impl<'de> Visitor<'de> for PresenceVisitor {
            type Value = NonNullPresence;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(NonNullPresence(false))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(NonNullPresence(false))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(NonNullPresence(true))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(NonNullPresence(true))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(NonNullPresence(true))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(NonNullPresence(true))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(NonNullPresence(true))
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(NonNullPresence(true))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(NonNullPresence(true))
            }
        }
        deserializer.deserialize_any(PresenceVisitor)
    }
}

#[derive(Default)]
struct QwenCountLine {
    kind: Option<String>,
    has_non_null_subtype: bool,
}

impl<'de> de::Deserialize<'de> for QwenCountLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = QwenCountLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenCountLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "subtype" => {
                            out.has_non_null_subtype = map.next_value::<NonNullPresence>()?.0;
                        }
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
struct QwenCustomTitlePayload {
    custom_title: Option<String>,
    title_source: Option<String>,
}

impl<'de> de::Deserialize<'de> for QwenCustomTitlePayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PayloadVisitor;
        impl<'de> Visitor<'de> for PayloadVisitor {
            type Value = QwenCustomTitlePayload;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("systemPayload")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenCustomTitlePayload::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "customTitle" => out.custom_title = map.next_value::<OptStr>()?.0,
                        "titleSource" => out.title_source = map.next_value::<OptStr>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(PayloadVisitor)
    }
}

#[derive(Default)]
struct QwenCustomTitleLine {
    kind: Option<String>,
    subtype: Option<String>,
    system_payload: Option<QwenCustomTitlePayload>,
}

impl<'de> de::Deserialize<'de> for QwenCustomTitleLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = QwenCustomTitleLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen custom_title line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenCustomTitleLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "subtype" => out.subtype = map.next_value::<OptStr>()?.0,
                        "systemPayload" => {
                            out.system_payload =
                                map.next_value::<OptObj<QwenCustomTitlePayload>>()?.0;
                        }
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

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    if path.extension().is_some_and(|ext| ext == "json") {
        return whole(super::gemini::read_as(AdapterKind::QwenCode, path, stamp), stamp);
    }
    let mut session = OpenedSession::open_head_tail(path)?;
    let first: Option<QwenFirstLine> = {
        let bytes = session.first_line_bytes()?;
        serde_json::from_slice(&bytes).ok()
    };
    let (from, mut tally) = session.resume_point(prev, &stamp);
    let offset = session.fold_from(from, |line| {
        let user = USER_FINDER.find(line).is_some();
        if !user && ASSISTANT_FINDER.find(line).is_none() {
            return;
        }
        if user && tally.first_prompt.is_none() {
            let Ok(record) = serde_json::from_slice::<Value>(line) else { return };
            if record.get("subtype").is_some_and(|subtype| !subtype.is_null()) {
                return;
            }
            match record.get("type").and_then(Value::as_str) {
                Some("user") => {
                    tally.messages += 1;
                    tally.first_prompt = typed_prompt(&record);
                }
                Some("assistant") => tally.messages += 1,
                _ => {}
            }
            return;
        }
        let Ok(record) = serde_json::from_slice::<QwenCountLine>(line) else { return };
        if record.has_non_null_subtype {
            return;
        }
        if matches!(record.kind.as_deref(), Some("user" | "assistant")) {
            tally.messages += 1;
        }
    })?;
    let session_id = first
        .as_ref()
        .and_then(|r| r.session_id.as_deref())
        .filter(|id| !id.is_empty())
        .map(str::to_owned);
    let Some(session_id) = session_id.or_else(|| file_stem(path)) else {
        let state = session.folded_state(stamp, offset, tally);
        return Ok(FileRead { entry: None, state });
    };
    let (title, title_source) = match custom_title_from_window(&session) {
        Some(named) => (Some(named.0), Some(named.1)),
        None => {
            let source = tally.first_prompt.as_ref().map(|_| TitleSource::Prompt);
            (tally.first_prompt.clone(), source)
        }
    };
    let archived = path.parent().and_then(Path::file_name).is_some_and(|name| name == ARCHIVE);
    let entry = ChatEntry {
        harness: AdapterKind::QwenCode,
        title,
        title_source,
        cwd: first
            .as_ref()
            .and_then(|r| r.cwd.as_deref())
            .filter(|cwd| !cwd.is_empty())
            .map(str::to_owned),
        created_ms: first.as_ref().and_then(|r| r.timestamp.as_deref()).and_then(parse_rfc3339_ms),
        updated_ms: stamp.mtime_ms,
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived,
        resume: Resume::Argv { argv: argv(&["qwen", "--resume", &session_id]), cwd_needed: true },
        session_id,
    };
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry: Some(entry), state })
}

/// `systemPayload.displayText` (what the user typed), else the text parts.
fn typed_prompt(record: &Value) -> Option<String> {
    if let Some(shown) = record.pointer("/systemPayload/displayText").and_then(prompt_text) {
        return Some(shown);
    }
    let parts = record.pointer("/message/parts")?.as_array()?;
    for part in parts {
        if let Some(text) = part.get("text").and_then(Value::as_str)
            && !text.trim().is_empty()
        {
            return prompt_str(text);
        }
    }
    None
}

/// The last `custom_title` record in the head and tail windows. An
/// `auto` title is generated; anything else the user set.
fn custom_title_from_window(session: &OpenedSession) -> Option<(String, TitleSource)> {
    let mut best: Option<(String, TitleSource)> = None;
    session.for_each_window_line(|line| {
        let fast = visit_top_level(line, |key, val| {
            if key == b"subtype" {
                return match unescaped_str(val) {
                    Some(b"custom_title") => ScanFlow::Fallback,
                    Some(_) => ScanFlow::Continue,
                    None => ScanFlow::Fallback,
                };
            }
            ScanFlow::Continue
        });
        if fast == ScanFlow::Continue {
            return;
        }
        if let Ok(record) = serde_json::from_slice::<QwenCustomTitleLine>(line)
            && record.kind.as_deref() == Some("system")
            && record.subtype.as_deref() == Some("custom_title")
            && let Some(payload) = record.system_payload
            && let Some(title) = payload.custom_title.as_deref().and_then(title_line)
        {
            let source = if payload.title_source.as_deref() == Some("auto") {
                TitleSource::Ai
            } else {
                TitleSource::Custom
            };
            best = Some((title, source));
        }
    });
    best
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    let session = match parts {
        ["projects", _, "chats", name] => is_v2_name(name),
        ["projects", _, "chats", dir, name] => *dir == ARCHIVE && is_v2_name(name),
        ["tmp", _, "chats", name] => is_v1_name(name),
        _ => false,
    };
    let store = matches!(parts, ["tmp", _, "logs.json"]);
    role(session, store)
}
