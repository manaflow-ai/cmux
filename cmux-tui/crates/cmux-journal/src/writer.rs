//! The writer thread: it takes every pending record as one batch, writes the batch with one
//! write, syncs it when it holds an acked record (group commit), rotates full segments, and
//! recovers from failed writes and syncs.
//!
//! Sync levels: an acked batch is synced with a barrier sync. The first barrier sync after a full
//! one starts the power-loss window; `Config::full_sync_interval` later the next batch's sync is a
//! full one, or, when no batch comes, a full sync runs alone. So an ack waits for a drive cache
//! flush at most once per interval, and never after an idle time.
//!
//! Sync markers (`format.rs`): after each successful sync that covered records, the writer owes a
//! marker that vouches for them. It appends it in the same write as the next records it writes to
//! that segment, ahead of them, after the durable listeners ran (so no reply waits for it), and
//! the next sync covers both; at a seal and at a rotation it appends it at once and one more full
//! sync covers it, so a sealed or full segment ends vouched for on the disk. Recovery trusts the
//! last segment only up to its last marker and writes the records after it again into a new
//! segment.
//!
//! The marker waits for the next records because the kernel charges a write by the pages it
//! dirties (macOS 16 KiB, Linux 4 KiB, each time a clean page becomes dirty), and a sync cleans
//! the pages it wrote. A marker appended right after its sync dirtied the page again on its own;
//! the full sync of the power-loss window, or the kernel's writeback, then cleaned it, and the next
//! batch dirtied it a third time: two pages charged for a lone acked change instead of one
//! (cmuxterm-hq#11322, `page_charge_tests.rs`). Written with the next records, it shares their
//! pages. A kill in between only means recovery writes the last synced batch again (step 4 of
//! `recovery.rs`), as it does for a marker an OS crash lost; nothing acked is lost.
//!
//! Failures:
//! - A failed write (a full disk): the segment is cut back to its size before the write, and the
//!   writer writes the same bytes again after a backoff. If the cut fails too, as below.
//! - A failed sync, or a failed cut: the writer never writes or syncs that segment again. A failed
//!   sync can leave the kernel's copy of its pages clean and lost, and a second sync would then
//!   report success for data that never reached the disk. It keeps every record after the durable
//!   LSN in memory (`retained`) and, after a backoff, writes them into a new segment whose header
//!   names the durable LSN as its "previous last LSN", so recovery reads the failed segment only
//!   through it. A restart in the backoff is safe too: the failed segment's records after its last
//!   marker are written again by recovery.
//! - A failed segment creation: made again from the start after a backoff.
//! - A panic on this thread (a listener's): the thread ends and the journal is closed: every
//!   append fails with `Closed`, every wait ends with `WriterEnded`, the listeners are dropped and
//!   `JournalStats::failing` says why. The daemon then stops (it never closed the journal itself),
//!   and recovery runs at its next start. The crate does not abort the process: the daemon owns
//!   that policy.
//!
//! While it backs off, the writer takes no new records; appends end in `AppendError::Backlog`
//! once `Config::max_pending_bytes` wait. Nothing waits for the disk except this thread.
//!
//! Kept records ([`crate::Journal::append_kept`]) are synced in idle time: once no record was
//! taken for `Config::kept_sync_quiet` after the last write. A burst of them (a person typing, a
//! script renaming) writes each batch at once and syncs none until it pauses, and the next acked
//! batch then syncs only its own records: before, it synced the whole burst in its turn (316
//! records, 1.17 MB: 7.3 ms against 2.3 ms, probe job 01189fd6, aws-m4pro-8). The quiet time is
//! longer than the gap between two typed keys: at 10 ms every key was a sync of its own.
//!
//! Group commit of acked batches: an acked batch that comes within `Config::ack_group_window` of
//! the last sync that held an acked record is written at once and synced when that window ends,
//! with whatever came meanwhile. A turn's end and the next prompt append about ten acked records
//! within two milliseconds; each used to get a sync of its own (cmuxterm-hq#11322). The first
//! acked batch after a quiet time is synced at once, so a prompt or a click waits for no window,
//! and so is a sync a waiter asked for (`wait_durable`), so a chain of waits pays none per hop.
//! The window runs from the start of the last acked sync: on a slow disk the records that came
//! during it wait for no window after it.
//!
//! The thread sleeps on a condition variable while nothing is owed. It sets a timer only while
//! written stream or kept records wait for their sync, synced records for their full sync, or a
//! failure for its retry.

use std::io;
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::{Arc, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use crate::Lsn;
use crate::format::{self, RECORD_HEADER_LEN, SEGMENT_HEADER_LEN, SegmentHeader};
use crate::journal::{Listener, MARKER_SLOT, PendingChunk, Shared, State, reset_slot_buf};
use crate::recovery::{LiveSegment, WriterStart, len64, make_segment};
use crate::storage::{Storage, StorageFile, SyncLevel};

/// Written and unsynced bytes past which a batch is synced at once, acked or not.
const MAX_UNSYNCED_BYTES: usize = 8 * 1024 * 1024;

struct Active {
    file: Box<dyn StorageFile>,
    size: u64,
}

/// What the loop does next.
struct Job {
    /// A seal or a stop: sync fully whatever is owed.
    close: bool,
    /// A stop: end after this job.
    last: bool,
}

/// A failed storage operation ([module docs](self)).
enum Failure {
    /// A write; the segment is cut back to its size before it and stays in use.
    Write(io::Error),
    /// A sync, a cut or a creation; the segment (if any) is not used again.
    Segment(io::Error),
}

/// Closes the journal when the writer thread ends, also by a panic ([module docs](self)). The
/// listeners are dropped first, so whatever a held reply waits on (a channel) closes.
struct Ended(Arc<Shared>);

impl Drop for Ended {
    fn drop(&mut self) {
        let panicked = std::thread::panicking();
        {
            let mut guard = self.0.listeners.lock().unwrap_or_else(PoisonError::into_inner);
            guard.clear();
            self.0.listeners_epoch.fetch_add(1, Ordering::Release);
        }
        {
            let mut guard = self.0.written_listeners.lock().unwrap_or_else(PoisonError::into_inner);
            guard.clear();
            self.0.written_listeners_epoch.fetch_add(1, Ordering::Release);
        }
        self.0.space_listeners.lock().unwrap_or_else(PoisonError::into_inner).clear();
        {
            let mut state = self.0.lock();
            state.ended = true;
            self.0.close(&mut state);
            if panicked {
                state.stats.failing =
                    Some("the journal writer stopped: a panic on its thread".into());
            }
        }
        self.0.durable.notify_all();
        self.0.wake.notify_all();
    }
}

pub(crate) struct Writer {
    shared: Arc<Shared>,
    storage: Arc<dyn Storage>,
    dir: PathBuf,
    journal_id: u64,
    active: Option<Active>,
    /// The number the next new segment takes.
    next_seq: u64,
    /// Every record taken from `pending` and not yet durable, encoded, in LSN order, after a
    /// `MARKER_SLOT`-byte prefix reserved for in-place marker stamping before `append`.
    retained: Vec<u8>,
    /// Contiguous inline records swapped out of `state.pending_buf` under the lock and merged (or
    /// swapped O(1)) into `retained` off the lock ([`Writer::merge_taken`]).
    taken_buf: Vec<u8>,
    /// Non-empty only when the taken batch included large off-lock records.
    taken_chunks: Vec<PendingChunk>,
    /// The LSN of the last record in `retained` (and `taken`).
    retained_last: Lsn,
    retained_ack: bool,
    /// `retained` holds a kept record: synced once the journal is quiet ([module docs](self)).
    retained_kept: bool,
    /// Bytes of `retained` written to `active`.
    written: usize,
    /// When the oldest written and unsynced byte was written.
    unsynced_since: Option<Instant>,
    /// When the newest written and unsynced byte was written.
    written_at: Option<Instant>,
    /// Records were written to `active` after its last marker.
    unmarked: bool,
    /// A marker `active` owes, for this LSN.
    marker: Option<Lsn>,
    /// A marker was written to `active` after its last sync.
    marker_unsynced: bool,
    durable: Lsn,
    full_durable: Lsn,
    /// When a barrier sync first made records durable that no full sync covers yet.
    unfull_since: Option<Instant>,
    /// When the last sync that held an acked record started ([module docs](self)).
    acked_sync_started: Option<Instant>,
    /// A waiter asked for the sync of what is held ([`crate::Journal::wait_durable`]): it waits
    /// for no group window.
    sync_asked: bool,
    retry_at: Option<Instant>,
    backoff: Duration,
    /// Writer-thread listener snapshots refreshed only when the corresponding epoch changes.
    cached_listeners: Vec<Listener>,
    cached_listeners_epoch: u64,
    cached_written_listeners: Vec<Listener>,
    cached_written_listeners_epoch: u64,
}

impl Writer {
    pub(crate) fn new(
        shared: Arc<Shared>,
        storage: Arc<dyn Storage>,
        dir: PathBuf,
        start: WriterStart,
    ) -> Self {
        let durable = shared.lock().stats.durable_lsn;
        let backoff = shared.config.retry_min;
        let tail = start.tail;
        Self {
            shared,
            storage,
            dir,
            journal_id: start.journal_id,
            next_seq: tail.seq.saturating_add(1),
            active: Some(Active { file: tail.file, size: tail.size }),
            retained: vec![0u8; MARKER_SLOT],
            taken_buf: vec![0u8; MARKER_SLOT],
            taken_chunks: Vec::new(),
            retained_last: durable,
            retained_ack: false,
            retained_kept: false,
            written: 0,
            unsynced_since: None,
            written_at: None,
            unmarked: false,
            marker: None,
            marker_unsynced: false,
            durable,
            full_durable: durable,
            unfull_since: None,
            acked_sync_started: None,
            sync_asked: false,
            retry_at: None,
            backoff,
            cached_listeners: Vec::new(),
            cached_listeners_epoch: 0,
            cached_written_listeners: Vec::new(),
            cached_written_listeners_epoch: 0,
        }
    }

    pub(crate) fn run(self) {
        // Declared first so `writer` (including its cached listener clones) drops BEFORE `_ended`
        // clears `shared`'s listeners and wakes waiters on both normal exit and panic unwind.
        let _ended = Ended(Arc::clone(&self.shared));
        let mut writer = self;
        writer.run_loop();
    }

    fn run_loop(&mut self) {
        loop {
            let job = self.next_job();
            self.merge_taken();
            if let Err(failure) = self.work(job.close) {
                self.fail(failure);
            }
            if job.last {
                break;
            }
        }
    }

    fn retained_bytes(&self) -> usize {
        self.retained.len().saturating_sub(MARKER_SLOT)
    }

    fn has_retained(&self) -> bool {
        self.retained.len() > MARKER_SLOT
    }

    fn has_taken(&self) -> bool {
        self.taken_buf.len() > MARKER_SLOT || !self.taken_chunks.is_empty()
    }

    /// Waits until something is owed and says what.
    fn next_job(&mut self) -> Job {
        // The guard borrows this clone, so `self` stays free for `take`.
        let shared = Arc::clone(&self.shared);
        let mut state = shared.lock();
        loop {
            let now = Instant::now();
            if state.stop {
                // One last attempt at what is pending, then the thread ends.
                self.take(&mut state);
                return Job { close: true, last: true };
            }
            if let Some(at) = self.retry_at {
                if now < at {
                    state = self.wait(state, Some(at));
                    continue;
                }
                self.retry_at = None;
                return Job { close: state.closed, last: false };
            }
            let took = self.take(&mut state);
            let owed = self.has_retained() || self.durable > self.full_durable;
            let asked = self.take_sync_ask(&mut state);
            if took
                || asked
                || (state.closed && owed)
                || self.sync_due(now)
                || self.kept_due(now)
                || self.ack_due(now)
                || self.full_due(now)
            {
                return Job { close: state.closed, last: false };
            }
            let deadline = self.deadline();
            state = self.wait(state, deadline);
        }
    }

    fn wait<'a>(
        &self,
        state: MutexGuard<'a, State>,
        until: Option<Instant>,
    ) -> MutexGuard<'a, State> {
        match until {
            None => self.shared.wake.wait(state).unwrap_or_else(PoisonError::into_inner),
            Some(at) => {
                let left = at.saturating_duration_since(Instant::now());
                self.shared.wake.wait_timeout(state, left).unwrap_or_else(PoisonError::into_inner).0
            }
        }
    }

    /// Moves the pending records into `taken_buf`/`taken_chunks`, joined (or swapped O(1)) into
    /// `retained` off the lock ([`Writer::merge_taken`]): one batch.
    fn take(&mut self, state: &mut State) -> bool {
        if state.pending_records == 0 {
            return false;
        }
        let bytes = std::mem::take(&mut state.pending_bytes);
        let stats = &mut state.stats;
        stats.batches = stats.batches.saturating_add(1);
        stats.records = stats.records.saturating_add(state.pending_records);
        stats.bytes = stats.bytes.saturating_add(len64(bytes));
        stats.max_batch_records = stats.max_batch_records.max(state.pending_records);
        // The batch leaves the queue: its bytes are room for appends again.
        self.shared.give_room(bytes);
        if !state.pending_chunks.is_empty() {
            let cur = state.pending_buf.len();
            if cur > state.pending_inline_flushed {
                state
                    .pending_chunks
                    .push(PendingChunk::Inline { start: state.pending_inline_flushed, end: cur });
            }
        }
        // Only buffer pointers swap under the lock: no batch copy or page faults on the lock.
        if !self.has_taken() {
            std::mem::swap(&mut self.taken_buf, &mut state.pending_buf);
            std::mem::swap(&mut self.taken_chunks, &mut state.pending_chunks);
            reset_slot_buf(&mut state.pending_buf);
        } else {
            self.append_taken_from(state);
        }
        state.pending_inline_flushed = MARKER_SLOT;
        self.retained_last = state.pending_last;
        self.retained_ack |= state.pending_ack;
        self.retained_kept |= state.pending_kept;
        state.pending_last = 0;
        state.pending_records = 0;
        state.pending_ack = false;
        state.pending_kept = false;
        true
    }

    fn append_taken_from(&mut self, state: &mut State) {
        if self.taken_chunks.is_empty() && state.pending_chunks.is_empty() {
            self.taken_buf
                .extend_from_slice(state.pending_buf.get(MARKER_SLOT..).unwrap_or_default());
        } else {
            let base = self.taken_buf.len();
            if self.taken_chunks.is_empty() && base > MARKER_SLOT {
                self.taken_chunks.push(PendingChunk::Inline { start: MARKER_SLOT, end: base });
            }
            let incoming = state.pending_buf.get(MARKER_SLOT..).unwrap_or_default();
            if state.pending_chunks.is_empty() {
                if !incoming.is_empty() {
                    self.taken_buf.extend_from_slice(incoming);
                    self.taken_chunks
                        .push(PendingChunk::Inline { start: base, end: self.taken_buf.len() });
                }
            } else {
                self.taken_buf.extend_from_slice(incoming);
                for chunk in state.pending_chunks.drain(..) {
                    match chunk {
                        PendingChunk::Inline { start, end } => {
                            let s = base.saturating_add(start.saturating_sub(MARKER_SLOT));
                            let e = base.saturating_add(end.saturating_sub(MARKER_SLOT));
                            self.taken_chunks.push(PendingChunk::Inline { start: s, end: e });
                        }
                        PendingChunk::Large(rec) => {
                            self.taken_chunks.push(PendingChunk::Large(rec));
                        }
                    }
                }
            }
        }
        reset_slot_buf(&mut state.pending_buf);
    }

    /// Merges the batch `take` set aside into `retained`, off the journal's lock: O(1) swap when
    /// `retained` is empty and the batch holds only inline records.
    fn merge_taken(&mut self) {
        if self.taken_chunks.is_empty() {
            if self.taken_buf.len() <= MARKER_SLOT {
                return;
            }
            if !self.has_retained() {
                std::mem::swap(&mut self.retained, &mut self.taken_buf);
                reset_slot_buf(&mut self.taken_buf);
                return;
            }
            self.retained.extend_from_slice(self.taken_buf.get(MARKER_SLOT..).unwrap_or_default());
            reset_slot_buf(&mut self.taken_buf);
            return;
        }
        let bytes = self
            .taken_chunks
            .iter()
            .map(|chunk| match chunk {
                PendingChunk::Inline { start, end } => end.saturating_sub(*start),
                PendingChunk::Large(rec) => rec.len(),
            })
            .fold(0usize, usize::saturating_add);
        self.retained.reserve(bytes);
        for chunk in self.taken_chunks.drain(..) {
            match chunk {
                PendingChunk::Inline { start, end } => {
                    self.retained
                        .extend_from_slice(self.taken_buf.get(start..end).unwrap_or_default());
                }
                PendingChunk::Large(rec) => self.retained.extend_from_slice(&rec),
            }
        }
        reset_slot_buf(&mut self.taken_buf);
    }

    /// A waiter asked for a sync ([`crate::Journal::wait_durable`]): the records held now are
    /// synced in the next job, as an acked batch is. An ask with nothing held is spent.
    fn take_sync_ask(&mut self, state: &mut State) -> bool {
        if !std::mem::take(&mut state.sync_asked) {
            return false;
        }
        // A batch `take` just took waits in `taken` until the job starts.
        if !self.has_retained() && !self.has_taken() {
            return false;
        }
        self.retained_ack = true;
        self.sync_asked = true;
        true
    }

    /// Written stream records waited out their delay.
    fn sync_due(&self, now: Instant) -> bool {
        self.has_retained()
            && self.written == self.retained_bytes()
            && self
                .unsynced_since
                .is_some_and(|since| passed(since, self.shared.config.stream_sync_delay, now))
    }

    /// Written kept records, and the journal was quiet for `Config::kept_sync_quiet` since the
    /// last write ([module docs](self)).
    fn kept_due(&self, now: Instant) -> bool {
        self.retained_kept
            && self.written == self.retained_bytes()
            && self.written_at.is_some_and(|at| passed(at, self.shared.config.kept_sync_quiet, now))
    }

    /// Written acked records, and the group window of the last acked sync has ended (or none
    /// ran): they are synced now ([module docs](self)).
    fn ack_due(&self, now: Instant) -> bool {
        self.retained_ack && self.written == self.retained_bytes() && self.ack_window_over(now)
    }

    /// No acked sync started within the group window, or a waiter asked for the sync: a chain
    /// of waits (each one asks once the one before it is durable) pays no window per hop.
    fn ack_window_over(&self, now: Instant) -> bool {
        self.sync_asked
            || self
                .acked_sync_started
                .is_none_or(|at| passed(at, self.shared.config.ack_group_window, now))
    }

    /// Synced records waited out the full-sync interval.
    fn full_due(&self, now: Instant) -> bool {
        self.unfull_since
            .is_some_and(|since| passed(since, self.shared.config.full_sync_interval, now))
    }

    fn deadline(&self) -> Option<Instant> {
        let config = &self.shared.config;
        let written = self.has_retained() && self.written == self.retained_bytes();
        let stream = if written {
            self.unsynced_since.and_then(|since| since.checked_add(config.stream_sync_delay))
        } else {
            None
        };
        let kept = if written && self.retained_kept {
            self.written_at.and_then(|at| at.checked_add(config.kept_sync_quiet))
        } else {
            None
        };
        let acked = if written && self.retained_ack {
            self.acked_sync_started.and_then(|at| at.checked_add(config.ack_group_window))
        } else {
            None
        };
        let full = self.unfull_since.and_then(|since| since.checked_add(config.full_sync_interval));
        [stream, kept, acked, full].into_iter().flatten().min()
    }

    fn work(&mut self, close: bool) -> Result<(), Failure> {
        // Records to write or sync, or synced records a full sync still owes. A rotation closes a
        // fully synced segment, so it owes nothing and the next segment waits for the next record.
        let owed = self.has_retained() || self.durable > self.full_durable;
        if self.active.is_none() {
            if !owed {
                return Ok(());
            }
            // After a failed sync or full sync, the records after `durable` (in `retained`) go into
            // the new segment, and its full syncs flush the drive cache for every file, so the
            // records the failed segment holds through `durable` become fully durable too.
            self.create_segment().map_err(Failure::Segment)?;
        }
        let now = Instant::now();
        let retained_bytes = self.retained_bytes();
        if self.written < retained_bytes {
            let Some(active) = self.active.as_mut() else {
                return Err(Failure::Segment(no_segment()));
            };
            // The marker the last sync owes goes first, in the same write and the same dirty
            // pages as the records after it ([module docs](self)). When `written == 0` (always
            // true right after a sync), stamp it in place into the `MARKER_SLOT` prefix with zero
            // allocation and zero batch copy.
            let appended = match self.marker {
                Some(lsn) if self.written == 0 => {
                    let marker = format::encode_marker_bytes(lsn);
                    if let Some(slot) = self.retained.get_mut(..MARKER_SLOT) {
                        slot.copy_from_slice(&marker);
                    }
                    active.file.append(&self.retained).map(|()| self.retained.len())
                }
                Some(lsn) => {
                    let unwritten = self
                        .retained
                        .get(MARKER_SLOT.saturating_add(self.written)..)
                        .unwrap_or_default();
                    let mut bytes = Vec::with_capacity(RECORD_HEADER_LEN + unwritten.len());
                    format::encode_marker(&mut bytes, lsn);
                    bytes.extend_from_slice(unwritten);
                    active.file.append(&bytes).map(|()| bytes.len())
                }
                None => {
                    let unwritten = self
                        .retained
                        .get(MARKER_SLOT.saturating_add(self.written)..)
                        .unwrap_or_default();
                    active.file.append(unwritten).map(|()| unwritten.len())
                }
            };
            let appended = match appended {
                Ok(appended) => appended,
                Err(error) => return Err(cut_back(active, error)),
            };
            active.size = active.size.saturating_add(len64(appended));
            if self.marker.take().is_some() {
                self.marker_unsynced = true;
            }
            self.written = retained_bytes;
            self.unmarked = true;
            if self.unsynced_since.is_none() {
                self.unsynced_since = Some(now);
            }
            self.written_at = Some(now);
            let last = self.retained_last;
            self.publish(|stats| stats.written_lsn = last);
            self.notify_written_listeners(last);
        }
        let segment_bytes = self.shared.config.segment_bytes;
        let full_segment = self.active.as_ref().is_some_and(|active| active.size >= segment_bytes);
        // A full sync: at a seal, at a rotation, or when synced records waited out the interval.
        let full = close || full_segment || self.full_due(now);
        let held = self.has_retained();
        let stream_delay = self.shared.config.stream_sync_delay;
        let due = held
            && ((self.retained_ack && self.ack_window_over(now))
                || self.retained_bytes() >= MAX_UNSYNCED_BYTES
                || self.unsynced_since.is_some_and(|since| passed(since, stream_delay, now))
                || self.kept_due(now));
        if due || (full && owed) {
            let level = if full { SyncLevel::Full } else { SyncLevel::Barrier };
            self.sync(level).map_err(Failure::Segment)?;
        }
        if close || full_segment {
            // A sealed or full segment ends with its marker on the disk, so the next open finds
            // every record vouched for and writes none again.
            self.write_marker()?;
            if self.marker_unsynced {
                self.sync_marker().map_err(Failure::Segment)?;
            }
        }
        if full_segment && !self.has_retained() {
            // Fully synced: the next record makes the next segment.
            self.active = None;
        }
        Ok(())
    }

    fn sync(&mut self, level: SyncLevel) -> io::Result<()> {
        let Some(active) = self.active.as_mut() else { return Err(no_segment()) };
        // The group window runs from the sync's start: on a slow disk, the acked records that
        // come during a sync share the next one anyway, which then waits for no window.
        let started = Instant::now();
        active.file.sync(level)?;
        self.marker_unsynced = false;
        let now = Instant::now();
        if self.has_retained() {
            self.durable = self.retained_last;
        }
        if self.unmarked {
            // Every record in the segment is on the disk now: the next write vouches for them.
            self.marker = Some(self.durable);
        }
        match level {
            SyncLevel::Full => {
                self.full_durable = self.durable;
                self.unfull_since = None;
            }
            SyncLevel::Barrier => {
                if self.durable > self.full_durable && self.unfull_since.is_none() {
                    self.unfull_since = Some(now);
                }
            }
        }
        if self.retained_ack {
            self.acked_sync_started = Some(started);
        }
        reset_slot_buf(&mut self.retained);
        self.retained_ack = false;
        self.sync_asked = false;
        self.retained_kept = false;
        self.written = 0;
        self.unsynced_since = None;
        self.written_at = None;
        self.backoff = self.shared.config.retry_min;
        let (durable, full_durable) = (self.durable, self.full_durable);
        let advanced = self.publish(|stats| {
            let advanced = durable > stats.durable_lsn;
            stats.durable_lsn = durable;
            self.shared.durable_lsn.store(durable, Ordering::Release);
            stats.full_durable_lsn = full_durable;
            match level {
                SyncLevel::Barrier => stats.barrier_syncs = stats.barrier_syncs.saturating_add(1),
                SyncLevel::Full => stats.full_syncs = stats.full_syncs.saturating_add(1),
            }
            stats.failing = None;
            stats.out_of_space = false;
            advanced
        });
        self.shared.durable.notify_all();
        if advanced {
            self.notify_durable_listeners(durable);
        }
        Ok(())
    }

    fn notify_written_listeners(&mut self, lsn: Lsn) {
        let epoch = self.shared.written_listeners_epoch.load(Ordering::Acquire);
        if epoch != self.cached_written_listeners_epoch {
            let guard =
                self.shared.written_listeners.lock().unwrap_or_else(PoisonError::into_inner);
            let latest = self.shared.written_listeners_epoch.load(Ordering::Acquire);
            self.cached_written_listeners.clear();
            self.cached_written_listeners.extend(guard.iter().cloned());
            self.cached_written_listeners_epoch = latest;
        }
        for listener in &self.cached_written_listeners {
            listener(lsn);
        }
    }

    fn notify_durable_listeners(&mut self, lsn: Lsn) {
        let epoch = self.shared.listeners_epoch.load(Ordering::Acquire);
        if epoch != self.cached_listeners_epoch {
            let guard = self.shared.listeners.lock().unwrap_or_else(PoisonError::into_inner);
            let latest = self.shared.listeners_epoch.load(Ordering::Acquire);
            self.cached_listeners.clear();
            self.cached_listeners.extend(guard.iter().cloned());
            self.cached_listeners_epoch = latest;
        }
        for listener in &self.cached_listeners {
            listener(lsn);
        }
    }

    /// Appends the marker `active` owes on its own, at a seal or a rotation (otherwise it goes in
    /// the next records' write: [module docs](self)). It is not synced here: the caller's full sync
    /// covers it, and recovery syncs the last segment before it reads it.
    fn write_marker(&mut self) -> Result<(), Failure> {
        let Some(lsn) = self.marker else { return Ok(()) };
        let Some(active) = self.active.as_mut() else { return Ok(()) };
        let bytes = format::encode_marker_bytes(lsn);
        if let Err(error) = active.file.append(&bytes) {
            return Err(cut_back(active, error));
        }
        active.size = active.size.saturating_add(len64(bytes.len()));
        self.marker = None;
        self.unmarked = false;
        self.marker_unsynced = true;
        Ok(())
    }

    /// A full sync of `active` for its last marker alone (a seal or a rotation).
    fn sync_marker(&mut self) -> io::Result<()> {
        let Some(active) = self.active.as_mut() else { return Err(no_segment()) };
        active.file.sync(SyncLevel::Full)?;
        self.marker_unsynced = false;
        self.publish(|stats| stats.full_syncs = stats.full_syncs.saturating_add(1));
        Ok(())
    }

    fn create_segment(&mut self) -> io::Result<()> {
        let header = SegmentHeader {
            journal_id: self.journal_id,
            seq: self.next_seq,
            first_lsn: self.durable.saturating_add(1),
            prev_last: self.durable,
        };
        let file = make_segment(self.storage.as_ref(), &self.dir, &header)?;
        self.shared
            .segments
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(LiveSegment { seq: header.seq, prev_last: header.prev_last });
        self.active = Some(Active { file, size: len64(SEGMENT_HEADER_LEN) });
        self.next_seq = header.seq.saturating_add(1);
        self.written = 0;
        self.unmarked = false;
        self.marker = None;
        self.marker_unsynced = false;
        self.publish(|stats| stats.segments_created = stats.segments_created.saturating_add(1));
        Ok(())
    }

    /// A failed write, sync or segment creation ([module docs](self)).
    fn fail(&mut self, failure: Failure) {
        let error = match failure {
            Failure::Write(error) => error,
            Failure::Segment(error) => {
                // Nothing in this segment after `durable` is trusted from now on.
                self.active = None;
                self.written = 0;
                self.unsynced_since = None;
                self.written_at = None;
                self.unmarked = false;
                self.marker = None;
                self.marker_unsynced = false;
                error
            }
        };
        self.retry_at = Instant::now().checked_add(self.backoff);
        self.backoff = self.backoff.saturating_mul(2).min(self.shared.config.retry_max);
        let text = error.to_string();
        let full = out_of_space(&error);
        let began = self.publish(|stats| {
            stats.failures = stats.failures.saturating_add(1);
            stats.failing = Some(text);
            let began = full && !stats.out_of_space;
            stats.out_of_space = full;
            began
        });
        self.shared.durable.notify_all();
        if began {
            let listeners =
                self.shared.space_listeners.lock().unwrap_or_else(PoisonError::into_inner).clone();
            for listener in listeners {
                listener();
            }
        }
    }

    fn publish<T>(&self, change: impl FnOnce(&mut crate::JournalStats) -> T) -> T {
        change(&mut self.shared.lock().stats)
    }
}

/// A file at its size limit, not a full disk: a new file has room ([`cut_back`]).
fn too_large(error: &io::Error) -> bool {
    if error.kind() == io::ErrorKind::FileTooLarge {
        return true;
    }
    #[cfg(unix)]
    if error.raw_os_error() == Some(libc::EFBIG) {
        return true;
    }
    false
}

/// A full disk or quota.
fn out_of_space(error: &io::Error) -> bool {
    if matches!(error.kind(), io::ErrorKind::StorageFull | io::ErrorKind::QuotaExceeded) {
        return true;
    }
    #[cfg(unix)]
    if matches!(error.raw_os_error(), Some(code) if code == libc::ENOSPC || code == libc::EDQUOT) {
        return true;
    }
    false
}

/// A failed append: the segment is cut back to its size before it. A failed cut ends the
/// segment's use.
fn cut_back(active: &mut Active, error: io::Error) -> Failure {
    match active.file.truncate(active.size) {
        // A segment at its file's size limit (`EFBIG`: `RLIMIT_FSIZE`, or the file system's
        // largest file) never takes another byte, so a retry into it fails forever; the next one
        // goes into a new segment, which holds the records after `durable` (`fail`). An empty one
        // is retried as it is: a record past the limit alone would make a segment per retry.
        Ok(()) if too_large(&error) && active.size > len64(SEGMENT_HEADER_LEN) => {
            Failure::Segment(error)
        }
        Ok(()) => Failure::Write(error),
        Err(_) => Failure::Segment(error),
    }
}

fn passed(since: Instant, delay: Duration, now: Instant) -> bool {
    since.checked_add(delay).is_none_or(|due| now >= due)
}

fn no_segment() -> io::Error {
    io::Error::other("the journal has no open segment")
}
