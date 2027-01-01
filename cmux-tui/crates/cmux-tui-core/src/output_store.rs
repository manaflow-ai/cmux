//! The terminal output store: where terminal output lives, outside the
//! durable session journal.
//!
//! The session journal used to keep every PTY read as a `terminal.output`
//! row (about 1.2 KB of metadata, six index rows and a synced commit per
//! read). An agent TUI that redraws its cursor at 40 Hz then made the daemon
//! write about 25 MB/s while idle, and one registry grew to 41.6 GB. Output
//! now never enters the journal; the journal keeps only structural events
//! (workspaces, panes, tabs, titles, cwd, agent status, resize, exit).
//!
//! Who owns what:
//! - The daemon's Ghostty terminal of each terminal is the hot copy: screen
//!   and scrollback, capped per terminal by Ghostty's `scrollback-limit`.
//!   Attach, screen, history and copy reads already come from it.
//! - This store keeps, per terminal, the stream position (offsets of the
//!   current generation) and a small tail of raw bytes for
//!   `terminal.output_read`, and it owns what is on disk, by
//!   `terminal.persistence.mode`:
//!   - `memory`: nothing on disk. A reboot (or the loss of a terminal host)
//!     loses the output; a daemon restart still re-adopts the live hosts.
//!   - `snapshot` (default): one compressed file per terminal (screen plus
//!     recent scrollback), replaced atomically, written only when the
//!     terminal's content changed (cursor redraws write nothing), at most
//!     every [`SNAPSHOT_INTERVAL`] and at quit, and the output after it in
//!     an append-only tail file written every [`TAIL_FLUSH_INTERVAL`]
//!     (`output_store/tail.rs`; the snapshot is its compaction). A respawn
//!     after the daemon and its hosts died (a crash, a reboot) seeds the new
//!     shell with the snapshot plus its tail (REOPEN-F3). What a kill of
//!     every process loses: the output of the last [`TAIL_FLUSH_INTERVAL`]
//!     and one writer pass, plus bytes that changed nothing the content
//!     digest sees (text, size, screen, history, cursor position: a cursor
//!     redrawn in place, a color-only change), which wait in memory up to
//!     [`TAIL_IDLE_BYTES`] so an idle TUI writes nothing. An OS crash or a
//!     power loss can lose up to [`TAIL_SYNC_INTERVAL`] more: the tail files
//!     are synced together at that interval, and each at quit.
//!   - `full`: the snapshot plus every output byte in per-terminal
//!     compressed segment files (see `output_store/segments.rs`).
//!
//! The append path (each PTY read) only copies bytes into memory under a
//! per-terminal lock. Disk work happens on one background writer thread
//! that sleeps until a terminal has new output, then waits out the interval,
//! so an idle session wakes nothing (tails written since their last sync
//! wake it once more, for that sync).

mod codec;
mod handoff;
mod log_state;
mod memory_budget;
mod parked_trim;
mod policy;
mod privacy;
mod recovery;
pub(crate) mod segments;
pub(crate) mod snapshot;
mod snapshot_io;
mod start;
mod tail;
mod tail_ring;
mod writer;

use log_state::LogState;
pub(crate) use log_state::{HistoryRows, OutputLogCache, OutputWindow, TerminalLog};
pub(crate) use policy::{PersistenceMode, PersistencePolicy};
pub(crate) use recovery::{RecoveryCut, RecoveryRace};
use tail_ring::TailRing;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use crate::Mux;
use crate::resource::TerminalPublicId;
/// Process override of the mode (tests, and a way out when the settings file
/// cannot be read). Same values as the setting.
const PERSISTENCE_MODE_ENV: &str = "CMUX_TUI_TERMINAL_PERSISTENCE";
/// Test-only shorter snapshot interval in milliseconds.
const SNAPSHOT_INTERVAL_ENV: &str = "CMUX_TUI_TEST_OUTPUT_SNAPSHOT_INTERVAL_MS";

/// The longest a changed terminal waits before its snapshot is written.
pub(crate) const SNAPSHOT_INTERVAL: Duration = Duration::from_secs(30);
/// Full mode: how long new output waits before it goes to a segment file.
pub(crate) const FULL_FLUSH_INTERVAL: Duration = Duration::from_secs(3);
/// Snapshot mode: how long new output waits before it goes to the tail
/// file. The most output a kill of the daemon and its hosts loses.
pub(crate) const TAIL_FLUSH_INTERVAL: Duration = Duration::from_millis(100);
/// Snapshot mode: the tail files written since their last sync are synced
/// together, this long after the first such write (`snapshot.rs`
/// `sync_due_tails`). The most output an OS crash or a power loss adds to
/// [`TAIL_FLUSH_INTERVAL`]; a kill of every process loses none of it (the
/// page cache keeps what write(2) took), and the quit pass syncs at once.
/// It was 1 s per tail with an F_FULLFSYNC each: 40 of 45 sampled file
/// system calls of the writer thread, and on scratch files 1.7 MiB/min of
/// physical writes for 0.19 MiB/min of output, against 0.2 MiB/min at 30 s
/// (`output_store/tail_sync_tests.rs`).
pub(crate) const TAIL_SYNC_INTERVAL: Duration = Duration::from_secs(30);
/// Snapshot mode: tail bytes past which a snapshot is written (the
/// compaction), so a restore replays about this much over it; at most once
/// per [`TAIL_COMPACT_SPACING`], so a flood captures its screen under the
/// parser lock once a second, not at every pass.
const TAIL_MAX_BYTES: u64 = 1024 * 1024;
/// Snapshot mode: the least time between two tail-cap compactions.
const TAIL_COMPACT_SPACING: Duration = Duration::from_secs(1);
/// Snapshot mode: tail bytes past which compaction skips its spacing
/// (a restore's replay during a flood).
const TAIL_FLOOD_MAX_BYTES: u64 = 16 * 1024 * 1024;
/// Snapshot mode: max raw tail-file bytes while snapshots fail; past it
/// bytes wait in memory (capped). Below `tail.rs` MAX_TAIL_FILE_BYTES.
const TAIL_HARD_MAX_BYTES: u64 = 32 * 1024 * 1024;
/// Snapshot mode: unchanged-content bytes (cursor redraws) kept in
/// memory, not the tail; past it a snapshot replaces them.
const TAIL_IDLE_BYTES: usize = 1024 * 1024;
/// Snapshot mode: unwritten tail bytes kept while writes fail; past it
/// the oldest drop and the next snapshot restarts the tail.
const TAIL_MAX_UNWRITTEN_BYTES: usize = 8 * 1024 * 1024;
/// Snapshot mode: how long a new size must hold before its snapshot.
/// Output in this window is not in the tail: the most a kill loses.
const RESIZE_SETTLE: Duration = Duration::from_secs(1);
/// Snapshot retry backoff bounds after a failed write.
const STORE_RETRY_MIN: Duration = Duration::from_secs(1);
const STORE_RETRY_MAX: Duration = Duration::from_secs(30);
/// Snapshot mode's replay line target; `MAX_SNAPSHOT_REPLAY_BYTES`
/// bounds it, so long-line terminals keep fewer rows.
pub(crate) const SNAPSHOT_HISTORY_LINES: usize = 100_000;
/// Snapshot mode: total disk across terminals; the oldest terminals go first.
pub(crate) const SNAPSHOT_DEFAULT_MAX_TOTAL_BYTES: u64 = 50 * 1024 * 1024;
/// Full mode: segment bytes per terminal; the oldest segments go first.
pub(crate) const FULL_DEFAULT_MAX_PER_TERMINAL_BYTES: u64 = 100 * 1024 * 1024;
/// Full mode: segment bytes across terminals; the oldest segments go first.
pub(crate) const FULL_DEFAULT_MAX_TOTAL_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// Smallest cap a setting may ask for (smaller values are raised to it).
const MIN_CAP_BYTES: u64 = 1024 * 1024;
/// Full mode: unflushed bytes per terminal that wake the writer at once,
/// so a flood doesn't wait the flush interval in RAM.
const FULL_PENDING_WAKE_BYTES: usize = 8 * 1024 * 1024;
/// Raw output bytes each terminal keeps in memory for `terminal.output_read`.
pub(crate) const OUTPUT_TAIL_BYTES: usize = 64 * 1024;
/// Directory beside the registry that holds the store's files.
pub(crate) const STORE_DIRECTORY: &str = "terminal-output";

/// The store. One per Mux.
pub(crate) struct OutputStore {
    /// `None` for an in-memory session (no registry directory).
    directory: Option<PathBuf>,
    logs: Mutex<HashMap<TerminalPublicId, Arc<TerminalLog>>>,
    writer: writer::Writer,
    full: segments::Segments,
    /// Snapshot mode: output after the snapshot goes to its tail file.
    tail: std::sync::atomic::AtomicBool,
    /// Last memory budget pass (at most once per snapshot interval).
    last_enforce: Mutex<Option<Instant>>,
    snapshot_interval: Duration,
    /// Last policy read (quit pass has no settings handle).
    policy: Mutex<Option<PersistencePolicy>>,
    recovery_bytes: Arc<std::sync::atomic::AtomicU64>,
    /// Serializes writer, checkpoint and quit passes.
    pass: Mutex<()>,
    /// A runtime left: next pass removes files of terminals out of session.
    prune_pending: std::sync::atomic::AtomicBool,
    memory_budget: memory_budget::MemoryBudget,
    /// Sum of logs' `resident` (changed under each log lock). `append` marks
    /// growth for measurement, so the budget pass starts when growth crosses
    /// the budget, not on the snapshot timer (P-AUSTIN B8).
    resident_total: std::sync::atomic::AtomicU64,
    /// Total above which output requests a budget pass: the budget, or where
    /// the last pass left it with all terminals at floor. `u64::MAX` until
    /// the writer runs.
    resident_trigger: std::sync::atomic::AtomicU64,
    /// Stream ends the snapshots recorded, by terminal: (generation, end).
    resume: Mutex<HashMap<TerminalPublicId, (String, u64)>>,
    /// Full mode: stored segment ends by terminal and generation (read at start).
    segment_resume: Mutex<HashMap<(TerminalPublicId, String), u64>>,
    /// The last output a stopped owner handed over, by terminal (read at
    /// start, `handoff.rs`): a log that resumes at its end starts with it.
    handed: Mutex<HashMap<TerminalPublicId, handoff::Handed>>,
    /// Incognito workspace terminals: memory only in every mode
    /// (design/spaces.md "Incognito"). Kept here since the flag row goes
    /// before terminal exits are recorded.
    private: Mutex<HashSet<TerminalPublicId>>,
    /// Known non-incognito terminals, to skip registry lookups; a terminal
    /// never changes kind.
    public: Mutex<HashSet<TerminalPublicId>>,
    /// Snapshot mode: when unsynced tails sync (`snapshot.rs`
    /// `sync_due_tails`); `None`: none pending.
    tail_sync_due: Mutex<Option<Instant>>,
    /// Tail file fsyncs since this store was made (`snapshot.rs`).
    tail_syncs: std::sync::atomic::AtomicU64,
    /// A test's clock for [`Self::now`]; `None`: the real one.
    #[cfg(test)]
    test_clock: Mutex<Option<Instant>>,
}

impl OutputStore {
    pub(crate) fn new(registry_directory: Option<&Path>) -> Self {
        let snapshot_interval = std::env::var(SNAPSHOT_INTERVAL_ENV)
            .ok()
            .and_then(|value| value.parse::<u64>().ok())
            .map_or(SNAPSHOT_INTERVAL, Duration::from_millis);
        Self {
            directory: registry_directory.map(|directory| directory.join(STORE_DIRECTORY)),
            logs: Mutex::new(HashMap::new()),
            writer: writer::Writer::default(),
            full: segments::Segments::default(),
            tail: std::sync::atomic::AtomicBool::new(false),
            last_enforce: Mutex::new(None),
            snapshot_interval,
            policy: Mutex::new(None),
            recovery_bytes: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            pass: Mutex::new(()),
            prune_pending: std::sync::atomic::AtomicBool::new(false),
            memory_budget: memory_budget::MemoryBudget::default(),
            resident_total: std::sync::atomic::AtomicU64::new(0),
            resident_trigger: std::sync::atomic::AtomicU64::new(u64::MAX),
            resume: Mutex::new(HashMap::new()),
            segment_resume: Mutex::new(HashMap::new()),
            handed: Mutex::new(HashMap::new()),
            private: Mutex::new(HashSet::new()),
            public: Mutex::new(HashSet::new()),
            tail_sync_due: Mutex::new(None),
            tail_syncs: std::sync::atomic::AtomicU64::new(0),
            #[cfg(test)]
            test_clock: Mutex::new(None),
        }
    }

    pub(crate) fn directory(&self) -> Option<&Path> {
        self.directory.as_deref()
    }

    fn log(&self, terminal_id: &TerminalPublicId, generation: &Arc<str>) -> Arc<TerminalLog> {
        let mut logs = self.logs.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(log) = logs.get(terminal_id) {
            return log.clone();
        }
        // A re-adopted terminal resumes at the last snapshot or segment end
        // (cursors stay valid, no offset reused). Segments may be newer or
        // outlive a capped snapshot. Read at start: no IO here.
        let snapshot_end = self
            .resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(terminal_id)
            .filter(|(resumed, _)| resumed.as_str() == generation.as_ref())
            .map(|(_, end)| end);
        let segment_end = {
            let mut ends = self.segment_resume.lock().unwrap_or_else(PoisonError::into_inner);
            segments::keys_of(generation)
                .into_iter()
                .filter_map(|key| ends.remove(&(terminal_id.clone(), key)))
                .max()
        };
        let start = snapshot_end.into_iter().chain(segment_end).max().unwrap_or(0);
        let mut state = LogState::new(generation.clone(), start);
        // The bytes the previous owner recorded last: a client that read up
        // to before `start` continues where it was (handoff.rs).
        if let Some(handed) =
            self.handed.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id)
            && let Some((handed_start, bytes)) = handoff::continuing(handed, generation, start)
        {
            state.tail_start = handed_start;
            state.tail = TailRing::from_vec(bytes, OUTPUT_TAIL_BYTES);
        }
        let log =
            Arc::new(TerminalLog { terminal_id: terminal_id.clone(), state: Mutex::new(state) });
        logs.insert(terminal_id.clone(), log.clone());
        log
    }

    /// Record parsed output. Memory only, no syscalls. `history`: size after
    /// `bytes` (O(1) under parser lock; `None` without a terminal); a growth
    /// step asks the writer to measure (`memory_budget.rs`), never walking
    /// pages here.
    #[cfg(test)]
    pub(crate) fn append(
        &self,
        terminal_id: &TerminalPublicId,
        generation: &Arc<str>,
        bytes: &[u8],
        history: Option<HistoryRows>,
    ) {
        if bytes.is_empty() {
            return;
        }
        let log = self.log(terminal_id, generation);
        let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        self.append_locked(state, generation, bytes, history);
    }

    /// [`OutputStore::append`] via `cache`'s weak log handle: no lock shared
    /// across readers. Forgotten logs are re-looked-up, so the cache never
    /// keeps or writes a dropped log.
    pub(crate) fn append_cached(
        &self,
        cache: &OutputLogCache,
        terminal_id: &TerminalPublicId,
        generation: &Arc<str>,
        bytes: &[u8],
        history: Option<HistoryRows>,
    ) {
        if bytes.is_empty() {
            return;
        }
        let mut cached = cache.0.lock().unwrap_or_else(PoisonError::into_inner);
        let live = cached.upgrade().filter(|log| log.terminal_id == *terminal_id);
        if let Some(log) = live {
            let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            if !state.forgotten {
                drop(cached);
                self.append_locked(state, generation, bytes, history);
                return;
            }
        }
        let log = self.log(terminal_id, generation);
        *cached = Arc::downgrade(&log);
        drop(cached);
        let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        self.append_locked(state, generation, bytes, history);
    }

    /// The body of [`OutputStore::append`] with the log's state locked.
    fn append_locked(
        &self,
        mut state: std::sync::MutexGuard<'_, LogState>,
        generation: &Arc<str>,
        bytes: &[u8],
        history: Option<HistoryRows>,
    ) {
        if let Some(history) = history
            && !state.measure_due
            && history.moved_past_step(state.measured_rows)
        {
            state.measure_due = true;
            self.writer.request_memory_pass();
        }
        if state.generation != *generation {
            // A new incarnation starts a new stream at offset 0.
            state.generation = generation.clone();
            state.tail_start = 0;
            state.tail.clear();
            state.pending.clear();
            state.pending_start = 0;
            state.invalidate_recovery();
        }
        let dropped = state.tail.push_slice(bytes);
        state.tail_start = state.tail_start.saturating_add(dropped);
        state.last_output = Instant::now();
        if self.tail_enabled() && !self.full.enabled() && state.flooded {
            // A flood the next snapshot covers: no copy into `pending`.
            state.pending_start = state.next_offset();
        } else if self.full.enabled() || self.tail_enabled() {
            if state.pending.is_empty() {
                state.pending_start = state.next_offset().saturating_sub(bytes.len() as u64);
            }
            let before = state.pending.len();
            state.pending.extend_from_slice(bytes);
            // Snapshot mode: fall back here past the cap, not at the next pass
            // (backoff can delay it), keeping memory bounded.
            if self.tail_enabled() && state.pending.len() > TAIL_MAX_UNWRITTEN_BYTES {
                state.fall_back_to_snapshot();
            }
            // Wake once when a flood crosses the threshold, not per chunk; never
            // during snapshot backoff (its retry wakes). Snapshot mode wakes at
            // half its cap so a healthy disk writes before `append` drops.
            let wake = if self.full.enabled() {
                FULL_PENDING_WAKE_BYTES
            } else {
                TAIL_MAX_UNWRITTEN_BYTES / 2
            };
            if before < wake
                && state.pending.len() >= wake
                && (self.full.enabled() || state.retry_wait().is_none())
            {
                state.dirty = true;
                drop(state);
                self.writer.mark_dirty(Duration::ZERO);
                return;
            }
        }
        if !state.dirty {
            state.dirty = true;
            drop(state);
            self.mark_dirty();
        }
    }

    /// Ask the writer for a pass after the mode's interval.
    fn mark_dirty(&self) {
        let interval = if self.full.enabled() {
            FULL_FLUSH_INTERVAL.min(self.snapshot_interval)
        } else if self.tail_enabled() {
            TAIL_FLUSH_INTERVAL.min(self.snapshot_interval)
        } else {
            self.snapshot_interval
        };
        self.writer.mark_dirty(interval);
    }

    /// Put a log back for a pass `delay` from now (a write backoff).
    fn mark_log_dirty_after(&self, log: &TerminalLog, delay: Duration) {
        if crate::workspace_registry::wal_durability::log_commit_threads() {
            eprintln!(
                "cmux-tui: idle-wake output-store retry terminal={} delay_ms={}",
                log.terminal_id,
                delay.as_millis()
            );
        }
        log.state.lock().unwrap_or_else(PoisonError::into_inner).dirty = true;
        self.writer.mark_dirty(delay);
    }

    /// Put a log back for the next pass (full mode spaces snapshots out).
    fn mark_log_dirty(&self, log: &TerminalLog) {
        if crate::workspace_registry::wal_durability::log_commit_threads() {
            eprintln!("cmux-tui: idle-wake output-store again terminal={}", log.terminal_id);
        }
        log.state.lock().unwrap_or_else(PoisonError::into_inner).dirty = true;
        self.mark_dirty();
    }

    /// The terminal's current generation and the offset after its last byte.
    pub(crate) fn stream_end(&self, terminal_id: &TerminalPublicId) -> Option<(Arc<str>, u64)> {
        let log =
            self.logs.lock().unwrap_or_else(PoisonError::into_inner).get(terminal_id)?.clone();
        let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        Some((state.generation.clone(), state.next_offset()))
    }

    /// Stream cursor, including a persisted snapshot/tail with no log yet
    /// (first read after adoption).
    pub(crate) fn stream_cursor(&self, terminal_id: &TerminalPublicId) -> Option<(Arc<str>, u64)> {
        if let Some(log) =
            self.logs.lock().unwrap_or_else(PoisonError::into_inner).get(terminal_id).cloned()
        {
            let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            return Some((state.generation.clone(), state.next_offset()));
        }
        self.resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(terminal_id)
            .map(|(generation, end)| (Arc::from(generation.as_str()), *end))
    }

    /// Output at or after `after`, ≤ `max_bytes` (≥1 if any). Too-old cursors
    /// start at the oldest kept byte. Full mode reads segments unlocked.
    pub(crate) fn read_after(
        &self,
        terminal_id: &TerminalPublicId,
        after: u64,
        max_bytes: u64,
    ) -> Option<OutputWindow> {
        let log =
            self.logs.lock().unwrap_or_else(PoisonError::into_inner).get(terminal_id)?.clone();
        let budget = usize::try_from(max_bytes.max(1)).unwrap_or(usize::MAX);
        // Flush drops memory only after writing, so bytes before an observed
        // `unflushed_start` are on disk. Missing in both means a flush
        // finished meanwhile; retry (else a pruned/cleared file).
        const TRIES: usize = 3;
        for attempt in 1..=TRIES {
            let (generation, end, unflushed_start) = {
                let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                (state.generation.clone(), state.next_offset(), state.unflushed_start())
            };
            if self.full.enabled()
                && after < unflushed_start
                && let Some(directory) = self.directory.as_deref()
                && let Some(mut window) =
                    segments::read_after(directory, terminal_id, &generation, after, budget)
            {
                // Memory holds all from the first unflushed byte; continue the window
                // if it reaches back.
                let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                if state.generation != generation {
                    window.truncated |= window.next_offset < end;
                    return Some(window);
                }
                state.continue_window(&mut window, budget);
                let end = state.next_offset();
                // Short with room and a flush happened: retry, files have the bytes.
                if window.next_offset < end
                    && window.bytes.len() < budget
                    && state.unflushed_start() != unflushed_start
                    && attempt < TRIES
                {
                    continue;
                }
                window.truncated |= window.next_offset < end;
                return Some(window);
            }
            let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            if self.full.enabled()
                && after < state.tail_start
                && after < state.unflushed_start()
                && state.unflushed_start() != unflushed_start
            {
                continue;
            }
            return Some(state.memory_window(after, budget, self.full.enabled()));
        }
        let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        Some(state.memory_window(after, budget, self.full.enabled()))
    }

    /// Terminal replaced from the host snapshot (reconnect): untapped bytes
    /// missed [`Self::append`]. Next read projects from offset zero; any
    /// mode; creates a log for a re-adopted terminal.
    pub(crate) fn stream_gap(&self, terminal_id: &TerminalPublicId, generation: &Arc<str>) {
        // Creating the log consumes the persisted cursor, so an idle
        // re-adopted screen stays recoverable before any append.
        let log = self.log(terminal_id, generation);
        let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.generation != *generation {
            state.generation = generation.clone();
            state.tail_start = 0;
            state.tail.clear();
            state.pending.clear();
            state.pending_start = 0;
        }
        if self.tail_enabled() {
            state.fall_back_to_snapshot();
        }
        state.gaps = state.gaps.saturating_add(1);
        state.invalidate_recovery();
        let wait = state.retry_wait();
        drop(state);
        if self.tail_enabled() {
            match wait {
                Some(wait) => self.mark_log_dirty_after(&log, wait),
                None => self.mark_log_dirty(&log),
            }
        }
    }

    /// Resize: snapshot mode asks for a pass to snapshot the new size once
    /// settled (or schedule retry), else a quiet program keeps the old-size
    /// screen stored. Memory only.
    pub(crate) fn resized(&self, terminal_id: &TerminalPublicId) {
        if !self.tail_enabled() {
            return;
        }
        let Some(log) =
            self.logs.lock().unwrap_or_else(PoisonError::into_inner).get(terminal_id).cloned()
        else {
            return;
        };
        self.mark_log_dirty(&log);
    }

    /// History cleared: drop stored output and snapshot at once.
    pub(crate) fn history_cleared(&self, terminal_id: &TerminalPublicId) {
        // An in-flight pass finishes first so it can't write old content back.
        let _pass = self.lock_pass();
        let Some(log) =
            self.logs.lock().unwrap_or_else(PoisonError::into_inner).get(terminal_id).cloned()
        else {
            return;
        };
        {
            let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            let end = state.next_offset();
            state.tail.clear();
            state.tail_start = end;
            state.invalidate_recovery();
            state.pending.clear();
            state.snapshot_digest = None;
            state.snapshot_at = None;
            state.segment_digest = None;
            state.tail_end = None;
            state.tail_bytes = 0;
            state.tail_digest = None;
            state.force_snapshot = true;
            state.dirty = true;
        }
        if let Some(directory) = self.directory.as_deref() {
            segments::remove(directory, terminal_id);
            self.full.forget(directory, terminal_id);
            tail::remove(directory, terminal_id);
            // Remove now, not at the next (possibly backed-off) snapshot.
            snapshot::remove(directory, terminal_id);
        }
        self.writer.mark_dirty(Duration::ZERO);
    }

    /// A parked mirror (surface/mirror_park.rs) rebuilds at configured
    /// scrollback: re-measure its budget.
    pub(crate) fn forget_scrollback_budget(&self, terminal_id: &TerminalPublicId) {
        self.memory_budget.forget(terminal_id);
    }

    /// Drop a departed runtime's memory. Files stay while it's in the
    /// session (respawn after host loss); next pass removes the rest.
    pub(crate) fn forget(&self, terminal_id: &TerminalPublicId) {
        self.memory_budget.forget(terminal_id);
        self.public.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id);
        // Incognito files (if marked after a write) go now. Stays marked: its
        // exit may be recorded after its workspace flag is gone.
        if self.private.lock().unwrap_or_else(PoisonError::into_inner).contains(terminal_id) {
            self.remove_files(terminal_id);
        }
        let removed = self.logs.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id);
        if let Some(log) = &removed {
            let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.forgotten = true;
            let resident = std::mem::take(&mut state.resident);
            self.account_resident(resident, 0);
        }
        if removed.is_some() && self.directory.is_some() {
            self.prune_pending.store(true, std::sync::atomic::Ordering::Release);
            self.mark_dirty();
        }
    }

    /// Respawn screen after host loss: full mode rebuilds from stored bytes,
    /// else snapshot plus tail, keeping up to `scrollback`. `None` in memory
    /// mode (never writes; files removed at start) or if nothing written.
    pub(crate) fn previous_screen(
        &self,
        terminal_id: &TerminalPublicId,
        scrollback: usize,
    ) -> Option<crate::workspace_registry::terminal_respawn_store::TerminalReplay> {
        let directory = self.directory.as_deref()?;
        if self.memory_only() {
            return None;
        }
        let full = self.cached_policy().is_some_and(|policy| policy.mode == PersistenceMode::Full);
        let (snapshot, generation, tail) = {
            // Writer swaps snapshot and removes its tail under the pass lock; read
            // both under it so they match. Rebuild runs after.
            let _pass = self.lock_pass();
            let (snapshot, generation, snapshot_end) = snapshot::read(directory, terminal_id)?;
            #[cfg(test)]
            run_between_screen_reads_for_test();
            // Snapshot mode: the output after the snapshot, from its tail.
            let tail = if full {
                Vec::new()
            } else {
                snapshot_end
                    .map(|end| tail::bytes_after(directory, terminal_id, &generation, end))
                    .unwrap_or_default()
            };
            (snapshot, generation, tail)
        };
        if full
            && let Some(rebuilt) = segments::rebuild(
                directory,
                terminal_id,
                &generation,
                snapshot.cols,
                snapshot.rows,
                scrollback,
            )
        {
            return Some(rebuilt);
        }
        Some(tail::restore(snapshot, &tail, scrollback))
    }

    /// Tests: persist like a snapshot-mode pass at default policy: snapshot
    /// at `snapshot_end`, then `tail` in the tail file.
    #[cfg(test)]
    pub(crate) fn persist_for_test(
        &self,
        terminal_id: &TerminalPublicId,
        generation: &str,
        terminal: &mut ghostty_vt::Terminal,
        snapshot_end: u64,
        tail: &[u8],
    ) -> anyhow::Result<()> {
        let directory = self
            .directory
            .as_deref()
            .ok_or_else(|| anyhow::anyhow!("the store has no directory"))?;
        let policy = PersistencePolicy::resolve(None, None, None);
        let (cols, rows) = (terminal.cols(), terminal.rows());
        let budget = snapshot::replay_budget(cols, rows, policy.max_bytes_per_terminal);
        let replay = terminal.vt_replay_bounded(budget)?.into_self_contained_bytes();
        snapshot::write(directory, terminal_id, generation, snapshot_end, cols, rows, &replay)?;
        tail::append(directory, terminal_id, generation, snapshot_end, snapshot_end, tail, false)
    }

    /// Take and clear logs that printed since the last look.
    fn take_dirty(&self) -> Vec<Arc<TerminalLog>> {
        let logs = self.logs.lock().unwrap_or_else(PoisonError::into_inner);
        logs.values()
            .filter(|log| {
                let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                std::mem::replace(&mut state.dirty, false)
            })
            .cloned()
            .collect()
    }

    /// Quit, on caller's thread: stop the writer, make all bytes durable.
    pub(crate) fn shutdown(&self, mux: &Mux) {
        if self.directory.is_none() {
            return;
        }
        self.writer.stop();
        // Synced-tail terminals are visited too: a screen digest, snapshotting
        // only where the tail can't carry it, alt screen included
        // (quit_pass_tests.rs).
        for log in self.logs.lock().unwrap_or_else(PoisonError::into_inner).values() {
            let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            if state.tail_bytes > 0 {
                state.dirty = true;
            }
        }
        self.write_now(mux);
        self.hand_over(mux);
    }

    /// After the last pass: each log's in-memory tail goes to the next owner
    /// (`handoff.rs`), never a private terminal's, nothing in memory mode.
    fn hand_over(&self, mux: &Mux) {
        let Some(directory) = self.directory.as_deref() else { return };
        if self.memory_only() {
            return;
        }
        let logs: Vec<Arc<TerminalLog>> =
            self.logs.lock().unwrap_or_else(PoisonError::into_inner).values().cloned().collect();
        for log in logs {
            if self.is_private(mux, &log.terminal_id) {
                continue;
            }
            let result = {
                let state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                if state.forgotten || state.tail.is_empty() {
                    continue;
                }
                let (first, second) = state.tail.as_slices();
                handoff::write_slices(
                    directory,
                    &log.terminal_id,
                    &state.generation,
                    state.tail_start,
                    first,
                    second,
                )
            };
            if let Err(error) = result {
                eprintln!(
                    "cmux-tui: terminal output store: hand over {}: {error:#}",
                    log.terminal_id.as_str()
                );
            }
        }
    }

    /// Store all output now (checkpoint, quit) for reboot respawn. Visits
    /// only terminals with non-durable bytes, so a quit with hundreds costs
    /// only printers' work while no daemon answers (quit_pass_tests.rs).
    pub(crate) fn write_now(&self, mux: &Mux) {
        if self.directory.is_none() {
            return;
        }
        for log in self.logs.lock().unwrap_or_else(PoisonError::into_inner).values() {
            let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
            if !state.pending.is_empty() || state.tail_unsynced || state.force_snapshot {
                state.dirty = true;
            }
        }
        let policy = self.cached_policy().unwrap_or_else(|| {
            PersistencePolicy::resolve(
                std::env::var(PERSISTENCE_MODE_ENV).ok().as_deref(),
                None,
                None,
            )
        });
        snapshot::final_pass(mux, self, policy);
    }

    /// Record `log`'s resident bytes (`rows`: history rows, `None` on alt
    /// screen or gone) and update [`Self::resident_total`]. No-op if forgotten.
    fn set_resident(&self, log: &TerminalLog, resident: u64, rows: Option<u64>) {
        let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.forgotten {
            return;
        }
        let previous = std::mem::replace(&mut state.resident, resident);
        // Caller clears `measure_due` before reading, so a racing append keeps
        // its ask. No rows: last primary measurement stays the base.
        if rows.is_some() {
            state.measured_rows = rows;
        }
        self.account_resident(previous, resident);
    }

    /// Shift a share of [`Self::resident_total`]; caller holds the log lock
    /// so the total equals the sum of `resident`.
    fn account_resident(&self, previous: u64, current: u64) {
        use std::sync::atomic::Ordering;
        if current >= previous {
            self.resident_total.fetch_add(current.saturating_sub(previous), Ordering::AcqRel);
        } else {
            let shrunk = previous.saturating_sub(current);
            let _ =
                self.resident_total.fetch_update(Ordering::AcqRel, Ordering::Acquire, |total| {
                    Some(total.saturating_sub(shrunk))
                });
        }
    }

    /// True when the measured total is over the next pass's trigger.
    fn resident_over_trigger(&self) -> bool {
        use std::sync::atomic::Ordering;
        self.resident_total.load(Ordering::Acquire) > self.resident_trigger.load(Ordering::Acquire)
    }

    fn resident_total(&self) -> u64 {
        self.resident_total.load(std::sync::atomic::Ordering::Acquire)
    }

    fn set_resident_trigger(&self, trigger: u64) {
        self.resident_trigger.store(trigger, std::sync::atomic::Ordering::Release);
    }

    fn tail_enabled(&self) -> bool {
        self.tail.load(std::sync::atomic::Ordering::Relaxed)
    }

    fn set_tail_enabled(&self, enabled: bool) {
        self.tail.store(enabled, std::sync::atomic::Ordering::Relaxed);
    }

    /// Budget pass due: once per mode interval (growth trigger covers the
    /// gap, `memory_budget.rs`).
    fn enforce_due(&self, full: bool) -> bool {
        let interval = if full {
            FULL_FLUSH_INTERVAL.min(self.snapshot_interval)
        } else {
            self.snapshot_interval
        };
        let mut last = self.last_enforce.lock().unwrap_or_else(PoisonError::into_inner);
        if last.is_some_and(|at| at.elapsed() < interval) {
            return false;
        }
        *last = Some(Instant::now());
        true
    }

    /// Tail sync clock: real, or a test's stopped one (`advance_clock`).
    fn now(&self) -> Instant {
        #[cfg(test)]
        {
            let stopped = *self.test_clock.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(now) = stopped {
                return now;
            }
        }
        Instant::now()
    }

    /// Stop [`Self::now`] (at the first call) and move it ahead by `by`.
    #[cfg(test)]
    fn advance_clock(&self, by: Duration) {
        let mut clock = self.test_clock.lock().unwrap_or_else(PoisonError::into_inner);
        *clock = Some(clock.unwrap_or_else(Instant::now) + by);
    }

    /// Unsynced tail write: sync due in [`TAIL_SYNC_INTERVAL`] unless set.
    fn tail_written(&self) {
        let mut due = self.tail_sync_due.lock().unwrap_or_else(PoisonError::into_inner);
        if due.is_none() {
            *due = self.now().checked_add(TAIL_SYNC_INTERVAL);
        }
    }

    /// Wait until tail sync (zero: now); `None`: none due.
    fn tail_sync_wait(&self) -> Option<Duration> {
        let due = (*self.tail_sync_due.lock().unwrap_or_else(PoisonError::into_inner))?;
        Some(due.saturating_duration_since(self.now()))
    }

    /// Logs with unsynced tail writes; clears flags and due sync.
    fn take_unsynced_tails(&self) -> Vec<Arc<TerminalLog>> {
        *self.tail_sync_due.lock().unwrap_or_else(PoisonError::into_inner) = None;
        let logs = self.logs.lock().unwrap_or_else(PoisonError::into_inner);
        logs.values()
            .filter(|log| {
                let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                std::mem::replace(&mut state.tail_unsynced, false)
            })
            .cloned()
            .collect()
    }

    /// One tail file was fsynced.
    fn count_tail_sync(&self) {
        self.tail_syncs.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }

    #[cfg(test)]
    fn tail_syncs(&self) -> u64 {
        self.tail_syncs.load(std::sync::atomic::Ordering::Relaxed)
    }

    fn lock_pass(&self) -> std::sync::MutexGuard<'_, ()> {
        self.pass.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn cache_policy(&self, policy: PersistencePolicy) {
        *self.policy.lock().unwrap_or_else(PoisonError::into_inner) = Some(policy);
    }

    fn cached_policy(&self) -> Option<PersistencePolicy> {
        *self.policy.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `memory` mode: no screen reaches disk, even exit replays or archives.
    pub(crate) fn memory_only(&self) -> bool {
        self.directory.is_none()
            || self.cached_policy().is_some_and(|policy| policy.mode == PersistenceMode::Memory)
    }
}

#[cfg(test)]
thread_local! {
    /// Test seam: runs between [`OutputStore::previous_screen`]'s reads.
    pub(crate) static BETWEEN_SCREEN_READS_FOR_TEST: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn run_between_screen_reads_for_test() {
    let hook = BETWEEN_SCREEN_READS_FOR_TEST.with(|slot| slot.borrow_mut().take());
    if let Some(hook) = hook {
        hook();
    }
}
