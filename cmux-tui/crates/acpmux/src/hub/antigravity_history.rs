//! Turn and tool-call timestamps from Google Antigravity's conversation SQLite database.
//!
//! ACP `session/load` replays a conversation's past without timestamps, so logging the replay
//! with wall-clock `now` collapses every adopted turn to ~0 ms (`Worked for 0s`). Antigravity
//! stores each conversation step in `<store>/conversations/<agent_session_id>.db`, table `steps`,
//! where `metadata` is a protobuf message carrying `created_at` (field 1,
//! `google.protobuf.Timestamp`) and `completed_at` (field 8, `google.protobuf.Timestamp`).
//!
//! This module reads that database strictly read-only (never locking or creating WAL sidecar
//! files) and aligns its turns and tool calls to the turns `load_history` collected from the
//! replay. Any missing, unreadable, or malformed database falls back cleanly to `None` so
//! `load_history` marks the turn `untimed` instead of claiming 0 s.

use super::load_history::LoadedTurn;
use super::{Hub, Session};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// `steps.step_type` for a person's prompt (`USER_INPUT`).
const STEP_USER_INPUT: i64 = 14;
/// `steps.step_type` for a model tool call carrying `toolCallId` at `step_payload` field 5->4->1.
const STEP_TOOL_CALL: i64 = 132;
/// All the time a chat's load waits for the times, over every store looked in, so a huge, locked or
/// hung store never stalls it.
// timeout: matches cmux-chat-index read-only SQLite deadline; past it falls back cleanly to untimed.
const SQLITE_DEADLINE: Duration = Duration::from_secs(2);

/// Recovered wall-clock timestamps (ms since Unix epoch) for one replayed turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct TurnTiming {
    pub started_at: u64,
    pub ended_at: u64,
    /// Per-`toolCallId` `(started_at, ended_at)` in ms.
    pub tools: HashMap<String, (Option<u64>, Option<u64>)>,
}

/// One turn reconstructed from `steps` in an Antigravity conversation `.db`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(super) struct DbTurn {
    pub prompt: String,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub tools: HashMap<String, (Option<u64>, Option<u64>)>,
}

/// Normalizes white space for prompt comparison, matching `load_history::words`.
fn words(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Decodes a base-128 protobuf varint from `buf` starting at `*pos`.
fn decode_varint(buf: &[u8], pos: &mut usize) -> Option<u64> {
    let mut val: u64 = 0;
    for shift in (0u32..64u32).step_by(7) {
        let &byte = buf.get(*pos)?;
        *pos = pos.checked_add(1)?;
        val |= u64::from(byte & 0x7f).checked_shl(shift)?;
        if byte & 0x80 == 0 {
            return Some(val);
        }
    }
    // 10th byte (bits 63..70): only bit 0 is valid in a 64-bit varint.
    let &byte = buf.get(*pos)?;
    *pos = pos.checked_add(1)?;
    if byte & 0x80 != 0 || byte > 1 {
        return None;
    }
    val |= u64::from(byte) << 63;
    Some(val)
}

enum ProtoField<'a> {
    Varint(u64),
    Bytes(&'a [u8]),
    Skipped,
}

/// Reads the next `(field_number, field_value)` from a protobuf message slice.
fn next_field<'a>(buf: &'a [u8], pos: &mut usize) -> Option<(u32, ProtoField<'a>)> {
    if *pos >= buf.len() {
        return None;
    }
    let tag = decode_varint(buf, pos)?;
    let field_num = u32::try_from(tag >> 3).ok()?;
    if field_num == 0 {
        return None;
    }
    match tag & 7 {
        0 => Some((field_num, ProtoField::Varint(decode_varint(buf, pos)?))),
        1 => {
            *pos = pos.checked_add(8)?;
            if *pos > buf.len() {
                return None;
            }
            Some((field_num, ProtoField::Skipped))
        }
        2 => {
            let len = usize::try_from(decode_varint(buf, pos)?).ok()?;
            let end = pos.checked_add(len)?;
            let slice = buf.get(*pos..end)?;
            *pos = end;
            Some((field_num, ProtoField::Bytes(slice)))
        }
        5 => {
            *pos = pos.checked_add(4)?;
            if *pos > buf.len() {
                return None;
            }
            Some((field_num, ProtoField::Skipped))
        }
        _ => None,
    }
}

/// Decodes a `google.protobuf.Timestamp` (`seconds` field 1, `nanos` field 2) into Unix ms.
pub(super) fn parse_timestamp_ms(buf: &[u8]) -> Option<u64> {
    let mut pos = 0;
    let mut seconds: Option<i64> = None;
    let mut nanos: i64 = 0;
    while let Some((field, val)) = next_field(buf, &mut pos) {
        if let ProtoField::Varint(raw) = val {
            match field {
                1 => seconds = Some(raw.cast_signed()),
                2 => nanos = raw.cast_signed(),
                _ => {}
            }
        }
    }
    let sec = u64::try_from(seconds.filter(|&s| s > 0)?).ok()?;
    let nanos_u64 = u64::try_from(nanos).ok().filter(|&n| n < 1_000_000_000)?;
    sec.checked_mul(1_000)?.checked_add(nanos_u64 / 1_000_000)
}

/// Extracts `(created_at_ms, completed_at_ms)` from a `steps.metadata` protobuf blob.
/// Field 1 is `created_at` and field 8 is `completed_at`.
pub(super) fn parse_step_timestamps(meta: &[u8]) -> (Option<u64>, Option<u64>) {
    let mut pos = 0;
    let mut created = None;
    let mut completed = None;
    while let Some((field, val)) = next_field(meta, &mut pos) {
        if let ProtoField::Bytes(slice) = val {
            match field {
                1 => created = parse_timestamp_ms(slice),
                8 => completed = parse_timestamp_ms(slice),
                _ => {}
            }
        }
    }
    (created, completed)
}

/// Extracts a person's prompt text from a `USER_INPUT` (`step_type = 14`) `step_payload` blob.
/// `UserInputStep` sits at field 19, with structured text items at field 3 (each text at field 1)
/// and fallback `user_response` text at field 2.
fn parse_user_prompt(payload: &[u8]) -> String {
    let mut pos = 0;
    while let Some((field, val)) = next_field(payload, &mut pos) {
        if field == 19
            && let ProtoField::Bytes(user_input) = val
        {
            let mut inner = 0;
            let mut fallback = String::new();
            let mut parts = String::new();
            while let Some((f2, v2)) = next_field(user_input, &mut inner) {
                if let ProtoField::Bytes(slice) = v2 {
                    match f2 {
                        2 => {
                            if let Ok(text) = std::str::from_utf8(slice)
                                && !crate::prompt_context::is_context_text(text)
                            {
                                fallback = text.to_owned();
                            }
                        }
                        3 => {
                            let mut item_pos = 0;
                            while let Some((f3, v3)) = next_field(slice, &mut item_pos) {
                                if f3 == 1
                                    && let ProtoField::Bytes(text_bytes) = v3
                                    && let Ok(text) = std::str::from_utf8(text_bytes)
                                    && !crate::prompt_context::is_context_text(text)
                                {
                                    parts.push_str(text);
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
            return if !parts.is_empty() { parts } else { fallback };
        }
    }
    String::new()
}

/// Extracts `toolCallId` from a tool-call (`step_type = 132`) `step_payload` blob (field 5->4->1).
fn parse_tool_call_id(payload: &[u8]) -> Option<String> {
    let mut p1 = 0;
    while let Some((f1, v1)) = next_field(payload, &mut p1) {
        if f1 == 5
            && let ProtoField::Bytes(step_data) = v1
        {
            let mut p2 = 0;
            while let Some((f2, v2)) = next_field(step_data, &mut p2) {
                if f2 == 4
                    && let ProtoField::Bytes(call) = v2
                {
                    let mut p3 = 0;
                    while let Some((f3, v3)) = next_field(call, &mut p3) {
                        if f3 == 1
                            && let ProtoField::Bytes(id) = v3
                        {
                            return std::str::from_utf8(id)
                                .ok()
                                .filter(|s| !s.is_empty())
                                .map(str::to_owned);
                        }
                    }
                }
            }
        }
    }
    None
}

/// Whether the read that `began` then has had its time.
fn spent(began: Instant) -> bool {
    began.elapsed() >= SQLITE_DEADLINE
}

/// Opens a harness SQLite file strictly read-only without creating `-shm` or taking write locks,
/// following `cmux-chat-index/src/sqlite.rs`. Its queries stop once the read that `began` is
/// [`spent`].
fn open_read_only(path: &Path, began: Instant) -> rusqlite::Result<Connection> {
    let sidecar = |suffix: &str| {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        PathBuf::from(name).exists()
    };
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY
        | OpenFlags::SQLITE_OPEN_NO_MUTEX
        | OpenFlags::SQLITE_OPEN_URI;
    let query = match (sidecar("-wal"), sidecar("-shm")) {
        // The agent has it open. `readonly_shm`: should it close between the look above and the
        // open below, SQLite refuses rather than make a new `-shm`.
        (true, true) => "readonly_shm=1",
        (true, false) => {
            return Err(rusqlite::Error::SqliteFailure(
                rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CANTOPEN),
                Some("a WAL without its shared-memory file; opening would create it".to_owned()),
            ));
        }
        (false, _) => "immutable=1",
    };
    let conn =
        Connection::open_with_flags(crate::adopt_antigravity::sqlite_uri(path, query), flags)?;
    conn.busy_timeout(SQLITE_DEADLINE.saturating_sub(began.elapsed()))?;
    conn.pragma_update(None, "query_only", true)?;
    conn.progress_handler(1_000, Some(move || spent(began)))?;
    Ok(conn)
}

/// Reads per-turn timestamps and tool-call timestamps from an Antigravity conversation `.db`.
/// Returns `None` if the file is missing, unreadable, malformed, or lacks the `steps` table, and
/// when the read that `began` is [`spent`].
pub(super) fn read_db_turns(path: &Path, began: Instant) -> Option<Vec<DbTurn>> {
    if spent(began) || !path.is_file() {
        return None;
    }
    let conn = open_read_only(path, began).ok()?;
    let mut stmt = conn
        .prepare(
            "SELECT step_type, metadata, \
             CASE WHEN step_type IN (14, 132) THEN step_payload ELSE NULL END \
             FROM steps ORDER BY idx",
        )
        .ok()?;
    let mut rows = stmt.query([]).ok()?;
    let mut out: Vec<DbTurn> = Vec::new();
    let mut in_prompt = false;
    while let Some(row) = rows.next().ok()? {
        // The handler counts SQLite's steps, and one step can read a very large payload.
        if spent(began) {
            return None;
        }
        let step_type: i64 = row.get(0).ok()?;
        let meta = row.get_ref(1).ok().and_then(|v| v.as_bytes().ok());
        let payload = row.get_ref(2).ok().and_then(|v| v.as_bytes().ok());
        let (created, completed) = meta.map_or((None, None), parse_step_timestamps);

        if step_type == STEP_USER_INPUT {
            let prompt = payload.map(parse_user_prompt).unwrap_or_default();
            if !in_prompt {
                out.push(DbTurn {
                    prompt,
                    started_at: created,
                    // Only the agent's steps end a turn: a prompt alone says nothing of how long
                    // its answer took.
                    ended_at: None,
                    tools: HashMap::new(),
                });
            } else if let Some(turn) = out.last_mut() {
                if !prompt.is_empty() {
                    if !turn.prompt.is_empty() {
                        turn.prompt.push(' ');
                    }
                    turn.prompt.push_str(&prompt);
                }
                if turn.started_at.is_none() {
                    turn.started_at = created;
                }
            }
            in_prompt = true;
            continue;
        }

        in_prompt = false;
        if out.is_empty() {
            out.push(DbTurn::default());
        }
        let Some(turn) = out.last_mut() else {
            continue;
        };
        if turn.started_at.is_none() {
            turn.started_at = created;
        }
        for ts in [created, completed].into_iter().flatten() {
            turn.ended_at = Some(turn.ended_at.map_or(ts, |prev| prev.max(ts)));
        }
        if step_type == STEP_TOOL_CALL
            && let Some(id) = payload.and_then(parse_tool_call_id)
        {
            turn.tools.insert(id, (created, completed));
        }
    }
    Some(out)
}

/// All `toolCallId`s present in a replayed `LoadedTurn`.
fn turn_tool_ids(turn: &LoadedTurn) -> Vec<&str> {
    let mut ids = Vec::new();
    for (_, msg) in &turn.updates {
        if let Some(id) = msg
            .get("params")
            .and_then(|p| p.get("update"))
            .and_then(|u| u.get("toolCallId"))
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
        {
            ids.push(id);
        }
    }
    ids
}

/// Aligns replayed `loaded` turns to `db` turns, returning per-turn timestamps where matched.
///
/// Tool-call IDs are globally unique anchors; remaining turns (such as 0-tool turns) are matched
/// by normalized prompt within each anchor-bounded segment, scanning from the newest end so
/// repeated prompts land on the right occurrence.
pub(super) fn match_timings(loaded: &[LoadedTurn], db: &[DbTurn]) -> Vec<Option<TurnTiming>> {
    if loaded.is_empty() || db.is_empty() {
        return vec![None; loaded.len()];
    }
    let db_prompts: Vec<String> = db.iter().map(|t| words(&t.prompt)).collect();
    let loaded_prompts: Vec<String> = loaded.iter().map(|t| words(&t.prompt)).collect();

    // Map each toolCallId in the DB to its DB turn index.
    let mut tool_to_db: HashMap<&str, usize> = HashMap::new();
    for (j, turn) in db.iter().enumerate() {
        for id in turn.tools.keys() {
            tool_to_db.entry(id.as_str()).or_insert(j);
        }
    }

    // Pass 1: anchor turns that share a unique toolCallId, keeping strictly increasing DB indices.
    let mut assigned: Vec<Option<usize>> = vec![None; loaded.len()];
    let mut last_db: Option<usize> = None;
    for (i, turn) in loaded.iter().enumerate() {
        let min_db = last_db.map_or(0, |j| j.saturating_add(1));
        let found = turn_tool_ids(turn)
            .into_iter()
            .filter_map(|id| tool_to_db.get(id).copied())
            .find(|&j| j >= min_db);
        if let Some(j) = found {
            if let Some(slot) = assigned.get_mut(i) {
                *slot = Some(j);
            }
            last_db = Some(j);
        }
    }

    // Pass 2: fill each unanchored segment bounded by consecutive anchors (plus prefix/suffix).
    let anchors: Vec<(usize, usize)> =
        assigned.iter().enumerate().filter_map(|(i, j)| j.map(|j| (i, j))).collect();
    let mut segments: Vec<(usize, usize, usize, usize, bool)> = Vec::new();
    let mut prev_l = 0;
    let mut prev_d = 0;
    for &(li, dj) in &anchors {
        if li > prev_l && dj > prev_d {
            segments.push((prev_l, li, prev_d, dj, prev_l > 0));
        }
        prev_l = li.saturating_add(1);
        prev_d = dj.saturating_add(1);
    }
    if prev_l < loaded.len() && prev_d < db.len() {
        segments.push((prev_l, loaded.len(), prev_d, db.len(), false));
    }

    for (l_start, l_end, d_start, d_end, is_middle) in segments {
        // Reverse-match by normalized prompt within [d_start, d_end).
        let mut upper = d_end;
        for i in (l_start..l_end).rev() {
            let Some(want) = loaded_prompts.get(i).filter(|w| !w.is_empty()) else {
                continue;
            };
            if let Some(j) =
                (d_start..upper).rev().find(|&j| db_prompts.get(j).is_some_and(|p| p == want))
            {
                if let Some(slot) = assigned.get_mut(i) {
                    *slot = Some(j);
                }
                upper = j;
            }
        }
        // An exact-length middle segment (or whole-conversation prompt-less turn) fills
        // image-only / prompt-less turns positionally between its anchors.
        let l_span = l_end.saturating_sub(l_start);
        let d_span = d_end.saturating_sub(d_start);
        if l_span == d_span && (is_middle || (anchors.is_empty() && loaded.len() == db.len())) {
            for offset in 0..l_span {
                let i = l_start.saturating_add(offset);
                let j = d_start.saturating_add(offset);
                let empty_or_same = loaded_prompts.get(i).is_some_and(|lp| {
                    lp.is_empty() || db_prompts.get(j).is_some_and(|dp| lp == dp)
                });
                if let Some(slot) = assigned.get_mut(i)
                    && slot.is_none()
                    && empty_or_same
                {
                    *slot = Some(j);
                }
            }
        } else if l_start == 0
            && d_start == 0
            && assigned.first().is_some_and(Option::is_none)
            && loaded_prompts.first().is_some_and(String::is_empty)
            && db_prompts.first().is_some_and(String::is_empty)
            && !assigned.get(1..).is_some_and(|rest| rest.contains(&Some(0)))
            && let Some(first) = assigned.first_mut()
        {
            // Prompt-less opening turn (e.g. conversation started with a system/subagent step).
            *first = Some(0);
        }
    }

    assigned
        .into_iter()
        .map(|slot| {
            let turn = db.get(slot?)?;
            let started_at = turn.started_at?;
            let ended_at = turn.ended_at.filter(|&ended| ended >= started_at)?;
            Some(TurnTiming { started_at, ended_at, tools: turn.tools.clone() })
        })
        .collect()
}

impl Hub {
    /// Candidate Antigravity conversation `.db` paths for `session` and `agent_sid`, in priority
    /// order. Empty for non-Antigravity sessions or unsafe session IDs.
    async fn antigravity_db_paths(&self, session: &Session, agent_sid: &str) -> Vec<PathBuf> {
        if !crate::adopt::is_bare_id(agent_sid)
            || !session.read_meta(super::stream::is_antigravity_meta)
        {
            return Vec::new();
        }
        let mut homes = self.antigravity_homes_for(session).await;
        // Also check the Desktop app store (`~/.gemini/antigravity`) only when running against
        // the real default harness home (never leaking into test fixture stores).
        let default_antigravity = crate::adopt::HarnessHomes::from_env().antigravity;
        if self.harness_homes().antigravity == default_antigravity
            && let Some(home) = dirs::home_dir()
        {
            let gui = home.join(".gemini").join("antigravity");
            if !homes.contains(&gui) {
                homes.push(gui);
            }
        }
        let file = format!("{agent_sid}.db");
        homes.into_iter().map(|h| h.join("conversations").join(&file)).collect()
    }

    /// The turns Antigravity's own store has for `session`, with their times. Empty when it has none
    /// that can be read, and after [`SQLITE_DEADLINE`]: the caller waits no longer, also for a disk
    /// that does not answer. The scan runs off the async runtime.
    pub(super) async fn antigravity_db_turns(
        &self,
        session: &Session,
        agent_sid: &str,
    ) -> Vec<DbTurn> {
        let began = Instant::now();
        let read = async {
            let paths = self.antigravity_db_paths(session, agent_sid).await;
            if paths.is_empty() {
                return None;
            }
            tokio::task::spawn_blocking(move || {
                paths
                    .into_iter()
                    .find_map(|p| read_db_turns(&p, began).filter(|turns| !turns.is_empty()))
            })
            .await
            .ok()
            .flatten()
        };
        tokio::time::timeout(SQLITE_DEADLINE, read).await.ok().flatten().unwrap_or_default()
    }
}
