//! Moonshot Kimi, two products with separate homes.
//!
//! kimi-cli (Python, `<KIMI_SHARE_DIR|~/.kimi>`): `sessions/<bucket>/<id>/`
//! holds `context.jsonl` (messages, bookkeeping roles start with `_`),
//! `wire.jsonl` (timestamped events, `TurnBegin.user_input` is a prompt) and
//! `state.json` (`custom_title`, `archived`; `metadata.json` before v1.14).
//! Before v0.59 a session was one `sessions/<bucket>/<id>.jsonl`. The bucket
//! is the md5 of the work dir (`<kaos>_<md5>` off the local kaos); the work
//! dir itself is only in `kimi.json`.
//!
//! Kimi Code (TypeScript, `<KIMI_CODE_HOME|~/.kimi-code>`):
//! `sessions/<wd>/session_<uuid>/state.json` with the metadata, and
//! `session_index.jsonl` (`{sessionId, sessionDir, workDir}`, tombstones
//! `{sessionId, deleted: true}`).

use std::borrow::Cow;
use std::collections::HashMap;
use std::fmt;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use memchr::memmem;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

use super::{PathRole, file_stem, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{IsTrue, OptCowStr, OptObj, PromptField, ignore_json_variants};
use crate::lines::{WINDOW, fold_lines, read_whole_json};
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::store_file::read_json_bounded;
use crate::text::{title_field, title_line};
use crate::time::parse_rfc3339_ms;

const CONTEXT: &str = "context.jsonl";
/// Upper bound for `kimi.json` and `session_index.jsonl` reads.
const INDEX_MAX: u64 = 4 * 1024 * 1024;

static ROLE_TIGHT: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""role":""#));
static ROLE_SPACED: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""role": ""#));
static ROLE_INTERNAL_TIGHT: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""role":"_"#));
static ROLE_INTERNAL_SPACED: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(b"\"role\": \"_"));
static ROLE_USER_TIGHT: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""role":"user"#));
static ROLE_USER_SPACED: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""role": "user"#));

#[inline]
fn has_pair_finders(
    line: &[u8],
    tight: &memmem::Finder<'static>,
    spaced: &memmem::Finder<'static>,
) -> bool {
    tight.find(line).is_some() || spaced.find(line).is_some()
}

#[derive(Default)]
struct KimiContentLine {
    content: Option<String>,
}

impl<'de> de::Deserialize<'de> for KimiContentLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Content,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("kimi context key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(if v == "content" { Field::Content } else { Field::Other })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = KimiContentLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("kimi context record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = KimiContentLine::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Content => out.content = map.next_value::<PromptField>()?.0,
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(V)
    }
}

#[derive(Default)]
struct WireTimestamp(Option<i64>);

impl<'de> de::Deserialize<'de> for WireTimestamp {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WireTimestamp;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("unix seconds or rfc3339 timestamp")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(WireTimestamp(parse_rfc3339_ms(v)))
            }
            fn visit_f64<E: de::Error>(self, seconds: f64) -> Result<Self::Value, E> {
                let ms = (seconds.is_finite() && seconds > 0.0 && seconds < 1e12)
                    .then(|| crate::time::f64_trunc_to_i64(seconds * 1000.0))
                    .flatten();
                Ok(WireTimestamp(ms))
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
                self.visit_f64(v as f64)
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
                self.visit_f64(v as f64)
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(WireTimestamp(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(WireTimestamp(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(WireTimestamp(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(WireTimestamp(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(WireTimestamp(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct WirePayload {
    user_input: Option<String>,
}

impl<'de> de::Deserialize<'de> for WirePayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            UserInput,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("wire payload key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(if v == "user_input" { Field::UserInput } else { Field::Other })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WirePayload;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("wire payload")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = WirePayload::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::UserInput => out.user_input = map.next_value::<PromptField>()?.0,
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(V)
    }
}

#[derive(Default)]
struct WireMessage<'a> {
    kind: Option<Cow<'a, str>>,
    payload: Option<WirePayload>,
}

impl<'de> de::Deserialize<'de> for WireMessage<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Type,
            Payload,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("wire message key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "type" => Field::Type,
                            "payload" => Field::Payload,
                            _ => Field::Other,
                        })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WireMessage<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("wire message")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = WireMessage::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Type => out.kind = map.next_value::<OptCowStr<'de>>()?.0,
                        Field::Payload => {
                            out.payload = map.next_value::<OptObj<WirePayload>>()?.0;
                        }
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(V)
    }
}

#[derive(Default)]
struct WireLine<'a> {
    timestamp_ms: Option<i64>,
    message: Option<WireMessage<'a>>,
}

impl<'de> de::Deserialize<'de> for WireLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Timestamp,
            Message,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("wire line key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "timestamp" => Field::Timestamp,
                            "message" => Field::Message,
                            _ => Field::Other,
                        })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WireLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("wire jsonl record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = WireLine::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Timestamp => out.timestamp_ms = map.next_value::<WireTimestamp>()?.0,
                        Field::Message => {
                            out.message = map.next_value::<OptObj<WireMessage<'de>>>()?.0;
                        }
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
            ignore_json_variants!(non_map => WireLine::default());
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct CodeIndexLine<'a> {
    session_id: Option<Cow<'a, str>>,
    deleted: bool,
    work_dir: Option<Cow<'a, str>>,
}

impl<'de> de::Deserialize<'de> for CodeIndexLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            SessionId,
            Deleted,
            WorkDir,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("session_index key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "sessionId" => Field::SessionId,
                            "deleted" => Field::Deleted,
                            "workDir" => Field::WorkDir,
                            _ => Field::Other,
                        })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CodeIndexLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("kimi session_index line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CodeIndexLine::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::SessionId => out.session_id = map.next_value::<OptCowStr<'de>>()?.0,
                        Field::Deleted => out.deleted = map.next_value::<IsTrue>()?.0,
                        Field::WorkDir => out.work_dir = map.next_value::<OptCowStr<'de>>()?.0,
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
            ignore_json_variants!(non_map => CodeIndexLine::default());
        }
        deserializer.deserialize_any(V)
    }
}

// ---------------------------------------------------------------- kimi-cli

pub(super) fn list_cli(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    let Ok(buckets) = fs::read_dir(root.join("sessions")) else { return Ok(out) };
    for bucket in buckets.flatten() {
        if !bucket.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        let Ok(children) = fs::read_dir(bucket.path()) else { continue };
        for child in children.flatten() {
            let Ok(kind) = child.file_type() else { continue };
            if kind.is_dir() {
                let context = child.path().join(CONTEXT);
                if context.is_file() {
                    out.push(context);
                }
            } else if kind.is_file()
                && child.file_name().to_str().is_some_and(|name| name.ends_with(".jsonl"))
            {
                out.push(child.path());
            }
        }
    }
    Ok(out)
}

/// The session dir of a `context.jsonl`; None for a legacy flat file.
fn session_dir(path: &Path) -> Option<&Path> {
    if path.file_name().and_then(|name| name.to_str()) == Some(CONTEXT) {
        path.parent()
    } else {
        None
    }
}

pub(super) fn read_cli(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    let (from, mut tally) = FileState::resume_point(prev, &stamp, path);
    let offset = fold_lines(path, from, |line| {
        if !has_pair_finders(line, &ROLE_TIGHT, &ROLE_SPACED)
            || has_pair_finders(line, &ROLE_INTERNAL_TIGHT, &ROLE_INTERNAL_SPACED)
        {
            return;
        }
        tally.messages = tally.messages.saturating_add(1);
        if tally.first_prompt.is_none()
            && has_pair_finders(line, &ROLE_USER_TIGHT, &ROLE_USER_SPACED)
            && let Ok(record) = serde_json::from_slice::<KimiContentLine>(line)
        {
            tally.first_prompt = record.content;
        }
    })?;
    let dir = session_dir(path);
    let session_id = match dir {
        Some(dir) => dir.file_name().and_then(|name| name.to_str()).map(str::to_owned),
        None => file_stem(path),
    };
    let Some(session_id) = session_id.filter(|id| !id.is_empty()) else {
        return Ok(FileRead { entry: None, state: FileState::folded(path, stamp, offset, tally) });
    };
    let meta = dir.map(SessionMeta::read).unwrap_or_default();
    let (title, title_source) = if let Some(custom) = meta.custom_title.clone() {
        (Some(custom), Some(TitleSource::Custom))
    } else if let Some(prompt) = meta.first_turn.clone().or_else(|| tally.first_prompt.clone()) {
        (Some(prompt), Some(TitleSource::Prompt))
    } else {
        (None, None)
    };
    let entry = ChatEntry {
        harness: AdapterKind::KimiCli,
        session_id,
        title,
        title_source,
        cwd: None,
        created_ms: meta.created_ms,
        updated_ms: stamp.mtime_ms,
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived: meta.archived,
        resume: Resume::ReadOnly,
    };
    Ok(FileRead { entry: Some(entry), state: FileState::folded(path, stamp, offset, tally) })
}

/// What `state.json`, `metadata.json` and the head of `wire.jsonl` say.
#[derive(Default)]
struct SessionMeta {
    custom_title: Option<String>,
    archived: bool,
    first_turn: Option<String>,
    created_ms: Option<i64>,
}

impl SessionMeta {
    fn read(dir: &Path) -> Self {
        let mut meta = Self::default();
        let small = |name: &str| read_json_bounded::<Value>(&dir.join(name), INDEX_MAX);
        if let Some(state) = small("state.json") {
            meta.custom_title = title_field(state.get("custom_title"));
            meta.archived = state.get("archived") == Some(&Value::Bool(true));
        }
        // Before v1.14 the title and archive flag lived in metadata.json.
        if let Some(legacy) = small("metadata.json") {
            if meta.custom_title.is_none() {
                meta.custom_title =
                    title_field(legacy.get("title")).filter(|title| title != "Untitled");
            }
            meta.archived |= legacy.get("archived") == Some(&Value::Bool(true));
        }
        read_wire_meta(&dir.join("wire.jsonl"), &mut meta);
        meta
    }
}

/// Streams complete JSON lines of the first `WINDOW` bytes of a wire log,
/// stopping as soon as both `created_ms` and `first_turn` are populated.
fn read_wire_meta(path: &Path, meta: &mut SessionMeta) {
    let Ok(file) = File::open(path) else { return };
    let mut bytes = Vec::new();
    if file.take(WINDOW).read_to_end(&mut bytes).is_err() {
        return;
    }
    let mut start = 0usize;
    for end in memchr::memchr_iter(b'\n', &bytes) {
        if let Some(line) = bytes.get(start..end)
            && !line.is_empty()
            && let Ok(record) = serde_json::from_slice::<WireLine<'_>>(line)
        {
            if meta.created_ms.is_none() {
                meta.created_ms = record.timestamp_ms;
            }
            if meta.first_turn.is_none()
                && let Some(message) = record.message
                && message.kind.as_deref() == Some("TurnBegin")
            {
                meta.first_turn = message.payload.and_then(|p| p.user_input);
            }
            if meta.created_ms.is_some() && meta.first_turn.is_some() {
                break;
            }
        }
        start = end.saturating_add(1);
    }
}

/// Folders from `kimi.json`: the bucket name is the md5 of the work dir.
pub(super) fn finish_cli(root: &Path, entries: &mut [ChatEntry]) {
    let Some(index) = read_json_bounded::<Value>(&root.join("kimi.json"), INDEX_MAX) else {
        return;
    };
    let mut buckets: HashMap<String, String> = HashMap::new();
    for work_dir in index.get("work_dirs").and_then(Value::as_array).into_iter().flatten() {
        let Some(path) = work_dir.get("path").and_then(Value::as_str).filter(|p| !p.is_empty())
        else {
            continue;
        };
        let digest = md5_hex(path.as_bytes());
        let bucket = match work_dir.get("kaos").and_then(Value::as_str) {
            Some(kaos) if kaos != "local" && !kaos.is_empty() => format!("{kaos}_{digest}"),
            _ => digest,
        };
        buckets.insert(bucket, path.to_owned());
    }
    let sessions = root.join("sessions");
    for entry in entries.iter_mut().filter(|entry| entry.cwd.is_none()) {
        let bucket = entry
            .source_path
            .strip_prefix(&sessions)
            .ok()
            .and_then(|rel| rel.iter().next())
            .and_then(|part| part.to_str());
        if let Some(path) = bucket.and_then(|bucket| buckets.get(bucket)) {
            entry.cwd = Some(path.clone());
        }
    }
}

pub(super) fn classify_cli(parts: &[&str]) -> PathRole {
    let name = parts.last().copied().unwrap_or_default();
    let in_sessions = parts.first() == Some(&"sessions");
    let session = in_sessions
        && match parts.len() {
            3 => name.ends_with(".jsonl"),
            4 => name == CONTEXT,
            _ => false,
        };
    let store = (parts.len() == 1 && name == "kimi.json")
        || (in_sessions
            && parts.len() == 4
            && matches!(name, "state.json" | "metadata.json" | "wire.jsonl"));
    role(session, store)
}

// --------------------------------------------------------------- Kimi Code

pub(super) fn list_code(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    let Ok(work_dirs) = fs::read_dir(root.join("sessions")) else { return Ok(out) };
    for work_dir in work_dirs.flatten() {
        if !work_dir.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        let Ok(sessions) = fs::read_dir(work_dir.path()) else { continue };
        for session in sessions.flatten() {
            let name = session.file_name();
            let is_session = name.to_str().is_some_and(|name| name.starts_with("session_"));
            let state = session.path().join("state.json");
            if is_session && state.is_file() {
                out.push(state);
            }
        }
    }
    Ok(out)
}

pub(super) fn read_code(path: &Path, stamp: FileStamp) -> io::Result<Option<ChatEntry>> {
    let Some(state) = read_whole_json(path)? else { return Ok(None) };
    let dir_name = path.parent().and_then(Path::file_name).and_then(|name| name.to_str());
    let Some(session_id) = state
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .or(dir_name)
        .map(str::to_owned)
    else {
        return Ok(None);
    };
    let custom = state.get("titleKind").and_then(Value::as_str) == Some("custom")
        || state.get("isCustomTitle") == Some(&Value::Bool(true));
    let kind = state.get("titleKind").and_then(Value::as_str);
    let title_source = if custom {
        TitleSource::Custom
    } else if kind == Some("replaceable") {
        TitleSource::Prompt
    } else {
        TitleSource::Ai
    };
    let (title, title_source) = match title_field(state.get("title")) {
        Some(title) => (Some(title), Some(title_source)),
        None => match state.get("lastPrompt").and_then(Value::as_str).and_then(title_line) {
            Some(prompt) => (Some(prompt), Some(TitleSource::Prompt)),
            None => (None, None),
        },
    };
    let millis = |key: &str| state.get(key).and_then(Value::as_i64);
    Ok(Some(ChatEntry {
        harness: AdapterKind::KimiCode,
        session_id,
        title,
        title_source,
        cwd: state
            .get("cwd")
            .and_then(Value::as_str)
            .filter(|cwd| !cwd.is_empty())
            .map(str::to_owned),
        created_ms: millis("createdAt"),
        updated_ms: millis("updatedAt").unwrap_or(stamp.mtime_ms),
        message_count: None,
        source_path: path.to_path_buf(),
        originator: None,
        archived: state.get("archived") == Some(&Value::Bool(true)),
        resume: Resume::ReadOnly,
    }))
}

/// `session_index.jsonl`: folders for sessions whose state has none, and
/// tombstones (`deleted: true`, last line per id wins) drop a session.
pub(super) fn finish_code(root: &Path, entries: &mut Vec<ChatEntry>) {
    let path = root.join("session_index.jsonl");
    if !fs::metadata(&path).is_ok_and(|meta| meta.len() <= INDEX_MAX) {
        return;
    }
    // id -> Some(work dir) or None when deleted.
    let mut index: HashMap<String, Option<String>> = HashMap::new();
    let folded = fold_lines(&path, 0, |line| {
        let Ok(record) = serde_json::from_slice::<CodeIndexLine<'_>>(line) else { return };
        let Some(id) = record.session_id else { return };
        if record.deleted {
            index.insert(id.into_owned(), None);
        } else {
            let work_dir = record.work_dir.map(Cow::into_owned).unwrap_or_default();
            index.insert(id.into_owned(), Some(work_dir));
        }
    });
    if folded.is_err() {
        return;
    }
    entries.retain(|entry| !matches!(index_lookup(&index, entry), Some(None)));
    for entry in entries.iter_mut() {
        if entry.cwd.is_none()
            && let Some(Some(work_dir)) = index_lookup(&index, entry)
            && !work_dir.is_empty()
        {
            entry.cwd = Some(work_dir.clone());
        }
    }
}

/// The index line of a session: by id, else by its session dir name.
fn index_lookup<'a>(
    index: &'a HashMap<String, Option<String>>,
    entry: &ChatEntry,
) -> Option<&'a Option<String>> {
    index.get(&entry.session_id).or_else(|| {
        let dir = entry.source_path.parent()?.file_name()?.to_str()?;
        index.get(dir)
    })
}

pub(super) fn classify_code(parts: &[&str]) -> PathRole {
    let name = parts.last().copied().unwrap_or_default();
    let session = parts.len() == 4 && parts.first() == Some(&"sessions") && name == "state.json";
    let store = parts.len() == 1 && name == "session_index.jsonl";
    role(session, store)
}

// --------------------------------------------------------------------- MD5

const MD5_S: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9,
    14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15,
    21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

const MD5_K: [u32; 64] = [
    0xd76a_a478,
    0xe8c7_b756,
    0x2420_70db,
    0xc1bd_ceee,
    0xf57c_0faf,
    0x4787_c62a,
    0xa830_4613,
    0xfd46_9501,
    0x6980_98d8,
    0x8b44_f7af,
    0xffff_5bb1,
    0x895c_d7be,
    0x6b90_1122,
    0xfd98_7193,
    0xa679_438e,
    0x49b4_0821,
    0xf61e_2562,
    0xc040_b340,
    0x265e_5a51,
    0xe9b6_c7aa,
    0xd62f_105d,
    0x0244_1453,
    0xd8a1_e681,
    0xe7d3_fbc8,
    0x21e1_cde6,
    0xc337_07d6,
    0xf4d5_0d87,
    0x455a_14ed,
    0xa9e3_e905,
    0xfcef_a3f8,
    0x676f_02d9,
    0x8d2a_4c8a,
    0xfffa_3942,
    0x8771_f681,
    0x6d9d_6122,
    0xfde5_380c,
    0xa4be_ea44,
    0x4bde_cfa9,
    0xf6bb_4b60,
    0xbebf_bc70,
    0x289b_7ec6,
    0xeaa1_27fa,
    0xd4ef_3085,
    0x0488_1d05,
    0xd9d4_d039,
    0xe6db_99e5,
    0x1fa2_7cf8,
    0xc4ac_5665,
    0xf429_2244,
    0x432a_ff97,
    0xab94_23a7,
    0xfc93_a039,
    0x655b_59c3,
    0x8f0c_cc92,
    0xffef_f47d,
    0x8584_5dd1,
    0x6fa8_7e4f,
    0xfe2c_e6e0,
    0xa301_4314,
    0x4e08_11a1,
    0xf753_7e82,
    0xbd3a_f235,
    0x2ad7_d2bb,
    0xeb86_d391,
];

/// MD5 (RFC 1321) as lowercase hex: kimi-cli names session buckets by it.
fn md5_hex(input: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut state: [u32; 4] = [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476];
    let padded_len = input.len().saturating_add(72) & !63;
    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut stack_buf = [0u8; 128];
    let mut heap_buf;
    let message: &[u8] = if padded_len <= stack_buf.len() {
        if let Some(dst) = stack_buf.get_mut(..input.len()) {
            dst.copy_from_slice(input);
        }
        if let Some(marker) = stack_buf.get_mut(input.len()) {
            *marker = 0x80;
        }
        if let Some(len_dst) = stack_buf.get_mut(padded_len.saturating_sub(8)..padded_len) {
            len_dst.copy_from_slice(&bit_len.to_le_bytes());
        }
        stack_buf.get(..padded_len).unwrap_or_default()
    } else {
        heap_buf = Vec::with_capacity(padded_len);
        heap_buf.extend_from_slice(input);
        heap_buf.push(0x80);
        heap_buf.resize(padded_len.saturating_sub(8), 0);
        heap_buf.extend_from_slice(&bit_len.to_le_bytes());
        &heap_buf
    };
    for chunk in message.as_chunks::<64>().0 {
        let mut words = [0u32; 16];
        for (dst, &word) in words.iter_mut().zip(chunk.as_chunks::<4>().0) {
            *dst = u32::from_le_bytes(word);
        }
        let [mut a, mut b, mut c, mut d] = state;
        for (i, (&shift, &constant)) in MD5_S.iter().zip(MD5_K.iter()).enumerate() {
            let (f, g) = match i / 16 {
                0 => ((b & c) | (!b & d), i),
                1 => ((d & b) | (!d & c), i.wrapping_mul(5).wrapping_add(1) & 15),
                2 => (b ^ c ^ d, i.wrapping_mul(3).wrapping_add(5) & 15),
                _ => (c ^ (b | !d), i.wrapping_mul(7) & 15),
            };
            let word = words.get(g).copied().unwrap_or(0);
            let rotated =
                a.wrapping_add(f).wrapping_add(constant).wrapping_add(word).rotate_left(shift);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(rotated);
        }
        let [s0, s1, s2, s3] = state;
        state = [s0.wrapping_add(a), s1.wrapping_add(b), s2.wrapping_add(c), s3.wrapping_add(d)];
    }
    let mut out = [0u8; 32];
    for (pair, byte) in out.chunks_exact_mut(2).zip(state.iter().flat_map(|w| w.to_le_bytes())) {
        if let [hi_slot, lo_slot] = pair
            && let (Some(&hi), Some(&lo)) =
                (HEX.get(usize::from(byte >> 4)), HEX.get(usize::from(byte & 0x0f)))
        {
            *hi_slot = hi;
            *lo_slot = lo;
        }
    }
    String::from_utf8(out.to_vec()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn md5_hex_matches_rfc1321_vectors() {
        assert_eq!(md5_hex(b""), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(md5_hex(b"abc"), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(md5_hex(b"/Users/alice/project"), "c125843da4a52aadef56ea4fbfada956");
    }

    #[test]
    fn zero_dom_wire_and_index_records_decode() -> Result<(), serde_json::Error> {
        let wire: WireLine<'_> = serde_json::from_slice(
            br#"{"timestamp":1760000000.5,"message":{"type":"TurnBegin","payload":{"user_input":"hello kimi","extra":[1,2,3]}}}"#,
        )?;
        assert_eq!(wire.timestamp_ms, Some(1_760_000_000_500));
        assert_eq!(wire.message.as_ref().and_then(|m| m.kind.as_deref()), Some("TurnBegin"));
        assert_eq!(
            wire.message.and_then(|m| m.payload).and_then(|p| p.user_input).as_deref(),
            Some("hello kimi")
        );

        let idx: CodeIndexLine<'_> = serde_json::from_slice(
            br#"{"sessionId":"s1","deleted":false,"workDir":"/work/repo"}"#,
        )?;
        assert_eq!(idx.session_id.as_deref(), Some("s1"));
        assert!(!idx.deleted);
        assert_eq!(idx.work_dir.as_deref(), Some("/work/repo"));
        Ok(())
    }
}
