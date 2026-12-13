//! Part of `Hub`; see `hub/mod.rs`. `_acpmux/history`'s turns, folded once per record.
//!
//! `Hub::history` read the chat's whole log for its summary kinds on every call: on a lane host
//! the daemon's busiest method by worker time, 19 reads of 0.78 s each (3.3 s at most) holding a
//! runtime worker, on a chat whose answer is 20 turns (`acpmux daemon stats`, 2026-11-29). A
//! chat's [`HistoryFold`] keeps the fold's state through the last record it read: a read folds
//! only the records stored since (`Store::scan_kinds_after`), so its cost is what is new, not the
//! log's length.
//!
//! The fold is dropped, and the next read folds the log from its start, when the log's records
//! change in place: a journal restore's cut (`journal_restore.rs`), a retention compaction
//! (`retention.rs`), or a log end below the seq it read through. It keeps at most
//! [`KEEP_TURNS`] turns; a read for more than it holds, once it dropped any, folds the whole log
//! and keeps nothing.

use serde_json::{Map, Value, json};

use super::{Hub, Session, history_timing, short_text};
use crate::rpc::RpcError;
use crate::store::EventRecord;

/// The most turns a chat's fold keeps: `acpmux history` asks for 20 by default.
pub(super) const KEEP_TURNS: usize = 1000;

/// The kinds a summary reads; only these records are parsed, one at a time: the whole log as
/// records grew the daemon by 347 MB for a 70 MB Chief log (perf100, rbx).
const KINDS: &[&str] = &[
    "user_message",
    "tool_call",
    "permission_request",
    "permission_auto",
    "usage_update",
    "turn_result",
    "turn_end",
    "turn_error",
];

/// A chat's history fold through record `through`.
#[derive(Default)]
pub(super) struct HistoryFold {
    through: u64,
    turns: Vec<Value>,
    cur: Option<Map<String, Value>>,
    timing: history_timing::Timing,
    /// Turns left out past [`KEEP_TURNS`].
    dropped: bool,
}

impl HistoryFold {
    fn apply(&mut self, e: EventRecord) {
        self.fold_one(e);
        if self.turns.len() > 2 * KEEP_TURNS {
            self.turns.drain(..self.turns.len() - KEEP_TURNS);
            self.dropped = true;
        }
    }

    /// [`Self::apply`] keeping every turn.
    fn turns_unbounded(&mut self, e: EventRecord) {
        self.fold_one(e);
    }

    fn fold_one(&mut self, e: EventRecord) {
        let fold = self;
        let seq = e.seq;
        let mut opened = false;
        match e.kind.as_str() {
            "user_message" if e.msg.get("steer").and_then(Value::as_bool) != Some(true) => {
                if let Some(mut t) = fold.cur.take() {
                    end_orphan(&mut t, e.at);
                    fold.turns.push(Value::Object(t));
                }
                let mut t = serde_json::Map::new();
                t.insert("seq".into(), json!(e.seq));
                t.insert("startedAt".into(), json!(e.at));
                t.insert(
                    "prompt".into(),
                    json!(short_text(e.msg.get("text").and_then(Value::as_str).unwrap_or(""), 120)),
                );
                t.insert("toolCalls".into(), json!(0));
                t.insert("permissions".into(), json!(0));
                t.insert("status".into(), json!("running"));
                fold.cur = Some(t);
                opened = true;
            }
            "tool_call" => {
                if let Some(t) = fold.cur.as_mut() {
                    let n = t.get("toolCalls").and_then(Value::as_u64).unwrap_or(0);
                    t.insert("toolCalls".into(), json!(n + 1));
                }
            }
            "permission_request" | "permission_auto" => {
                if let Some(t) = fold.cur.as_mut() {
                    let n = t.get("permissions").and_then(Value::as_u64).unwrap_or(0);
                    t.insert("permissions".into(), json!(n + 1));
                }
            }
            "usage_update" => {
                if let Some(t) = fold.cur.as_mut()
                    && let Some(u) = e.msg.pointer("/params/update/used").and_then(Value::as_u64)
                {
                    t.insert("tokens".into(), json!(u));
                }
            }
            "turn_result" => {
                if let Some(t) = fold.cur.as_mut() {
                    if let Some(id) = e.msg.get("turnId") {
                        t.insert("turnId".into(), id.clone());
                    }
                    // The times a transcript alone lacks (this daemon's copy of a peer chat).
                    history_timing::fill_from_receipt(t, &e.msg);
                    t.insert(
                        "status".into(),
                        e.msg.get("status").cloned().unwrap_or(json!("completed")),
                    );
                    t.insert(
                        "stopReason".into(),
                        e.msg.get("stopReason").cloned().unwrap_or(Value::Null),
                    );
                    t.insert("endedAt".into(), json!(e.at));
                    let started = t.get("startedAt").and_then(Value::as_u64).unwrap_or(e.at);
                    t.insert("wallMs".into(), json!(e.at.saturating_sub(started)));
                    if let Some(err) = e.msg.get("error") {
                        t.insert("error".into(), err.clone());
                    }
                    // Why a failed turn ended with no answer (`outcome_unknown`: a daemon
                    // restart cut it short), so a reader tells that from an agent error.
                    if let Some(detail) = e.msg.get("detail") {
                        t.insert("detail".into(), detail.clone());
                    }
                }
            }
            "turn_end" | "turn_error" => {
                // Older logs without turn_result.
                if let Some(t) = fold.cur.as_mut()
                    && t.get("endedAt").is_none()
                {
                    let failed = e.kind == "turn_error";
                    t.insert("status".into(), json!(if failed { "failed" } else { "completed" }));
                    t.insert(
                        "stopReason".into(),
                        e.msg.get("stopReason").cloned().unwrap_or(Value::Null),
                    );
                    t.insert("endedAt".into(), json!(e.at));
                    let started = t.get("startedAt").and_then(Value::as_u64).unwrap_or(e.at);
                    t.insert("wallMs".into(), json!(e.at.saturating_sub(started)));
                }
            }
            _ => {}
        }
        fold.timing.note(&e, fold.cur.as_mut(), opened);
        fold.through = fold.through.max(seq);
    }

    /// The newest `limit` turns, the open one last.
    fn newest(&self, limit: usize) -> Vec<Value> {
        let open = self.cur.iter().map(|t| Value::Object(t.clone()));
        let all: Vec<Value> = self.turns.iter().cloned().chain(open).collect();
        let n = all.len();
        all.into_iter().skip(n.saturating_sub(limit)).collect()
    }
}

/// A turn a newer prompt opened over with no end in the log (an older daemon's replaced turn,
/// `turn_terminal.rs`) reads as superseded at that prompt, never as running forever.
fn end_orphan(t: &mut Map<String, Value>, at: u64) {
    if t.get("endedAt").is_some() || t.get("status").and_then(Value::as_str) != Some("running") {
        return;
    }
    t.insert("status".into(), json!(super::turn_terminal::SUPERSEDED));
    t.insert("reason".into(), json!(super::turn_terminal::reason::NO_TERMINAL_EVENT));
    t.insert("endedAt".into(), json!(at));
    let started = t.get("startedAt").and_then(Value::as_u64).unwrap_or(at);
    t.insert("wallMs".into(), json!(at.saturating_sub(started)));
}

/// The kinds [`Hub::history`] reads: the summary's and the timing's.
pub(super) fn history_kinds() -> Vec<&'static str> {
    KINDS.iter().chain(history_timing::KINDS).copied().collect()
}

/// [`Hub::history`]'s newest `limit` turns of `records`, oldest first, kept nowhere: this daemon's
/// copy of a peer chat (`peer_snapshot/read.rs`), which carries no log to fold incrementally.
pub(super) fn history_turns(
    limit: usize,
    records: impl IntoIterator<Item = EventRecord>,
) -> Vec<Value> {
    let mut whole = HistoryFold::default();
    for e in records {
        whole.turns_unbounded(e);
    }
    whole.newest(limit)
}

impl Hub {
    /// [`Hub::history`]: the chat's fold brought up to its log's end, then its newest turns.
    pub(super) fn history_folded(&self, session: &Session, limit: usize) -> Vec<Value> {
        let kinds = history_kinds();
        let end = session.meta.lock().unwrap_or_else(|e| e.into_inner()).last_seq;
        let mut slot = session.history_fold.lock().unwrap_or_else(|e| e.into_inner());
        let stale = slot.as_ref().is_some_and(|f| f.through > end);
        if stale {
            *slot = None;
        }
        let fold = slot.get_or_insert_with(HistoryFold::default);
        let after = fold.through;
        let read = crate::qos::off_worker(|| {
            self.store.scan_kinds_after(&session.id, after, &kinds, &mut |e: EventRecord| {
                if e.seq > after {
                    fold.apply(e);
                }
                true
            })
        });
        let short = fold.dropped && limit > fold.turns.len();
        let out = fold.newest(limit);
        if read.is_err() {
            // A read that failed partway folded only some records: the next starts over.
            *slot = None;
        }
        if !short {
            return out;
        }
        drop(slot);
        // More than the fold keeps: the whole log, kept nowhere.
        let mut whole = HistoryFold { dropped: false, ..Default::default() };
        let _ = self.scan_kinds_off(&session.id, &kinds, &mut |e| {
            whole.turns_unbounded(e);
            true
        });
        whole.newest(limit)
    }

    /// The seq of the log's last `turn_result`; only those records are parsed.
    pub(super) fn latest_turn_result(&self, id: &str) -> Result<Option<u64>, RpcError> {
        let mut latest = None;
        self.store
            .scan_kinds(id, &["turn_result"], &mut |e: EventRecord| {
                latest = latest.max(Some(e.seq));
                true
            })
            .map_err(|e| RpcError::internal(e.to_string()))?;
        Ok(latest)
    }

    /// Drops chat `session`'s history fold: its log's records changed in place.
    pub(super) fn forget_history_fold(&self, session: &Session) {
        *session.history_fold.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}
