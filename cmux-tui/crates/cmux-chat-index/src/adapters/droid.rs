//! Factory Droid: `<root>/<encoded cwd>/<uuid>.jsonl` (and a legacy flat
//! `<root>/<id>.jsonl`). Line 1 is `session_start` with the id, title and
//! folder; a rename rewrites it in place. Messages are
//! `{type:"message", timestamp, message:{role, content}}`. A session started
//! by another one (`callingSessionId`) is a subagent run, not a chat.

use std::borrow::Cow;
use std::fmt;
use std::fs;
use std::io;
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use memchr::memmem;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};

use super::{PathRole, argv, file_stem, files_one_level_down, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{IsTrue, OptCowStr, OptObj, OptStr, PromptField, ScanFlow, visit_top_level};
use crate::lines::OpenedSession;
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::title_line;
use crate::time::parse_rfc3339_ms;

static MESSAGE_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"message""#));

fn is_session_name(name: &str) -> bool {
    name.ends_with(".jsonl")
}

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = files_one_level_down(root, is_session_name)?;
    for child in fs::read_dir(root)?.flatten() {
        let name = child.file_name();
        if child.file_type().is_ok_and(|kind| kind.is_file())
            && name.to_str().is_some_and(is_session_name)
        {
            out.push(child.path());
        }
    }
    Ok(out)
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    let session = matches!(parts, [name] | [_, name] if is_session_name(name));
    role(session, false)
}

#[derive(Default)]
struct DroidHeader {
    kind: Option<String>,
    calling_session_id: Option<String>,
    manual: bool,
    title: Option<String>,
    id: Option<String>,
    cwd: Option<String>,
}

impl<'de> de::Deserialize<'de> for DroidHeader {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct HeaderVisitor;
        impl<'de> Visitor<'de> for HeaderVisitor {
            type Value = DroidHeader;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("droid session_start header")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = DroidHeader::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "callingSessionId" => {
                            out.calling_session_id = map.next_value::<OptStr>()?.0;
                        }
                        "isSessionTitleManuallySet" => out.manual = map.next_value::<IsTrue>()?.0,
                        "title" => out.title = map.next_value::<OptStr>()?.0,
                        "id" => out.id = map.next_value::<OptStr>()?.0,
                        "cwd" => out.cwd = map.next_value::<OptStr>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(HeaderVisitor)
    }
}

#[derive(Default)]
struct DroidInnerMessage {
    role: Option<String>,
    content: PromptField,
}

impl<'de> de::Deserialize<'de> for DroidInnerMessage {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MsgVisitor;
        impl<'de> Visitor<'de> for MsgVisitor {
            type Value = DroidInnerMessage;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("droid inner message")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = DroidInnerMessage::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "role" => out.role = map.next_value::<OptStr>()?.0,
                        "content" => out.content = map.next_value::<PromptField>()?,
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
struct DroidMessageLine {
    message: Option<DroidInnerMessage>,
}

impl<'de> de::Deserialize<'de> for DroidMessageLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = DroidMessageLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("droid message line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut message = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "message" {
                        message = map.next_value::<OptObj<DroidInnerMessage>>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(DroidMessageLine { message })
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

#[derive(Default)]
struct TimestampOnly<'a> {
    timestamp: Option<Cow<'a, str>>,
}

impl<'de> de::Deserialize<'de> for TimestampOnly<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct TsVisitor;
        impl<'de> Visitor<'de> for TsVisitor {
            type Value = TimestampOnly<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("timestamp record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut timestamp = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "timestamp" {
                        timestamp = map.next_value::<OptCowStr<'de>>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(TimestampOnly { timestamp })
            }
        }
        deserializer.deserialize_map(TsVisitor)
    }
}

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    let skip = || FileRead {
        entry: None,
        state: FileState { stamp, offset: stamp.size, ..FileState::default() },
    };
    let mut session = OpenedSession::open_head_tail(path)?;
    let header: Option<DroidHeader> = {
        let first = session.first_line_bytes()?;
        serde_json::from_slice(&first).ok()
    };
    let Some(header) = header.filter(|record| record.kind.as_deref() == Some("session_start"))
    else {
        return Ok(skip());
    };
    if header.calling_session_id.as_deref().is_some_and(|id| !id.is_empty()) {
        return Ok(skip());
    }
    let (from, mut tally) = session.resume_point(prev, &stamp);
    let offset = session.fold_from(from, |line| {
        if MESSAGE_FINDER.find(line).is_none() {
            return;
        }
        tally.messages = tally.messages.saturating_add(1);
        if tally.first_prompt.is_none()
            && let Ok(record) = serde_json::from_slice::<DroidMessageLine>(line)
            && let Some(msg) = record.message
            && msg.role.as_deref() == Some("user")
        {
            tally.first_prompt = msg.content.0;
        }
    })?;
    let mut created_ms = None;
    let mut seen_first_valid = false;
    session.for_each_head_line(|line| {
        if !seen_first_valid {
            // Skip line 0 (session_start), matching `window.head.iter().skip(1)`.
            if serde_json::from_slice::<IgnoredAny>(line).is_ok() {
                seen_first_valid = true;
            }
            return ControlFlow::Continue(());
        }
        let fast = visit_top_level(line, |key, _| {
            if key == b"timestamp" { ScanFlow::Fallback } else { ScanFlow::Continue }
        });
        if fast == ScanFlow::Continue {
            return ControlFlow::Continue(());
        }
        if let Ok(ts) = serde_json::from_slice::<TimestampOnly<'_>>(line)
            && let Some(ms) = ts.timestamp.as_deref().and_then(parse_rfc3339_ms)
        {
            created_ms = Some(ms);
            return ControlFlow::Break(());
        }
        ControlFlow::Continue(())
    });
    let (title, title_source) =
        match (header.title.as_deref().and_then(title_line), &tally.first_prompt) {
            (Some(title), _) => (
                Some(title),
                Some(if header.manual { TitleSource::Custom } else { TitleSource::Ai }),
            ),
            (None, Some(prompt)) => (Some(prompt.clone()), Some(TitleSource::Prompt)),
            (None, None) => (None, None),
        };
    let session_id = header.id.filter(|id| !id.is_empty()).or_else(|| file_stem(path));
    let entry = session_id.map(|session_id| ChatEntry {
        harness: AdapterKind::Droid,
        title,
        title_source,
        cwd: header.cwd.filter(|cwd| !cwd.is_empty()),
        created_ms,
        updated_ms: stamp.mtime_ms,
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived: false,
        resume: Resume::Argv { argv: argv(&["droid", "--resume", &session_id]), cwd_needed: true },
        session_id,
    });
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry, state })
}
