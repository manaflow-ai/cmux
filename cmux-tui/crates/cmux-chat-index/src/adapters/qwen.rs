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
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::{PathRole, argv, file_stem, role, whole};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{
    OptCowStr, OptObj, OptStr, PromptField, ScanFlow, ignore_json_variants, unescaped_str,
    visit_top_level,
};
use crate::lines::OpenedSession;
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::{prompt_str, title_line};
use crate::time::parse_rfc3339_ms;

const ARCHIVE: &str = "archive";

static USER_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"user""#));
static ASSISTANT_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"assistant""#));

macro_rules! json_field_enum {
    ($vis:vis enum $name:ident { $($variant:ident => $lit:literal),+ $(,)? }) => {
        $vis enum $name {
            $($variant,)+
            Other,
        }
        impl<'de> de::Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                struct V;
                impl Visitor<'_> for V {
                    type Value = $name;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("a JSON object key")
                    }
                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            $($lit => $name::$variant,)+
                            _ => $name::Other,
                        })
                    }
                }
                d.deserialize_identifier(V)
            }
        }
    };
}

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

json_field_enum!(enum FirstField {
    SessionId => "sessionId",
    Cwd => "cwd",
    Timestamp => "timestamp",
});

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
                while let Some(key) = map.next_key::<FirstField>()? {
                    match key {
                        FirstField::SessionId => out.session_id = map.next_value::<OptStr>()?.0,
                        FirstField::Cwd => out.cwd = map.next_value::<OptStr>()?.0,
                        FirstField::Timestamp => out.timestamp = map.next_value::<OptStr>()?.0,
                        FirstField::Other => {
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
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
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
struct QwenCountLine<'a> {
    kind: Option<Cow<'a, str>>,
    has_non_null_subtype: bool,
}

json_field_enum!(enum CountField {
    Type => "type",
    Subtype => "subtype",
});

impl<'de> de::Deserialize<'de> for QwenCountLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = QwenCountLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenCountLine::default();
                while let Some(key) = map.next_key::<CountField>()? {
                    match key {
                        CountField::Type => out.kind = map.next_value::<OptCowStr<'de>>()?.0,
                        CountField::Subtype => {
                            out.has_non_null_subtype = map.next_value::<NonNullPresence>()?.0;
                        }
                        CountField::Other => {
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
struct QwenDisplayPayload {
    display_text: Option<String>,
}

json_field_enum!(enum DisplayField {
    DisplayText => "displayText",
});

impl<'de> de::Deserialize<'de> for QwenDisplayPayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = QwenDisplayPayload;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen systemPayload")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenDisplayPayload::default();
                while let Some(key) = map.next_key::<DisplayField>()? {
                    match key {
                        DisplayField::DisplayText => {
                            out.display_text = map.next_value::<PromptField>()?.0;
                        }
                        DisplayField::Other => {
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
struct QwenTextPart(Option<String>);

json_field_enum!(enum TextPartField {
    Text => "text",
});

impl<'de> de::Deserialize<'de> for QwenTextPart {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = QwenTextPart;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen message part")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut text = None;
                while let Some(key) = map.next_key::<TextPartField>()? {
                    match key {
                        TextPartField::Text => text = map.next_value::<OptStr>()?.0,
                        TextPartField::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(QwenTextPart(text))
            }
            ignore_json_variants!(non_map => QwenTextPart(None));
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct QwenPartsPrompt(Option<String>);

impl<'de> de::Deserialize<'de> for QwenPartsPrompt {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = QwenPartsPrompt;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen parts array")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut found = None;
                while let Some(part) = seq.next_element::<QwenTextPart>()? {
                    if found.is_none()
                        && let Some(text) = part.0
                        && !text.trim().is_empty()
                    {
                        found = Some(prompt_str(&text));
                    }
                }
                Ok(QwenPartsPrompt(found.flatten()))
            }
            ignore_json_variants!(non_seq => QwenPartsPrompt(None));
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
struct QwenMessageParts {
    parts_prompt: Option<String>,
}

json_field_enum!(enum MessagePartsField {
    Parts => "parts",
});

impl<'de> de::Deserialize<'de> for QwenMessageParts {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = QwenMessageParts;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen message")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenMessageParts::default();
                while let Some(key) = map.next_key::<MessagePartsField>()? {
                    match key {
                        MessagePartsField::Parts => {
                            out.parts_prompt = map.next_value::<QwenPartsPrompt>()?.0;
                        }
                        MessagePartsField::Other => {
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
struct QwenPromptLine<'a> {
    kind: Option<Cow<'a, str>>,
    has_non_null_subtype: bool,
    display_text: Option<String>,
    parts_prompt: Option<String>,
}

json_field_enum!(enum PromptLineField {
    Type => "type",
    Subtype => "subtype",
    SystemPayload => "systemPayload",
    Message => "message",
});

impl<'de> de::Deserialize<'de> for QwenPromptLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = QwenPromptLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen prompt record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenPromptLine::default();
                while let Some(key) = map.next_key::<PromptLineField>()? {
                    match key {
                        PromptLineField::Type => out.kind = map.next_value::<OptCowStr<'de>>()?.0,
                        PromptLineField::Subtype => {
                            out.has_non_null_subtype = map.next_value::<NonNullPresence>()?.0;
                        }
                        PromptLineField::SystemPayload => {
                            out.display_text = map
                                .next_value::<OptObj<QwenDisplayPayload>>()?
                                .0
                                .and_then(|p| p.display_text);
                        }
                        PromptLineField::Message => {
                            out.parts_prompt = map
                                .next_value::<OptObj<QwenMessageParts>>()?
                                .0
                                .and_then(|m| m.parts_prompt);
                        }
                        PromptLineField::Other => {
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
struct QwenCustomTitlePayload {
    custom_title: Option<String>,
    title_source: Option<String>,
}

json_field_enum!(enum CustomTitlePayloadField {
    CustomTitle => "customTitle",
    TitleSource => "titleSource",
});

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
                while let Some(key) = map.next_key::<CustomTitlePayloadField>()? {
                    match key {
                        CustomTitlePayloadField::CustomTitle => {
                            out.custom_title = map.next_value::<OptStr>()?.0;
                        }
                        CustomTitlePayloadField::TitleSource => {
                            out.title_source = map.next_value::<OptStr>()?.0;
                        }
                        CustomTitlePayloadField::Other => {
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
struct QwenCustomTitleLine<'a> {
    kind: Option<Cow<'a, str>>,
    subtype: Option<Cow<'a, str>>,
    system_payload: Option<QwenCustomTitlePayload>,
}

json_field_enum!(enum CustomTitleLineField {
    Type => "type",
    Subtype => "subtype",
    SystemPayload => "systemPayload",
});

impl<'de> de::Deserialize<'de> for QwenCustomTitleLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = QwenCustomTitleLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("qwen custom_title line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = QwenCustomTitleLine::default();
                while let Some(key) = map.next_key::<CustomTitleLineField>()? {
                    match key {
                        CustomTitleLineField::Type => {
                            out.kind = map.next_value::<OptCowStr<'de>>()?.0;
                        }
                        CustomTitleLineField::Subtype => {
                            out.subtype = map.next_value::<OptCowStr<'de>>()?.0;
                        }
                        CustomTitleLineField::SystemPayload => {
                            out.system_payload =
                                map.next_value::<OptObj<QwenCustomTitlePayload>>()?.0;
                        }
                        CustomTitleLineField::Other => {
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
            let Ok(record) = serde_json::from_slice::<QwenPromptLine<'_>>(line) else { return };
            if record.has_non_null_subtype {
                return;
            }
            match record.kind.as_deref() {
                Some("user") => {
                    tally.messages = tally.messages.saturating_add(1);
                    tally.first_prompt = record.display_text.or(record.parts_prompt);
                }
                Some("assistant") => tally.messages = tally.messages.saturating_add(1),
                _ => {}
            }
            return;
        }
        let Ok(record) = serde_json::from_slice::<QwenCountLine<'_>>(line) else { return };
        if record.has_non_null_subtype {
            return;
        }
        if matches!(record.kind.as_deref(), Some("user" | "assistant")) {
            tally.messages = tally.messages.saturating_add(1);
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
        if let Ok(record) = serde_json::from_slice::<QwenCustomTitleLine<'_>>(line)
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
