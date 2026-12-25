//! ACP's two ways to open a stored session on a new connection
//! (https://agentclientprotocol.com/protocol/v1/session-setup): `session/load`
//! (`agentCapabilities.loadSession`) replays the conversation as
//! `session/update` notices before it answers; `session/resume`
//! (`sessionCapabilities.resume`) answers once the session is ready and replays
//! nothing. Both attach the connection, so it hears the session's updates from
//! then on.

use super::*;
use std::collections::VecDeque;

/// Listed in `initialize`'s `_meta.acpmux.features`: this build's `session/resume` replays no
/// history. A peer link forwards a resume only to a peer that lists it (`peer_forward.rs`).
pub const FEATURE: &str = "sessionResume";

/// The most records one `session/load` replays, the newest ones, so a long chat's transcript
/// ends where the chat is now. The log is never held whole: a replay reads its records one at a
/// time from where the newest `REPLAY_LIMIT` start (`Hub::newest_window`). It replayed the
/// oldest 100,000 and stopped with no word of it, so a chat past them showed a transcript that
/// ended days back (8 of 175 chats on one lane, 22 of 557 on a Mac's daemon, 2026-11-18).
pub(crate) const REPLAY_LIMIT: u64 = 100_000;

/// Maximum serialized bytes one `session/load` replay will enqueue, kept well below
/// [`super::super::outbound::OUTBOUND_BYTE_BOUND`] (64 MiB) so replaying a large history never
/// trips `reader.too_slow` and puts clients into a disconnect-and-retry loop.
pub(crate) const REPLAY_BYTE_BUDGET: usize = 24 << 20;

const _: () = assert!(REPLAY_BYTE_BUDGET <= super::super::outbound::OUTBOUND_BYTE_BOUND / 2);

/// Maximum UTF-8 text bytes merged into one coalesced `agent_message_chunk` or
/// `agent_thought_chunk` notification during `session/load` replay (matches
/// `hub::chunk_join::JOINED_TEXT_BYTES`).
pub(crate) const COALESCED_CHUNK_TEXT_BYTES: usize = 32 * 1024;

/// A notification serialized for a specific connection (redacted, masked, ABI-downgraded, and
/// frame-bounded) so its exact wire size can be budgeted before enqueueing without serializing
/// twice.
struct PreparedLine {
    line: String,
    label: Option<String>,
}

impl PreparedLine {
    fn bytes(&self) -> usize {
        self.line.len()
    }
}

fn prepare_notification(conn: &Conn, msg: &Message) -> PreparedLine {
    let redacted = if conn.origin == Origin::Peer && super::super::message_has_hosts(msg) {
        let mut copy = msg.clone();
        let changed = match &mut copy {
            Message::Notification { params: Some(params), .. } => {
                crate::server::pending::redact_message_hosts(params)
            }
            _ => false,
        };
        changed.then_some(copy)
    } else {
        None
    };
    let base = redacted.as_ref().unwrap_or(msg);
    let masked = (!conn.raw_text).then(|| super::super::peer_text::masked(base)).flatten();
    let msg = masked.as_ref().unwrap_or(base);
    let down = conn.written_down(msg, None);
    let msg = down.as_ref().unwrap_or(msg);
    match msg.bounded_line_replying(None) {
        Ok(line) => {
            let label =
                crate::perf_watch::on().then(|| crate::wire_size::What::of(msg, None).label());
            let line = super::super::conn_capture::mark_status(&conn.transport, None, msg, line);
            PreparedLine { line, label }
        }
        Err(bytes) => {
            tracing::debug!(
                conn = %conn.id,
                method = ?msg.method(),
                bytes,
                "left out a notification too large to send"
            );
            let line = Message::notification(
                "_acpmux/lagged",
                json!({"dropped": 1, "reason": "message_too_large"}),
            )
            .to_line();
            PreparedLine { line, label: None }
        }
    }
}

fn send_prepared(conn: &Conn, prepared: PreparedLine) -> bool {
    conn.raise_gate();
    if let Some(label) = prepared.label {
        conn.perf_bytes(|| label, prepared.line.len());
    }
    conn.out.lock().push_row(
        prepared.line,
        super::super::outbound::Lane::Bulk,
        super::super::outbound::Row::None,
    )
}

/// Bounds a replay below both `cap` and half of the connection's remaining outbound headroom,
/// so even back-to-back loads on an active connection stay safely below `OUTBOUND_BYTE_BOUND`.
fn effective_byte_budget(conn: &Conn, cap: usize) -> usize {
    let gauge = conn.out.gauge();
    let headroom = gauge.bound.saturating_sub(gauge.bytes) / 2;
    cap.min(headroom).max(1)
}

/// An in-progress run of adjacent `agent_message_chunk` or `agent_thought_chunk` text updates
/// that differ only in `update.content.text`.
struct PendingChunk {
    /// `params` with `sessionId` set and `update.content.text` cleared to `""`, before
    /// `_meta.acpmux.{seq,at,kind,replay}` is merged. Comparing `kind` and `template` ensures
    /// `messageId`, `sessionUpdate`, subagent `_meta`, annotations, and any other fields match.
    template: Value,
    kind: String,
    text: String,
    /// Newest chunk's `seq` and `at`, keeping client cursors monotonic with live updates.
    seq: u64,
    at: u64,
}

impl PendingChunk {
    fn try_take(session_id: &str, rec: &mut crate::store::EventRecord) -> Option<Self> {
        if !matches!(rec.kind.as_str(), "agent_message_chunk" | "agent_thought_chunk") {
            return None;
        }
        if rec.msg.pointer("/params/update/sessionUpdate").and_then(Value::as_str)
            != Some(rec.kind.as_str())
        {
            return None;
        }
        if rec.msg.pointer("/params/update/content/type").and_then(Value::as_str) != Some("text") {
            return None;
        }
        if !rec.msg.pointer("/params/update/content/text").is_some_and(Value::is_string) {
            return None;
        }
        let mut template = rec.msg.get_mut("params").map(Value::take)?;
        let text = match template.pointer_mut("/update/content/text")? {
            Value::String(s) => std::mem::take(s),
            _ => return None,
        };
        template.set("sessionId", Value::String(session_id.to_owned()));
        Some(Self { template, kind: rec.kind.clone(), text, seq: rec.seq, at: rec.at })
    }

    fn can_merge(&self, next: &Self) -> bool {
        self.kind == next.kind
            && self.template == next.template
            && self.text.len().saturating_add(next.text.len()) <= COALESCED_CHUNK_TEXT_BYTES
    }

    fn merge(&mut self, next: Self) {
        self.text.push_str(&next.text);
        self.seq = next.seq;
        self.at = next.at;
    }

    fn into_message(self) -> (u64, Message) {
        let mut p = self.template;
        if let Some(text) = p.pointer_mut("/update/content/text") {
            *text = Value::String(self.text);
        }
        crate::hub::merge_mux_meta(
            &mut p,
            json!({"seq": self.seq, "at": self.at, "kind": self.kind, "replay": true}),
        );
        (self.seq, Message::notification(method::SESSION_UPDATE, p))
    }
}

struct ReplayEntry {
    seq: u64,
    line: PreparedLine,
    /// Set for `_acpmux/message` entries so `MessageNotices::replay` runs only if the entry is
    /// kept and emitted (not evicted by the byte budget).
    message_seq: Option<u64>,
}

/// Keeps the newest suffix of prepared replay notifications that fits within `budget` bytes,
/// evicting oldest entries first so replay stays bounded in both memory and outbound queue usage.
struct ReplayTail {
    entries: VecDeque<ReplayEntry>,
    bytes: usize,
    budget: usize,
    dropped_through: u64,
}

impl ReplayTail {
    fn new(budget: usize) -> Self {
        Self { entries: VecDeque::new(), bytes: 0, budget, dropped_through: 0 }
    }

    fn push(&mut self, entry: ReplayEntry) {
        let size = entry.line.bytes();
        if size > self.budget {
            while let Some(old) = self.entries.pop_front() {
                self.bytes = self.bytes.saturating_sub(old.line.bytes());
                self.dropped_through = self.dropped_through.max(old.seq);
            }
            self.dropped_through = self.dropped_through.max(entry.seq);
            return;
        }
        while self.bytes.saturating_add(size) > self.budget {
            let Some(old) = self.entries.pop_front() else { break };
            self.bytes = self.bytes.saturating_sub(old.line.bytes());
            self.dropped_through = self.dropped_through.max(old.seq);
        }
        self.bytes = self.bytes.saturating_add(size);
        self.entries.push_back(entry);
    }
}

/// `session/load`: replay the history as ACP updates, then answer. A chat past
/// [`REPLAY_LIMIT`] records or [`REPLAY_BYTE_BUDGET`] serialized bytes replays its newest tail,
/// coalescing adjacent text/thought chunks, and the answer says what it left out
/// (`_meta.acpmux.replayTruncated`).
pub(super) fn load(
    hub: &Hub,
    conn: &Conn,
    resolved: Option<&Arc<crate::hub::Session>>,
    params: &Value,
) -> Result<Value, RpcError> {
    load_with_budget(hub, conn, resolved, params, REPLAY_BYTE_BUDGET)
}

pub(super) fn load_with_budget(
    hub: &Hub,
    conn: &Conn,
    resolved: Option<&Arc<crate::hub::Session>>,
    params: &Value,
    byte_budget_cap: usize,
) -> Result<Value, RpcError> {
    let s = resolved_session(hub, resolved, params)?;
    // Before the attach: a message the live stream sends during the replay is not
    // replayed again, nor one replayed sent live (`MessageNotices`).
    conn.message_notices.lock().unwrap_or_else(|e| e.into_inner()).reopen(None, &s.id);
    attach(hub, conn, &s.id);
    if conn.out.is_closed() {
        return Ok(opened(hub, &s));
    }
    let window =
        hub.newest_window(&s.id, REPLAY_LIMIT).map_err(|e| RpcError::internal(e.to_string()))?;
    if window.after > 0 {
        tracing::warn!(
            session = %s.id,
            skipped = window.after,
            total = window.newest,
            limit = REPLAY_LIMIT,
            "session/load replays the newest {REPLAY_LIMIT} records; {} older of {} not replayed",
            window.after,
            window.newest,
        );
    }
    let budget = effective_byte_budget(conn, byte_budget_cap);
    let mut tail = ReplayTail::new(budget);
    let mut pending: Option<PendingChunk> = None;
    let mut newest_seen = window.newest;
    let mut aborted = false;
    let flush_pending = |pending: &mut Option<PendingChunk>, tail: &mut ReplayTail| {
        if let Some(chunk) = pending.take() {
            let (seq, msg) = chunk.into_message();
            let line = prepare_notification(conn, &msg);
            tail.push(ReplayEntry { seq, line, message_seq: None });
        }
    };
    // The replay reads the log from disk: off the runtime's workers (`qos::off_worker`).
    crate::qos::off_worker(|| {
        hub.scan_events(&s.id, window.after, &mut |mut rec| {
            if conn.out.is_closed() {
                aborted = true;
                return false;
            }
            newest_seen = newest_seen.max(rec.seq);
            if rec.dir == "mux" && rec.kind == "user_message" {
                flush_pending(&mut pending, &mut tail);
                let text = rec.msg.get("text").and_then(Value::as_str).unwrap_or("");
                let msg = Message::notification(
                    method::SESSION_UPDATE,
                    json!({"sessionId": s.id, "update": {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": text}}, "_meta": {"acpmux": {"seq": rec.seq, "at": rec.at, "replay": true}}}),
                );
                let line = prepare_notification(conn, &msg);
                tail.push(ReplayEntry { seq: rec.seq, line, message_seq: None });
            } else if rec.dir == "mux" && rec.kind == "_acpmux/message" {
                // Another daemon's link, served as Peer or added with the dashboard token
                // (`view::a_link`), takes the event envelope, so its hub keeps the sequence
                // and replays it after a reconnect: its hub reads no compact notice.
                // Person/app clients keep the compact notice they already consume.
                let msg = if super::super::view::a_link(conn) {
                    Some(Message::notification(
                        method::MUX_EVENT,
                        super::super::event_value(&s.id, &rec),
                    ))
                } else if conn.client_features.hears_any(&[crate::capabilities::SESSION_MESSAGES])
                {
                    Some(Message::notification(method::MUX_MESSAGE, rec.msg.clone()))
                } else {
                    None
                };
                if let Some(msg) = msg {
                    flush_pending(&mut pending, &mut tail);
                    let line = prepare_notification(conn, &msg);
                    tail.push(ReplayEntry { seq: rec.seq, line, message_seq: Some(rec.seq) });
                }
            } else if rec.dir == "in"
                && !rec.kind.ends_with(".replay")
                && rec.msg.get("method").and_then(Value::as_str) == Some(method::SESSION_UPDATE)
            {
                if let Some(chunk) = PendingChunk::try_take(&s.id, &mut rec) {
                    if let Some(cur) = &mut pending {
                        if cur.can_merge(&chunk) {
                            cur.merge(chunk);
                        } else {
                            flush_pending(&mut pending, &mut tail);
                            pending = Some(chunk);
                        }
                    } else {
                        pending = Some(chunk);
                    }
                } else {
                    flush_pending(&mut pending, &mut tail);
                    let mut p = rec.msg.get("params").cloned().unwrap_or(json!({}));
                    p.set("sessionId", Value::String(s.id.clone()));
                    crate::hub::merge_mux_meta(
                        &mut p,
                        json!({"seq": rec.seq, "at": rec.at, "kind": rec.kind, "replay": true}),
                    );
                    let msg = Message::notification(method::SESSION_UPDATE, p);
                    let line = prepare_notification(conn, &msg);
                    tail.push(ReplayEntry { seq: rec.seq, line, message_seq: None });
                }
            }
            true
        })
    })
    .map_err(|e| RpcError::internal(e.to_string()))?;

    if aborted || conn.out.is_closed() {
        return Ok(opened(hub, &s));
    }
    flush_pending(&mut pending, &mut tail);

    if tail.dropped_through > 0 {
        let skipped = window.after.max(tail.dropped_through);
        tracing::warn!(
            session = %s.id,
            skipped,
            total = newest_seen,
            byte_budget = budget,
            replayed_bytes = tail.bytes,
            "session/load capped replay to newest {} bytes (budget {budget}); older records through seq {skipped} not replayed",
            tail.bytes,
        );
    }

    for entry in tail.entries {
        if let Some(msg_seq) = entry.message_seq {
            // Once, whether the live stream or this replay sends it first.
            let fresh = conn
                .message_notices
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .replay(None, &s.id, msg_seq);
            if !fresh {
                continue;
            }
        }
        if !send_prepared(conn, entry.line) {
            break;
        }
    }

    let mut answer = opened(hub, &s);
    let skipped = window.after.max(tail.dropped_through);
    if skipped > 0
        && let Some(meta) = answer.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut)
    {
        meta.insert(
            "replayTruncated".to_owned(),
            truncated(window, newest_seen, tail.dropped_through, budget),
        );
    }
    Ok(answer)
}

/// The answer's word that the replay left out the chat's older records: `skipped` of `total`
/// (the chat's records are numbered from 1: the records through seq `skipped`), for a client to
/// show as one line above the transcript ("Older messages not loaded: N of M"). Seqs count every
/// record the chat logged, some of which log retention may have since dropped (`store/compact.rs`).
fn truncated(
    window: crate::store::NewestWindow,
    newest_seen: u64,
    dropped_through: u64,
    budget: usize,
) -> Value {
    let skipped = window.after.max(dropped_through);
    let total = window.newest.max(newest_seen);
    if dropped_through > 0 {
        json!({"skipped": skipped, "total": total, "limit": REPLAY_LIMIT, "byteBudget": budget})
    } else {
        json!({"skipped": skipped, "total": total, "limit": REPLAY_LIMIT})
    }
}

/// `session/resume`: attach and answer, with no history ("the Agent MUST NOT
/// replay the conversation history"). A client that wants it reads it with
/// `_acpmux/attach` or `session/load`.
pub(super) fn resume(
    hub: &Hub,
    conn: &Conn,
    resolved: Option<&Arc<crate::hub::Session>>,
    params: &Value,
) -> Result<Value, RpcError> {
    let s = resolved_session(hub, resolved, params)?;
    // This connection's own reopen, as for a load: it hears the chat's messages again, live.
    conn.message_notices.lock().unwrap_or_else(|e| e.into_inner()).reopen(None, &s.id);
    attach(hub, conn, &s.id);
    Ok(opened(hub, &s))
}

/// The answer to both: the session's modes and config options, and its summary.
fn opened(hub: &Hub, s: &crate::hub::Session) -> Value {
    let meta = s.meta();
    json!({"modes": crate::hub::permission_modes::of_session(&meta), "configOptions": meta.config_options, "_meta": {"acpmux": hub.session_summary(s)}})
}

#[cfg(test)]
#[path = "session_load_replay_budget_tests.rs"]
mod session_load_replay_budget_tests;
