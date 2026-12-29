//! The mirror's unit: one source frame's changes for an origin and the mark
//! after them, written in one log append with the mark last.
//!
//! A unit never enters the per-row keyed slots. It waits in its origin's
//! `UpdateKey::Source` slot, the slot takeovers use, so units and takeovers
//! for one origin leave the queue in the order they came. Rows of another
//! source for the same origin wait in the row slots and are refused by
//! ownership when the writer reaches them, so no row slot can carry a change
//! the mark claims. At most two units per origin are unapplied: one in the
//! writer's storage retry and one the slot took meanwhile, joined into one
//! append; another is refused as full.
//!
//! A unit names the mark it follows (`after`), and the writer applies it
//! only when that is the origin's mark now; a walk's first unit names none
//! and applies only while the mark is off. A unit the writer dropped after
//! `submit_unit` answered (the origin leaving, a takeover, a removal) leaves
//! the mark where it was, so the stream's next unit is refused whole too and
//! the dialer starts again from the mark: no mark is ever ahead of rows that
//! were never written.
use super::*;
use acpmux_book::index::{IndexRecord, MarkRecord, MirrorMark};
use std::collections::HashSet;

/// The fewest bytes one operation takes in a frame: a `gone` op with a
/// one-byte origin and chat id, `{"op":"gone","seq":0,"origin":"a","chatId":"a"}`,
/// and its comma.
pub const MIN_OP_BYTES: usize = 50;

/// The most operations in one frame a peer sends: the serving side cuts every
/// list frame (a delta, a page) at `MAX_REPLAY_FRAME_BYTES` and a window at its
/// row count, 5,242 of the smallest op.
pub const MAX_FRAME_CHANGES: usize = crate::wire::MAX_REPLAY_FRAME_BYTES / MIN_OP_BYTES;

/// At most this many changes in one unit, the bound on rows held per origin.
/// A unit applies in one writer turn at about 3.7 µs a row, so a local row in
/// the same turn waited about 20 ms behind a unit of [`MAX_FRAME_CHANGES`]
/// against 75 µs alone; at this size it waits about 2 ms. The dialer cuts a
/// frame into units of this size, each with the mark after its last change.
/// Measured: about 3.7 µs a row in one writer turn: 512 rows hold a local write about 2 ms.
pub const MAX_UNIT_CHANGES: usize = 512;

/// At most this many mirror changes in one writer turn, all origins together
/// (decision 298). A turn writes its units before a local row queued with them,
/// at 4.1 to 5.1 µs a change whatever the count (build, append, the index apply
/// and publishing, measured at 512 to 15,360 changes a turn), and ends with one
/// log sync of about 0.3 ms. So a local row waits behind at most two units,
/// about 5 ms: with 30 units of [`MAX_UNIT_CHANGES`] queued, its capped p95 was
/// 4.1 to 5.5 ms, against 8.0 to 10.0 ms at four units, where the bound of 10 ms
/// sat on the p95 (`turn_cap_compare`, cmux#44124). Draining all 30 units took
/// within 3% of the same time at both counts. The units past this count wait for the next turns.
pub const MAX_TURN_UNIT_CHANGES: usize = 2 * MAX_UNIT_CHANGES;

pub enum UnitChange {
    Summary(Box<Summary>),
    Gone { chat_id: String },
}

pub struct MirrorUnit {
    pub origin: String,
    /// The mark this unit follows: the origin's mark when the source sent it,
    /// or none for a walk's first unit.
    pub after: Option<MirrorMark>,
    pub changes: Vec<UnitChange>,
    pub mark: MirrorMark,
}

#[derive(Default)]
pub struct Counters {
    forged: AtomicU64,
    rows_over_bound: AtomicU64,
    applied: AtomicU64,
    full: AtomicU64,
    not_owner: AtomicU64,
    held: AtomicU64,
    storage: AtomicU64,
    mark_bytes: AtomicU64,
    out_of_order: AtomicU64,
    join_refused: AtomicU64,
    /// Units queued and not yet handled by the writer, per origin.
    in_flight: Mutex<HashMap<Arc<str>, u32>>,
    /// The takeovers the writer handled, per origin and by any source.
    takeovers: Mutex<HashMap<Arc<str>, TakeoverTurns>>,
    /// Woken after each writer turn: a unit was handled or an origin moved.
    settled: Notify,
}

/// The takeovers the writer handled for one origin: those it applied (the
/// source set, the mark off) and those it held with the origin (leaving, or
/// its record waiting for the storage retry), and those it refused (the
/// origin past the bound on origins). A held takeover that is later released
/// counts again when it applies.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct TakeoverTurns {
    pub applied: u64,
    pub held: u64,
    pub refused: u64,
}

/// What the writer did with one takeover.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum TakeoverTurn {
    Applied,
    Held,
    Refused,
}

/// One read of the mirror's counters.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MirrorCounts {
    /// Units refused whole because a change named another origin.
    pub forged: u64,
    /// Changes refused because their unit was over [`MAX_UNIT_CHANGES`].
    pub rows_over_bound: u64,
    /// Units written with their mark.
    pub applied: u64,
    /// Units refused because one was already unapplied for the origin.
    pub full: u64,
    /// Units refused whole because their source does not own the origin.
    pub not_owner: u64,
    /// Units refused whole because the origin was leaving.
    pub held: u64,
    /// Unit appends that failed and wait for the storage retry.
    pub storage: u64,
    /// Bytes the marks added to their appends.
    pub mark_bytes: u64,
    /// Units refused whole because the mark they follow is not the origin's
    /// mark now, and unapplied units a takeover dropped.
    pub out_of_order: u64,
    /// Unapplied units dropped because the next unit did not follow their
    /// mark or came from another source.
    pub join_refused: u64,
}

impl Counters {
    fn add_in_flight(&self, origin: &Arc<str>, delta: i32) {
        if let Ok(mut in_flight) = self.in_flight.lock() {
            let count = in_flight.entry(origin.clone()).or_default();
            *count = count.saturating_add_signed(delta);
            if *count == 0 {
                in_flight.remove(origin);
            }
        }
    }

    pub(super) fn note_takeover(&self, origin: &str, turn: TakeoverTurn) {
        if let Ok(mut takeovers) = self.takeovers.lock() {
            let turns = takeovers.entry(origin.into()).or_default();
            match turn {
                TakeoverTurn::Applied => turns.applied = turns.applied.saturating_add(1),
                TakeoverTurn::Held => turns.held = turns.held.saturating_add(1),
                TakeoverTurn::Refused => turns.refused = turns.refused.saturating_add(1),
            }
        }
    }

    fn in_flight(&self, origin: &str) -> u32 {
        self.in_flight.lock().map_or(0, |in_flight| in_flight.get(origin).copied().unwrap_or(0))
    }

    /// Wakes the dialers waiting for an origin to settle.
    pub(super) fn wake(&self) {
        self.settled.notify_waiters();
    }

    fn read(&self) -> MirrorCounts {
        MirrorCounts {
            forged: self.forged.load(Ordering::Relaxed),
            rows_over_bound: self.rows_over_bound.load(Ordering::Relaxed),
            applied: self.applied.load(Ordering::Relaxed),
            full: self.full.load(Ordering::Relaxed),
            not_owner: self.not_owner.load(Ordering::Relaxed),
            held: self.held.load(Ordering::Relaxed),
            storage: self.storage.load(Ordering::Relaxed),
            mark_bytes: self.mark_bytes.load(Ordering::Relaxed),
            out_of_order: self.out_of_order.load(Ordering::Relaxed),
            join_refused: self.join_refused.load(Ordering::Relaxed),
        }
    }
}

/// A unit whose append failed. A takeover after it drops it.
pub(super) struct RetryUnit {
    source: Source,
    after: Option<MirrorMark>,
    changes: Vec<UnitChange>,
    mark: MirrorMark,
}

#[derive(Default)]
pub(super) struct WriterMirror {
    pub counters: Arc<Counters>,
    units: HashMap<String, RetryUnit>,
    off: HashSet<String>,
    /// [`MAX_TURN_UNIT_CHANGES`]; a measurement lifts it to compare.
    pub turn_changes: usize,
    /// Unit appends a test makes fail before they write.
    #[cfg(test)]
    pub fail_appends: usize,
}

impl WriterMirror {
    pub(super) fn new(counters: Arc<Counters>) -> Self {
        Self {
            counters,
            units: HashMap::new(),
            off: HashSet::new(),
            turn_changes: MAX_TURN_UNIT_CHANGES,
            #[cfg(test)]
            fail_appends: 0,
        }
    }

    pub(super) fn retry_pending(&self) -> bool {
        !self.units.is_empty() || !self.off.is_empty()
    }
}

impl Hub {
    /// Queues one frame's unit. The unit is checked whole here: every change
    /// must name the unit's origin and the count must be in bound. Ownership
    /// is checked whole by the writer. Nothing is applied if this refuses.
    pub fn submit_unit(&self, source: Source, unit: MirrorUnit) -> Result<(), HubError> {
        let counters = &self.mirror;
        if let Err(error) = origins::validate_takeover(&unit.origin, source) {
            counters.forged.fetch_add(1, Ordering::Relaxed);
            return Err(error);
        }
        if unit.changes.len() > MAX_UNIT_CHANGES {
            counters.rows_over_bound.fetch_add(unit.changes.len() as u64, Ordering::Relaxed);
            return Err(HubError::UnitRowLimit);
        }
        let mut changes = Vec::with_capacity(unit.changes.len());
        for change in unit.changes {
            match change {
                UnitChange::Summary(summary) => {
                    if summary.origin != unit.origin {
                        counters.forged.fetch_add(1, Ordering::Relaxed);
                        return Err(HubError::ForgedOrigin(summary.origin));
                    }
                    changes.push(UnitChange::Summary(Box::new(summary.prepare()?)));
                }
                UnitChange::Gone { chat_id } => {
                    RowKey::new(unit.origin.as_str(), chat_id.as_str()).validate()?;
                    changes.push(UnitChange::Gone { chat_id });
                }
            }
        }
        let origin = unit.origin;
        let key: Arc<str> = origin.as_str().into();
        let unit = MirrorUnit { origin, after: unit.after, changes, mark: unit.mark };
        // Counted before the enqueue, so the writer never handles a unit the
        // count does not hold.
        counters.add_in_flight(&key, 1);
        let result = self.updates.enqueue(
            UpdateKey::Source(key.clone()),
            PendingUpdate::Unit { source, unit: Box::new(unit) },
        );
        if result.is_err() {
            counters.add_in_flight(&key, -1);
        }
        if matches!(result, Err(HubError::UnitQueueFull)) {
            counters.full.fetch_add(1, Ordering::Relaxed);
        }
        result
    }

    /// No unit of `origin` is queued, in the writer or waiting for the
    /// storage retry, and the origin is not leaving: the mark is where every
    /// unit the source sent left it.
    pub fn mirror_settled(&self, origin: &str) -> bool {
        self.mirror.in_flight(origin) == 0
            && self.updates.pending.lock().is_ok_and(|pending| !pending.retrying.contains(origin))
            && !self.published.load().is_origin_leaving(origin)
    }

    /// The takeovers of `origin` the writer handled so far. Each writer turn
    /// wakes [`Self::wait_mirror_until`], so a dialer waits on a change here.
    pub fn takeover_turns(&self, origin: &str) -> TakeoverTurns {
        self.mirror.takeovers.lock().map_or_else(
            |_| TakeoverTurns::default(),
            |turns| turns.get(origin).copied().unwrap_or_default(),
        )
    }

    /// Waits until [`Self::mirror_settled`], woken by the writer's turns.
    pub async fn wait_mirror_settled(&self, origin: &str) {
        self.wait_mirror_until(|hub| hub.mirror_settled(origin)).await;
    }

    /// Waits until `done` holds, checked again after each writer turn.
    pub async fn wait_mirror_until(&self, done: impl Fn(&Self) -> bool) {
        loop {
            let notified = self.mirror.settled.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if done(self) {
                return;
            }
            notified.await;
        }
    }

    /// The mark of the last unit written for `origin`, if no takeover wrote
    /// it off since.
    pub fn mirror_mark(&self, origin: &str) -> Option<MirrorMark> {
        self.published.load().mirror_mark(origin)
    }

    pub fn mirror_counts(&self) -> MirrorCounts {
        self.mirror.read()
    }
}

impl UnitChange {
    fn chat_id(&self) -> &str {
        match self {
            Self::Summary(summary) => &summary.chat_id,
            Self::Gone { chat_id } => chat_id,
        }
    }
}

impl HubWriter {
    pub(super) fn apply_unit(&mut self, source: Source, unit: MirrorUnit) -> Result<(), HubError> {
        let key: Arc<str> = unit.origin.as_str().into();
        let result = self.apply_queued_unit(source, unit);
        self.mirror.counters.add_in_flight(&key, -1);
        self.mirror.counters.wake();
        result
    }

    fn apply_queued_unit(&mut self, source: Source, unit: MirrorUnit) -> Result<(), HubError> {
        let MirrorUnit { origin, after, changes, mark } = unit;
        let mut retry = RetryUnit { source, after, changes, mark };
        // A unit queued before an earlier one's append failed goes after it:
        // the two are written as one, in order, with the newer mark. They
        // join only when the later one follows the earlier one's mark from
        // the same source; otherwise the earlier one is dropped.
        if let Some(mut earlier) = self.mirror.units.remove(&origin) {
            if earlier.source == source && retry.after == Some(earlier.mark) {
                earlier.changes.append(&mut retry.changes);
                earlier.mark = retry.mark;
                retry = earlier;
            } else {
                self.mirror.counters.join_refused.fetch_add(1, Ordering::Relaxed);
            }
        }
        self.write_unit(&origin, retry)
    }

    fn write_unit(&mut self, origin: &str, unit: RetryUnit) -> Result<(), HubError> {
        let counters = self.mirror.counters.clone();
        let current = self.published.load_full();
        if self.holds_origin(origin)
            || (self.origins.ended.contains_key(origin)
                && current
                    .origin(origin)
                    .is_some_and(|record| record.state == OriginState::Removed))
        {
            counters.held.fetch_add(1, Ordering::Relaxed);
            self.release_unit_slot(origin);
            return Err(HubError::UnitHeld);
        }
        if let Err(error) = self.check_source(unit.source, origin) {
            counters.not_owner.fetch_add(1, Ordering::Relaxed);
            self.release_unit_slot(origin);
            return Err(error);
        }
        if unit.after != current.mirror_mark(origin) {
            counters.out_of_order.fetch_add(1, Ordering::Relaxed);
            self.release_unit_slot(origin);
            return Err(HubError::UnitOutOfOrder);
        }
        // The last change for a chat in the unit wins; each chat is written once.
        #[cfg(test)]
        let began = std::time::Instant::now();
        let mut seen = HashSet::with_capacity(unit.changes.len());
        let mut keep = vec![false; unit.changes.len()];
        for (slot, change) in keep.iter_mut().zip(unit.changes.iter()).rev() {
            *slot = seen.insert(change.chat_id());
        }
        drop(seen);
        let mut seq = current.seq();
        let mut records = Vec::with_capacity(unit.changes.len());
        for (change, keep) in unit.changes.iter().zip(keep) {
            if !keep {
                continue;
            }
            let record = match change {
                UnitChange::Summary(summary) => {
                    let key = summary.key();
                    let existing = current.get_row(&key);
                    // As for every remote row: a closed one with no live row
                    // to close is not kept, and an unchanged one is not written.
                    if (!summary.is_live() && existing.is_none())
                        || existing.is_some_and(|row| row.same_content(summary))
                    {
                        continue;
                    }
                    IndexRecord {
                        seq: seq.saturating_add(1),
                        origin: origin.to_owned(),
                        chat_id: summary.chat_id.clone(),
                        summary: (**summary).clone(),
                        gone: false,
                    }
                }
                UnitChange::Gone { chat_id } => {
                    let key = RowKey::new(origin, chat_id.as_str());
                    if current.get_row(&key).is_none()
                        && (current.disk().is_none()
                            || current.is_shadowed(&key)
                            || current.is_snapshot_origin_hidden(origin))
                    {
                        continue;
                    }
                    IndexRecord {
                        seq: seq.saturating_add(1),
                        origin: origin.to_owned(),
                        chat_id: chat_id.clone(),
                        summary: Summary::new(chat_id.clone()),
                        gone: true,
                    }
                }
            };
            seq = seq.saturating_add(1);
            records.push(record);
        }
        let mark = MarkRecord { seq, origin: origin.to_owned(), mark: Some(unit.mark) };
        #[cfg(test)]
        let built = std::time::Instant::now();
        #[cfg(test)]
        {
            self.turn_measure.unit_ns[0] += built.duration_since(began).as_nanos();
        }
        #[cfg(test)]
        let injected = self.mirror.fail_appends.checked_sub(1).map(|left| {
            self.mirror.fail_appends = left;
        });
        #[cfg(not(test))]
        let injected: Option<()> = None;
        if let Some(log) = self.log.as_mut() {
            let appended = match injected {
                Some(()) => Err(std::io::Error::other("injected append failure")),
                None => log.append_unit(&records, &mark),
            };
            match appended {
                Ok(_) => {
                    counters.mark_bytes.fetch_add(mark.encoded_len(), Ordering::Relaxed);
                    self.log_dirty = true;
                }
                Err(error) => {
                    // The caller counts the returned error in `log_errors`.
                    counters.storage.fetch_add(1, Ordering::Relaxed);
                    self.storage_retry = Some(
                        std::time::Instant::now()
                            .checked_add(std::time::Duration::from_secs(1))
                            .unwrap_or_else(std::time::Instant::now),
                    );
                    // Only the changes that were to be written are kept;
                    // the rest were already no-ops against the index.
                    let changes = records
                        .into_iter()
                        .map(|record| {
                            if record.gone {
                                UnitChange::Gone { chat_id: record.chat_id }
                            } else {
                                UnitChange::Summary(Box::new(record.summary))
                            }
                        })
                        .collect();
                    self.hold_unit_slot(origin);
                    self.mirror.units.insert(
                        origin.to_owned(),
                        RetryUnit {
                            source: unit.source,
                            after: unit.after,
                            changes,
                            mark: unit.mark,
                        },
                    );
                    return Err(HubError::Log(error));
                }
            }
        }
        #[cfg(test)]
        {
            self.turn_measure.unit_ns[1] += built.elapsed().as_nanos();
        }
        self.mirror.off.remove(origin);
        self.release_unit_slot(origin);
        if let Some(job) = self.compaction.as_mut() {
            for record in &records {
                job.changed.insert(RowKey::new(origin, record.chat_id.as_str()));
            }
        }
        for record in &records {
            self.retry_log.remove(&RowKey::new(origin, record.chat_id.as_str()));
        }
        self.publish_unit(records, &mark);
        counters.applied.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }

    /// Publishes a unit's rows, already in the log, and then its mark. The rows
    /// apply into one owned index, so the unit copies each map's shared path
    /// once; the index is published once, before the rows' history and wakes,
    /// in the order a single apply keeps.
    fn publish_unit(&mut self, records: Vec<IndexRecord>, mark: &MarkRecord) {
        #[cfg(test)]
        let began = std::time::Instant::now();
        let current = self.published.load_full();
        let mut next = current.as_ref().clone();
        for record in &records {
            let key = RowKey::new(record.origin.as_str(), record.chat_id.as_str());
            next = if record.gone {
                let removed = next.remove_row(record.seq, &key);
                removed.unwrap_or(next).advance_seq(record.seq)
            } else {
                next.apply_summary_owned(record.seq, record.summary.clone())
            };
        }
        let next = next.apply_mark(mark);
        // One op per folder the unit touched, from before the unit to after it.
        let mut folders = std::collections::BTreeSet::new();
        let mut folder_ops = Vec::new();
        for record in &records {
            let key = RowKey::new(record.origin.as_str(), record.chat_id.as_str());
            let old = current.get_row(&key);
            let new = next.get_row(&key);
            let mut first = |row: &Option<Arc<Summary>>| {
                row.as_ref()
                    .filter(|row| {
                        acpmux_book::index::FolderKey::of(row)
                            .is_some_and(|folder| folders.insert(folder))
                    })
                    .cloned()
            };
            let old = first(&old);
            let new = first(&new);
            folder_ops.extend(next.folder_changes(&current, old.as_deref(), new.as_deref()));
        }
        #[cfg(test)]
        let applied = std::time::Instant::now();
        #[cfg(test)]
        {
            self.turn_measure.unit_ns[2] += applied.duration_since(began).as_nanos();
        }
        self.hold_history(current.seq(), next.seq());
        self.publish_folder_index(next, &folder_ops);
        for record in records {
            if record.gone {
                let key = RowKey::new(record.origin.as_str(), record.chat_id.as_str());
                self.record_history(ListItem::Gone {
                    seq: record.seq,
                    chat_id: record.chat_id,
                    origin: record.origin,
                });
                self.publish_gone(record.seq, &key);
            } else {
                let event = SummaryEvent { seq: record.seq, summary: Arc::new(record.summary) };
                self.record_history(ListItem::Summary(event.clone()));
                self.publish(event);
            }
        }
        #[cfg(test)]
        {
            self.turn_measure.unit_ns[3] += applied.elapsed().as_nanos();
        }
    }

    /// A takeover writes the origin's mark off in its own turn, so a replay
    /// after it gives no cursor and the new source walks. A unit still
    /// waiting for the storage retry no longer follows the mark: dropped.
    pub(super) fn write_mark_off(&mut self, origin: &str) {
        if self.mirror.units.remove(origin).is_some() {
            self.mirror.counters.out_of_order.fetch_add(1, Ordering::Relaxed);
            self.release_unit_slot(origin);
        }
        self.append_mark_off(origin);
    }

    fn append_mark_off(&mut self, origin: &str) {
        if self.published.load().mirror_mark(origin).is_none() && !self.mirror.off.contains(origin)
        {
            return;
        }
        let current = self.published.load_full();
        let record = MarkRecord { seq: current.seq(), origin: origin.to_owned(), mark: None };
        self.published.store(Arc::new(current.apply_mark(&record)));
        if let Some(log) = self.log.as_mut() {
            match log.append_mark(&record) {
                Ok(_) => {
                    self.log_dirty = true;
                    self.mirror.off.remove(origin);
                }
                Err(_) => {
                    self.log_errors.fetch_add(1, Ordering::Relaxed);
                    self.storage_retry = Some(
                        std::time::Instant::now()
                            .checked_add(std::time::Duration::from_secs(1))
                            .unwrap_or_else(std::time::Instant::now),
                    );
                    self.mirror.off.insert(origin.to_owned());
                }
            }
        }
    }

    /// Retries failed unit appends and mark-offs in the storage retry turn.
    pub(super) fn retry_mirror(&mut self) -> Option<HubError> {
        let mut first = None;
        let off: Vec<_> = self.mirror.off.iter().cloned().collect();
        for origin in off {
            self.append_mark_off(&origin);
        }
        let origins: Vec<_> = self.mirror.units.keys().cloned().collect();
        for origin in origins {
            let Some(unit) = self.mirror.units.remove(&origin) else { continue };
            if let Err(error) = self.write_unit(&origin, unit) {
                first.get_or_insert(error);
            }
        }
        first
    }

    fn hold_unit_slot(&self, origin: &str) {
        if let Ok(mut pending) = self.updates.pending.lock() {
            pending.retrying.insert(origin.into());
        }
    }

    fn release_unit_slot(&self, origin: &str) {
        if let Ok(mut pending) = self.updates.pending.lock() {
            pending.retrying.remove(origin);
        }
    }
}
