//! Pi coding agent (`<PI_CODING_AGENT_DIR|~/.pi/agent>/sessions`,
//! `~/.coding-agent/sessions` before v0.20, plus `--session-dir`,
//! `PI_CODING_AGENT_SESSION_DIR`, `sessionDir`). Line 1 is the session header
//! in every format version (v1 without `version`, v2 tree ids, v3 current);
//! `message` and `session_info` records keep their shape across them.
//! `session_info` renames (last wins, empty clears). Opening an old file
//! migrates it in place, which the stamp and head print see as a rewrite.
//! v0.30.0 wrote sessions into the agent dir itself; those strays are listed too.

use std::borrow::Cow;
use std::fmt;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use memchr::memmem;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};

use super::{PathRole, argv, files_one_level_down, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{OptCowStr, OptObj, OptStr, PromptField};
use crate::lines::OpenedSession;
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::title_line;
use crate::time::parse_rfc3339_ms;

static MESSAGE_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"message""#));
static INFO_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"session_info""#));

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = files_one_level_down(root, |name| name.ends_with(".jsonl"))?;
    out.extend(jsonl_in(root));
    // Only a real Pi agent dir: a custom `.../sessions` root must not list
    // its parent folder.
    if root.file_name().is_some_and(|name| name == "sessions")
        && let Some(agent_dir) = root.parent()
        && (agent_dir.ends_with(".pi/agent") || agent_dir.ends_with(".coding-agent"))
    {
        out.extend(jsonl_in(agent_dir));
    }
    Ok(out)
}

fn jsonl_in(dir: &Path) -> Vec<PathBuf> {
    let Ok(children) = std::fs::read_dir(dir) else { return Vec::new() };
    children
        .flatten()
        .filter(|child| child.file_type().is_ok_and(|kind| kind.is_file()))
        .map(|child| child.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "jsonl"))
        .collect()
}

#[derive(Default)]
struct PiHeader {
    kind: Option<String>,
    id: Option<String>,
    cwd: Option<String>,
    timestamp: Option<String>,
}

impl<'de> de::Deserialize<'de> for PiHeader {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct HeaderVisitor;
        impl<'de> Visitor<'de> for HeaderVisitor {
            type Value = PiHeader;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("pi session header")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = PiHeader::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "id" => out.id = map.next_value::<OptStr>()?.0,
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
        deserializer.deserialize_map(HeaderVisitor)
    }
}

#[derive(Default)]
struct PiInnerMessage {
    role: Option<String>,
    content: PromptField,
}

impl<'de> de::Deserialize<'de> for PiInnerMessage {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MsgVisitor;
        impl<'de> Visitor<'de> for MsgVisitor {
            type Value = PiInnerMessage;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("pi message")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = PiInnerMessage::default();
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
struct PiMessageLine {
    message: Option<PiInnerMessage>,
}

impl<'de> de::Deserialize<'de> for PiMessageLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = PiMessageLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("pi message line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut message = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "message" {
                        message = map.next_value::<OptObj<PiInnerMessage>>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(PiMessageLine { message })
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

#[derive(Default)]
struct PiInfoLine<'a> {
    name: Option<Cow<'a, str>>,
}

impl<'de> de::Deserialize<'de> for PiInfoLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct InfoVisitor;
        impl<'de> Visitor<'de> for InfoVisitor {
            type Value = PiInfoLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("pi session_info line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut name = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "name" {
                        name = map.next_value::<OptCowStr<'de>>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(PiInfoLine { name })
            }
        }
        deserializer.deserialize_map(InfoVisitor)
    }
}

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    let mut session = OpenedSession::open_prefix(path, prev.is_some())?;
    let header: Option<PiHeader> = {
        let first = session.first_line_bytes()?;
        serde_json::from_slice(&first).ok()
    };
    let Some(header) = header.filter(|record| record.kind.as_deref() == Some("session")) else {
        return Ok(FileRead {
            entry: None,
            state: FileState { stamp, offset: stamp.size, ..FileState::default() },
        });
    };
    let (from, mut tally) = session.resume_point(prev, &stamp);
    let offset = session.fold_from(from, |line| {
        if MESSAGE_FINDER.find(line).is_some() {
            tally.messages = tally.messages.saturating_add(1);
            if tally.first_prompt.is_none()
                && let Ok(record) = serde_json::from_slice::<PiMessageLine>(line)
                && let Some(msg) = record.message
                && msg.role.as_deref() == Some("user")
            {
                tally.first_prompt = msg.content.0;
            }
        } else if INFO_FINDER.find(line).is_some()
            && let Ok(record) = serde_json::from_slice::<PiInfoLine<'_>>(line)
        {
            tally.name = record.name.as_deref().and_then(title_line);
        }
    })?;
    let (title, title_source) = match (&tally.name, &tally.first_prompt) {
        (Some(name), _) => (Some(name.clone()), Some(TitleSource::Custom)),
        (None, Some(prompt)) => (Some(prompt.clone()), Some(TitleSource::Prompt)),
        (None, None) => (None, None),
    };
    let entry = header.id.map(|session_id| ChatEntry {
        harness: AdapterKind::Pi,
        session_id,
        title,
        title_source,
        cwd: header.cwd.filter(|cwd| !cwd.is_empty()),
        created_ms: header.timestamp.as_deref().and_then(parse_rfc3339_ms),
        updated_ms: stamp.mtime_ms,
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived: false,
        // The file path is exact and works from any folder.
        resume: Resume::Argv {
            argv: argv(&["pi", "--session", &path.display().to_string()]),
            cwd_needed: false,
        },
    });
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry, state })
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    let name = parts.last().copied().unwrap_or_default();
    role(matches!(parts.len(), 1 | 2) && name.ends_with(".jsonl"), false)
}
