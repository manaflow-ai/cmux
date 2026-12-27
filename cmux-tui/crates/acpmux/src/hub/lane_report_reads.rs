//! A lane result its authenticated parent already consumed does not become another task.
//! Only successful local reads and explicit completion waits count; each mark names one turn.
//!
//! A prompt whose caller waits for its reply and prints it (`acpmux run`, `acpmux send --wait`:
//! `_meta.acpmux.readsReply`, `cli/output.rs` `collect_once`) reads the turn it runs, while that
//! caller's connection is still open when the turn ends ([`LaneReplyReader`]). A Claude Code
//! subagent runs those in its lead's session with its lead's caller token, so before this the lead
//! got a second copy of every reply its subagent already had as a lane report turn (W5-M,
//! 2026-11-08). A caller that left first (a timed-out CLI) read nothing: its report goes. A
//! steer into a running turn and a turn several messages joined (`digest.rs`) are never read
//! this way: their reply answers more than the waiting caller's message.

use super::*;
use std::collections::BTreeMap;
use std::sync::Weak;

/// Recent result receipts per lane. The lane link owns their lifetime.
#[derive(Default)]
pub(super) struct LaneReportReads {
    lanes: StdMutex<BTreeMap<String, Reads>>,
}

#[derive(Default)]
struct Reads {
    parent: String,
    turns: BTreeMap<u64, Receipt>,
    waits: BTreeMap<String, usize>,
    /// Callers that wait for a turn's reply and print it, by turn id: each by its reader's key,
    /// with whether its connection ended ([`LaneReplyReader`]).
    replies: BTreeMap<String, BTreeMap<u64, tokio::sync::watch::Receiver<bool>>>,
}

#[derive(Default)]
struct Receipt {
    turn_id: String,
    start_seq: u64,
    ended: bool,
    read: bool,
    /// Its turn ran several messages that joined one turn (`digest.rs`): a waiting caller's
    /// reply answers its own message only, so it reads none of the turn ([`LaneReplyReader`]).
    joined: bool,
}

impl Reads {
    /// Whether a caller still connected waits for turn `turn_id`'s reply and prints it.
    fn reply_read(&self, turn_id: &str) -> bool {
        self.replies.get(turn_id).is_some_and(|r| r.values().any(|ended| !*ended.borrow()))
    }

    fn trim(&mut self) {
        while self.turns.len() > 64 {
            let Some(turn) = self
                .turns
                .iter()
                .find(|(_, r)| {
                    !self.waits.contains_key(&r.turn_id) && !self.replies.contains_key(&r.turn_id)
                })
                .map(|(t, _)| *t)
            else {
                break;
            };
            self.turns.remove(&turn);
        }
    }
}

/// Cancels a caller's completion subscriptions when the wait returns, times out or is dropped.
pub(crate) struct LaneReportWait {
    hub: Weak<Hub>,
    turns: Vec<(String, String)>,
}

impl Drop for LaneReportWait {
    fn drop(&mut self) {
        let Some(hub) = self.hub.upgrade() else { return };
        let mut lanes = hub.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
        for (lane, turn) in &self.turns {
            if let Some(reads) = lanes.get_mut(lane) {
                if let Some(count) = reads.waits.get_mut(turn) {
                    *count = count.saturating_sub(1);
                    if *count == 0 {
                        reads.waits.remove(turn);
                    }
                }
                reads.trim();
            }
        }
    }
}

/// One caller that waits for a lane prompt's reply and prints it (`readsReply`): from the
/// prompt's acceptance, which names its turn, until its request returns. Dropped, it reads no
/// more; a connection that ended before the turn did read nothing.
pub(crate) struct LaneReplyReader {
    hub: Weak<Hub>,
    lane: String,
    key: u64,
    ended: tokio::sync::watch::Receiver<bool>,
}

/// Each [`LaneReplyReader`]'s own key.
static NEXT_READER: AtomicU64 = AtomicU64::new(1);

impl LaneReplyReader {
    /// `accepted` with this reader's registration first: the acceptance names the turn the
    /// prompt runs in (`turnId`); a duplicate of a prompt already run names none to read.
    pub(crate) fn watch(
        &self,
        accepted: Option<Box<dyn FnOnce(Value) + Send>>,
    ) -> Box<dyn FnOnce(Value) + Send> {
        let (hub, lane, key, ended) =
            (self.hub.clone(), self.lane.clone(), self.key, self.ended.clone());
        Box::new(move |v: Value| {
            // A duplicate of a prompt already run, or a steer into another prompt's turn: the
            // turn's reply answers more than this caller's prompt, so it reads none of it.
            let duplicate = v.get("duplicate").and_then(Value::as_bool) == Some(true)
                || v.get("steer").and_then(Value::as_bool) == Some(true);
            if let (Some(hub), Some(turn), false) =
                (hub.upgrade(), v.get("turnId").and_then(Value::as_str), duplicate)
            {
                hub.lane_report_reply_register(&lane, turn, key, ended);
            }
            if let Some(accepted) = accepted {
                accepted(v);
            }
        })
    }
}

impl Drop for LaneReplyReader {
    fn drop(&mut self) {
        let Some(hub) = self.hub.upgrade() else { return };
        let mut lanes = hub.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(reads) = lanes.get_mut(&self.lane) {
            reads.replies.retain(|_, readers| {
                readers.remove(&self.key);
                !readers.is_empty()
            });
            reads.trim();
        }
    }
}

impl Hub {
    /// A reader for a prompt to `lane` whose caller waits for its reply and prints it, when the
    /// caller is the session the lane reports to; `ended` is the caller's connection's end.
    pub(crate) fn lane_report_reply_reader(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        ended: tokio::sync::watch::Receiver<bool>,
    ) -> Option<LaneReplyReader> {
        let caller = caller?;
        (self.lane_report_parent(lane).as_deref() == Some(caller)).then(|| LaneReplyReader {
            hub: Arc::downgrade(self),
            lane: lane.to_owned(),
            key: NEXT_READER.fetch_add(1, Ordering::Relaxed),
            ended,
        })
    }

    /// Reader `key` waits for turn `turn_id` of `lane`; a turn that already ended is read now.
    fn lane_report_reply_register(
        &self,
        lane: &str,
        turn_id: &str,
        key: u64,
        ended: tokio::sync::watch::Receiver<bool>,
    ) {
        let Some(parent) = self.lane_report_parent(lane) else { return };
        let mut lanes = self.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
        let reads = lanes.entry(lane.to_owned()).or_default();
        reads.parent = parent;
        let live = !*ended.borrow();
        reads.replies.entry(turn_id.to_owned()).or_default().insert(key, ended);
        let ended = reads.turns.values_mut().filter(|r| r.turn_id == turn_id && r.ended);
        for receipt in ended.filter(|r| !r.joined) {
            receipt.read |= live;
        }
    }
}

impl Hub {
    /// Turn `turn` of `lane` started with messages that joined one turn (`digest.rs`).
    pub(super) fn lane_report_turn_joined(&self, lane: &str, turn: u64) {
        let Some(parent) = self.lane_report_parent(lane) else { return };
        let mut lanes = self.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
        let reads = lanes.entry(lane.to_owned()).or_default();
        reads.parent = parent;
        reads.turns.entry(turn).or_default().joined = true;
        reads.trim();
    }
}

impl Hub {
    /// Register only the parent's named local lanes and the turn running at registration.
    pub(crate) fn lane_report_wait(
        self: &Arc<Self>,
        caller: Option<&str>,
        ids: &[String],
    ) -> LaneReportWait {
        let mut guard = LaneReportWait { hub: Arc::downgrade(self), turns: Vec::new() };
        let Some(caller) = caller else { return guard };
        for id in ids {
            if self.lane_report_parent(id).as_deref() != Some(caller) {
                continue;
            }
            let Ok(session) = self.resolve(id) else { continue };
            let Some(running) = session.turn() else { continue };
            let mut lanes = self.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
            let reads = lanes.entry(id.clone()).or_default();
            reads.parent = caller.to_owned();
            *reads.waits.entry(running.turn_id.clone()).or_default() += 1;
            // The result can have arrived between reading the running turn and taking this lock.
            for receipt in
                reads.turns.values_mut().filter(|r| r.turn_id == running.turn_id && r.ended)
            {
                receipt.read = true;
            }
            guard.turns.push((id.clone(), running.turn_id));
        }
        guard
    }

    /// Record one completed turn. Called before report delivery and by reads racing that hook.
    pub(super) fn lane_report_ended(&self, lane: &str, turn: u64) {
        let Ok(session) = self.resolve(lane) else { return };
        let Some(last) = session.read_meta(|m| m.last_turn.clone()) else { return };
        // Never attribute the next turn's result to this turn if its end hooks run out of order.
        if last.get("turnCount").and_then(Value::as_u64) != Some(turn) {
            return;
        }
        self.lane_report_record_result(lane, &last);
    }

    /// A result names the count captured before its turn released the queue, never the count
    /// of a successor which may already be running when this result is written.
    pub(super) fn lane_report_record_result(&self, lane: &str, result: &Value) {
        let Some(parent) = self.lane_report_parent(lane) else { return };
        let Some(turn) = result.get("turnCount").and_then(Value::as_u64) else { return };
        let mut lanes = self.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
        let reads = lanes.entry(lane.to_owned()).or_default();
        reads.parent = parent;
        let receipt = reads.turns.entry(turn).or_default();
        receipt.turn_id =
            result.get("turnId").and_then(Value::as_str).unwrap_or_default().to_owned();
        receipt.start_seq = result.get("turnSeq").and_then(Value::as_u64).unwrap_or(0);
        receipt.ended = true;
        receipt.read |= reads.waits.contains_key(&receipt.turn_id);
        let (turn_id, joined) = (receipt.turn_id.clone(), receipt.joined);
        if !joined
            && reads.reply_read(&turn_id)
            && let Some(receipt) = reads.turns.get_mut(&turn)
        {
            receipt.read = true;
        }
        reads.trim();
    }

    fn lane_report_sync(&self, lane: &str) {
        if let Ok(session) = self.resolve(lane)
            && let Some(turn) = session
                .meta()
                .last_turn
                .as_ref()
                .and_then(|v| v.get("turnCount"))
                .and_then(Value::as_u64)
        {
            self.lane_report_ended(lane, turn);
        }
    }

    pub(super) fn lane_report_was_read(&self, lane: &str, turn: u64) -> bool {
        self.lane_report_sync(lane);
        self.lane_report_reads
            .lanes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(lane)
            .and_then(|r| r.turns.get(&turn))
            .is_some_and(|r| r.read)
    }

    pub(super) fn lane_report_forget(&self, id: &str) {
        self.lane_report_reads
            .lanes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|lane, reads| lane != id && reads.parent != id);
    }

    /// `lane`'s link ended: its receipts go, and those of lanes it started stay.
    pub(super) fn lane_report_unlinked(&self, lane: &str) {
        self.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner()).remove(lane);
    }

    /// A successful completion wait returned this ended result. Running/permission hits do not count.
    pub(crate) fn lane_report_wait_read(self: &Arc<Self>, caller: Option<&str>, rows: &[Value]) {
        for row in rows {
            let Some(lane) = row.get("sessionId").and_then(Value::as_str) else { continue };
            let ended = row.get("matched").and_then(Value::as_array).is_some_and(|a| {
                a.iter().any(|v| matches!(v.as_str(), Some("ready" | "done" | "turnEnded")))
            });
            if !ended {
                continue;
            }
            let turn_id = row.pointer("/lastTurn/turnId").and_then(Value::as_str);
            self.lane_report_read_where(caller, lane, |r| {
                turn_id.is_some_and(|id| id == r.turn_id)
            });
        }
    }

    /// History includes exact ended turn ids, not just the newest turn's current state.
    pub(crate) fn lane_report_history_read(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        turns: &[Value],
    ) {
        self.lane_report_read_where(caller, lane, |r| {
            turns.iter().any(|t| {
                t.get("endedAt").is_some()
                    && t.get("turnId").and_then(Value::as_str) == Some(r.turn_id.as_str())
            })
        });
    }

    /// `last` reads transcript events. Count only a returned result together with its reply,
    /// never a filtered state-only read or a page of an older turn.
    pub(crate) fn lane_report_events_read(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        events: &[EventRecord],
    ) {
        self.lane_report_read_events(caller, lane, events, |e| Some((e.seq, &e.kind, &e.msg)));
    }

    /// Extracts compact `(turn_id, max_agent_message_chunk_seq_below_turn_result)` spans from a
    /// page so cached serialized pages can evaluate lane report reads without retaining or
    /// re-parsing a `serde_json::Value` tree.
    pub(crate) fn lane_report_turn_spans(events: &[EventRecord]) -> Arc<[(String, u64)]> {
        let has_result = events.iter().any(|e| e.kind == "turn_result");
        if !has_result {
            return Arc::from([]);
        }
        let mut chunk_seqs: Vec<u64> = events
            .iter()
            .filter(|e| {
                e.msg.pointer("/params/update/sessionUpdate").and_then(Value::as_str)
                    == Some("agent_message_chunk")
            })
            .map(|e| e.seq)
            .collect();
        if chunk_seqs.is_empty() {
            return Arc::from([]);
        }
        chunk_seqs.sort_unstable();
        let mut spans = Vec::new();
        for e in events {
            if e.kind == "turn_result"
                && let Some(turn_id) = e.msg.get("turnId").and_then(Value::as_str)
            {
                let below = chunk_seqs.partition_point(|&seq| seq < e.seq);
                if let Some(&max_chunk) = below.checked_sub(1).and_then(|i| chunk_seqs.get(i)) {
                    spans.push((turn_id.to_owned(), max_chunk));
                }
            }
        }
        Arc::from(spans)
    }

    /// Evaluates lane-report read tracking against a cached serialized page's compact turn spans.
    pub(crate) fn lane_report_cached_page_read(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        spans: &[(String, u64)],
    ) {
        if caller.is_none() || spans.is_empty() {
            return;
        }
        self.lane_report_read_where(caller, lane, |r| {
            r.start_seq > 0
                && spans
                    .iter()
                    .any(|(turn_id, max_chunk)| turn_id == &r.turn_id && *max_chunk > r.start_seq)
        });
    }

    /// An unchanged cached page contains the same records as a fresh read. Check the current
    /// caller and current lane link just as on a fresh read.
    #[cfg(test)]
    pub(crate) fn lane_report_event_page_read(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        page: &Value,
    ) {
        if let Some(events) = page.get("events").and_then(Value::as_array) {
            self.lane_report_read_events(caller, lane, events, |e| {
                Some((e.get("seq")?.as_u64()?, e.get("kind")?.as_str()?, e.get("msg")?))
            });
        }
    }

    fn lane_report_read_events<E>(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        events: &[E],
        fields: impl Fn(&E) -> Option<(u64, &str, &Value)>,
    ) {
        self.lane_report_read_where(caller, lane, |r| {
            r.start_seq > 0
                && events.iter().filter_map(&fields).any(|(end, kind, msg)| {
                    kind == "turn_result"
                        && msg.get("turnId").and_then(Value::as_str) == Some(r.turn_id.as_str())
                        && events.iter().filter_map(&fields).any(|(seq, _, msg)| {
                            seq > r.start_seq
                                && seq < end
                                && msg
                                    .pointer("/params/update/sessionUpdate")
                                    .and_then(Value::as_str)
                                    == Some("agent_message_chunk")
                        })
                })
        });
    }

    fn lane_report_read_where(
        self: &Arc<Self>,
        caller: Option<&str>,
        lane: &str,
        observed: impl Fn(&Receipt) -> bool,
    ) {
        let Some(caller) =
            caller.filter(|caller| self.lane_report_parent(lane).as_deref() == Some(*caller))
        else {
            return;
        };
        self.lane_report_sync(lane);
        let turns = {
            let mut lanes = self.lane_report_reads.lanes.lock().unwrap_or_else(|e| e.into_inner());
            let Some(reads) = lanes.get_mut(lane) else { return };
            reads
                .turns
                .iter_mut()
                .filter_map(|(turn, receipt)| {
                    if !receipt.ended || !observed(receipt) {
                        return None;
                    }
                    receipt.read = true;
                    Some(*turn)
                })
                .collect::<Vec<_>>()
        };
        for turn in turns {
            self.lane_report_reconcile_read(caller, lane, turn);
        }
    }

    /// If the result was read after admission, remove only its still-waiting report. An already
    /// started turn is never cancelled. Repeated reads and the admission race are idempotent.
    pub(super) fn lane_report_reconcile_read(
        self: &Arc<Self>,
        parent: &str,
        lane: &str,
        turn: u64,
    ) {
        if !self.lane_report_was_read(lane, turn) {
            return;
        }
        let Ok(session) = self.resolve(parent) else { return };
        // Validate provenance and remove under the same lock: a person's edit must never
        // disappear because an earlier snapshot still called the prompt a lane report.
        let mut queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
        let (removed, mut ledger) = {
            let queue = &mut *queue;
            let indices: Vec<usize> = queue
                .iter()
                .enumerate()
                .filter_map(|(index, q)| {
                    let p = q.run.provenance.as_ref()?;
                    (p.get("kind").and_then(Value::as_str) == Some(super::lane_reports::KIND)
                        && p.get("from").and_then(Value::as_str) == Some(lane)
                        && p.get("turn").and_then(Value::as_u64) == Some(turn))
                    .then_some(index)
                })
                .collect();
            let ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
            let removed: Vec<_> =
                indices.into_iter().rev().map(|index| queue.remove(index)).collect();
            session.queued.fetch_sub(removed.len() as u64, Ordering::SeqCst);
            (removed, ledger)
        };
        let archived: Vec<_> = removed
            .into_iter()
            .map(|removed| {
                let id = removed.prompt_id.clone();
                let text = prompt_text(&removed.run.blocks);
                let provenance = removed.run.provenance.clone().unwrap_or(Value::Null);
                self.settle_removed(
                    &session,
                    removed,
                    &mut ledger,
                    json!({"reason": "lane-result-read"}),
                );
                (id, text, provenance)
            })
            .collect();
        drop(ledger);
        // Taken out and logged under one lock, as `remove_queued_by` does.
        drop(queue);
        for (id, text, provenance) in archived {
            self.lane_report_delivered_read(&session, lane, &id, &text, &provenance);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "lane_report_reads_tests.rs"]
mod tests;
