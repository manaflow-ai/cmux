//! Read-only Antigravity conversation SQLite enrichment for adopted/loaded chats
//! (`hub/load_history.rs`).
//!
//! `agy acp`'s `session/load` replays conversation updates without timestamps and omits compacted
//! (`status == 5`) tool call steps. When the conversation's local SQLite store
//! (`~/.gemini/antigravity-cli/conversations/<agentSessionId>.db`) is present on disk, we open
//! it read-only, parse the protobuf `steps` rows with a bounds-checked wire reader (zero panics),
//! recover real per-turn and per-step Unix ms timestamps, and synthesize completed `tool_call` +
//! `tool_call_update` records for compacted tool steps omitted from the ACP replay.

use super::load_history::LoadedTurn;
use super::{Hub, Session};
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::Duration;

const STEP_USER_PROMPT: i64 = 14;
const STEP_TOOL_CALL: i64 = 132;
const STATUS_COMPACTED: i64 = 5;

/// Cap synthesized compacted tools per turn so an enormous compacted turn cannot bloat the log.
const MAX_COMPACTED_TOOLS: usize = 400;
/// Cap synthesized `rawOutput` text preview per compacted tool call.
const MAX_OUTPUT_BYTES: usize = 512;
/// Minimum plausible Unix timestamp in seconds (2001-09-09) so non-timestamp varints are ignored.
const MIN_UNIX_SECS: u64 = 1_000_000_000;

/// Enriches `turns` in place from Antigravity's local SQLite store when `session` is an
/// Antigravity chat and its conversation `.db` file exists. Best-effort: any missing file,
/// SQLite error, or malformed protobuf blob silently leaves the affected turn untouched.
pub(super) fn enrich_session(
    hub: &Hub,
    session: &Session,
    agent_sid: &str,
    turns: &mut [LoadedTurn],
) {
    if turns.is_empty() || !crate::adopt::is_bare_id(agent_sid) {
        return;
    }
    let is_agy = session.read_meta(super::stream::is_antigravity_meta);
    if !is_agy {
        return;
    }
    let store = hub.harness_homes.lock().unwrap_or_else(|e| e.into_inner()).antigravity.clone();
    let db_path = store.join("conversations").join(format!("{agent_sid}.db"));
    if !db_path.is_file() {
        return;
    }
    enrich_from_db(&db_path, agent_sid, turns);
}

/// Core enrichment entry point, taking an explicit SQLite path for direct unit testing.
pub(super) fn enrich_from_db(db_path: &Path, agent_sid: &str, turns: &mut [LoadedTurn]) {
    if turns.is_empty() {
        return;
    }
    let Some(db_turns) = read_db_turns(db_path) else {
        return;
    };
    if db_turns.is_empty() {
        return;
    }
    let matches = match_turns(turns, &db_turns);
    for (loaded, matched) in turns.iter_mut().zip(matches) {
        let Some(db_idx) = matched else {
            continue;
        };
        apply_turn(loaded, &db_turns[db_idx], agent_sid);
    }
}

#[derive(Debug, Default)]
struct DbTurn {
    prompt_joined: String,
    prompt_spaced: String,
    started_at: Option<u64>,
    ended_at: Option<u64>,
    tools: Vec<DbToolCall>,
}

#[derive(Debug)]
struct DbToolCall {
    call_id: String,
    tool_name: String,
    status: i64,
    started_at: Option<u64>,
    ended_at: Option<u64>,
    summary: CompactedToolSummary,
}

#[derive(Debug, Default)]
struct CompactedToolSummary {
    verb: Option<String>,
    category: Option<String>,
    label: Option<String>,
    path: Option<String>,
    command: Option<String>,
    cwd: Option<String>,
    exit_code: Option<i64>,
    output: Option<String>,
}

fn read_db_turns(db_path: &Path) -> Option<Vec<DbTurn>> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(db_path, flags).ok()?;
    let _ = conn.busy_timeout(Duration::from_millis(200));
    let mut stmt = conn
        .prepare("SELECT idx, step_type, status, metadata, step_payload FROM steps ORDER BY idx")
        .ok()?;
    let rows = stmt
        .query_map([], |row| {
            let idx: i64 = row.get(0)?;
            let step_type: i64 = row.get(1)?;
            let status: i64 = row.get(2)?;
            let metadata: Option<Vec<u8>> = row.get(3)?;
            let payload: Option<Vec<u8>> = row.get(4)?;
            Ok((idx, step_type, status, metadata, payload))
        })
        .ok()?;

    let mut turns: Vec<DbTurn> = Vec::new();
    for row in rows {
        let Ok((idx, step_type, status, metadata, payload)) = row else {
            continue;
        };
        let meta = metadata.as_deref().map(parse_step_meta).unwrap_or_default();
        if step_type == STEP_USER_PROMPT {
            let (prompt_joined, prompt_spaced) =
                payload.as_deref().map(parse_prompt_text).unwrap_or_default();
            let mut turn = DbTurn {
                prompt_joined,
                prompt_spaced,
                started_at: meta.created_at.or_else(|| meta.min_ts()),
                ended_at: meta.max_ts(),
                tools: Vec::new(),
            };
            note_turn_times(&mut turn, &meta);
            turns.push(turn);
            continue;
        }
        let Some(turn) = turns.last_mut() else {
            continue;
        };
        note_turn_times(turn, &meta);
        if step_type == STEP_TOOL_CALL {
            let call_id = meta.call_id.unwrap_or_else(|| format!("agy-step-{idx}"));
            let tool_name = meta.tool_name.unwrap_or_else(|| "tool".to_owned());
            let started_at = meta.started_at.or(meta.created_at);
            let ended_at = meta.completed_at.or(meta.f7_at).or(started_at);
            let summary = if status == STATUS_COMPACTED {
                payload.as_deref().map(parse_compacted_tool_summary).unwrap_or_default()
            } else {
                CompactedToolSummary::default()
            };
            turn.tools.push(DbToolCall {
                call_id,
                tool_name,
                status,
                started_at,
                ended_at,
                summary,
            });
        }
    }
    Some(turns)
}

fn note_turn_times(turn: &mut DbTurn, meta: &StepMeta) {
    if let Some(lo) = meta.min_ts() {
        turn.started_at = Some(turn.started_at.map_or(lo, |cur| cur.min(lo)));
    }
    if let Some(hi) = meta.max_ts() {
        turn.ended_at = Some(turn.ended_at.map_or(hi, |cur| cur.max(hi)));
    }
}

/// Aligns `loaded` turns to indices in `db_turns`, preserving order and avoiding mis-attribution.
fn match_turns(loaded: &[LoadedTurn], db_turns: &[DbTurn]) -> Vec<Option<usize>> {
    // Fast path: exact contiguous suffix alignment (standard `MAX_TURNS` or `first_unshown` slice).
    if db_turns.len() >= loaded.len() {
        let offset = db_turns.len() - loaded.len();
        let all_ok =
            loaded.iter().enumerate().all(|(i, lt)| turns_compatible(lt, &db_turns[offset + i]));
        if all_ok {
            return (offset..db_turns.len()).map(Some).collect();
        }
    }
    // General monotonic forward match by normalized prompt or shared toolCallId.
    let mut out = vec![None; loaded.len()];
    let mut cursor = 0usize;
    for (i, lt) in loaded.iter().enumerate() {
        if let Some(rel) = db_turns[cursor..].iter().position(|dt| turns_match_strict(lt, dt)) {
            let found = cursor + rel;
            out[i] = Some(found);
            cursor = found + 1;
        }
    }
    out
}

fn normalize_words(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn prompt_matches(loaded_prompt: &str, db: &DbTurn) -> bool {
    let want = normalize_words(loaded_prompt);
    if want.is_empty() {
        return false;
    }
    let joined = normalize_words(&db.prompt_joined);
    if !joined.is_empty() && joined == want {
        return true;
    }
    let spaced = normalize_words(&db.prompt_spaced);
    !spaced.is_empty() && spaced == want
}

fn shares_tool_call(loaded: &LoadedTurn, db: &DbTurn) -> bool {
    if db.tools.is_empty() {
        return false;
    }
    let db_ids: HashSet<&str> = db.tools.iter().map(|t| t.call_id.as_str()).collect();
    loaded.updates.iter().any(|(_, msg)| {
        msg.pointer("/params/update/toolCallId")
            .and_then(Value::as_str)
            .is_some_and(|id| db_ids.contains(id))
    })
}

fn turns_match_strict(loaded: &LoadedTurn, db: &DbTurn) -> bool {
    prompt_matches(&loaded.prompt, db) || shares_tool_call(loaded, db)
}

fn turns_compatible(loaded: &LoadedTurn, db: &DbTurn) -> bool {
    if loaded.prompt.trim().is_empty() {
        // Promptless leading turn only aligns if it shares a tool call or DB turn is also empty.
        db.prompt_joined.trim().is_empty() || shares_tool_call(loaded, db)
    } else {
        turns_match_strict(loaded, db)
    }
}

fn apply_turn(loaded: &mut LoadedTurn, db: &DbTurn, agent_sid: &str) {
    let started = db.started_at;
    let ended = match (started, db.ended_at) {
        (Some(s), Some(e)) => Some(e.max(s)),
        (s, e) => e.or(s),
    };
    loaded.started_at = started;
    loaded.ended_at = ended;

    let tool_times: HashMap<&str, (Option<u64>, Option<u64>)> =
        db.tools.iter().map(|t| (t.call_id.as_str(), (t.started_at, t.ended_at))).collect();

    let existing_ids: HashSet<String> = loaded
        .updates
        .iter()
        .filter_map(|(_, msg)| {
            msg.pointer("/params/update/toolCallId").and_then(Value::as_str).map(ToOwned::to_owned)
        })
        .collect();

    // Synthesize compacted (`status == 5`) tool calls that `agy acp` omitted from `session/load`.
    let compacted: Vec<&DbToolCall> = db
        .tools
        .iter()
        .filter(|t| t.status == STATUS_COMPACTED && !existing_ids.contains(&t.call_id))
        .collect();
    let skip = compacted.len().saturating_sub(MAX_COMPACTED_TOOLS);

    let mut new_updates: Vec<(&'static str, Value)> =
        Vec::with_capacity((compacted.len() - skip) * 2 + loaded.updates.len());
    let mut new_times: Vec<Option<u64>> = Vec::with_capacity(new_updates.capacity());

    for tool in &compacted[skip..] {
        let start_at = tool.started_at.or(started);
        let end_at = tool.ended_at.or(start_at).or(ended);
        let (call_msg, update_msg) = synthesize_tool_pair(agent_sid, tool);
        new_updates.push(("tool_call", call_msg));
        new_times.push(start_at);
        new_updates.push(("tool_call_update", update_msg));
        new_times.push(end_at);
    }

    for (kind, msg) in loaded.updates.drain(..) {
        let ts = match kind {
            "tool_call" => msg
                .pointer("/params/update/toolCallId")
                .and_then(Value::as_str)
                .and_then(|id| tool_times.get(id))
                .and_then(|(s, e)| s.or(*e))
                .or(started),
            "tool_call_update" => msg
                .pointer("/params/update/toolCallId")
                .and_then(Value::as_str)
                .and_then(|id| tool_times.get(id))
                .and_then(|(s, e)| e.or(*s))
                .or(ended),
            "agent_message_chunk" => ended.or(started),
            _ => started.or(ended),
        };
        new_updates.push((kind, msg));
        new_times.push(ts);
    }

    loaded.updates = new_updates;
    loaded.update_times = new_times;
}

fn synthesize_tool_pair(agent_sid: &str, tool: &DbToolCall) -> (Value, Value) {
    let kind = acp_tool_kind(&tool.tool_name, tool.summary.category.as_deref());
    let title = tool_title(tool);

    let mut call_update = json!({
        "sessionUpdate": "tool_call",
        "toolCallId": tool.call_id,
        "title": title,
        "kind": kind,
        "status": "in_progress",
    });
    if let Some(raw_input) = tool_raw_input(tool) {
        call_update["rawInput"] = raw_input;
    }
    if let Some(path) = tool.summary.path.as_deref() {
        call_update["locations"] = json!([{"path": path}]);
    }

    let mut done_update = json!({
        "sessionUpdate": "tool_call_update",
        "toolCallId": tool.call_id,
        "status": "completed",
    });
    if let Some(raw_output) = tool_raw_output(tool) {
        done_update["rawOutput"] = raw_output;
    }

    let wrap = |update: Value| {
        json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": agent_sid, "update": update},
        })
    };
    (wrap(call_update), wrap(done_update))
}

fn acp_tool_kind(tool_name: &str, category: Option<&str>) -> &'static str {
    match tool_name {
        "run_command" => "execute",
        "read_file" | "view_file" | "view_file_outline" | "view_code_item" => "read",
        "edit_file" | "write_file" | "multi_replace_file_content" | "replace_file_content" => {
            "edit"
        }
        "search_web" | "grep_search" | "find_by_name" | "list_dir" => "search",
        _ => match category {
            Some("terminal") => "execute",
            Some("files") => "read",
            Some("edits") => "edit",
            Some("web") => "search",
            _ => "other",
        },
    }
}

fn tool_title(tool: &DbToolCall) -> String {
    if let Some(label) = tool.summary.label.as_deref().filter(|s| !s.is_empty()) {
        if let Some(verb) = tool.summary.verb.as_deref().filter(|s| !s.is_empty()) {
            return format!("{verb} {label}");
        }
        return label.to_owned();
    }
    if let Some(path) = tool.summary.path.as_deref().filter(|s| !s.is_empty()) {
        let base = Path::new(path).file_name().and_then(|s| s.to_str()).unwrap_or(path);
        if let Some(verb) = tool.summary.verb.as_deref().filter(|s| !s.is_empty()) {
            return format!("{verb} {base}");
        }
        return format!("{} {base}", tool.tool_name);
    }
    if let Some(cmd) = tool.summary.command.as_deref().filter(|s| !s.is_empty()) {
        let short: String = cmd.chars().take(120).collect();
        return short;
    }
    if let Some(verb) = tool.summary.verb.as_deref().filter(|s| !s.is_empty()) {
        return verb.to_owned();
    }
    tool.tool_name.clone()
}

fn tool_raw_input(tool: &DbToolCall) -> Option<Value> {
    let mut map = serde_json::Map::new();
    if let Some(cmd) = tool.summary.command.as_deref().filter(|s| !s.is_empty()) {
        map.insert("command".to_owned(), Value::String(cmd.to_owned()));
    }
    if let Some(cwd) = tool.summary.cwd.as_deref().filter(|s| !s.is_empty()) {
        map.insert("cwd".to_owned(), Value::String(cwd.to_owned()));
    }
    if let Some(path) = tool.summary.path.as_deref().filter(|s| !s.is_empty()) {
        map.insert("path".to_owned(), Value::String(path.to_owned()));
    }
    if let Some(label) = tool.summary.label.as_deref().filter(|s| !s.is_empty())
        && map.is_empty()
    {
        map.insert("summary".to_owned(), Value::String(label.to_owned()));
    }
    (!map.is_empty()).then_some(Value::Object(map))
}

fn tool_raw_output(tool: &DbToolCall) -> Option<Value> {
    let mut map = serde_json::Map::new();
    if let Some(code) = tool.summary.exit_code {
        map.insert("exit_code".to_owned(), json!(code));
    }
    if let Some(output) = tool.summary.output.as_deref().filter(|s| !s.is_empty()) {
        map.insert("output".to_owned(), Value::String(truncate_utf8(output, MAX_OUTPUT_BYTES)));
    }
    (!map.is_empty()).then_some(Value::Object(map))
}

fn truncate_utf8(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_owned();
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

// ---------------------------------------------------------------------------
// Zero-dependency, bounds-checked protobuf wire reader (never panics)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum WireValue<'a> {
    Varint(u64),
    Bytes(&'a [u8]),
    Fixed64,
    Fixed32,
}

#[derive(Debug, Clone, Copy)]
struct Field<'a> {
    num: u32,
    wire: WireValue<'a>,
}

fn read_varint(buf: &[u8], pos: &mut usize) -> Option<u64> {
    let mut value = 0u64;
    let mut shift = 0u32;
    while *pos < buf.len() {
        let byte = buf[*pos];
        *pos += 1;
        if shift >= 64 {
            return None;
        }
        value |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Some(value);
        }
        shift += 7;
    }
    None
}

fn parse_fields(buf: &[u8]) -> Vec<Field<'_>> {
    let mut fields = Vec::new();
    let mut pos = 0usize;
    while pos < buf.len() {
        let Some(tag) = read_varint(buf, &mut pos) else {
            break;
        };
        let num = u32::try_from(tag >> 3).unwrap_or(0);
        if num == 0 {
            break;
        }
        match tag & 7 {
            0 => {
                let Some(v) = read_varint(buf, &mut pos) else {
                    break;
                };
                fields.push(Field { num, wire: WireValue::Varint(v) });
            }
            1 => {
                if buf.len().saturating_sub(pos) < 8 {
                    break;
                }
                pos += 8;
                fields.push(Field { num, wire: WireValue::Fixed64 });
            }
            2 => {
                let Some(len_u64) = read_varint(buf, &mut pos) else {
                    break;
                };
                let Ok(len) = usize::try_from(len_u64) else {
                    break;
                };
                if buf.len().saturating_sub(pos) < len {
                    break;
                }
                let slice = &buf[pos..pos + len];
                pos += len;
                fields.push(Field { num, wire: WireValue::Bytes(slice) });
            }
            5 => {
                if buf.len().saturating_sub(pos) < 4 {
                    break;
                }
                pos += 4;
                fields.push(Field { num, wire: WireValue::Fixed32 });
            }
            _ => break,
        }
    }
    fields
}

fn as_utf8(bytes: &[u8]) -> Option<&str> {
    std::str::from_utf8(bytes).ok()
}

/// Parses a `google.protobuf.Timestamp` (`f1`: seconds, `f2`: nanos) into Unix ms.
fn parse_timestamp_ms(buf: &[u8]) -> Option<u64> {
    let mut secs = 0u64;
    let mut nanos = 0u64;
    for field in parse_fields(buf) {
        match (field.num, field.wire) {
            (1, WireValue::Varint(v)) => secs = v,
            (2, WireValue::Varint(v)) => nanos = v,
            _ => {}
        }
    }
    if secs < MIN_UNIX_SECS || nanos >= 1_000_000_000 {
        return None;
    }
    secs.checked_mul(1000)?.checked_add(nanos / 1_000_000)
}

#[derive(Debug, Default)]
struct StepMeta {
    created_at: Option<u64>,
    started_at: Option<u64>,
    f7_at: Option<u64>,
    completed_at: Option<u64>,
    call_id: Option<String>,
    tool_name: Option<String>,
}

impl StepMeta {
    fn all_ts(&self) -> impl Iterator<Item = u64> {
        [self.created_at, self.started_at, self.f7_at, self.completed_at].into_iter().flatten()
    }

    fn min_ts(&self) -> Option<u64> {
        self.all_ts().min()
    }

    fn max_ts(&self) -> Option<u64> {
        self.all_ts().max()
    }
}

fn parse_step_meta(buf: &[u8]) -> StepMeta {
    let mut meta = StepMeta::default();
    for field in parse_fields(buf) {
        let WireValue::Bytes(bytes) = field.wire else {
            continue;
        };
        match field.num {
            1 => meta.created_at = parse_timestamp_ms(bytes),
            4 => {
                for sub in parse_fields(bytes) {
                    if let WireValue::Bytes(text) = sub.wire
                        && let Some(s) = as_utf8(text)
                        && !s.is_empty()
                    {
                        match sub.num {
                            1 => meta.call_id = Some(s.to_owned()),
                            2 => meta.tool_name = Some(s.to_owned()),
                            _ => {}
                        }
                    }
                }
            }
            6 => meta.started_at = parse_timestamp_ms(bytes),
            7 => meta.f7_at = parse_timestamp_ms(bytes),
            8 => meta.completed_at = parse_timestamp_ms(bytes),
            _ => {}
        }
    }
    meta
}

/// Extracts a `step_type == 14` user prompt from `step_payload.f19`, skipping cmux context blocks.
fn parse_prompt_text(payload: &[u8]) -> (String, String) {
    let mut f2_text: Option<String> = None;
    let mut parts: Vec<String> = Vec::new();
    for field in parse_fields(payload) {
        if field.num != 19 {
            continue;
        }
        let WireValue::Bytes(f19) = field.wire else {
            continue;
        };
        for sub in parse_fields(f19) {
            let WireValue::Bytes(bytes) = sub.wire else {
                continue;
            };
            match sub.num {
                2 => {
                    if let Some(s) = as_utf8(bytes)
                        && !crate::prompt_context::is_context_text(s)
                    {
                        f2_text = Some(s.to_owned());
                    }
                }
                3 => {
                    for chunk in parse_fields(bytes) {
                        if chunk.num == 1
                            && let WireValue::Bytes(text) = chunk.wire
                            && let Some(s) = as_utf8(text)
                            && !crate::prompt_context::is_context_text(s)
                        {
                            parts.push(s.to_owned());
                        }
                    }
                }
                _ => {}
            }
        }
    }
    if !parts.is_empty() {
        return (parts.concat(), parts.join(" "));
    }
    let fallback = f2_text.unwrap_or_default();
    (fallback.clone(), fallback)
}

/// Extracts compacted tool call title/path/command/output from `step_payload.f140.f2.f3`.
fn parse_compacted_tool_summary(payload: &[u8]) -> CompactedToolSummary {
    let mut out = CompactedToolSummary::default();
    for field in parse_fields(payload) {
        if field.num != 140 {
            continue;
        }
        let WireValue::Bytes(f140) = field.wire else {
            continue;
        };
        for f140_field in parse_fields(f140) {
            if f140_field.num != 2 {
                continue;
            }
            let WireValue::Bytes(f2) = f140_field.wire else {
                continue;
            };
            for f2_field in parse_fields(f2) {
                if f2_field.num != 3 {
                    continue;
                }
                let WireValue::Bytes(f3) = f2_field.wire else {
                    continue;
                };
                parse_render_summary(f3, &mut out);
            }
        }
    }
    out
}

fn strip_file_uri(uri: &str) -> String {
    uri.strip_prefix("file://").unwrap_or(uri).to_owned()
}

fn parse_render_summary(f3: &[u8], out: &mut CompactedToolSummary) {
    for field in parse_fields(f3) {
        let WireValue::Bytes(bytes) = field.wire else {
            continue;
        };
        match field.num {
            // `update_steps` stores the active step title in f1.
            1 if out.label.is_none() => {
                if let Some(s) = as_utf8(bytes)
                    && !s.trim().is_empty()
                {
                    out.label = Some(s.trim().to_owned());
                }
            }
            5 => {
                if let Some(s) = as_utf8(bytes)
                    && !s.trim().is_empty()
                {
                    out.verb = Some(s.trim().to_owned());
                }
            }
            7 => {
                if let Some(s) = as_utf8(bytes)
                    && !s.trim().is_empty()
                {
                    out.category = Some(s.trim().to_owned());
                }
            }
            9 => parse_summary_chip(bytes, out),
            10 => parse_summary_output(bytes, out),
            _ => {}
        }
    }
}

fn parse_summary_chip(f9: &[u8], out: &mut CompactedToolSummary) {
    for field in parse_fields(f9) {
        let WireValue::Bytes(bytes) = field.wire else {
            continue;
        };
        match field.num {
            1 => {
                if let Some(s) = as_utf8(bytes) {
                    let trimmed = s.trim();
                    if !trimmed.is_empty() && !trimmed.starts_with('·') && out.label.is_none() {
                        out.label = Some(trimmed.to_owned());
                    }
                }
            }
            2 | 4 if out.path.is_none() => {
                for sub in parse_fields(bytes) {
                    if sub.num == 1
                        && let WireValue::Bytes(uri) = sub.wire
                        && let Some(s) = as_utf8(uri)
                        && !s.trim().is_empty()
                    {
                        out.path = Some(strip_file_uri(s.trim()));
                        break;
                    }
                }
            }
            _ => {}
        }
    }
}

fn parse_summary_output(f10: &[u8], out: &mut CompactedToolSummary) {
    for field in parse_fields(f10) {
        match (field.num, field.wire) {
            (1, WireValue::Bytes(bytes)) if out.output.is_none() => {
                if let Some(s) = as_utf8(bytes)
                    && !s.trim().is_empty()
                {
                    out.output = Some(s.to_owned());
                }
            }
            (3, WireValue::Bytes(term)) => {
                for sub in parse_fields(term) {
                    match (sub.num, sub.wire) {
                        (1, WireValue::Bytes(cmd)) => {
                            if let Some(s) = as_utf8(cmd)
                                && !s.is_empty()
                            {
                                out.command = Some(s.to_owned());
                            }
                        }
                        (2, WireValue::Bytes(cwd)) => {
                            if let Some(s) = as_utf8(cwd)
                                && !s.is_empty()
                            {
                                out.cwd = Some(s.to_owned());
                            }
                        }
                        (3, WireValue::Varint(code)) => {
                            out.exit_code = Some(code as i64);
                        }
                        (4, WireValue::Bytes(text)) => {
                            if let Some(s) = as_utf8(text)
                                && !s.is_empty()
                            {
                                out.output = Some(s.to_owned());
                            }
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_history_tests.rs"]
mod tests;
