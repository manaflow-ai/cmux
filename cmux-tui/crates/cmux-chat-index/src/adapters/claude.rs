//! Claude Code: `<root>/<encoded cwd>/<session uuid>.jsonl`, append-only
//! (0.2.106+). Title and folder come from the head and tail windows (as
//! Claude's own picker and the Agent SDK read them); the message count is
//! folded incrementally. Subagents: inline `isSidechain` (to 2.0.27), flat
//! `agent-*.jsonl` (2.0.28-2.1.1), `<id>/subagents/` (2.1.2+). Claude
//! 0.2.90-0.2.109 also kept a SQLite store, `<config dir>/__store.db`.

use std::borrow::Cow;
use std::collections::HashSet;
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use memchr::memmem;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::Value;

use super::{PathRole, file_stem, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::json_scan::{
    IsTrue, OptObj, OptStr, PromptField, ScanFlow, unescaped_str, visit_top_level,
};
use crate::lines::{OpenedSession, trim_padding};
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::{prompt_text, title_field, title_line};
use crate::time::parse_rfc3339_ms;

static TYPE_PREFIX_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":""#));

/// True iff `line` contains `"type":"user"` or `"type":"assistant"`, in a single SIMD pass.
#[inline]
fn is_user_or_assistant(line: &[u8]) -> bool {
    let mut pos = 0usize;
    while let Some(rel) = TYPE_PREFIX_FINDER.find(line.get(pos..).unwrap_or_default()) {
        let after = pos.saturating_add(rel).saturating_add(8);
        let rest = line.get(after..).unwrap_or_default();
        if rest.starts_with(b"user\"") || rest.starts_with(b"assistant\"") {
            return true;
        }
        // Advance to the trailing `"` of `"type":"` so overlapping `"type":"type":"user"` matches.
        pos = pos.saturating_add(rel).saturating_add(7);
    }
    false
}

/// Lists Claude Code session files and the `<project>/<subdir>` directories seen in the same
/// `read_dir` pass so `scan_root` skips `stat` on absent `<session>/custom-title.json` sidecars.
pub(super) fn list_with_sidecar_dirs(root: &Path) -> io::Result<(Vec<PathBuf>, HashSet<PathBuf>)> {
    let mut files = Vec::new();
    let mut sidecar_dirs = HashSet::new();
    for group in fs::read_dir(root)?.flatten() {
        if !group.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        let Ok(children) = fs::read_dir(group.path()) else { continue };
        for child in children.flatten() {
            let Ok(kind) = child.file_type() else { continue };
            if kind.is_file() {
                let name = child.file_name();
                // Old-layout subagents sit beside sessions as agent-*.jsonl; new-layout
                // ones are under <uuid>/subagents/ and are two levels down, so not listed.
                if name
                    .to_str()
                    .is_some_and(|name| name.ends_with(".jsonl") && !name.starts_with("agent-"))
                {
                    files.push(child.path());
                }
            } else if kind.is_dir() || kind.is_symlink() {
                sidecar_dirs.insert(child.path());
            }
        }
    }
    Ok((files, sidecar_dirs))
}

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    list_with_sidecar_dirs(root).map(|(files, _)| files)
}

#[derive(Default)]
struct SidechainOnly {
    is_sidechain: bool,
}

impl<'de> de::Deserialize<'de> for SidechainOnly {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct SidechainVisitorFull;
        impl<'de> Visitor<'de> for SidechainVisitorFull {
            type Value = SidechainOnly;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut is_sidechain = false;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "isSidechain" {
                        is_sidechain = map.next_value::<IsTrue>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(SidechainOnly { is_sidechain })
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(SidechainOnly::default())
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(SidechainOnly::default())
            }
        }
        deserializer.deserialize_any(SidechainVisitorFull)
    }
}

fn first_line_is_sidechain(line: &[u8]) -> bool {
    if line.is_empty() {
        return false;
    }
    let fast = visit_top_level(line, |key, val| {
        if key == b"isSidechain" && val != b"false" {
            return ScanFlow::Fallback;
        }
        ScanFlow::Continue
    });
    if fast == ScanFlow::Continue {
        return false;
    }
    serde_json::from_slice::<SidechainOnly>(line).is_ok_and(|record| record.is_sidechain)
}

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
    check_sidecar: bool,
) -> io::Result<FileRead> {
    let mut session = OpenedSession::open_head_tail(path)?;
    // The real first line (the head window drops a first line over 64 KiB).
    let is_sidechain = {
        let first = session.first_line_bytes()?;
        first_line_is_sidechain(&first)
    };
    if is_sidechain {
        return Ok(FileRead {
            entry: None,
            state: FileState { stamp, offset: stamp.size, ..FileState::default() },
        });
    }
    let (from, mut tally) = session.resume_point(prev, &stamp);
    let mut titles = Titles::default();
    let offset = if from == 0 && session.is_whole_file() {
        // Single pass over the entire file in memory: count messages and extract titles together.
        let raw = session.raw_head();
        let mut pos = 0usize;
        while let Some(rest) = raw.get(pos..) {
            let Some(nl) = memchr::memchr(b'\n', rest) else {
                break;
            };
            let line = trim_padding(rest.get(..nl).unwrap_or_default());
            pos = pos.saturating_add(nl).saturating_add(1);
            if is_user_or_assistant(line) {
                tally.messages = tally.messages.saturating_add(1);
            }
            if !line.is_empty() && !line.iter().all(u8::is_ascii_whitespace) {
                titles.add_line(line);
            }
        }
        // A trailing line without `\n` is not folded into `offset`/`tally`, but `window` reads it.
        if let Some(tail) = raw.get(pos..) {
            let line = trim_padding(tail);
            if !line.is_empty() && !line.iter().all(u8::is_ascii_whitespace) {
                titles.add_line(line);
            }
        }
        pos as u64
    } else {
        let offset = session.fold_from(from, |line| {
            if is_user_or_assistant(line) {
                tally.messages = tally.messages.saturating_add(1);
            }
        })?;
        session.for_each_window_line(|line| {
            titles.add_line(line);
        });
        offset
    };
    let session_id = file_stem(path).ok_or_else(|| io::Error::other("session file has no name"))?;
    if titles.continued_in {
        // Superseded by the session it continued in (the SDK skips it too).
        return Ok(FileRead {
            entry: None,
            state: FileState { stamp, offset: stamp.size, ..FileState::default() },
        });
    }
    if titles.custom.is_none() && check_sidecar {
        titles.custom = sidecar_title(path, &session_id);
    }
    let (title, title_source) = titles.best();
    let entry = ChatEntry {
        harness: AdapterKind::ClaudeCode,
        session_id,
        title,
        title_source,
        cwd: titles.relocated.or(titles.cwd),
        created_ms: titles.created_ms,
        updated_ms: stamp.mtime_ms,
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived: false,
        resume: Resume::Adopt,
    };
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry: Some(entry), state })
}

#[derive(Default)]
struct ClaudeMessage {
    content: PromptField,
}

impl<'de> de::Deserialize<'de> for ClaudeMessage {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MsgVisitor;
        impl<'de> Visitor<'de> for MsgVisitor {
            type Value = ClaudeMessage;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a message object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut content = PromptField::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "content" {
                        content = map.next_value::<PromptField>()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(ClaudeMessage { content })
            }
        }
        deserializer.deserialize_map(MsgVisitor)
    }
}

#[derive(Default)]
struct ClaudeTitleLine {
    cwd: Option<String>,
    timestamp: Option<String>,
    kind: Option<String>,
    custom_title: Option<String>,
    ai_title: Option<String>,
    last_prompt: Option<String>,
    relocated_cwd: Option<String>,
    continued_in_session_id: Option<String>,
    is_meta: bool,
    is_sidechain: bool,
    is_compact_summary: bool,
    message: Option<ClaudeMessage>,
}

impl<'de> de::Deserialize<'de> for ClaudeTitleLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = ClaudeTitleLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = ClaudeTitleLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "cwd" => out.cwd = map.next_value::<OptStr>()?.0,
                        "timestamp" => out.timestamp = map.next_value::<OptStr>()?.0,
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "customTitle" => out.custom_title = map.next_value::<OptStr>()?.0,
                        "aiTitle" => out.ai_title = map.next_value::<OptStr>()?.0,
                        "lastPrompt" => out.last_prompt = map.next_value::<OptStr>()?.0,
                        "relocatedCwd" => out.relocated_cwd = map.next_value::<OptStr>()?.0,
                        "continuedInSessionId" => {
                            out.continued_in_session_id = map.next_value::<OptStr>()?.0;
                        }
                        "isMeta" => out.is_meta = map.next_value::<IsTrue>()?.0,
                        "isSidechain" => out.is_sidechain = map.next_value::<IsTrue>()?.0,
                        "isCompactSummary" => {
                            out.is_compact_summary = map.next_value::<IsTrue>()?.0;
                        }
                        "message" => out.message = map.next_value::<OptObj<ClaudeMessage>>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(ClaudeTitleLine::default())
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(ClaudeTitleLine::default())
            }
        }
        deserializer.deserialize_any(LineVisitor)
    }
}

/// Last custom title > last AI title > last prompt > first typed prompt.
/// A `summary` record alone never names a chat: it can describe another one.
#[derive(Default)]
struct Titles {
    custom: Option<String>,
    ai: Option<String>,
    last_prompt: Option<String>,
    first_prompt: Option<String>,
    cwd: Option<String>,
    /// `/cd` moved the session: the last `relocated` record wins.
    relocated: Option<String>,
    continued_in: bool,
    created_ms: Option<i64>,
}

impl Titles {
    fn add_line(&mut self, line: &[u8]) {
        let need_cwd = self.cwd.is_none();
        let need_ts = self.created_ms.is_none();
        let need_prompt = self.first_prompt.is_none();
        let fast = visit_top_level(line, |key, val| {
            if need_cwd && key == b"cwd" {
                return ScanFlow::Fallback;
            }
            if need_ts && key == b"timestamp" {
                return ScanFlow::Fallback;
            }
            if key == b"type" {
                return match unescaped_str(val) {
                    Some(
                        b"custom-title" | b"ai-title" | b"last-prompt" | b"relocated"
                        | b"continued-in",
                    ) => ScanFlow::Fallback,
                    Some(b"user") if need_prompt => ScanFlow::Fallback,
                    Some(_) => ScanFlow::Continue,
                    None => ScanFlow::Fallback,
                };
            }
            ScanFlow::Continue
        });
        if fast == ScanFlow::Continue {
            return;
        }
        let Ok(record) = serde_json::from_slice::<ClaudeTitleLine>(line) else {
            return;
        };
        if self.cwd.is_none() {
            self.cwd = record.cwd.filter(|cwd| !cwd.is_empty());
        }
        if self.created_ms.is_none() {
            self.created_ms = record.timestamp.as_deref().and_then(parse_rfc3339_ms);
        }
        match record.kind.as_deref() {
            Some("custom-title") => {
                replace(&mut self.custom, record.custom_title.as_deref().and_then(title_line));
            }
            Some("ai-title") => {
                replace(&mut self.ai, record.ai_title.as_deref().and_then(title_line));
            }
            Some("last-prompt") => {
                replace(&mut self.last_prompt, record.last_prompt.as_deref().and_then(title_line));
            }
            Some("relocated") => {
                replace(&mut self.relocated, record.relocated_cwd.filter(|cwd| !cwd.is_empty()));
            }
            Some("continued-in") => {
                self.continued_in =
                    record.continued_in_session_id.as_deref().is_some_and(|id| !id.is_empty());
            }
            Some("user")
                if self.first_prompt.is_none()
                    && !record.is_meta
                    && !record.is_sidechain
                    && !record.is_compact_summary =>
            {
                self.first_prompt = record.message.and_then(|msg| msg.content.0);
            }
            _ => {}
        }
    }

    fn best(&self) -> (Option<String>, Option<TitleSource>) {
        [
            (&self.custom, TitleSource::Custom),
            (&self.ai, TitleSource::Ai),
            (&self.last_prompt, TitleSource::Prompt),
            (&self.first_prompt, TitleSource::Prompt),
        ]
        .into_iter()
        .find_map(|(title, source)| title.clone().map(|title| (Some(title), Some(source))))
        .unwrap_or((None, None))
    }
}

fn replace(slot: &mut Option<String>, value: Option<String>) {
    if value.is_some() {
        *slot = value;
    }
}

const SIDECAR: &str = "custom-title.json";

/// The title sidecar of transcript `path`: the one file besides it that [`read`] takes from.
pub(super) fn sidecar_path(path: &Path) -> Option<PathBuf> {
    Some(path.parent()?.join(file_stem(path)?).join(SIDECAR))
}

/// `<enc>/<session id>/custom-title.json` (`{customTitle}`), read when the
/// transcript has no custom title.
fn sidecar_title(path: &Path, session_id: &str) -> Option<String> {
    let file = path.parent()?.join(session_id).join(SIDECAR);
    let value: Value = crate::store_file::read_json_bounded(&file, 64 * 1024)?;
    title_field(value.get("customTitle"))
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    let name = parts.last().copied().unwrap_or_default();
    let session = parts.len() == 2 && name.ends_with(".jsonl") && !name.starts_with("agent-");
    // The custom-title sidecar renames its session.
    let sidecar = parts.len() == 3 && name == SIDECAR;
    role(session, sidecar)
}

/// Claude Code 0.2.90-0.2.109 (2025-04/05) kept chats in
/// `<config dir>/__store.db` (better-sqlite3, drizzle): `base_messages`,
/// `user_messages`, `conversation_summaries`. The root is
/// `<config dir>/projects`, so the store sits beside it.
pub(super) fn add_legacy_store(root: &Path, entries: &mut Vec<ChatEntry>) {
    if root.file_name().is_none_or(|name| name != "projects") {
        return;
    }
    let Some(db) = root.parent().map(|dir| dir.join("__store.db")).filter(|db| db.is_file()) else {
        return;
    };
    let Ok(found) = legacy_sessions(&db) else { return };
    let known: HashSet<String> = entries.iter().map(|entry| entry.session_id.clone()).collect();
    entries.extend(found.into_iter().filter(|entry| !known.contains(&entry.session_id)));
}

fn legacy_sessions(db: &Path) -> rusqlite::Result<Vec<ChatEntry>> {
    use crate::sqlite::{columns, open_read_only};
    let conn = open_read_only(db)?;
    let cols = columns(&conn, "base_messages")?;
    if !["uuid", "session_id", "timestamp", "message_type"].iter().all(|c| cols.contains(*c)) {
        return Ok(Vec::new());
    }
    let side = if cols.contains("isSidechain") { "coalesce(isSidechain, 0) = 0" } else { "1 = 1" };
    let cwd = if cols.contains("cwd") { "max(cwd)" } else { "NULL" };
    let sql = format!(
        "SELECT session_id, min(timestamp), max(timestamp), count(*), {cwd} FROM base_messages
         WHERE {side} AND session_id IS NOT NULL GROUP BY session_id"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, Option<i64>>(1)?,
            row.get::<_, Option<i64>>(2)?,
            row.get::<_, i64>(3)?,
            row.get::<_, Option<String>>(4)?,
        ))
    })?;
    let first_prompt = |session: &str| -> Option<String> {
        let message: Option<String> = conn
            .query_row(
                "SELECT u.message FROM base_messages b JOIN user_messages u ON u.uuid = b.uuid
                 WHERE b.session_id = ?1 AND b.message_type = 'user' ORDER BY b.timestamp, b.uuid
                 LIMIT 1",
                [session],
                |row| row.get(0),
            )
            .ok()?;
        let value: Value = serde_json::from_str(&message?).ok()?;
        value.get("content").and_then(prompt_text)
    };
    let mut out = Vec::new();
    for row in rows {
        let (id, first, last, count, cwd) = row?;
        let title = first_prompt(&id);
        // drizzle `mode: "timestamp"` stores Unix seconds.
        let ms = |secs: Option<i64>| {
            secs.map(|secs| if secs > 100_000_000_000 { secs } else { secs.saturating_mul(1000) })
        };
        out.push(ChatEntry {
            harness: AdapterKind::ClaudeCode,
            title_source: title.as_ref().map(|_| TitleSource::Prompt),
            title,
            cwd: cwd.filter(|cwd| !cwd.is_empty()),
            created_ms: ms(first),
            updated_ms: ms(last).or(ms(first)).unwrap_or(0),
            message_count: Some(u64::try_from(count).unwrap_or(0)),
            source_path: db.to_path_buf(),
            originator: None,
            archived: false,
            // Claude Code no longer reads this store.
            resume: Resume::ReadOnly,
            session_id: id,
        });
    }
    Ok(out)
}
