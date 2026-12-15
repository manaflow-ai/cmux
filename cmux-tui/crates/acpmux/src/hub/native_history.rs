//! `_acpmux/native_history`: a chat's older turns, read from its Claude Code transcript a page at
//! a time (Leo 2026-10-29: "i also like the way it just loads in the subagent stuff instantly :("
//! / "as in i want ours to load fast too :(").
//!
//! Adopting or watching a Claude Code chat seeds its log with the transcript's newest page only
//! (`adoption.rs`, `watch.rs`, `adopt_replay_page.rs`), and a `native_history` record whose
//! `before` is where the next older page ends. A pane that has paged the log back to its first
//! record asks for the page before that cursor, then for the page before the cursor each reply
//! gives, until it is 0. The reply goes to the caller only: no page is ever written to the log.
//!
//! `{sessionId, before, mark}` → `{events, before, mark, turns, read}`. `events` are the page's turns as
//! adopting logs them (`turn_records`), oldest first, each with a `seq` below 1, so they sort before
//! every logged record and never count as one of the log's (`native_seq`). `before` is the next
//! cursor, 0 when nothing older holds a turn. A page reads at most `PAGE_MAX_BYTES` (16 MiB) and
//! a step, paging past pages with no turn up to `SCAN_MAX_BYTES` (`claude_page_with_turns`).
//!
//! Where: the chat's watched transcript, else its Claude session's `<id>.jsonl` in the store its
//! agent runs with, found as `_acpmux/subagent_transcript` finds that store. The caller names only
//! a cursor, never a path.

use super::native_history_chain as chain;
use super::{Hub, Session};
use crate::adopt_replay::PastTurn;
use crate::rpc::{MAX_MESSAGE_BYTES, RpcError};
use crate::store::now_ms;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::io::{Read, Seek, SeekFrom};
use std::path::PathBuf;
use std::sync::Arc;

/// The `initialize` feature of a daemon that serves `_acpmux/native_history`; a peer that does
/// not list it is never sent one (`peer_forward.rs`).
pub const FEATURE: &str = "nativeHistory";

/// Transcript pages read at once on this daemon: each parses up to 16 MiB of JSON lines.
static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

/// Leave the same one MiB envelope room as ordinary event pages. Native history is a JSON-RPC
/// reply (and may cross a peer that adds metadata), so its result must stay below the transport
/// limit before the request id and wrappers are added.
const REPLY_BYTES: usize = MAX_MESSAGE_BYTES - (1 << 20);

/// A record's place on its page takes the low `KEY_BITS` of its seq; the page's cursor the rest.
/// A page holds at most `PAGE_TURNS` (200) turns of at most `MAX_TOOLS` (400) calls, so at most
/// 200 × 805 records: under 2^18.
const KEY_BITS: u32 = 18;
/// Every native seq is below 1 and at least -2^52, a safe integer in JavaScript.
const SEQ_SPAN: i64 = 1 << 52;
/// The furthest cursor a seq can hold: 16 GiB into a transcript.
pub(super) const MAX_BEFORE: u64 = 1 << (52 - KEY_BITS);

/// Bytes around a native cursor that identify the transcript version. The mark includes the
/// file's stable identity where the platform supplies one, plus a full SHA-256 of the bytes
/// immediately before the cursor. Appending to a transcript preserves this boundary; truncating,
/// rotating, or replacing it makes the cursor stale without hashing a whole (possibly huge) file.
const MARK_BYTES: u64 = 4096;

fn file_identity(meta: &std::fs::Metadata) -> (u64, u64) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (meta.dev(), meta.ino())
    }
    #[cfg(not(unix))]
    {
        let _ = meta;
        (0, 0)
    }
}

fn digest(file: &mut std::fs::File, at: u64, n: u64) -> Option<String> {
    file.seek(SeekFrom::Start(at)).ok()?;
    let mut bytes = vec![0; usize::try_from(n).ok()?];
    file.read_exact(&mut bytes).ok()?;
    Some(format!("{:x}", Sha256::digest(bytes)))
}

/// A cursor mark is `v1:<dev>:<ino>:<len>:<n>:<sha256>`, where `n` bytes immediately before `before`
/// were hashed. The empty mark is impossible for a usable cursor (`before > 0`).
pub(crate) fn mark(input: &mut std::fs::File, before: u64) -> Option<String> {
    let meta = input.metadata().ok()?;
    if before == 0 || before > meta.len() {
        return None;
    }
    let n = before.min(MARK_BYTES);
    let hash = digest(input, before - n, n)?;
    let (dev, ino) = file_identity(&meta);
    Some(format!("v1:{dev}:{ino}:{}:{n}:{hash}", meta.len()))
}

/// Validates a cursor against the same transcript identity and boundary bytes. A growing file is
/// valid; a shorter, replaced, or rewritten boundary is rejected.
fn mark_holds(input: &mut std::fs::File, before: u64, mark: &str) -> bool {
    let meta = match input.metadata() {
        Ok(meta) => meta,
        Err(_) => return false,
    };
    let mut fields = mark.split(':');
    if fields.next() != Some("v1") {
        return false;
    }
    let (Ok(dev), Ok(ino), Ok(len), Ok(n)) = (
        fields.next().unwrap_or_default().parse::<u64>(),
        fields.next().unwrap_or_default().parse::<u64>(),
        fields.next().unwrap_or_default().parse::<u64>(),
        fields.next().unwrap_or_default().parse::<u64>(),
    ) else {
        return false;
    };
    let Some(hash) = fields.next().filter(|hash| !hash.is_empty()) else { return false };
    let (current_dev, current_ino) = file_identity(&meta);
    if (dev, ino) != (current_dev, current_ino)
        || len < before
        || meta.len() < len
        || fields.next().is_some()
        || n == 0
        || n > MARK_BYTES
        || n > before
        || before > meta.len()
    {
        return false;
    }
    digest(input, before - n, n).is_some_and(|actual| actual == hash)
}

fn stale() -> RpcError {
    RpcError::invalid_params("the transcript changed since this history cursor was read")
        .with_data(json!({"reason": "transcriptRead.stale"}))
}

/// The seq of the `k`th record of the page that ends at `before`. The same cursor gives the same
/// seqs every time, so a page read twice merges as one, and every seq of an older page (a smaller
/// `before`) is below every seq of a newer one.
pub(super) fn native_seq(before: u64, k: usize) -> i64 {
    debug_assert!(before < MAX_BEFORE && k < 1 << KEY_BITS);
    (((before as i64) << KEY_BITS) | k as i64) - SEQ_SPAN
}

/// One record of a past turn as a chat's log holds it.
pub(super) struct TurnRecord {
    pub dir: &'static str,
    pub kind: &'static str,
    pub msg: Value,
    /// When it happened (ms since the epoch), when the transcript says.
    pub at: Option<u64>,
    /// `turn_end` and `turn_result` name their turn's `turn_started` seq (`turnSeq`), which the
    /// caller sets once it knows it.
    pub names_turn: bool,
}

/// The records a past turn shows as, oldest first, `turn_started` first: its prompt, its tool
/// calls (each starts running and its update settles it, so the pane folds them under "Worked
/// for"), its answer, and its end. Adopting logs them (`replay_adopted`); an older page sends them.
pub(super) fn turn_records(
    turn: &PastTurn,
    agent_sid: &str,
    turn_id: &str,
    prompt_id: &str,
) -> Vec<TurnRecord> {
    turn_records_with(turn, agent_sid, turn_id, prompt_id, None)
}

/// [`turn_records`], with each Claude Code Agent call's subagent records around its call when
/// `subagents` names the chat (the acpmux session its subagents are under) and the subagent files
/// beside its transcript (`adopt_subagents.rs`): an adopted chat shows its subagents as live.
pub(super) fn turn_records_with(
    turn: &PastTurn,
    agent_sid: &str,
    turn_id: &str,
    prompt_id: &str,
    subagents: Option<(&str, &crate::adopt_subagents::AgentFiles)>,
) -> Vec<TurnRecord> {
    let update = |fields: Value| json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": agent_sid, "update": fields}});
    let record = |dir, kind, msg, at| TurnRecord { dir, kind, msg, at, names_turn: false };
    // The turn ends with its answer, or its last tool call when that ended later.
    let started = turn.prompt_at;
    let answered = turn.answer_at.or(started);
    let ended = turn.tools.iter().filter_map(|t| t.ended_at).chain(answered).max();
    let mut out = vec![record(
        "mux",
        "turn_started",
        json!({"prompt": turn.prompt.chars().take(200).collect::<String>(), "client": "adopt", "promptId": prompt_id, "turnId": turn_id, "control": "local"}),
        started,
    )];
    // A page that begins inside a turn has that turn's prompt in the older page.
    if !turn.prompt.is_empty() {
        out.push(record(
            "mux",
            "user_message",
            json!({"text": turn.prompt, "client": "adopt", "promptId": prompt_id, "turnId": turn_id}),
            started,
        ));
    }
    // A line the harness wrote into the turn (a task notification, a peer's message) shows where
    // it came, among the calls, as a user row marked with its origin: the pane folds it with the
    // turn's work by that mark (`_meta.lineOrigin`, incomingMessage.ts), never as a prompt. It was
    // read into the running turn, as a steer is (`steer`): it neither opens a turn nor splits one.
    let harness = |out: &mut Vec<TurnRecord>, from: usize, to: usize| {
        for (n, line) in
            turn.harness.iter().enumerate().filter(|(_, l)| (from..to).contains(&l.after_tools))
        {
            out.push(record(
                "mux",
                "user_message",
                json!({"text": line.text, "client": "adopt", "promptId": format!("{prompt_id}-harness-{n}"), "turnId": turn_id, "steer": true, "_meta": {"lineOrigin": line.origin.wire()}}),
                line.at.or(started),
            ));
        }
    };
    for (i, tool) in turn.tools.iter().enumerate() {
        harness(&mut out, i, i + 1);
        let start = tool.started_at.or(tool.ended_at).or(started);
        // A subagent comes before its Agent call, as live (`claude_stdio`'s `spawn_subagent`).
        let agent =
            subagents.and_then(|(chat, files)| crate::adopt_subagents::records(tool, chat, files));
        let after = agent.and_then(|(spawned, after)| {
            out.push(record("in", "subagent_spawned", update(spawned), start));
            after
        });
        let mut call = tool.call.clone();
        call.set("sessionUpdate", json!("tool_call"));
        call.set("toolCallId", json!(tool.id));
        call.set("status", json!("in_progress"));
        out.push(record("in", "tool_call", update(call), start));
        let mut done = tool.done.clone();
        done.set("sessionUpdate", json!("tool_call_update"));
        done.set("toolCallId", json!(tool.id));
        out.push(record("in", "tool_call_update", update(done), tool.ended_at.or(start)));
        if let Some(after) = after {
            let kind = match after.get("sessionUpdate").and_then(Value::as_str) {
                Some("subagent_progress") => "subagent_progress",
                _ => "subagent_state_update",
            };
            out.push(record("in", kind, update(after), tool.ended_at.or(start)));
        }
    }
    harness(&mut out, turn.tools.len(), usize::MAX);
    if !turn.answer.is_empty() {
        out.push(record(
            "in",
            "agent_message_chunk",
            update(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": turn.answer}})),
            answered,
        ));
    }
    let mut end =
        record("mux", "turn_end", json!({"stopReason": "end_turn", "turnId": turn_id}), ended);
    end.names_turn = true;
    out.push(end);
    // A settled turn: clients and restart recovery read `turn_result`, not `turn_end`.
    let mut result = record(
        "mux",
        "turn_result",
        json!({"status": "completed", "stopReason": "end_turn", "turnId": turn_id, "promptId": prompt_id}),
        ended,
    );
    result.names_turn = true;
    out.push(result);
    out
}

pub(crate) async fn handle(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(params)?)?;
    if session.purged.load(std::sync::atomic::Ordering::SeqCst) {
        return Err(RpcError::invalid_params("no such chat"));
    }
    let before =
        params.get("before").and_then(Value::as_u64).filter(|b| *b > 0).ok_or_else(|| {
            RpcError::invalid_params("before must be a native_history cursor above 0")
        })?;
    if before >= MAX_BEFORE {
        return Err(RpcError::invalid_params("before is past the 16 GiB a cursor can name"));
    }
    // Before cursor marks shipped, the daemon persisted only `{before}`. Upgrade only an exact
    // cursor emitted by this chat's own native_history seed; an arbitrary unmarked number remains
    // refused. Legacy cursors cannot prove file identity, so the boundary is marked now and the
    // normal bounded validation applies to subsequent pages.
    let mark = match params.get("mark") {
        Some(Value::String(mark)) if !mark.is_empty() => Some(mark.clone()),
        Some(Value::Null) | None => None,
        Some(_) => return Err(stale()),
    };
    let meta = session.meta();
    let home = super::subagent_transcript::claude_home(hub, &meta).await;
    // The chat's earlier transcripts: recorded ids, then its fork lineage (`fork_lineage.rs`).
    let current = transcript(hub, &session).await;
    let (seed_floor, full) = {
        let (meta, home, current) = (meta.clone(), home.clone(), current.clone());
        tokio::task::spawn_blocking(move || {
            chain::full_chain(&meta, home.as_deref(), current.as_deref())
        })
        .await
        .unwrap_or_default()
    };
    let (file, depth, seed, mark) =
        which_transcript(hub, &session, &meta, home.clone(), mark, &full).await?;
    // Where paging goes on once this transcript is read to its start (`native_history_chain.rs`),
    // and where its own work starts.
    // The transcripts before this one: by its place in the chain (ids in a chain are distinct);
    // the current or a watched transcript has the whole chain before it.
    let (older, floor): (Vec<chain::Older>, u64) =
        match seed.as_ref().filter(|_| depth > 0 || seed != meta.agent_session_id) {
            None => (full.clone(), seed_floor),
            Some(id) => match full.iter().position(|o| &o.id == id) {
                Some(at) => (
                    full.get(at.saturating_add(1)..).map(<[_]>::to_vec).unwrap_or_default(),
                    full.get(at).map_or(0, |o| o.floor),
                ),
                None => (Vec::new(), 0),
            },
        };
    let _turn = READS.acquire().await.map_err(|e| RpcError::internal(e.to_string()))?;
    let session = session.clone();
    let hub = hub.clone();
    tokio::task::spawn_blocking(move || {
        let mut input = std::fs::File::open(&file).map_err(|_| stale())?;
        let mut hop: Option<chain::Hop> = None;
        let mark = match mark {
            Some(mark) => mark,
            None => {
                let mut issued = false;
                hub.store
                    .scan_kinds(&session.id, &["native_history"], &mut |event| {
                        if event.dir == "mux"
                            && event.msg.get("before").and_then(Value::as_u64) == Some(before)
                            && event.msg.get("mark").is_none_or(Value::is_null)
                        {
                            issued = true;
                            false
                        } else {
                            true
                        }
                    })
                    .map_err(|_| stale())?;
                if !issued {
                    return Err(stale());
                }
                self::mark(&mut input, before).ok_or_else(stale)?
            }
        };
        if !mark_holds(&mut input, before, &mark) {
            return Err(stale());
        }
        // Keep whole turns whenever possible. A transcript's raw page is bounded, but JSON
        // escaping and ACP event envelopes can expand it past the one-frame RPC limit. Re-read
        // from the same byte cursor with fewer turns until the serialized result fits. The cursor
        // returned by each smaller page is its own start, so no turn is skipped.
        let mut want = crate::adopt_replay::PAGE_TURNS;
        let mut reread = 0u64;
        let reply = loop {
            let page = crate::adopt_replay::claude_page_with_turns_from(
                &mut input,
                Some(before),
                want,
                floor,
            );
            let page_read = page.read;
            let turn_count = page.turns.len();
            // The page and its marks use one descriptor. Recheck after reading for an in-place
            // truncate/rewrite; appends are fine, as are rotations while this descriptor is held.
            if !mark_holds(&mut input, before, &mark) {
                return Err(stale());
            }
            let next_mark = if page.start > 0 { self::mark(&mut input, page.start) } else { None };
            // An earlier transcript's cursor stays chained, so its next page keeps its own band.
            let next_mark = match (depth, seed.as_deref()) {
                (1.., Some(id)) => next_mark.map(|inner| chain::chain_mark(depth, id, &inner)),
                _ => next_mark,
            };
            if page.start == 0 && hop.is_none() {
                hop = Some(chain::hop(home.as_deref(), &older, depth));
            }
            let at_start = hop.as_ref().filter(|_| page.start == 0);
            let mut reply = page_reply_at(&session, depth, before, page, next_mark, at_start);
            if result_bytes(&reply) <= REPLY_BYTES || turn_count <= 1 {
                if reread > 0 {
                    let read = reply.get("read").and_then(Value::as_u64).unwrap_or(0);
                    if let Some(fields) = reply.as_object_mut() {
                        fields.insert("read".into(), json!(read.saturating_add(reread)));
                    }
                }
                break fit_reply(reply);
            }
            reread = reread.saturating_add(page_read);
            want = turn_count.div_ceil(2);
        };
        Ok(reply)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?
}

/// The transcript a cursor reads, how many transcripts back from the seeded one it is, the
/// Claude id it belongs to (None for a watched file) and the cursor's own mark:
/// - a chained mark (`native_history_chain.rs`) names one of the chat's earlier Claude ids, the
///   only ones it may name;
/// - else the chat's transcript ([`transcript`]); when the mark was taken on another file, the
///   seeded transcript of a chat that has since resumed under a new id: the earlier id whose file
///   it was taken on.
async fn which_transcript(
    hub: &Arc<Hub>,
    session: &Session,
    meta: &crate::store::SessionMeta,
    home: Option<PathBuf>,
    mark: Option<String>,
    full: &[chain::Older],
) -> Result<(PathBuf, u32, Option<String>, Option<String>), RpcError> {
    if let Some(chained) = mark.as_deref().and_then(chain::parse) {
        // A chained cursor names one of the chat's own earlier transcripts at its place in the
        // chain: a recorded id, or a transcript of its fork lineage, whose file is known.
        let listed = full.iter().find(|o| o.id == chained.id);
        if let Some(file) = listed.and_then(|o| o.file.clone()) {
            return Ok((file, chained.depth, Some(chained.id), Some(chained.inner)));
        }
        let (Some(home), true) = (home, chain::authorized(meta, &chained.id)) else {
            return Err(stale());
        };
        let id = chained.id.clone();
        let file = tokio::task::spawn_blocking(move || crate::adopt::find_claude(&home, &id))
            .await
            .ok()
            .flatten()
            .ok_or_else(stale)?;
        return Ok((file, chained.depth, Some(chained.id), Some(chained.inner)));
    }
    let watched = meta.watching.as_ref().is_some_and(|w| w.family == "claude");
    let current = transcript(hub, session).await;
    let seed = if watched {
        None
    } else {
        meta.agent_session_id
            .clone()
            .filter(|_| meta.agent_session_family.as_deref().is_none_or(|f| f == "claude"))
    };
    let moved = match (&mark, &current) {
        (Some(mark), Some(file)) => chain::identity(mark).is_some_and(|want| {
            std::fs::metadata(file).ok().map(|m| file_identity(&m)) != Some(want)
        }),
        (Some(_), None) => true,
        _ => false,
    };
    if moved
        && !watched
        && let (Some(home), Some(mark)) = (home, mark.clone())
    {
        let ids: Vec<String> = meta.previous_agent_session_ids.iter().rev().cloned().collect();
        let wanted = mark.clone();
        let found =
            tokio::task::spawn_blocking(move || chain::seeded_by_mark(&home, &ids, &wanted))
                .await
                .ok()
                .flatten();
        if let Some((id, file)) = found {
            return Ok((file, 0, Some(id), Some(mark)));
        }
    }
    let file = current
        .ok_or_else(|| RpcError::invalid_params("the chat has no Claude Code transcript"))?;
    Ok((file, 0, seed, mark))
}

/// The chat's Claude Code transcript: the one it watches, else its Claude session's in its store.
async fn transcript(hub: &Arc<Hub>, session: &Session) -> Option<PathBuf> {
    let meta = session.meta();
    if let Some(watching) = meta.watching.as_ref().filter(|w| w.family == "claude") {
        return Some(watching.file.clone());
    }
    let id = meta.agent_session_id.clone().filter(|id| super::subagent_transcript::plain_id(id))?;
    let home = super::subagent_transcript::claude_home(hub, &meta).await?;
    tokio::task::spawn_blocking(move || crate::adopt::find_claude(&home, &id)).await.ok().flatten()
}

#[cfg(test)]
fn page_reply(
    session: &Session,
    before: u64,
    page: crate::adopt_replay::ClaudePage,
    mark: Option<String>,
) -> Value {
    page_reply_at(session, 0, before, page, mark, None)
}

/// The reply for `page`, `depth` transcripts back. `hop`, given when the page reached its
/// transcript's start, puts the joins' dividers first and points the cursor at the older one.
fn page_reply_at(
    session: &Session,
    depth: u32,
    before: u64,
    page: crate::adopt_replay::ClaudePage,
    mark: Option<String>,
    hop: Option<&chain::Hop>,
) -> Value {
    let agent_sid = session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_default();
    // A record the transcript gives no time takes the one before it, else the page's first.
    let first_at = page.turns.iter().find_map(|t| t.prompt_at.or(t.answer_at));
    let mut at = first_at.unwrap_or_else(now_ms);
    let mut events = Vec::new();
    for text in hop.map(|hop| hop.dividers(first_at)).unwrap_or_default() {
        events.push(chain::divider(
            &session.id,
            chain::seq(depth, before, events.len()),
            at,
            &text,
        ));
    }
    let mut compactions = page.compactions.iter().copied().peekable();
    for (i, turn) in page.turns.iter().enumerate() {
        while compactions.next_if(|&c| c <= i).is_some() {
            let seq = chain::seq(depth, before, events.len());
            let when = turn.prompt_at.unwrap_or(at);
            events.push(chain::divider(&session.id, seq, when, "compacted"));
        }
        let (turn_id, prompt_id) = if depth == 0 {
            (format!("native-{before}-{i}"), format!("native-prompt-{before}-{i}"))
        } else {
            (format!("native-{depth}-{before}-{i}"), format!("native-prompt-{depth}-{before}-{i}"))
        };
        let mut turn_seq = 0;
        for record in turn_records(turn, &agent_sid, &turn_id, &prompt_id) {
            let seq = chain::seq(depth, before, events.len());
            let mut msg = record.msg;
            if record.names_turn {
                msg.set("turnSeq", json!(turn_seq));
            }
            if record.kind == "turn_started" {
                turn_seq = seq;
            }
            super::tool_paths::add_canonical_paths(session, record.kind, &mut msg);
            at = record.at.unwrap_or(at);
            events.push(json!({"sessionId": session.id, "seq": seq, "at": at,
                "dir": record.dir, "kind": record.kind, "msg": msg}));
        }
    }
    if compactions.next().is_some() {
        events.push(chain::divider(
            &session.id,
            chain::seq(depth, before, events.len()),
            at,
            "compacted",
        ));
    }
    let turns = page.turns.len();
    match hop.and_then(|hop| hop.next.as_ref()) {
        // A new transcript's cursor is its end: it jumps forward in bytes, which the reply says.
        Some(next) => json!({"events": events, "before": next.before, "mark": next.mark,
            "turns": turns, "read": page.read,
            "olderTranscript": {"agentSessionId": next.id, "depth": next.depth}}),
        None => json!({"events": events, "before": page.start, "mark": mark, "turns": turns,
            "read": page.read}),
    }
}

/// The serialized result size, before the request id and JSON-RPC envelope. The one MiB margin in
/// [`REPLY_BYTES`] is deliberately larger than those wrappers and peer annotations.
fn result_bytes(reply: &Value) -> usize {
    serde_json::to_string(reply).map_or(usize::MAX, |text| text.len())
}

/// Omit the largest event payloads only when one whole turn still cannot fit after page sizing.
/// Every event, including its sequence, kind, timestamps and identity, remains in the page; only
/// its renderable message is replaced by the same explicit marker used by ordinary event pages
/// (`paging::fit_reply`). This makes a large turn finite and advances its byte cursor instead of
/// returning `message.too_large` forever.
fn fit_reply(mut reply: Value) -> Value {
    super::fit_reply(&mut reply);
    reply
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "native_history_tests.rs"]
mod tests;
