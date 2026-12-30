//! Codex CLI and the Codex desktop app (same `CODEX_HOME`). Primary source:
//! the `threads` table of the newest `state_<n>.sqlite`. Without it, the
//! rollout files under `sessions/` and `archived_sessions/`. Names from
//! `session_index.jsonl` (last line per id wins).

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, PoisonError};

use memchr::memmem;
use serde_json::Value;

use super::{PathRole, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::lines::{OpenedSession, fold_lines, read_whole_json};
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::title_line;
use crate::time::{parse_rfc3339_bytes, parse_rfc3339_ms};

mod decode;
mod rows;
mod threads;
use decode::{
    SessionIndexLine, UserMessageLine, parse_first_line, parse_typed_prompt, request_from_str,
};
pub use rows::{CodexThreadRow, thread_rows};
pub use threads::forget;
use threads::query_threads;

const ARCHIVED: &str = "archived_sessions";
/// The folders that hold rollouts ([`classify`]'s sessions); every other file of the root that
/// [`classify`] reads is the root's own entry.
pub(super) const SESSION_FOLDERS: &[&str] = &["sessions", ARCHIVED];

static USER_MESSAGE_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""type":"user_message""#));
static USER_TEXT_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""user.text""#));
static ROLE_USER_FINDER: LazyLock<memmem::Finder<'static>> =
    LazyLock::new(|| memmem::Finder::new(br#""role":"user""#));

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    collect_rollouts(&root.join("sessions"), 4, &mut out);
    collect_rollouts(&root.join(ARCHIVED), 1, &mut out);
    Ok(out)
}

fn collect_rollouts(dir: &Path, depth: u32, out: &mut Vec<PathBuf>) {
    let Ok(children) = fs::read_dir(dir) else { return };
    for child in children.flatten() {
        let Ok(kind) = child.file_type() else { continue };
        if kind.is_dir() && depth > 1 {
            collect_rollouts(&child.path(), depth.saturating_sub(1), out);
        } else if kind.is_file() && child.file_name().to_str().is_some_and(is_rollout) {
            out.push(child.path());
        }
    }
}

fn is_rollout(name: &str) -> bool {
    name.starts_with("rollout-")
        && (name.ends_with(".jsonl") || name.ends_with(".jsonl.zst") || name.ends_with(".json"))
}

/// The typed request of a user message, without the IDE preamble.
fn request_text(content: &Value) -> Option<String> {
    match content {
        Value::String(text) => request_from_str(text),
        Value::Array(parts) => {
            let mut single: Option<&str> = None;
            let mut joined: Option<String> = None;
            for part in parts {
                if matches!(part.get("type").and_then(Value::as_str), Some("input_text" | "text"))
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
            let text = joined.as_deref().or(single).unwrap_or_default();
            request_from_str(text)
        }
        _ => None,
    }
}

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or_default();
    let (file_id, file_created) = parse_rollout_name(name).unzip();
    let archived = path.components().any(|part| part == Component::Normal(ARCHIVED.as_ref()));
    let mut entry = ChatEntry {
        harness: AdapterKind::Codex,
        session_id: file_id.unwrap_or_default(),
        title: None,
        title_source: None,
        cwd: None,
        created_ms: file_created.flatten(),
        updated_ms: stamp.mtime_ms,
        message_count: None,
        source_path: path.to_path_buf(),
        originator: None,
        archived,
        resume: Resume::Adopt,
    };
    let whole = FileState { stamp, offset: stamp.size, ..FileState::default() };
    if name.ends_with(".zst") {
        // Compressed rollouts (older than 7 days): no zstd reader, so no count.
        return Ok(FileRead {
            entry: (!entry.session_id.is_empty()).then_some(entry),
            state: whole,
        });
    }
    if name.ends_with(".json") {
        // The TypeScript CLI (2025-04 to 2025-08): one JSON object rewritten
        // each turn, `{"session":{id,timestamp,instructions},"items":[...]}`.
        let entry = read_typescript_rollout(path, entry)?;
        return Ok(FileRead { entry, state: whole });
    }
    let mut session = OpenedSession::open_prefix(path, prev.is_some())?;
    let first = {
        let bytes = session.first_line_bytes()?;
        parse_first_line(&bytes)
    };
    // Rollouts before rust-v0.32.0 have no RolloutLine wrapper: line 1 is
    // `{"id","timestamp","instructions"}` and then bare response items.
    let wrapped = first.as_ref().is_some_and(|record| record.has_payload);
    if let Some(meta) =
        first.as_ref().filter(|record| record.kind.as_deref() == Some("session_meta"))
    {
        if let Some(payload) = meta.payload.as_ref() {
            if payload.source_subagent || payload.thread_source.as_deref() == Some("subagent") {
                return Ok(FileRead { entry: None, state: whole });
            }
            if let Some(id) = payload.id.as_deref() {
                id.clone_into(&mut entry.session_id);
            }
            entry.cwd = payload.cwd.as_deref().filter(|t| !t.is_empty()).map(str::to_owned);
            entry.originator =
                payload.originator.as_deref().filter(|t| !t.is_empty()).map(str::to_owned);
            let started = payload.timestamp.as_deref().or(meta.timestamp.as_deref());
            entry.created_ms = started.and_then(parse_rfc3339_ms).or(entry.created_ms);
        } else {
            entry.created_ms =
                meta.timestamp.as_deref().and_then(parse_rfc3339_ms).or(entry.created_ms);
        }
    } else if let Some(meta) = first.as_ref().filter(|_| !wrapped)
        && let Some(id) = meta.id.as_deref().filter(|id| !id.is_empty())
    {
        id.clone_into(&mut entry.session_id);
    }
    let (from, mut tally) = session.resume_point(prev, &stamp);
    let offset = session.fold_from(from, |line| {
        if wrapped {
            if USER_MESSAGE_FINDER.find(line).is_some() {
                tally.messages = tally.messages.saturating_add(1);
                if tally.first_prompt.is_none()
                    && let Ok(record) = serde_json::from_slice::<UserMessageLine>(line)
                {
                    tally.first_prompt = record.payload.and_then(|p| p.message.0);
                }
            } else if USER_TEXT_FINDER.find(line).is_some()
                && let Some(prompt) = parse_typed_prompt(line, tally.first_prompt.is_none())
            {
                tally.messages = tally.messages.saturating_add(1);
                if let Some(title) = prompt {
                    tally.first_prompt.get_or_insert(title);
                }
            }
        } else if ROLE_USER_FINDER.find(line).is_some() {
            let Ok(item) = serde_json::from_slice::<Value>(line) else { return };
            if item.get("type").and_then(Value::as_str) != Some("message") {
                return;
            }
            let content = item.get("content").unwrap_or(&Value::Null);
            if tally.cwd.is_none() {
                tally.cwd = environment_cwd(content);
            }
            if let Some(prompt) = request_text(content) {
                tally.messages = tally.messages.saturating_add(1);
                tally.first_prompt.get_or_insert(prompt);
            }
        }
    })?;
    entry.message_count = Some(tally.messages);
    entry.title_source = tally.first_prompt.as_ref().map(|_| TitleSource::Prompt);
    entry.title.clone_from(&tally.first_prompt);
    if entry.cwd.is_none() {
        entry.cwd.clone_from(&tally.cwd);
    }
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry: (!entry.session_id.is_empty()).then_some(entry), state })
}

/// `<cwd>/path</cwd>` inside an `<environment_context>` user message.
fn environment_cwd(content: &Value) -> Option<String> {
    let extract = |text: &str| -> Option<String> {
        let body = text.trim_start().strip_prefix("<environment_context>")?;
        let start = body.find("<cwd>")?.saturating_add("<cwd>".len());
        let len = body.get(start..)?.find("</cwd>")?;
        let cwd = body.get(start..start.saturating_add(len))?.trim();
        (!cwd.is_empty()).then(|| cwd.to_owned())
    };
    match content {
        Value::String(text) => extract(text),
        Value::Array(parts) => parts
            .iter()
            .filter_map(|part| part.get("text").and_then(Value::as_str))
            .find_map(extract),
        _ => None,
    }
}

fn read_typescript_rollout(path: &Path, mut entry: ChatEntry) -> io::Result<Option<ChatEntry>> {
    let Some(file) = read_whole_json(path)? else { return Ok(None) };
    let session = file.get("session").unwrap_or(&Value::Null);
    if let Some(id) = session.get("id").and_then(Value::as_str).filter(|id| !id.is_empty()) {
        id.clone_into(&mut entry.session_id);
    }
    if entry.session_id.is_empty() {
        return Ok(None);
    }
    // `session.timestamp` is the last save, not the start.
    if let Some(saved) = session.get("timestamp").and_then(Value::as_str).and_then(parse_rfc3339_ms)
    {
        entry.updated_ms = saved;
    }
    let users = file.get("items").and_then(Value::as_array).into_iter().flatten().filter(|item| {
        item.get("type").and_then(Value::as_str) == Some("message")
            && item.get("role").and_then(Value::as_str) == Some("user")
    });
    let mut count = 0u64;
    let mut first_title = None;
    for item in users {
        if let Some(prompt) = item.get("content").and_then(request_text) {
            count = count.saturating_add(1);
            if first_title.is_none() {
                first_title = Some(prompt);
            }
        }
    }
    entry.message_count = Some(count);
    entry.title = first_title;
    entry.title_source = entry.title.as_ref().map(|_| TitleSource::Prompt);
    // The TypeScript CLI had no resume; show it read-only.
    entry.resume = Resume::ReadOnly;
    Ok(Some(entry))
}

/// `rollout-2026-10-01T10-00-00-<thread id>[_<rollout id>].jsonl[.zst]` or
/// the first Rust and TypeScript names `rollout-2025-05-07-<uuid>.json[l]`:
/// the thread id and the start time (read as UTC).
fn parse_rollout_name(name: &str) -> Option<(String, Option<i64>)> {
    let stem = name.strip_prefix("rollout-")?;
    let stem = stem
        .strip_suffix(".jsonl.zst")
        .or_else(|| stem.strip_suffix(".jsonl"))
        .or_else(|| stem.strip_suffix(".json"))?;
    if stem.as_bytes().get(10) == Some(&b'-') {
        let date = stem.get(..10)?;
        let id = stem.get(11..).filter(|id| !id.is_empty())?;
        let created = if date.len() == 10 {
            let mut buf = [0u8; 20];
            let (dst, rest) = buf.split_at_mut(10);
            dst.copy_from_slice(date.as_bytes());
            rest.copy_from_slice(b"T00:00:00Z");
            parse_rfc3339_bytes(&buf)
        } else {
            None
        };
        return Some((id.to_owned(), created));
    }
    let (stamp, rest) = (stem.get(..19)?, stem.get(20..)?);
    let id = rest.split('_').next().filter(|id| !id.is_empty())?;
    let head = stamp.get(..13)?;
    let mid = stamp.get(14..16)?;
    let tail = stamp.get(17..19)?;
    let created = if head.len() == 13 && mid.len() == 2 && tail.len() == 2 {
        let mut buf = [b':'; 19];
        if let Some(dst) = buf.get_mut(..13) {
            dst.copy_from_slice(head.as_bytes());
        }
        if let Some(dst) = buf.get_mut(14..16) {
            dst.copy_from_slice(mid.as_bytes());
        }
        if let Some(dst) = buf.get_mut(17..19) {
            dst.copy_from_slice(tail.as_bytes());
        }
        parse_rfc3339_bytes(&buf)
    } else {
        None
    };
    Some((id.to_owned(), created))
}

pub(super) fn read_store(root: &Path) -> io::Result<Option<Vec<ChatEntry>>> {
    let Some(db) = newest_state_db(root)? else { return Ok(None) };
    // A locked, missing or unknown DB falls back to the rollout files.
    let Ok(mut entries) = query_threads(&db) else { return Ok(None) };
    apply_session_index(root, &mut entries);
    Ok(Some(entries))
}

fn newest_state_db(root: &Path) -> io::Result<Option<PathBuf>> {
    let mut best: Option<(u64, PathBuf)> = None;
    for child in fs::read_dir(root)?.flatten() {
        let name = child.file_name();
        let Some(version) = name
            .to_str()
            .and_then(|name| name.strip_prefix("state_")?.strip_suffix(".sqlite"))
            .and_then(|digits| digits.parse::<u64>().ok())
        else {
            continue;
        };
        if best.as_ref().is_none_or(|(current, _)| version > *current) {
            best = Some((version, child.path()));
        }
    }
    Ok(best.map(|(_, path)| path))
}

/// Names from `session_index.jsonl` replace every title except a DB name.
pub(super) fn apply_session_index(root: &Path, entries: &mut [ChatEntry]) {
    if entries.is_empty() {
        return;
    }
    let Some(names) = session_index_names(&root.join("session_index.jsonl")) else { return };
    for entry in entries {
        if entry.title_source == Some(TitleSource::Custom) {
            continue;
        }
        if let Some(Some(name)) = names.get(&entry.session_id) {
            entry.title = Some(name.clone());
            entry.title_source = Some(TitleSource::Custom);
        }
    }
}

type Names = HashMap<String, Option<String>>;

/// Each session index read, by path, with the stamp it was read at.
type ReadIndexes = HashMap<PathBuf, (FileStamp, Arc<Names>)>;
static SESSION_INDEXES: Mutex<Option<ReadIndexes>> = Mutex::new(None);

/// The names `index` gives (last line per id wins), None when it cannot be read. Read again
/// only when its stamp moved: a watcher applies each rollout write through
/// [`apply_session_index`], and the index holds a line per named thread, so reading it whole
/// each time made one rollout line cost the whole index.
fn session_index_names(index: &Path) -> Option<Arc<Names>> {
    let stamp = FileStamp::of(&fs::metadata(index).ok()?);
    let mut guard = SESSION_INDEXES.lock().unwrap_or_else(PoisonError::into_inner);
    let known = guard.get_or_insert_with(HashMap::new);
    if let Some((at, names)) = known.get(index)
        && *at == stamp
    {
        return Some(names.clone());
    }
    let mut names = Names::new();
    fold_lines(index, 0, |line| {
        if let Ok(record) = serde_json::from_slice::<SessionIndexLine<'_>>(line)
            && let Some(id) = record.id
        {
            let name = record.thread_name.as_deref().and_then(title_line);
            names.insert(id.into_owned(), name);
        }
    })
    .ok()?;
    let names = Arc::new(names);
    known.insert(index.to_path_buf(), (stamp, names.clone()));
    Some(names)
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    let name = parts.last().copied().unwrap_or_default();
    let session = matches!(parts.first(), Some(&("sessions" | ARCHIVED))) && is_rollout(name);
    let store = parts.len() == 1
        && ((name.starts_with("state_") && name.contains(".sqlite"))
            || name == "session_index.jsonl");
    role(session, store)
}
