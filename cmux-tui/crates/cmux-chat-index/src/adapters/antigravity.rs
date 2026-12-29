//! Google Antigravity (desktop app and its CLI): one summary row per conversation in
//! `<root>/conversation_summaries.db`, table `conversation_summaries`. Only that table is read,
//! and of it only the title, preview, folder, times and step count: never `raw_summary`, the
//! search tables, or the conversation files beside the database (`conversations/<id>.db`,
//! protobuf, the app's own). The newest [`RECENT`] conversations are listed; sub-agent
//! conversations (`nesting_depth > 0`) belong to their parent. Times are RFC 3339 text with a
//! space (`2026-10-01 10:00:00.123456+00:00`).
//!
//! Resumable through acpmux adopt: adopting a Desktop conversation clones its SQLite database
//! and `brain/<id>` directory into the Antigravity CLI store without modifying Desktop's store.

use std::cmp::Reverse;
use std::collections::{BTreeSet, HashSet};
use std::io;
use std::path::Path;

use rusqlite::Connection;
use serde_json::Value;

use super::{PathRole, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::sqlite::{columns, open_read_only};
use crate::text::title_line;
use crate::time::parse_rfc3339_ms;

const DB: &str = "conversation_summaries.db";
const TABLE: &str = "conversation_summaries";
/// How many conversations are listed, newest first.
pub(super) const RECENT: usize = 200;

pub(super) fn read_store(root: &Path) -> io::Result<Vec<ChatEntry>> {
    let db = root.join(DB);
    if !db.is_file() {
        return Ok(Vec::new());
    }
    // A failing DB fails the scan: the index keeps its last result.
    open_read_only(&db).and_then(|conn| query(&conn, &db)).map_err(io::Error::other)
}

fn pick<'a>(cols: &HashSet<String>, name: &'a str) -> &'a str {
    if cols.contains(name) { name } else { "NULL" }
}

fn query(conn: &Connection, db: &Path) -> rusqlite::Result<Vec<ChatEntry>> {
    // Keep candidate selection and summary decoding on the same WAL snapshot.
    let snapshot = conn.unchecked_transaction()?;
    let conn = &snapshot;
    let cols = columns(conn, TABLE)?;
    if !cols.contains("conversation_id") || !cols.contains("last_modified_time") {
        return Ok(Vec::new());
    }
    let col = |name: &'static str| pick(&cols, name);
    let top_level = if cols.contains("nesting_depth") { "nesting_depth = 0" } else { "1 = 1" };
    // Bound retained candidates and summary decoding separately: older malformed
    // summary fields must not prevent listing the newest conversations.
    let mut recent = BTreeSet::new();
    {
        let mut candidates = conn.prepare(&format!(
            "SELECT conversation_id, last_modified_time FROM {TABLE} WHERE {top_level}"
        ))?;
        let rows = candidates.query_map([], |row| {
            Ok((row.get::<_, Option<String>>(0)?, row.get::<_, Option<String>>(1)?))
        })?;
        for row in rows {
            let (Some(id), modified) = row? else { continue };
            if id.is_empty() {
                continue;
            }
            let updated_ms = modified.as_deref().and_then(parse_rfc3339_ms).unwrap_or(0);
            recent.insert((Reverse(updated_ms), id));
            if recent.len() > RECENT {
                recent.pop_last();
            }
        }
    }
    let sql = format!(
        "SELECT {title}, {preview}, {steps}, {folders} FROM {TABLE} WHERE conversation_id = ?1",
        title = col("title"),
        preview = col("preview"),
        steps = col("step_count"),
        folders = col("workspace_uris"),
    );
    let mut stmt = conn.prepare(&sql)?;
    let mut entries = Vec::with_capacity(recent.len());
    for (Reverse(updated_ms), id) in recent {
        let (title, preview, steps, folders) = stmt.query_row([&id], |row| {
            Ok((
                row.get::<_, Option<String>>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, Option<i64>>(2)?,
                row.get::<_, Option<String>>(3)?,
            ))
        })?;
        let (title, title_source) = match title.as_deref().and_then(title_line) {
            Some(title) => (Some(title), Some(TitleSource::Ai)),
            None => {
                let typed = preview.as_deref().and_then(title_line);
                let source = typed.as_ref().map(|_| TitleSource::Prompt);
                (typed, source)
            }
        };
        entries.push(ChatEntry {
            harness: AdapterKind::Antigravity,
            session_id: id,
            title,
            title_source,
            cwd: folders.as_deref().and_then(first_folder),
            created_ms: None,
            updated_ms,
            message_count: steps.and_then(|steps| u64::try_from(steps).ok()),
            source_path: db.to_path_buf(),
            originator: None,
            archived: false,
            resume: Resume::Adopt,
        });
    }
    Ok(entries)
}

/// The first local folder of `workspace_uris`, a JSON list of `file://` URIs.
fn first_folder(uris: &str) -> Option<String> {
    let uris: Value = serde_json::from_str(uris).ok()?;
    uris.as_array()?.iter().filter_map(Value::as_str).find_map(file_uri_path)
}

/// The path of a `file://` URI with no host, its percent escapes decoded.
pub(super) fn file_uri_path(uri: &str) -> Option<String> {
    let path = uri.strip_prefix("file://")?;
    if !path.starts_with('/') {
        return None;
    }
    let bytes = path.as_bytes();
    if memchr::memchr(b'%', bytes).is_none() {
        return (!path.is_empty()).then(|| path.to_owned());
    }
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0usize;
    while let Some(&byte) = bytes.get(at) {
        let hex = |byte: u8| char::from(byte).to_digit(16).and_then(|d| u8::try_from(d).ok());
        match (
            byte,
            bytes.get(at.saturating_add(1)).copied().and_then(hex),
            bytes.get(at.saturating_add(2)).copied().and_then(hex),
        ) {
            (b'%', Some(high), Some(low)) => {
                out.push((high << 4) | low);
                at = at.saturating_add(3);
            }
            (byte, _, _) => {
                out.push(byte);
                at = at.saturating_add(1);
            }
        }
    }
    String::from_utf8(out).ok().filter(|path| !path.is_empty())
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    role(false, matches!(parts, [name] if *name == DB || *name == "conversation_summaries.db-wal"))
}

#[cfg(test)]
#[path = "antigravity_tests.rs"]
mod tests;
