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

use std::collections::VecDeque;

use serde_json::value::RawValue;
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
    /// Completed turns packed as compact JSON text (zero `BTreeMap` `LeafNode`s in RAM).
    turns: VecDeque<Box<RawValue>>,
    cur: Option<Map<String, Value>>,
    timing: history_timing::Timing,
    /// Turns left out past the retained ring cap.
    dropped: bool,
}

impl HistoryFold {
    fn apply(&mut self, e: EventRecord) {
        self.apply_bounded(e, KEEP_TURNS);
    }

    /// Folds `e` while keeping at most `cap` completed turns in the ring buffer (`O(1)` pop).
    fn apply_bounded(&mut self, e: EventRecord, cap: usize) {
        self.fold_one(e);
        while self.turns.len() > cap {
            self.turns.pop_front();
            self.dropped = true;
        }
    }

    fn fold_one(&mut self, e: EventRecord) {
        let fold = self;
        let seq = e.seq;
        let mut opened = false;
        match e.kind.as_str() {
            "user_message" if e.msg.get("steer").and_then(Value::as_bool) != Some(true) => {
                if let Some(mut t) = fold.cur.take() {
                    end_orphan(&mut t, e.at);
                    fold.turns.push_back(pack_turn(t));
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

    /// The newest `limit` turns, the open one last, unpacking only the returned slice.
    fn newest(&self, limit: usize) -> Vec<Value> {
        if limit == 0 {
            return Vec::new();
        }
        let has_open = usize::from(self.cur.is_some());
        let total = self.turns.len().saturating_add(has_open);
        let take = total.min(limit);
        let completed_take = take.saturating_sub(has_open);
        let skip = self.turns.len().saturating_sub(completed_take);
        let mut out = Vec::with_capacity(take);
        for turn in self.turns.range(skip..) {
            out.push(unpack_turn(turn));
        }
        if let Some(open) = &self.cur {
            out.push(Value::Object(open.clone()));
        }
        out
    }

    /// Consumes the fold and returns the newest `limit` turns without cloning any turn values.
    fn into_newest(mut self, limit: usize) -> Vec<Value> {
        if limit == 0 {
            return Vec::new();
        }
        let has_open = usize::from(self.cur.is_some());
        let total = self.turns.len().saturating_add(has_open);
        let take = total.min(limit);
        let completed_take = take.saturating_sub(has_open);
        let drop_front = self.turns.len().saturating_sub(completed_take);
        self.turns.drain(..drop_front);
        let mut out = Vec::with_capacity(take);
        out.extend(self.turns.into_iter().map(|raw| unpack_turn(&raw)));
        if let Some(open) = self.cur {
            out.push(Value::Object(open));
        }
        out
    }
}

/// Packs a completed turn map into compact JSON text so retained turns hold zero
/// `BTreeMap` `LeafNode<String, Value>` allocations (640 B each) in RAM.
fn pack_turn(turn: Map<String, Value>) -> Box<RawValue> {
    let json = serde_json::to_string(&turn).unwrap_or_else(|_| "{}".to_owned());
    RawValue::from_string(json).unwrap_or_else(|_| RawValue::NULL.to_owned())
}

/// Unpacks a retained compact JSON turn on demand for the returned slice of `_acpmux/history`.
fn unpack_turn(raw: &RawValue) -> Value {
    serde_json::from_str(raw.get()).unwrap_or(Value::Null)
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
        whole.apply_bounded(e, limit);
    }
    whole.into_newest(limit)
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
        let available = fold.turns.len().saturating_add(usize::from(fold.cur.is_some()));
        let short = fold.dropped && limit > available;
        let out = (!short).then(|| fold.newest(limit));
        if read.is_err() {
            // A read that failed partway folded only some records: the next starts over.
            *slot = None;
        }
        if let Some(out) = out {
            return out;
        }
        drop(slot);
        // More than the fold keeps: the whole log, bounded to `limit` turns in memory.
        let mut whole = HistoryFold::default();
        let _ = self.scan_kinds_off(&session.id, &kinds, &mut |e| {
            whole.apply_bounded(e, limit);
            true
        });
        whole.into_newest(limit)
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

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    fn record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
        EventRecord {
            seq,
            at: 1_000 + seq,
            dir: dir.into(),
            kind: kind.into(),
            msg,
            ..Default::default()
        }
    }

    /// Reference implementation matching the original unbounded Vec + full-clone `newest()`.
    fn reference_history_turns(limit: usize, records: &[EventRecord]) -> Vec<Value> {
        let mut fold = HistoryFold::default();
        for e in records {
            fold.fold_one(e.clone());
        }
        let open = fold.cur.iter().map(|t| Value::Object(t.clone()));
        let all: Vec<Value> = fold.turns.iter().map(|raw| unpack_turn(raw)).chain(open).collect();
        let n = all.len();
        all.into_iter().skip(n.saturating_sub(limit)).collect()
    }

    #[test]
    fn bounded_history_turns_and_newest_match_reference_across_limits_and_edge_cases() {
        let mut records = Vec::new();
        let mut seq = 1u64;
        let mut state = 0x51a7_cafe_u64;
        let mut next_u64 = || {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            state
        };
        for t in 0..150u64 {
            records.push(record(
                seq,
                "mux",
                "user_message",
                json!({"text": format!("turn prompt {t}"), "steer": false}),
            ));
            seq += 1;
            let tools = next_u64() % 4;
            for _ in 0..tools {
                records.push(record(
                    seq,
                    "in",
                    "tool_call",
                    json!({"params": {"update": {"title": "sh"}}}),
                ));
                seq += 1;
            }
            if next_u64() % 3 == 0 {
                records.push(record(seq, "mux", "permission_auto", json!({})));
                seq += 1;
            }
            if next_u64() % 2 == 0 {
                records.push(record(
                    seq,
                    "in",
                    "usage_update",
                    json!({"params": {"update": {"used": 100 + t * 7}}}),
                ));
                seq += 1;
            }
            match next_u64() % 7 {
                0 => {}
                1 => {
                    records.push(record(seq, "mux", "turn_end", json!({"stopReason": "end_turn"})));
                    seq += 1;
                }
                2 => {
                    records.push(record(seq, "mux", "turn_error", json!({"stopReason": "error"})));
                    seq += 1;
                }
                _ => {
                    records.push(record(
                        seq,
                        "mux",
                        "turn_result",
                        json!({"turnId": format!("t-{t}"), "status": "completed", "stopReason": "end_turn"}),
                    ));
                    seq += 1;
                }
            }
        }

        for close_tail in [false, true] {
            let mut stream = records.clone();
            if close_tail {
                stream.push(record(
                    seq,
                    "mux",
                    "turn_result",
                    json!({"turnId": "t-final", "status": "completed"}),
                ));
            }
            for limit in [0, 1, 2, 5, 20, 149, 150, 151, 500] {
                let expected = reference_history_turns(limit, &stream);
                let actual = history_turns(limit, stream.iter().cloned());
                assert_eq!(
                    actual, expected,
                    "history_turns mismatch for close_tail={close_tail} limit={limit}"
                );

                let mut fold = HistoryFold::default();
                for e in &stream {
                    fold.apply_bounded(e.clone(), 40);
                    assert!(fold.turns.len() <= 40, "ring must never exceed cap");
                }
                if limit <= 40 {
                    assert_eq!(
                        fold.newest(limit),
                        expected,
                        "newest() mismatch for close_tail={close_tail} limit={limit}"
                    );
                }
            }
        }

        for limit in [0, 1, 20] {
            assert!(history_turns(limit, std::iter::empty()).is_empty());
        }
    }

    #[test]
    fn history_fold_ring_stays_bounded_at_keep_turns_and_handles_overflow_read() {
        let total_turns = (KEEP_TURNS as u64) + 250;
        let mut records = Vec::with_capacity((total_turns * 2) as usize);
        let mut seq = 1u64;
        for t in 0..total_turns {
            records.push(record(seq, "mux", "user_message", json!({"text": format!("p{t}")})));
            seq += 1;
            records.push(record(
                seq,
                "mux",
                "turn_result",
                json!({"turnId": format!("t{t}"), "status": "completed"}),
            ));
            seq += 1;
        }
        let mut fold = HistoryFold::default();
        for e in &records {
            fold.apply(e.clone());
            assert!(
                fold.turns.len() <= KEEP_TURNS,
                "HistoryFold::apply must never exceed KEEP_TURNS"
            );
        }
        assert!(fold.dropped);
        assert_eq!(fold.turns.len(), KEEP_TURNS);
        for limit in [0, 1, 20, KEEP_TURNS, KEEP_TURNS + 1] {
            let got = fold.newest(limit);
            let want = reference_history_turns(limit.min(KEEP_TURNS + 1), &records);
            assert_eq!(got, want, "limit={limit}");
        }
    }

    #[test]
    fn packed_history_fold_turns_stay_compact_below_btree_leaf_footprint() {
        let mut fold = HistoryFold::default();
        let mut seq = 1u64;
        for t in 0..(KEEP_TURNS as u64) {
            fold.apply(record(
                seq,
                "mux",
                "user_message",
                json!({"text": format!("investigate memory footprint turn {t}")}),
            ));
            seq += 1;
            fold.apply(record(
                seq,
                "in",
                "tool_call",
                json!({"params": {"update": {"title": "sh"}}}),
            ));
            seq += 1;
            fold.apply(record(
                seq,
                "in",
                "usage_update",
                json!({"params": {"update": {"used": 10_000 + t * 13}}}),
            ));
            seq += 1;
            fold.apply(record(
                seq,
                "mux",
                "turn_result",
                json!({
                    "turnId": format!("t-{t}"),
                    "status": "completed",
                    "stopReason": "end_turn",
                    "timing": {
                        "toAgentMs": 12,
                        "firstModelMs": 420,
                        "firstCallUsage": {
                            "inputTokens": 1200,
                            "cacheReadInputTokens": 8000,
                            "cacheCreationInputTokens": 500
                        }
                    }
                }),
            ));
            seq += 1;
        }
        // Push one more turn to close the final completed turn into the packed ring.
        fold.apply(record(seq, "mux", "user_message", json!({"text": "latest open turn"})));
        assert_eq!(fold.turns.len(), KEEP_TURNS);
        let packed_bytes: usize = fold.turns.iter().map(|r| r.get().len()).sum();
        let avg_bytes = packed_bytes / KEEP_TURNS;
        // One `BTreeMap` `LeafNode<String, Value>` alone is 640 B (and each turn with
        // `firstCallUsage` previously allocated 2+ LeafNodes >= 1,280 B plus ~15 String allocs).
        assert!(
            avg_bytes < 450,
            "expected compact packed turn avg < 450 B, got {avg_bytes} B ({packed_bytes} B total)"
        );
        let newest = fold.newest(5);
        assert_eq!(newest.len(), 5);
        assert_eq!(
            newest.last().and_then(|v| v.get("prompt")).and_then(Value::as_str),
            Some("latest open turn")
        );
        assert_eq!(
            newest
                .first()
                .and_then(|v| v.pointer("/firstCallUsage/inputTokens"))
                .and_then(Value::as_u64),
            Some(1200)
        );
    }
}
