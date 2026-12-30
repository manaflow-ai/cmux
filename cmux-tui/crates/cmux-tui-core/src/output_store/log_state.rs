//! Per-terminal stream state, in-memory output tail ring, and read windows.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use super::recovery::RecoveryCut;
use super::tail_ring::TailRing;
use super::{
    OUTPUT_TAIL_BYTES, RESIZE_SETTLE, STORE_RETRY_MAX, STORE_RETRY_MIN, TAIL_COMPACT_SPACING,
    TAIL_FLUSH_INTERVAL, TAIL_MAX_BYTES,
};
use crate::resource::TerminalPublicId;

/// One terminal's place in its output stream and its in-memory tail.
pub(super) struct LogState {
    pub(super) generation: Arc<str>,
    /// Stream offset of `tail[0]`.
    pub(super) tail_start: u64,
    pub(super) tail: TailRing,
    /// Output arrived since the snapshot writer last looked.
    pub(super) dirty: bool,
    /// Content digest of the last snapshot written (or found unchanged).
    pub(super) snapshot_digest: Option<u64>,
    /// When the last snapshot was written (full mode spaces them out).
    pub(super) snapshot_at: Option<Instant>,
    /// Content digest at the last stored segment frame.
    pub(super) segment_digest: Option<u64>,
    pub(super) last_output: Instant,
    /// Full mode: bytes not yet in a segment file, from `pending_start`.
    pub(super) pending: Vec<u8>,
    pub(super) pending_start: u64,
    /// Last measured primary-screen resident bytes, as in
    /// [`super::OutputStore::resident_total`].
    pub(super) resident: u64,
    /// History rows at the last `resident` measurement; `None` before one.
    pub(super) measured_rows: Option<u64>,
    /// History grew past the re-measure step: the writer measures on its
    /// next wake.
    pub(super) measure_due: bool,
    /// Left the store (`OutputStore::forget`): no measurement adds to the total.
    pub(super) forgotten: bool,
    /// This daemon's stored snapshot offset, generation, size; `None` before one.
    pub(super) snapshot_end: Option<u64>,
    pub(super) snapshot_generation: Option<Arc<str>>,
    pub(super) snapshot_size: Option<(u16, u16)>,
    /// Snapshot mode: stream offset after the tail's last byte (the
    /// snapshot's offset if empty).
    pub(super) tail_end: Option<u64>,
    /// Snapshot mode: raw bytes in the tail file.
    pub(super) tail_bytes: u64,
    /// Snapshot mode: content digest at the last stored byte.
    pub(super) tail_digest: Option<u64>,
    /// Snapshot mode: the tail file was written since its last sync.
    pub(super) tail_unsynced: bool,
    /// Next pass snapshots even if unchanged (tail gap, cleared history,
    /// mode change).
    pub(super) force_snapshot: bool,
    /// Snapshot mode: a flood outran the tail ([`super::TAIL_FLOOD_MAX_BYTES`] in
    /// one spacing). Its bytes are dropped; a snapshot, at most once per
    /// [`TAIL_COMPACT_SPACING`], covers them. Cleared when one reaches the
    /// stream end.
    pub(super) flooded: bool,
    /// A write failure was reported; cleared on success (one report per
    /// failing stretch).
    pub(super) store_error: bool,
    /// Snapshot mode backoff: no snapshot before this; delay doubles up to
    /// [`STORE_RETRY_MAX`] (a full disk mustn't replay every terminal per pass).
    pub(super) retry_at: Option<Instant>,
    pub(super) retry_delay: Duration,
    /// Snapshot mode: stream gap count (`OutputStore::stream_gap`); a
    /// snapshot captured at an older count doesn't clear the request.
    pub(super) gaps: u64,
    /// Needs a recovery cursor: offsets can't describe output written
    /// with no daemon tap.
    pub(super) gap_pending: bool,
    pub(super) recovery_epoch: Arc<str>,
    pub(super) recovery_cut: Arc<Mutex<Option<Arc<RecoveryCut>>>>,
    /// Snapshot mode: last captured size and since when; snapshot once it
    /// holds [`RESIZE_SETTLE`] (not per pass during a divider drag).
    pub(super) size_seen: Option<((u16, u16), Instant)>,
}

impl LogState {
    /// A log of `generation` whose stream continues at offset `start`.
    pub(super) fn new(generation: Arc<str>, start: u64) -> Self {
        Self {
            generation,
            tail_start: start,
            tail: TailRing::with_max_bytes(OUTPUT_TAIL_BYTES),
            dirty: false,
            snapshot_digest: None,
            snapshot_at: None,
            segment_digest: None,
            last_output: Instant::now(),
            pending: Vec::new(),
            pending_start: start,
            resident: 0,
            measured_rows: None,
            measure_due: false,
            forgotten: false,
            snapshot_end: None,
            snapshot_generation: None,
            snapshot_size: None,
            tail_end: None,
            tail_bytes: 0,
            tail_digest: None,
            tail_unsynced: false,
            force_snapshot: false,
            flooded: false,
            store_error: false,
            retry_at: None,
            retry_delay: Duration::ZERO,
            gaps: 0,
            gap_pending: false,
            recovery_epoch: Arc::from(crate::workspace_registry::new_uuid_v4()),
            recovery_cut: Arc::new(Mutex::new(None)),
            size_seen: None,
        }
    }

    /// Snapshot mode: unwritten bytes can't continue the tail (gap, failed
    /// write, flood, resize, unknown privacy). Dropped: the next snapshot of
    /// the live terminal covers them.
    pub(super) fn fall_back_to_snapshot(&mut self) {
        self.pending = Vec::new();
        self.pending_start = self.next_offset();
        self.tail_end = None;
        self.tail_digest = None;
        self.force_snapshot = true;
    }

    /// Snapshot mode: when to retry a needed snapshot (drop, new generation,
    /// resize, tail over cap): after backoff, size settle and compaction
    /// spacing, no sooner than the flush interval. `None`: none needed.
    pub(super) fn snapshot_retry_in(&self) -> Option<Duration> {
        let new_generation = self.snapshot_generation.as_deref() != Some(&*self.generation);
        let resized = !new_generation
            && self.size_seen.is_some_and(|(size, _)| self.snapshot_size != Some(size));
        if !(self.force_snapshot || new_generation || resized) {
            // Tail over cap or a flood: compact after the spacing even if the
            // terminal stays quiet.
            return (self.tail_bytes >= TAIL_MAX_BYTES || self.flooded).then(|| {
                TAIL_FLUSH_INTERVAL
                    .max(self.retry_wait().unwrap_or_default())
                    .max(self.compaction_wait())
            });
        }
        let settle = self
            .size_seen
            .filter(|_| resized)
            .map_or(Duration::ZERO, |(_, since)| RESIZE_SETTLE.saturating_sub(since.elapsed()));
        Some(TAIL_FLUSH_INTERVAL.max(self.retry_wait().unwrap_or_default()).max(settle))
    }

    /// Snapshot-mode flood: drop unwritten bytes (the spaced snapshot covers
    /// them) and stop keeping new ones.
    pub(super) fn start_flood_hold(&mut self) {
        self.flooded = true;
        self.pending = Vec::new();
        self.pending_start = self.next_offset();
        self.tail_end = None;
        self.tail_digest = None;
    }

    /// The time left before a tail-cap compaction may be written.
    pub(super) fn compaction_wait(&self) -> Duration {
        self.snapshot_at
            .map_or(Duration::ZERO, |at| TAIL_COMPACT_SPACING.saturating_sub(at.elapsed()))
    }

    /// Record a captured size; true once held [`RESIZE_SETTLE`].
    pub(super) fn note_size(&mut self, size: (u16, u16)) -> bool {
        match self.size_seen {
            Some((seen, since)) if seen == size => since.elapsed() >= RESIZE_SETTLE,
            _ => {
                self.size_seen = Some((size, Instant::now()));
                false
            }
        }
    }

    /// A write failed: back off the next snapshot; returns the wait.
    pub(super) fn store_failed(&mut self) -> Duration {
        self.retry_delay =
            self.retry_delay.saturating_mul(2).clamp(STORE_RETRY_MIN, STORE_RETRY_MAX);
        self.retry_at = Instant::now().checked_add(self.retry_delay);
        self.retry_delay
    }

    /// A write went through: the disk takes writes again.
    pub(super) fn store_succeeded(&mut self) {
        self.store_error = false;
        self.retry_at = None;
        self.retry_delay = Duration::ZERO;
    }

    /// The time left before a snapshot may be tried again, if any.
    pub(super) fn retry_wait(&self) -> Option<Duration> {
        self.retry_at
            .and_then(|at| at.checked_duration_since(Instant::now()))
            .filter(|left| !left.is_zero())
    }

    /// Drop the oldest unwritten bytes past `max`, leaving a gap: snapshot
    /// mode restarts the tail; full-mode reads report it.
    pub(super) fn cap_pending(&mut self, max: usize) {
        if self.pending.len() <= max {
            return;
        }
        // Trim to 3/4 so a flood doesn't shift the buffer every pass.
        let keep = (max / 4).saturating_mul(3);
        let excess = self.pending.len().saturating_sub(keep);
        self.pending.drain(..excess);
        self.pending_start = self.pending_start.saturating_add(excess as u64);
        self.tail_end = None;
        self.force_snapshot = true;
    }

    pub(super) fn next_offset(&self) -> u64 {
        self.tail_start.saturating_add(self.tail.len() as u64)
    }

    /// The first byte not yet in a segment file (full mode), else the end.
    pub(super) fn unflushed_start(&self) -> u64 {
        if self.pending.is_empty() { self.next_offset() } else { self.pending_start }
    }

    /// Extend a segment-file window with following memory bytes within
    /// `budget`; no-op if memory doesn't reach the window's end.
    pub(super) fn continue_window(&self, window: &mut OutputWindow, budget: usize) {
        let room = budget.saturating_sub(window.bytes.len());
        if room == 0 {
            return;
        }
        let end = self.next_offset();
        let from_pending = !self.pending.is_empty()
            && self.pending_start < self.tail_start
            && self.pending_start.saturating_add(self.pending.len() as u64) == end;
        let source_start = if from_pending { self.pending_start } else { self.tail_start };
        let start = window.next_offset.clamp(source_start, end);
        if start != window.next_offset {
            return;
        }
        let available = usize::try_from(end.saturating_sub(start)).unwrap_or(usize::MAX);
        let take = available.min(room);
        if take == 0 {
            return;
        }
        let skip = usize::try_from(start.saturating_sub(source_start)).unwrap_or(usize::MAX);
        if from_pending {
            let slice = self.pending.get(skip..skip.saturating_add(take)).unwrap_or_default();
            window.bytes.extend_from_slice(slice);
        } else {
            self.tail.extend_range_into(&mut window.bytes, skip, take);
        }
        window.next_offset = start.saturating_add(take as u64);
        window.truncated = take < available;
    }

    /// Kept bytes at or after `after`, at most `budget`, from memory.
    ///
    /// `full`: unflushed bytes may predate the tail, and the segment files
    /// keep them once written, so they are served. Snapshot mode keeps only
    /// the tail: its unflushed bytes before the tail leave memory at the next
    /// pass, and serving them made the oldest byte of a read depend on the
    /// writer's timing (FEEDBACK 9b).
    pub(super) fn memory_window(&self, after: u64, budget: usize, full: bool) -> OutputWindow {
        let end = self.next_offset();
        let from_pending = full
            && !self.pending.is_empty()
            && self.pending_start < self.tail_start
            && self.pending_start.saturating_add(self.pending.len() as u64) == end;
        let source_start = if from_pending { self.pending_start } else { self.tail_start };
        let start = after.clamp(source_start, end);
        let skip = usize::try_from(start.saturating_sub(source_start)).unwrap_or(usize::MAX);
        let available = usize::try_from(end.saturating_sub(start)).unwrap_or(usize::MAX);
        let take = available.min(budget);
        let bytes = if from_pending {
            self.pending.get(skip..skip.saturating_add(take)).unwrap_or_default().to_vec()
        } else {
            self.tail.copy_range(skip, take)
        };
        OutputWindow {
            start_offset: start,
            next_offset: start.saturating_add(take as u64),
            bytes,
            truncated: take < available,
        }
    }
}

/// Reader's weak log handle ([`super::OutputStore::append_cached`]).
#[derive(Default)]
pub(crate) struct OutputLogCache(pub(super) Mutex<std::sync::Weak<TerminalLog>>);

/// One terminal's output log.
pub(crate) struct TerminalLog {
    pub(super) terminal_id: TerminalPublicId,
    pub(super) state: Mutex<LogState>,
}

/// O(1) history size under the parser lock: the scrollback budget's
/// growth signal (`memory_budget.rs`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct HistoryRows {
    /// Rows in the primary screen's scrollback.
    pub(crate) rows: u64,
    /// Rows on the screen (the smallest re-measure step).
    pub(crate) screen_rows: u64,
}

impl HistoryRows {
    /// Re-measure when history moves 1/16 (at least a screen): resident
    /// bytes known to ~1/16 (Ghostty allocates whole pages), and growth from
    /// empty to limit costs O(log) measurements.
    const STEP_DIVISOR: u64 = 16;

    /// `None` on the alternate screen: not primary history (and full-screen
    /// programs don't grow it), so no measurement.
    pub(crate) fn of(terminal: &ghostty_vt::Terminal) -> Option<Self> {
        (terminal.active_screen() != ghostty_vt::Screen::Alternate).then(|| Self {
            rows: u64::try_from(terminal.scrollback_rows()).unwrap_or(u64::MAX),
            screen_rows: u64::from(terminal.rows()),
        })
    }

    pub(super) fn moved_past_step(self, measured: Option<u64>) -> bool {
        let Some(measured) = measured else { return true };
        let step = (measured / Self::STEP_DIVISOR).max(self.screen_rows).max(1);
        self.rows.abs_diff(measured) >= step
    }
}

/// A window of retained output after a cursor.
#[derive(Debug)]
pub(crate) struct OutputWindow {
    pub(crate) start_offset: u64,
    pub(crate) next_offset: u64,
    pub(crate) bytes: Vec<u8>,
    /// Bytes after `next_offset` exist (the byte budget cut the window).
    pub(crate) truncated: bool,
}
