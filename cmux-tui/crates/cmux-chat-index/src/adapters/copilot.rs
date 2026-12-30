//! GitHub Copilot CLI, every layout under the Copilot home (`~/.copilot`):
//!
//! - v1 (to 0.0.341): `history-session-state/session_<id>_<startMs>.json`,
//!   one JSON object `{sessionId, startTime, chatMessages[], ...}`.
//! - v2 (0.0.342): flat `session-state/<id>.jsonl` event logs.
//! - v3 (0.0.378+): `session-state/<id>/events.jsonl` plus `workspace.yaml`
//!   (`name`, `summary`, `cwd`, `created_at`, `updated_at`, `user_named`).
//!
//! Event lines are `{id, timestamp, parentId, type, data}`; `session.start`
//! carries the id, start time and `context.cwd`.

use std::borrow::Cow;
use std::fmt;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use memchr::memmem;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::Value;

use super::{PathRole, argv, file_stem, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{OptCowStr, OptObj, OptStr, PromptField};
use crate::lines::{OpenedSession, read_whole_json};
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::{prompt_text, title_line};
use crate::time::parse_rfc3339_ms;

const HISTORY: &str = "history-session-state";
const STATE: &str = "session-state";
const EVENTS: &str = "events.jsonl";
const WORKSPACE: &str = "workspace.yaml";
/// Upper bound for `workspace.yaml`.
const WORKSPACE_MAX: u64 = 64 * 1024;

#[derive(Default)]
struct CopilotStartContext {
    cwd: Option<String>,
}

impl<'de> de::Deserialize<'de> for CopilotStartContext {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Cwd,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("context key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(if v == "cwd" { Field::Cwd } else { Field::Other })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CopilotStartContext;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot start context")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CopilotStartContext::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Cwd => out.cwd = map.next_value::<OptStr>()?.0,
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
struct CopilotStartData {
    session_id: Option<String>,
    start_time: Option<String>,
    context: Option<CopilotStartContext>,
}

impl<'de> de::Deserialize<'de> for CopilotStartData {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            SessionId,
            StartTime,
            Context,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("start data key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "sessionId" => Field::SessionId,
                            "startTime" => Field::StartTime,
                            "context" => Field::Context,
                            _ => Field::Other,
                        })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CopilotStartData;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot start data")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CopilotStartData::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::SessionId => out.session_id = map.next_value::<OptStr>()?.0,
                        Field::StartTime => out.start_time = map.next_value::<OptStr>()?.0,
                        Field::Context => {
                            out.context = map.next_value::<OptObj<CopilotStartContext>>()?.0;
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
struct CopilotStartLine<'a> {
    kind: Option<Cow<'a, str>>,
    timestamp: Option<Cow<'a, str>>,
    data: Option<CopilotStartData>,
}

impl<'de> de::Deserialize<'de> for CopilotStartLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Type,
            Timestamp,
            Data,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("event key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "type" => Field::Type,
                            "timestamp" => Field::Timestamp,
                            "data" => Field::Data,
                            _ => Field::Other,
                        })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CopilotStartLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot start event")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CopilotStartLine::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Type => out.kind = map.next_value::<OptCowStr<'de>>()?.0,
                        Field::Timestamp => out.timestamp = map.next_value::<OptCowStr<'de>>()?.0,
                        Field::Data => {
                            out.data = map.next_value::<OptObj<CopilotStartData>>()?.0;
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
struct CopilotDataContent {
    content: Option<String>,
}

impl<'de> de::Deserialize<'de> for CopilotDataContent {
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
                        f.write_str("user data key")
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
            type Value = CopilotDataContent;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot user data")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CopilotDataContent::default();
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
struct CopilotDataTitle {
    title: Option<String>,
}

impl<'de> de::Deserialize<'de> for CopilotDataTitle {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Title,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("title data key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(if v == "title" { Field::Title } else { Field::Other })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CopilotDataTitle;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot title data")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CopilotDataTitle::default();
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Title => {
                            out.title = map
                                .next_value::<OptCowStr<'de>>()?
                                .0
                                .as_deref()
                                .and_then(title_line);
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

struct CopilotEventData<T>(Option<T>);

impl<T> Default for CopilotEventData<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<'de, T: de::Deserialize<'de>> de::Deserialize<'de> for CopilotEventData<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            Data,
            Other,
        }
        impl<'de> de::Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("event key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(if v == "data" { Field::Data } else { Field::Other })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
        struct V<T>(std::marker::PhantomData<T>);
        impl<'de, T: de::Deserialize<'de>> Visitor<'de> for V<T> {
            type Value = CopilotEventData<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("copilot event")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut data = None;
                while let Some(key) = map.next_key::<Field>()? {
                    match key {
                        Field::Data => data = map.next_value::<OptObj<T>>()?.0,
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(CopilotEventData(data))
            }
        }
        deserializer.deserialize_map(V(std::marker::PhantomData))
    }
}

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    if let Ok(children) = fs::read_dir(root.join(HISTORY)) {
        for child in children.flatten() {
            let name = child.file_name();
            if child.file_type().is_ok_and(|kind| kind.is_file())
                && name.to_str().is_some_and(is_history_name)
            {
                out.push(child.path());
            }
        }
    }
    if let Ok(children) = fs::read_dir(root.join(STATE)) {
        for child in children.flatten() {
            let Ok(kind) = child.file_type() else { continue };
            let name = child.file_name();
            if kind.is_file() && name.to_str().is_some_and(|name| name.ends_with(".jsonl")) {
                out.push(child.path());
            } else if kind.is_dir() {
                let events = child.path().join(EVENTS);
                if events.is_file() {
                    out.push(events);
                }
            }
        }
    }
    Ok(out)
}

fn is_history_name(name: &str) -> bool {
    name.starts_with("session_") && name.ends_with(".json")
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    match parts {
        [HISTORY, name] => role(is_history_name(name), false),
        [STATE, name] => role(name.ends_with(".jsonl"), false),
        [STATE, _, EVENTS] => PathRole::Session,
        [STATE, _, WORKSPACE] => PathRole::Store,
        _ => PathRole::Ignore,
    }
}

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    let whole = FileState { stamp, offset: stamp.size, ..FileState::default() };
    if path.extension().is_some_and(|ext| ext == "json") {
        return Ok(FileRead { entry: read_history(path, stamp)?, state: whole });
    }
    let v3 = path.file_name().is_some_and(|name| name == EVENTS);
    let file_id = if v3 {
        path.parent().and_then(Path::file_name).and_then(|name| name.to_str()).map(str::to_owned)
    } else {
        file_stem(path)
    };
    static USER_FINDER: std::sync::LazyLock<memmem::Finder<'static>> =
        std::sync::LazyLock::new(|| memmem::Finder::new(br#""type":"user.message""#));
    static ASSISTANT_FINDER: std::sync::LazyLock<memmem::Finder<'static>> =
        std::sync::LazyLock::new(|| memmem::Finder::new(br#""type":"assistant.message""#));
    static TITLE_FINDER: std::sync::LazyLock<memmem::Finder<'static>> =
        std::sync::LazyLock::new(|| memmem::Finder::new(br#""type":"session.title_changed""#));

    let mut session = OpenedSession::open_prefix(path, prev.is_some())?;
    let first_bytes = session.first_line_bytes()?;
    let start = serde_json::from_slice::<CopilotStartLine<'_>>(&first_bytes)
        .ok()
        .filter(|record| record.kind.as_deref() == Some("session.start"));
    let start_data = start.as_ref().and_then(|record| record.data.as_ref());
    let session_id = start_data
        .and_then(|d| d.session_id.as_deref())
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .or(file_id);
    let created_ms = start_data
        .and_then(|d| d.start_time.as_deref())
        .filter(|text| !text.is_empty())
        .and_then(parse_rfc3339_ms)
        .or_else(|| {
            start.as_ref().and_then(|record| record.timestamp.as_deref()).and_then(parse_rfc3339_ms)
        });
    let start_cwd = start_data
        .and_then(|d| d.context.as_ref())
        .and_then(|ctx| ctx.cwd.as_deref())
        .filter(|text| !text.is_empty())
        .map(str::to_owned);
    let workspace = if v3 {
        path.parent().map(|dir| Workspace::read(&dir.join(WORKSPACE))).unwrap_or_default()
    } else {
        Workspace::default()
    };

    let (from, mut tally) = session.resume_point(prev, &stamp);
    let offset = session.fold_from(from, |line| {
        if USER_FINDER.find(line).is_some() {
            tally.messages = tally.messages.saturating_add(1);
            if tally.first_prompt.is_none()
                && let Ok(record) =
                    serde_json::from_slice::<CopilotEventData<CopilotDataContent>>(line)
            {
                tally.first_prompt = record.0.and_then(|d| d.content);
            }
        } else if ASSISTANT_FINDER.find(line).is_some() {
            tally.messages = tally.messages.saturating_add(1);
        } else if TITLE_FINDER.find(line).is_some()
            && let Ok(record) = serde_json::from_slice::<CopilotEventData<CopilotDataTitle>>(line)
            && let Some(title) = record.0.and_then(|d| d.title)
        {
            tally.name = Some(title);
        }
    })?;

    let (title, title_source) = if let Some(name) = &tally.name {
        (Some(name.clone()), Some(TitleSource::Ai))
    } else if let Some(name) = &workspace.name {
        let source = if workspace.user_named { TitleSource::Custom } else { TitleSource::Ai };
        (Some(name.clone()), Some(source))
    } else if let Some(summary) = &workspace.summary {
        (Some(summary.clone()), Some(TitleSource::Ai))
    } else if let Some(prompt) = &tally.first_prompt {
        (Some(prompt.clone()), Some(TitleSource::Prompt))
    } else {
        (None, None)
    };
    let entry = session_id.map(|session_id| ChatEntry {
        harness: AdapterKind::CopilotCli,
        title,
        title_source,
        cwd: start_cwd.or_else(|| workspace.cwd.clone()),
        created_ms: created_ms.or(workspace.created_ms),
        updated_ms: stamp.mtime_ms.max(workspace.updated_ms.unwrap_or(0)),
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived: false,
        resume: Resume::Argv {
            argv: argv(&["copilot", "--resume", &session_id]),
            cwd_needed: true,
        },
        session_id,
    });
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry, state })
}

/// A time that may be an ISO string or epoch milliseconds.
fn time_ms(value: Option<&Value>) -> Option<i64> {
    match value? {
        Value::String(text) => parse_rfc3339_ms(text),
        Value::Number(number) => number.as_i64(),
        _ => None,
    }
}

/// v1: `session_<id>_<startMs>.json`, one object rewritten whole.
fn read_history(path: &Path, stamp: FileStamp) -> io::Result<Option<ChatEntry>> {
    let Some(file) = read_whole_json(path)? else { return Ok(None) };
    let name_id = path
        .file_stem()
        .and_then(|stem| stem.to_str())
        .and_then(|stem| stem.strip_prefix("session_"))
        .and_then(|rest| rest.rsplit_once('_'))
        .map(|(id, _)| id.to_owned())
        .filter(|id| !id.is_empty());
    let Some(session_id) = file
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .map(str::to_owned)
        .or(name_id)
    else {
        return Ok(None);
    };
    let messages = file.get("chatMessages").and_then(Value::as_array);
    let turns = messages.into_iter().flatten().filter(|message| {
        matches!(message.get("role").and_then(Value::as_str), Some("user" | "assistant"))
    });
    let mut count = 0u64;
    let mut first_prompt = None;
    for message in turns {
        count = count.saturating_add(1);
        if first_prompt.is_none() && message.get("role").and_then(Value::as_str) == Some("user") {
            first_prompt = message.get("content").and_then(prompt_text);
        }
    }
    Ok(Some(ChatEntry {
        harness: AdapterKind::CopilotCli,
        title_source: first_prompt.as_ref().map(|_| TitleSource::Prompt),
        title: first_prompt,
        cwd: None,
        created_ms: time_ms(file.get("startTime")),
        updated_ms: stamp.mtime_ms,
        message_count: Some(count),
        source_path: path.to_path_buf(),
        originator: None,
        archived: false,
        resume: Resume::Argv {
            argv: argv(&["copilot", "--resume", &session_id]),
            cwd_needed: true,
        },
        session_id,
    }))
}

/// The top-level scalars of `workspace.yaml` the index needs.
#[derive(Default)]
struct Workspace {
    name: Option<String>,
    summary: Option<String>,
    cwd: Option<String>,
    created_ms: Option<i64>,
    updated_ms: Option<i64>,
    user_named: bool,
}

impl Workspace {
    fn read(path: &Path) -> Self {
        let mut out = Self::default();
        let Ok(file) = File::open(path) else { return out };
        let mut bytes = Vec::new();
        if file.take(WORKSPACE_MAX).read_to_end(&mut bytes).is_err() {
            return out;
        }
        let text = String::from_utf8_lossy(&bytes);
        for line in text.lines() {
            // Only top-level keys: nested maps and lists are indented.
            if line.starts_with([' ', '\t', '-', '#']) {
                continue;
            }
            let Some((key, value)) = line.split_once(':') else { continue };
            let Some(value) = yaml_scalar(value) else { continue };
            match key.trim() {
                "name" => out.name = title_line(&value),
                "summary" => out.summary = title_line(&value),
                "cwd" => out.cwd = Some(value).filter(|cwd| !cwd.is_empty()),
                "created_at" => out.created_ms = parse_rfc3339_ms(&value),
                "updated_at" => out.updated_ms = parse_rfc3339_ms(&value),
                "user_named" => out.user_named = value == "true",
                _ => {}
            }
        }
        out
    }
}

/// A plain, single-quoted or double-quoted YAML scalar on one line. None
/// for an empty value, a block indicator or a flow collection.
fn yaml_scalar(raw: &str) -> Option<String> {
    let raw = raw.trim();
    if raw.is_empty() || raw.starts_with(['|', '>', '[', '{', '&', '*', '!']) {
        return None;
    }
    if let Some(body) = raw.strip_prefix('"') {
        let mut out = String::new();
        let mut chars = body.chars();
        while let Some(ch) = chars.next() {
            match ch {
                '"' => return Some(out),
                '\\' => match chars.next()? {
                    'n' => out.push('\n'),
                    't' => out.push('\t'),
                    other => out.push(other),
                },
                other => out.push(other),
            }
        }
        return None;
    }
    if let Some(body) = raw.strip_prefix('\'') {
        let end = body.rfind('\'')?;
        return Some(body.get(..end)?.replace("''", "'"));
    }
    // A plain scalar ends before ` #` (a comment).
    let plain = raw.split(" #").next().unwrap_or(raw).trim_end();
    Some(plain.to_owned()).filter(|value| value != "null" && value != "~")
}
