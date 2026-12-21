//! A chat's restore point: where its next log load begins (cmuxterm-hq
//! `docs/design/acpmux-per-chat-startup.md`).
//!
//! Leo, 2026-11-12: "even if a chat is long, there should be no percievable difference".
//!
//! A log load (`log_load.rs`) folds the chat's log: its ownership epoch, its transfer authority,
//! an open turn, a subagent retry, its queue, the message copies a crash left unwritten. Each
//! fold read the whole log, so a god chat's first prompt after a start waited for about ten
//! reads of its history. A load whose folds ended quiet, and that appended nothing, saves the seq
//! it read to in `restore-point.json`, with the few values that carry across it (the epoch, the
//! authority, the queue's branch, holds and order, `QueueCarry`). The next load folds only the
//! records after that seq from those values. Quiet means nothing waited: no queued prompt, no
//! prompt between the queue and its turn, no open turn, no move, no agent pair message still held (a point carries those, `QueueCarry`), no subagent
//! retry, no message copy still to write. Every other part of each fold was empty there, so the
//! fold of what follows gives what a fold of the whole log gives (`restore_point_tests.rs`
//! folds both ways).
//!
//! A load that did not end quiet keeps the point it began from: still right, since nothing
//! before that seq changed. A point that does not match its log (the record at its seq differs,
//! or its seq is past the log's end) is not used; the load reads the whole log.

use super::*;

/// The point's format. Another one is not read: the load reads the whole log and saves this one.
// Older points could split a steer request from its late refusal.
// Rebuild those once from the durable journal.
const VERSION: u32 = 2;

#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RestorePoint {
    pub(crate) v: u32,
    /// The last record the load that saved it read.
    pub(crate) seq: u64,
    /// That record's time and kind: a log replaced since (an import) does not match.
    pub(crate) at: u64,
    pub(crate) kind: String,
    /// The highest transfer fencing epoch through `seq` (`transfer_authority.rs`).
    pub(crate) ownership_epoch: u64,
    /// The last transfer record through `seq` that decides authority, as `(seq, blocked)`.
    pub(crate) transfer_authority: Option<(u64, bool)>,
    pub(crate) queue: super::queue::QueueCarry,
    /// The prompts a `prompt_stop_requested` through `seq` names (`auto_resume.rs`
    /// `seed_prompt_stops`); none in a point saved before it was carried.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) prompt_stops: Option<Vec<String>>,
}

impl Hub {
    /// `session`'s restore point, when it matches its log; none for a chat read whole.
    pub(super) fn read_restore_point(&self, session: &Session) -> Option<RestorePoint> {
        let bytes = self.store.restore_point(&session.id)?;
        let point: RestorePoint = serde_json::from_slice(&bytes).ok()?;
        if point.v != VERSION || point.seq == 0 || point.seq > session.seq.load(Ordering::SeqCst) {
            return None;
        }
        // A fork's log joins its parent's (`store/fork_view.rs`): it is read whole.
        if session.read_meta(|m| m.fork_seq).is_some() {
            return None;
        }
        let record = self.record_at(session, point.seq)?;
        (record.at == point.at && record.kind == point.kind).then_some(point)
    }

    /// The record at `seq`, read from the end of the records before `seq + 1`: a page of the log,
    /// never the segment that holds it (`Store::scan_back`). `events` from `seq - 1` parsed that
    /// whole segment, as much as a fold of the log the point is there to skip.
    pub(super) fn record_at(&self, session: &Session, seq: u64) -> Option<EventRecord> {
        self.record_in(&session.id, seq)
    }

    /// [`Self::record_at`] of the chat `id`.
    pub(super) fn record_in(&self, id: &str, seq: u64) -> Option<EventRecord> {
        let mut found = None;
        self.store
            .scan_back(id, seq - 1, seq + 1, &|_, _| false, &mut |rec| {
                found = Some(rec);
                false
            })
            .ok()?;
        found.filter(|r| r.seq == seq)
    }

    /// Saves `point` for `session`'s next load. A failed write leaves the last one, which is
    /// still right.
    pub(super) fn save_restore_point(&self, session: &Session, mut point: RestorePoint) {
        if session.read_meta(|m| m.fork_seq).is_some() || point.seq == 0 {
            return;
        }
        let Some(record) = self.record_at(session, point.seq) else { return };
        point.v = VERSION;
        point.at = record.at;
        point.kind = record.kind;
        let Ok(bytes) = serde_json::to_vec(&point) else { return };
        if let Err(error) = self.store.save_restore_point(&session.id, &bytes) {
            tracing::debug!(session = %session.id, "restore point not saved: {error:#}");
        }
    }

    /// Fast read of `session`'s saved restore-point seq for adoption ordering (0 when absent or
    /// mismatched version/bounds); does not scan the log.
    pub(super) fn restore_point_seq(&self, session: &Session) -> u64 {
        let Some(bytes) = self.store.restore_point(&session.id) else { return 0 };
        let Ok(point) = serde_json::from_slice::<RestorePoint>(&bytes) else { return 0 };
        if point.v != VERSION || point.seq > session.seq.load(Ordering::Relaxed) {
            return 0;
        }
        point.seq
    }

    /// Advances `session`'s restore point in the background after a turn ends quietly, throttled
    /// per chat. Without this, long-running active chats only wrote `restore-point.json` at a
    /// quiet startup, accumulating 100k+ unread events across turns and stalling future restarts.
    pub(in crate::hub) fn advance_restore_point_at_turn_end(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) {
        const EVERY: std::time::Duration = std::time::Duration::from_secs(30);
        if self.shutting_down()
            || !self.session_log_loaded(session)
            || session.turn().is_some()
            || session.queued() > 0
            || session.read_meta(|m| m.fork_seq.is_some() || m.subagent_retry_open)
            || Self::keeps_unstored(session)
        {
            return;
        }
        type Saving = HashMap<String, Option<std::time::Instant>>;
        static SAVING: std::sync::LazyLock<std::sync::Mutex<Saving>> =
            std::sync::LazyLock::new(Default::default);
        {
            let mut saving = SAVING.lock().unwrap_or_else(|e| e.into_inner());
            match saving.get(&session.id) {
                Some(None) => return,
                Some(Some(at)) if at.elapsed() < EVERY => return,
                _ => {}
            }
            saving.insert(session.id.clone(), None);
        }
        let (hub, session) = (self.clone(), session.clone());
        let save = move || {
            crate::qos::background(|| {
                hub.save_restore_point_now(&session);
            });
            SAVING
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(session.id.clone(), Some(std::time::Instant::now()));
        };
        match tokio::runtime::Handle::try_current() {
            // bare blocking (daemon): owned startup, loader, probe, timer, or restore work
            Ok(rt) => drop(rt.spawn_blocking(save)),
            Err(_) => save(),
        }
    }

    /// Incrementally advances `restore-point.json` from the previous restore point through
    /// `settled_seq` when `session` is quiet, using read-only folds and verifying `settled_seq`
    /// is unchanged before writing. Returns true when a newer restore point was saved.
    pub(super) fn save_restore_point_now(self: &Arc<Self>, session: &Arc<Session>) -> bool {
        if self.shutting_down()
            || session.turn().is_some()
            || session.queued() > 0
            || session.read_meta(|m| m.fork_seq.is_some() || m.subagent_retry_open)
            || Self::keeps_unstored(session)
        {
            return false;
        }
        let Ok(_loaded) = session.log_load.try_lock() else { return false };
        let point = self.read_restore_point(session);
        let read_to = self.settled_seq(session);
        if read_to == 0 || point.as_ref().is_some_and(|p| p.seq >= read_to) {
            return false;
        }
        let after = point.as_ref().map_or(0, |p| p.seq);
        let Ok(ownership_epoch) = self.ownership_epoch_after(
            &session.id,
            after,
            point.as_ref().map_or(0, |p| p.ownership_epoch),
        ) else {
            return false;
        };
        if self.shutting_down() {
            return false;
        }
        let Some(transfer_authority) = self.scan_transfer_authority_after(session, point.as_ref())
        else {
            return false;
        };
        if !matches!(self.open_turn(session, after), Some(None)) || self.shutting_down() {
            return false;
        }
        let Some(queue) =
            self.fold_quiet_queue_carry(session, point.as_ref().map(|p| (p.seq, &p.queue)))
        else {
            return false;
        };
        if self.shutting_down() {
            return false;
        }
        let Some(stops_set) = self.read_prompt_stops_after(
            session,
            after,
            point.as_ref().and_then(|p| p.prompt_stops.as_deref()),
        ) else {
            return false;
        };
        let mut prompt_stops: Vec<String> = stops_set.into_iter().collect();
        prompt_stops.sort();
        if !super::message_events::recover_message_events_after(self, session, after) {
            return false;
        }
        if self.shutting_down()
            || session.turn().is_some()
            || session.queued() > 0
            || session.read_meta(|m| m.subagent_retry_open)
            || Self::keeps_unstored(session)
            || self.settled_seq(session) != read_to
        {
            return false;
        }
        self.save_restore_point(
            session,
            RestorePoint {
                seq: read_to,
                ownership_epoch,
                transfer_authority,
                queue,
                prompt_stops: Some(prompt_stops),
                ..Default::default()
            },
        );
        true
    }

    /// Pure scan of `prompt_stop_requested` records past `after`, starting from `point_stops`.
    fn read_prompt_stops_after(
        &self,
        session: &Session,
        after: u64,
        point_stops: Option<&[String]>,
    ) -> Option<HashSet<String>> {
        // A point that carries none (one saved before this) is read past: the whole log.
        let (after, mut roots) = match point_stops {
            Some(stops) => (after, stops.iter().cloned().collect::<HashSet<_>>()),
            None => (0, HashSet::new()),
        };
        self.store
            .scan_kinds_after(&session.id, after, &["prompt_stop_requested"], &mut |event| {
                if event.dir == "mux"
                    && event.kind == "prompt_stop_requested"
                    && let Some(prompt) = event.msg.get("promptId").and_then(Value::as_str)
                {
                    roots.insert(prompt.to_owned());
                }
                true
            })
            .ok()?;
        Some(roots)
    }

    /// `session`'s last seq, read while no append is under way: a load that reads the same
    /// before and after its folds appended nothing, and its folds read every record through it.
    pub(super) fn settled_seq(&self, session: &Session) -> u64 {
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        session.seq.load(Ordering::SeqCst)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "restore_point_tests.rs"]
mod tests;
