//! Journal maintenance: hook delivery dispatch, internal diagnostics, reconnect checkpoints, journal checkpoints and segments, the periodic maintenance worker, and their test hooks.

mod diagnostic_sinks;
pub(super) use diagnostic_sinks::DiagnosticSinks;

use super::*;

const JOURNAL_MAINTENANCE_INTERVAL: Duration = Duration::from_secs(30);
const JOURNAL_MAINTENANCE_CHECKPOINT_RECORDS: u64 = 4_096;
const JOURNAL_MAINTENANCE_SEAL_BATCHES_PER_TICK: usize = 8;
/// Live rows a pending output cleanup may hold back from sealing: 64
/// segments' worth.
const OUTPUT_CLEANUP_SEAL_HOLD_RECORDS: u64 = 65_536;
/// A maintenance tick this long is logged: its steps hold the workspace
/// registry lock that `tab.update` and `list-workspaces` wait on, so a slow
/// tick stalls the app's requests (a 12-15 s stall on 2026-10-21 left no
/// trace of its cause).
const SLOW_MAINTENANCE_TICK: Duration = Duration::from_millis(500);
/// How long one slice of the index backfill worker spends filling the kept
/// reducer records (and kind maps) of segments sealed before sealing wrote
/// them. A segment decodes in tens of milliseconds on that thread, with no
/// registry lock; only its commit takes the lock.
const REDUCER_RECORD_BACKFILL_BUDGET: Duration = Duration::from_millis(200);
/// How long the index backfill worker waits after the owner starts, so it
/// never competes with the start's restore.
const INDEX_BACKFILL_START_DELAY: Duration = Duration::from_secs(30);
/// The worker's rest between slices: a fifth of a core at most. It keeps
/// its normal priority because a slice takes the registry lock (a commit,
/// or a legacy kind backfill slice), and a throttled thread holding it
/// would stall requests. In the 30 s maintenance tick the backfill took one
/// 200 ms slice per tick, and a 12M-record registry would have needed most
/// of a day of uptime; at this pace it takes minutes.
const INDEX_BACKFILL_PAUSE: Duration = Duration::from_millis(800);
/// After a failed slice the worker waits this long; after
/// [`INDEX_BACKFILL_ATTEMPTS`] failures in a row it stops until the next
/// start.
const INDEX_BACKFILL_RETRY: Duration = Duration::from_secs(30);
const INDEX_BACKFILL_ATTEMPTS: u32 = 5;
/// Segments that need no kept records one backfill plan passes over.
const REDUCER_RECORD_BACKFILL_SKIP: usize = 256;
/// Free pages the registry keeps for its next rows (64 MiB of 4096-byte
/// pages); maintenance returns to the file system only what is free over
/// them, one step a tick. Sealing frees the pages of the rows it archives
/// and the next rows reuse them, so a registry in use always has some free:
/// returning every one meant a vacuum commit on every tick for good (on a
/// 10.8 GB registry, 2 MiB a minute for hours, about as many WAL bytes),
/// and a worker that never settled. The reserve is a fixed size, not a
/// share of the file: it is the headroom between two seals, which follows
/// the write rate, not the registry's age.
const JOURNAL_VACUUM_KEPT_FREE_PAGES: u64 = 16_384;
/// The longest a tick's vacuum step holds the workspace registry lock. A
/// step of 256 pages was meant to be short, but on a registry with millions
/// of free pages it held the lock for seconds (the largest share of the
/// daemon's long registry holds), and every request behind it waited. The
/// step returns what fits in this time; the rest waits for later ticks.
const JOURNAL_VACUUM_STEP_BUDGET: Duration = Duration::from_millis(50);

/// How long each step of one maintenance tick took.
#[derive(Default)]
struct MaintenanceSteps {
    steps: Vec<(&'static str, Duration)>,
}

impl MaintenanceSteps {
    fn time<T>(&mut self, step: &'static str, run: impl FnOnce() -> T) -> T {
        let started = Instant::now();
        let value = run();
        self.record(step, started.elapsed());
        value
    }

    fn record(&mut self, step: &'static str, took: Duration) {
        self.steps.push((step, took));
    }

    /// One line naming the tick's total and its slowest step, when the tick
    /// took at least `threshold`.
    fn slow_report(&self, threshold: Duration) -> Option<String> {
        let total: Duration = self.steps.iter().map(|(_, took)| *took).sum();
        if total < threshold {
            return None;
        }
        let (slowest, took) = self.steps.iter().max_by_key(|(_, took)| *took)?;
        Some(format!(
            "slow journal maintenance: {} ms ({} steps; slowest {slowest} {} ms)",
            total.as_millis(),
            self.steps.len(),
            took.as_millis()
        ))
    }
}

/// Debug builds only: overrides [`JOURNAL_MAINTENANCE_INTERVAL`] so behavior
/// tests through the binary see maintenance ticks in seconds. Release builds
/// ignore it.
#[cfg(debug_assertions)]
const JOURNAL_MAINTENANCE_INTERVAL_TEST_ENV: &str = "CMUX_TUI_TEST_JOURNAL_MAINTENANCE_INTERVAL_MS";

/// Debug builds only: overrides [`INDEX_BACKFILL_START_DELAY`].
#[cfg(debug_assertions)]
const INDEX_BACKFILL_DELAY_TEST_ENV: &str = "CMUX_TUI_TEST_INDEX_BACKFILL_DELAY_MS";

fn index_backfill_start_delay() -> Duration {
    #[cfg(debug_assertions)]
    if let Some(ms) = std::env::var(INDEX_BACKFILL_DELAY_TEST_ENV)
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
    {
        return Duration::from_millis(ms);
    }
    INDEX_BACKFILL_START_DELAY
}

fn journal_maintenance_interval() -> Duration {
    #[cfg(debug_assertions)]
    if let Some(ms) = std::env::var(JOURNAL_MAINTENANCE_INTERVAL_TEST_ENV)
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .filter(|ms| *ms > 0)
    {
        return Duration::from_millis(ms);
    }
    JOURNAL_MAINTENANCE_INTERVAL
}

#[derive(Default)]
struct ControlState {
    stopped: bool,
    /// A journal commit was published since the worker last started a tick.
    journal_changed: bool,
    /// The worker sleeps until the journal changes: only then does a commit
    /// notify it, so commits never wake it while it waits out an interval.
    waiting_for_change: bool,
    /// Why the last tick was deferred, while every tick since has been deferred for that
    /// reason: it is logged when it changes, not on each tick.
    deferred: Option<String>,
    /// Deferrals logged so far (a test reads it).
    deferrals_logged: u64,
}

/// The worker's stop signal and its "the registry changed" wake. The mux owns
/// it from construction, so every [`Mux::publish_journal_event`] (and a
/// ledger write that publishes none) can mark it.
#[derive(Default)]
pub(super) struct JournalMaintenanceControl {
    state: Mutex<ControlState>,
    changed: Condvar,
}

impl JournalMaintenanceControl {
    fn lock(&self) -> MutexGuard<'_, ControlState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The registry changed (a published journal event, or a write that
    /// fills a mutation ledger without one). Wakes the worker only when it
    /// sleeps until the next change, and only for the first of a burst.
    pub(super) fn note_change(&self) {
        let mut state = self.lock();
        if !state.journal_changed {
            state.journal_changed = true;
            if state.waiting_for_change {
                self.changed.notify_all();
            }
        }
    }

    /// Notes that a tick was deferred for `reason`. True when the reason is new: the first
    /// deferred tick, or another reason than the tick before. A session that stays over a
    /// limit is deferred on every tick (each 30 s) for the same reason, which then fills the
    /// log with one line for each tick and says nothing new.
    fn note_deferred(&self, reason: &str) -> bool {
        let mut state = self.lock();
        if state.deferred.as_deref() == Some(reason) {
            return false;
        }
        state.deferred = Some(reason.to_string());
        state.deferrals_logged = state.deferrals_logged.saturating_add(1);
        true
    }

    /// A tick ran to its end: the next deferral is logged, whatever its reason.
    fn note_not_deferred(&self) {
        self.lock().deferred = None;
    }

    #[cfg(test)]
    pub(super) fn deferrals_logged(&self) -> u64 {
        self.lock().deferrals_logged
    }

    fn stop(&self) {
        self.lock().stopped = true;
        self.changed.notify_all();
    }

    /// Waits `timeout` unless stopped first; false once stopped.
    fn rest(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut state = self.lock();
        while !state.stopped {
            let Some(left) = deadline.checked_duration_since(Instant::now()) else { break };
            state =
                self.changed.wait_timeout(state, left).unwrap_or_else(PoisonError::into_inner).0;
        }
        !state.stopped
    }

    /// Blocks until the journal changed since the last tick started, or
    /// until `fallback`. False once stopped.
    fn wait_for_change(&self, fallback: Duration) -> bool {
        let deadline = Instant::now() + fallback;
        let mut state = self.lock();
        state.waiting_for_change = true;
        while !state.stopped && !state.journal_changed {
            let Some(left) = deadline.checked_duration_since(Instant::now()) else { break };
            state =
                self.changed.wait_timeout(state, left).unwrap_or_else(PoisonError::into_inner).0;
        }
        state.waiting_for_change = false;
        !state.stopped
    }

    /// Waits out `interval`, so the changes it gathers share one tick, then
    /// starts the tick: later changes count for the next one. False once
    /// stopped.
    fn wait_interval_then_start_tick(&self, interval: Duration) -> bool {
        let deadline = Instant::now() + interval;
        let mut state = self.lock();
        while !state.stopped {
            let Some(left) = deadline.checked_duration_since(Instant::now()) else { break };
            state =
                self.changed.wait_timeout(state, left).unwrap_or_else(PoisonError::into_inner).0;
        }
        state.journal_changed = false;
        !state.stopped
    }
}

/// Whether a maintenance tick left work for the next one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TickOutcome {
    /// More to do (a bounded batch, a retry, a pause): tick again after the
    /// interval.
    WorkRemains,
    /// Nothing left: the next tick waits for a journal change.
    Settled,
}

/// The journal maintenance worker of a persistent session: a tick bounds and
/// scans the mutation ledgers, migrates a legacy registry to incremental
/// auto-vacuum, takes a checkpoint after enough new records, seals bounded
/// segments up to the latest checkpoint, and returns the free pages over
/// [`JOURNAL_VACUUM_KEPT_FREE_PAGES`], one bounded step a tick. Ticks are
/// at least one interval apart. Once a tick finds nothing left to do, the
/// worker sleeps until the journal changes, so an idle daemon does not wake
/// for maintenance (it used to tick every 30 s for good); the ledger scan
/// interval bounds that sleep, so the hourly ledger scan still runs.
pub(super) struct JournalMaintenance {
    control: Arc<JournalMaintenanceControl>,
    thread: Option<std::thread::JoinHandle<()>>,
    /// The index backfill worker ([`run_index_backfill`]).
    backfill: Option<std::thread::JoinHandle<()>>,
}

impl JournalMaintenance {
    fn start(mux: &Arc<Mux>) -> anyhow::Result<Self> {
        let control = mux.journal_maintenance_control.clone();
        let worker_control = control.clone();
        let weak_mux = Arc::downgrade(mux);
        let interval = journal_maintenance_interval();
        let thread = std::thread::Builder::new().name("cmux-journal-maintenance".into()).spawn(
            move || {
                let mut ledgers = ledger_maintenance::LedgerMaintenance::default();
                let mut outcome = TickOutcome::WorkRemains;
                loop {
                    if outcome == TickOutcome::Settled
                        && !worker_control.wait_for_change(ledger_maintenance::LEDGER_SCAN_INTERVAL)
                    {
                        return;
                    }
                    if !worker_control.wait_interval_then_start_tick(interval) {
                        return;
                    }
                    let Some(mux) = weak_mux.upgrade() else { return };
                    // Not demoted: a tick holds the workspace registry lock (the auto-vacuum migration, a full
                    // VACUUM) that layout commits take, so a lowered holder would delay the resize reply under
                    // load. It keeps the thread's own QoS, as before cmux-interactivity.
                    outcome = mux.run_journal_maintenance(&mut ledgers);
                    // A tick runs 30 s or more after the last request, past
                    // the quiet trim it armed: arm it again, or the pages the
                    // checkpoint and sealing freed stay with the process.
                    cmux_tui_platform::malloc_quiet_trim::note_activity();
                }
            },
        )?;
        let backfill_control = control.clone();
        let weak_mux = Arc::downgrade(mux);
        let backfill = std::thread::Builder::new()
            .name("cmux-journal-index-backfill".into())
            .spawn(move || run_index_backfill(&weak_mux, &backfill_control))?;
        Ok(Self { control, thread: Some(thread), backfill: Some(backfill) })
    }

    pub(super) fn stop(mut self) {
        self.control.stop();
        for thread in [self.thread.take(), self.backfill.take()].into_iter().flatten() {
            // The last `Arc<Mux>` can drop on a worker itself; it must not
            // join its own thread.
            if thread.thread().id() != std::thread::current().id() {
                let _ = thread.join();
            }
        }
    }
}

/// The owner's index backfill: the seal-time indexes (kind maps and kept
/// reducer records) of segments sealed before a build wrote them, filled a
/// segment at a time while the owner serves, at most a fifth of a core, from
/// a durable cursor, so a stopped daemon resumes where it was. Without
/// them every reducer version bump decodes every such segment again
/// (17.5 s at 3M records; the kind read with them takes 0.4 s). It ends
/// when nothing is left, and starts again at the next owner start.
fn run_index_backfill(weak_mux: &Weak<Mux>, control: &JournalMaintenanceControl) {
    if !control.rest(index_backfill_start_delay()) {
        return;
    }
    let mut failures = 0;
    loop {
        let outcome = {
            let Some(mux) = weak_mux.upgrade() else { return };
            // Not demoted, like the tick: a slice holds the workspace registry lock layout commits take.
            if mux.journal_maintenance_paused() { Ok(true) } else { mux.run_index_backfill_slice() }
        };
        // Same as a maintenance tick: the slices' freed pages are trimmed
        // once they stop (slices 800 ms apart keep postponing it).
        cmux_tui_platform::malloc_quiet_trim::note_activity();
        let rest = match outcome {
            Ok(false) => return,
            Ok(true) => {
                failures = 0;
                INDEX_BACKFILL_PAUSE
            }
            Err(error) => {
                failures += 1;
                eprintln!("cmux-tui: journal index backfill deferred: {error:#}");
                if failures >= INDEX_BACKFILL_ATTEMPTS {
                    return;
                }
                INDEX_BACKFILL_RETRY
            }
        };
        if !control.rest(rest) {
            return;
        }
    }
}

impl Drop for JournalMaintenance {
    /// A mux dropped without a shutdown still ends its worker, which may
    /// sleep until the next journal change.
    fn drop(&mut self) {
        self.control.stop();
    }
}

impl Mux {
    pub(super) fn start_journal_maintenance(self: &Arc<Self>) -> anyhow::Result<()> {
        if self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .session_journal_database_path()
            .is_some()
        {
            let maintenance = JournalMaintenance::start(self)?;
            *self.journal_maintenance.lock().unwrap_or_else(PoisonError::into_inner) =
                Some(maintenance);
        }
        Ok(())
    }

    pub(crate) fn stop_journal_maintenance(&self) {
        let maintenance =
            self.journal_maintenance.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(maintenance) = maintenance {
            maintenance.stop();
        }
    }

    /// Once per owner: a legacy registry too large to convert without a
    /// long stall keeps its free pages (cx-4bd8m).
    fn note_auto_vacuum_deferred(&self, live_bytes: u64) {
        static NOTED: AtomicBool = AtomicBool::new(false);
        if NOTED.swap(true, Ordering::Relaxed) {
            return;
        }
        eprintln!(
            "cmux-tui: session journal auto-vacuum conversion deferred: {} MiB live data",
            live_bytes / (1024 * 1024)
        );
        self.report_internal_diagnostic(
            "session journal auto-vacuum conversion deferred; the registry keeps its free pages",
        );
    }

    /// Like the reconnect retention worker: no maintenance while the daemon
    /// shuts down, hands off its hosts, or ends terminals.
    pub(super) fn journal_maintenance_paused(&self) -> bool {
        self.shutting_down.load(Ordering::Acquire)
            || self.journal_retention.teardown_active()
            || self.clients.daemon_handoff_in_progress()
    }

    /// One tick; [`TickOutcome::Settled`] only when nothing is left: the
    /// ledgers are within their bounds, no migration, checkpoint or seal is
    /// due, and the free pages over [`JOURNAL_VACUUM_KEPT_FREE_PAGES`] are
    /// less than one step of the incremental vacuum.
    fn run_journal_maintenance(
        &self,
        ledgers: &mut ledger_maintenance::LedgerMaintenance,
    ) -> TickOutcome {
        if self.journal_maintenance_paused() {
            return TickOutcome::WorkRemains;
        }
        let mut steps = MaintenanceSteps::default();
        let ledgers_remain = steps.time("ledgers", || self.run_ledger_maintenance(ledgers));
        // The roster cursor follows the head, so a start replays one tick. A
        // settled worker wakes on every journal change, so the head never
        // moves without a tick that catches the roster up.
        steps.time("agent_roster", || self.catch_up_agent_roster());
        let result = (|| -> anyhow::Result<TickOutcome> {
            let migration = steps.time("auto_vacuum_migration", || {
                self.workspace_registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .migrate_journal_auto_vacuum()
            })?;
            match migration {
                // A legacy registry migration performs one full VACUUM. Keep
                // that rewrite isolated to this maintenance tick before
                // attempting checkpoint or sealing work.
                crate::workspace_registry::AutoVacuumMigration::Converted => {
                    return Ok(TickOutcome::WorkRemains);
                }
                crate::workspace_registry::AutoVacuumMigration::Deferred { live_bytes } => {
                    self.note_auto_vacuum_deferred(live_bytes);
                }
                crate::workspace_registry::AutoVacuumMigration::NotNeeded => {}
            }
            let head = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .session_journal_head()?;
            let latest = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .journal_checkpoints()?
                .into_iter()
                .next();
            let checkpoint_source = latest.map_or(0, |checkpoint| checkpoint.source_sequence);
            let mut sealed_through = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .journal_segments_end()?;
            let pending_seal = checkpoint_source > sealed_through;
            if !pending_seal
                && head.saturating_sub(checkpoint_source) < JOURNAL_MAINTENANCE_CHECKPOINT_RECORDS
            {
                let pruned = self.prune_journal_checkpoints(&mut steps);
                let pages_remain = steps.time("incremental_vacuum", || {
                    self.workspace_registry
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .incremental_journal_vacuum_within(
                            JOURNAL_VACUUM_KEPT_FREE_PAGES,
                            JOURNAL_VACUUM_STEP_BUDGET,
                        )
                })?;
                return Ok(if pages_remain || pruned {
                    TickOutcome::WorkRemains
                } else {
                    TickOutcome::Settled
                });
            }

            let target = if pending_seal {
                checkpoint_source
            } else {
                let checkpoint_key = format!("auto_checkpoint_{head}");
                steps
                    .time("checkpoint", || {
                        self.create_journal_boundary("journal-maintenance", &checkpoint_key)
                    })?
                    .checkpoint
                    .source_sequence
            };
            if target == 0 {
                return Ok(TickOutcome::WorkRemains);
            }
            // The live rows are mostly output that the pending cleanup
            // removes; sealing them first is wasted work. The seal waits, so
            // work remains: a settled worker would sleep past the cleanup.
            // It waits only while the live rows stay few: a cleanup that
            // stalls must not stop sealing for good (one registry held
            // 5.77M live rows, 59 GB, through a week of a pending cleanup).
            if self.output_cleanup_pending()
                && head.saturating_sub(sealed_through) < OUTPUT_CLEANUP_SEAL_HOLD_RECORDS
            {
                return Ok(TickOutcome::WorkRemains);
            }

            for batch in 0..JOURNAL_MAINTENANCE_SEAL_BATCHES_PER_TICK {
                if sealed_through >= target {
                    break;
                }
                let key = format!("auto_segment_{target}_{batch}_{sealed_through}");
                let commit = steps.time("seal", || {
                    self.seal_journal_segments(target, "journal-maintenance", &key)
                })?;
                if commit.through_sequence <= sealed_through {
                    break;
                }
                sealed_through = commit.through_sequence;
            }
            self.prune_journal_checkpoints(&mut steps);
            steps.time("incremental_vacuum", || {
                self.workspace_registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .incremental_journal_vacuum_within(
                        JOURNAL_VACUUM_KEPT_FREE_PAGES,
                        JOURNAL_VACUUM_STEP_BUDGET,
                    )
            })?;
            // A checkpoint or seal changed the journal: the next tick checks
            // again, and settles once there is nothing left.
            Ok(TickOutcome::WorkRemains)
        })();
        if let Some(report) = steps.slow_report(SLOW_MAINTENANCE_TICK) {
            eprintln!("cmux-tui: {report}");
            self.report_internal_diagnostic(report);
        }
        match result {
            Ok(outcome) => {
                self.journal_maintenance_control.note_not_deferred();
                if outcome == TickOutcome::Settled && !ledgers_remain {
                    TickOutcome::Settled
                } else {
                    TickOutcome::WorkRemains
                }
            }
            Err(error) => {
                // Said when it starts and when its reason changes, not on each tick: the
                // tick is tried again each 30 s for as long as its cause stays.
                let reason = format!("{error:#}");
                if self.journal_maintenance_control.note_deferred(&reason) {
                    eprintln!(
                        "cmux-tui: journal maintenance deferred: {reason} (tried again on \
                         each tick; not logged again while the reason is the same)"
                    );
                    self.report_internal_diagnostic(
                        "journal maintenance deferred; checkpoint maintenance will retry",
                    );
                }
                TickOutcome::WorkRemains
            }
        }
    }
}

impl Mux {
    /// One slice of the index backfill ([`run_index_backfill`]): a slice of
    /// a legacy kind backfill that started and never finished (until it
    /// does, kind reads trust no map it may have left partial), then one of
    /// the kept reducer records, which also maps segments sealed before
    /// kind maps. True while either has work left.
    pub(super) fn run_index_backfill_slice(&self) -> anyhow::Result<bool> {
        let legacy = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .continue_legacy_kind_backfill()?;
        let records = self.backfill_sealed_reducer_records()?;
        let packs = self.pack_legacy_reducer_records()?;
        Ok(legacy || records || packs)
    }

    /// One bounded slice of the move of an older build's kept reducer
    /// records into packs (`session_journal::reducer_records`): a segment's
    /// rows are read on a connection of the move's own, written as one pack,
    /// and then deleted a few rows at a time, each write one short hold of
    /// the registry lock. It needs no cursor: the oldest row left says where
    /// it is. True while rows remain.
    pub(super) fn pack_legacy_reducer_records(&self) -> anyhow::Result<bool> {
        use crate::workspace_registry::session_journal::reducer_records::{
            ReducerRecordPackStep, prepare_reducer_record_pack,
        };
        // The cleanup rebuilds every segment under a new id.
        if self.output_cleanup_pending() {
            return Ok(false);
        }
        let started = Instant::now();
        let mut reader = None;
        let mut wrote = false;
        let remains = loop {
            if started.elapsed() >= REDUCER_RECORD_BACKFILL_BUDGET {
                break true;
            }
            let step = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .plan_reducer_record_pack()?;
            match step {
                ReducerRecordPackStep::Done => break false,
                ReducerRecordPackStep::Delete { segment_id, first } => {
                    self.workspace_registry
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .delete_packed_reducer_rows(&segment_id, first)?;
                }
                ReducerRecordPackStep::Pack { segment_id, first } => {
                    if reader.is_none() {
                        let path = self
                            .workspace_registry
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .session_journal_database_path()
                            .context("the reducer record packs need a persistent session")?;
                        reader = Some(crate::workspace_registry::open_registry_database_read_only(
                            &path,
                        )?);
                    }
                    let Some(reader) = reader.as_ref() else { continue };
                    if let Some(prepared) = prepare_reducer_record_pack(reader, segment_id, first)?
                    {
                        self.workspace_registry
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .commit_reducer_record_pack(prepared)?;
                    }
                }
            }
            wrote = true;
        };
        if wrote {
            self.request_registry_flush();
        }
        Ok(remains)
    }

    /// One bounded slice of the backfill of kept reducer records
    /// (`session_journal::reducer_records`): segments sealed before sealing
    /// kept them are decoded off the registry lock, a segment at a time,
    /// for about [`REDUCER_RECORD_BACKFILL_BUDGET`]. The cursor is durable,
    /// so a stopped daemon resumes where it was. Never at start: until a
    /// segment is filled, a kind-scoped read decodes it as before. True
    /// while segments remain. What the slice committed (kept records and
    /// cursor moves) is flushed: no request answer follows to flush it, and
    /// an idle daemon would leave the whole backfill in the WAL.
    pub(super) fn backfill_sealed_reducer_records(&self) -> anyhow::Result<bool> {
        let remains = self.backfill_sealed_reducer_records_slice();
        self.request_registry_flush();
        remains
    }

    fn backfill_sealed_reducer_records_slice(&self) -> anyhow::Result<bool> {
        use crate::workspace_registry::session_journal::reducer_records::ReducerRecordBackfillStep;
        // The cleanup rebuilds every segment under a new id; rows written
        // now would be dropped with the old ones.
        if self.output_cleanup_pending() {
            return Ok(false);
        }
        let started = Instant::now();
        let mut reader = None;
        while started.elapsed() < REDUCER_RECORD_BACKFILL_BUDGET {
            let step = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .plan_reducer_record_backfill(REDUCER_RECORD_BACKFILL_SKIP)?;
            let plan = match step {
                ReducerRecordBackfillStep::Done => return Ok(false),
                ReducerRecordBackfillStep::Passed => continue,
                ReducerRecordBackfillStep::Decode(plan) => plan,
            };
            if reader.is_none() {
                let path = self
                    .workspace_registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .session_journal_database_path()
                    .context("the reducer record backfill needs a persistent session")?;
                reader = Some(crate::workspace_registry::SessionJournalReader::open(&path)?);
            }
            let Some(reader) = reader.as_ref() else { continue };
            let prepared = plan.prepare(reader)?;
            self.workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .commit_reducer_record_backfill(prepared)?;
        }
        Ok(true)
    }

    pub(crate) fn journal_hook_states(
        &self,
    ) -> anyhow::Result<Vec<crate::workspace_registry::JournalHookState>> {
        self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner).journal_hook_states()
    }

    pub(crate) fn journal_events_caused_by_hooks(
        &self,
        hook_ids: &[String],
        event_ids: &[String],
    ) -> anyhow::Result<HashSet<(String, String)>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .journal_events_caused_by_hooks(hook_ids, event_ids)
    }

    pub(crate) fn put_journal_hook(
        self: &Arc<Self>,
        manifest: &crate::JournalHookManifest,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<crate::JournalAppendCommit> {
        // Before the registry lock, as a hook report takes them
        // (`agent_hooks_at_rest.rs`).
        let hooks_changing = self.agent_hooks_at_rest.journal_hooks_changing();
        // The same for a terminal's live facts (`terminal_live.rs`).
        let live_fact_hooks_changing = self.terminal_live.journal_hooks_changing();
        let commit = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .put_journal_hook(manifest, origin, idempotency_key)?;
        drop(live_fact_hooks_changing);
        drop(hooks_changing);
        if !commit.replayed {
            self.publish_journal_event();
        }
        crate::journal_hooks::start(self)?;
        Ok(commit)
    }

    pub(crate) fn try_claim_journal_hook_dispatcher(&self) -> bool {
        self.journal_hook_dispatcher_started
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
    }

    pub(crate) fn journal_hook_runtime(&self) -> Arc<crate::journal_hooks::JournalHookRuntime> {
        self.journal_hook_runtime.clone()
    }

    pub(crate) fn release_journal_hook_dispatcher(&self) {
        self.journal_hook_dispatcher_started.store(false, Ordering::Release);
    }

    pub(crate) fn schedule_journal_hook_deliveries(
        &self,
        scans: &[crate::workspace_registry::JournalHookScan],
    ) -> anyhow::Result<Vec<bool>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .schedule_journal_hook_deliveries(scans)
    }

    /// When the next scheduled hook retry is due, if any.
    pub(crate) fn next_journal_hook_attempt_deadline(&self) -> anyhow::Result<Option<Instant>> {
        let now_ms = crate::workspace_registry::unix_epoch_ms()?;
        let next = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .next_journal_hook_attempt_at_ms()?;
        Ok(next.map(|at| Instant::now() + Duration::from_millis(at.saturating_sub(now_ms))))
    }

    pub(crate) fn pending_journal_hook_deliveries(
        &self,
        limit: usize,
    ) -> anyhow::Result<Vec<crate::workspace_registry::JournalHookDelivery>> {
        let now_ms = crate::workspace_registry::unix_epoch_ms()?;
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_journal_hook_deliveries(now_ms, limit)
    }

    pub(crate) fn start_journal_hook_deliveries(
        &self,
        deliveries: &[crate::workspace_registry::JournalHookDelivery],
    ) -> anyhow::Result<Vec<crate::workspace_registry::JournalHookAttempt>> {
        let attempts = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .start_journal_hook_deliveries(deliveries)?;
        if !attempts.is_empty() {
            self.publish_journal_event();
        }
        Ok(attempts)
    }

    pub(crate) fn finish_journal_hook_deliveries(
        &self,
        results: &[crate::workspace_registry::JournalHookDeliveryResult],
    ) -> anyhow::Result<()> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .finish_journal_hook_deliveries(results)?;
        if !results.is_empty() {
            self.publish_journal_event();
        }
        Ok(())
    }

    /// Logs a skipped terminal-host reconnect checkpoint at most once
    /// until a later reconnect checkpoint succeeds. A checkpoint is a
    /// journal-replay optimization: skipping one only moves the next replay
    /// boundary back, so repeated skips are daemon-log noise, not per-toast
    /// news.
    pub(crate) fn report_skipped_reconnect_checkpoint(
        &self,
        terminal_id: impl fmt::Display,
        error: &anyhow::Error,
    ) {
        let message = format!(
            "skipped terminal {terminal_id} reconnect checkpoint (replay starts from the previous boundary): {error:#}"
        );
        if self.reconnect_checkpoint_skip_reported.swap(true, Ordering::AcqRel) {
            return;
        }
        self.report_internal_diagnostic(message);
    }

    pub(crate) fn note_reconnect_checkpoint_captured(&self) {
        self.reconnect_checkpoint_skip_reported.store(false, Ordering::Release);
    }

    /// Deletes a batch of old, sealed checkpoints; true when it deleted any.
    /// A failure only defers the pruning: an older binary that opened the
    /// registry may have put back the trigger that refuses every delete.
    fn prune_journal_checkpoints(&self, steps: &mut MaintenanceSteps) -> bool {
        let pruned = steps.time("checkpoint_prune", || {
            self.workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .prune_journal_checkpoints()
        });
        match pruned {
            Ok(deleted) => deleted > 0,
            Err(error) => {
                eprintln!("cmux-tui: journal checkpoint pruning deferred: {error:#}");
                false
            }
        }
    }

    /// A checkpoint that stores the session's state (version 1): what a client asks for with
    /// `session.journal.checkpoint.create`. It is refused past the terminal limit.
    pub(crate) fn create_journal_checkpoint(
        &self,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<crate::workspace_registry::JournalCheckpointCommit> {
        self.create_checkpoint_row(
            origin,
            idempotency_key,
            crate::journal_checkpoint::JOURNAL_REDUCER_VERSION,
            crate::journal_checkpoint::capture,
        )
    }

    /// A boundary checkpoint (version 2, `journal_checkpoint/boundary.rs`): the daemon's own,
    /// for journal maintenance, a terminal host's reconnect and shutdown. It stores no session
    /// state and has no terminal limit, so its cost does not grow with the session.
    pub(crate) fn create_journal_boundary(
        &self,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<crate::workspace_registry::JournalCheckpointCommit> {
        self.create_checkpoint_row(
            origin,
            idempotency_key,
            crate::journal_checkpoint::JOURNAL_BOUNDARY_VERSION,
            crate::journal_checkpoint::capture_boundary,
        )
    }

    fn create_checkpoint_row(
        &self,
        origin: &str,
        idempotency_key: &str,
        reducer_version: u32,
        capture: fn(&Mux) -> anyhow::Result<crate::journal_checkpoint::CapturedCheckpoint>,
    ) -> anyhow::Result<crate::workspace_registry::JournalCheckpointCommit> {
        let mut last_error = None;
        for attempt in 0..crate::journal_checkpoint::MAX_CHECKPOINT_CAPTURE_ATTEMPTS {
            if let Some(commit) = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .journal_checkpoint_receipt(origin, idempotency_key)?
            {
                return Ok(commit);
            }
            let captured = match capture(self) {
                Ok(captured) => captured,
                Err(error)
                    if crate::journal_checkpoint::capture_error_is_retryable(&error)
                        && attempt + 1
                            < crate::journal_checkpoint::MAX_CHECKPOINT_CAPTURE_ATTEMPTS =>
                {
                    last_error = Some(error);
                    std::thread::yield_now();
                    continue;
                }
                Err(error) => return Err(error),
            };
            match self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .create_journal_checkpoint(
                    captured.source_sequence,
                    reducer_version,
                    &captured.state,
                    &captured.blobs,
                    origin,
                    idempotency_key,
                ) {
                Ok(commit) => {
                    if !commit.journal.replayed {
                        self.publish_journal_event();
                    }
                    return Ok(commit);
                }
                Err(error)
                    if crate::journal_checkpoint::capture_error_is_retryable(&error)
                        && attempt + 1
                            < crate::journal_checkpoint::MAX_CHECKPOINT_CAPTURE_ATTEMPTS =>
                {
                    last_error = Some(error);
                    std::thread::yield_now();
                }
                Err(error) => return Err(error),
            }
        }
        Err(last_error.expect("checkpoint retry loop must retain its last error"))
    }

    pub(crate) fn journal_checkpoints(
        &self,
    ) -> anyhow::Result<Vec<crate::workspace_registry::JournalCheckpointSummary>> {
        self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner).journal_checkpoints()
    }

    pub(crate) fn journal_restore_preview(&self, selector: &str) -> anyhow::Result<Value> {
        let checkpoint = self
            .workspace_registry
            .lock()
            .unwrap()
            .journal_checkpoint(selector)?
            .with_context(|| format!("journal checkpoint {selector:?} does not exist"))?;
        let mut reducer =
            if checkpoint.reducer_version == crate::journal_checkpoint::JOURNAL_BOUNDARY_VERSION {
                // A boundary row stored no state: it is built now, and the records from the row
                // to it are read for their terminal streams (`journal_checkpoint/boundary.rs`).
                let built = crate::journal_checkpoint::built_state(self)?;
                crate::journal_checkpoint::RestoreReducer::from_built_state(&checkpoint, built)?
            } else {
                crate::journal_checkpoint::RestoreReducer::new(&checkpoint)?
            };

        let database_path = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .session_journal_database_path();
        if let Some(database_path) = database_path {
            let reader = crate::workspace_registry::SessionJournalReader::open(&database_path)?;
            let mut cursor = reader.restore_cursor(checkpoint.source_sequence)?;
            let head_sequence = loop {
                let page = cursor.next_page(1024)?;
                let head = page.head_sequence;
                let empty = page.records.is_empty();
                for record in page.records {
                    reducer.apply_read(&record)?;
                }
                if empty {
                    break head;
                }
            };
            if reducer.last_sequence() < head_sequence
                && cursor.tail_is_pruned(reducer.last_sequence())?
            {
                reducer.skip_pruned_tail(head_sequence);
            }
            cursor.finish()?;
            return reducer.finish(head_sequence);
        }

        let mut sequence = checkpoint.source_sequence;
        let mut target_head = None;
        let head_sequence = loop {
            let page = self.session_journal_after(sequence, 1024)?;
            let head = *target_head.get_or_insert(page.head_sequence);
            let empty = page.records.is_empty();
            for record in page.records {
                if record.sequence > head {
                    break;
                }
                sequence = record.sequence;
                reducer.apply_read(&record)?;
            }
            if empty || sequence >= head {
                break head;
            }
        };
        reducer.finish(head_sequence)
    }

    pub(crate) fn journal_segments(&self) -> anyhow::Result<Vec<crate::JournalSegment>> {
        self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner).journal_segments()
    }

    pub(crate) fn seal_journal_segments(
        &self,
        through_sequence: u64,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<crate::workspace_registry::JournalSegmentSealCommit> {
        // One sealer at a time: a seal that waits here plans its segment
        // from the boundary the one before it left. The registry lock is not
        // held while a segment compresses, so this lock orders the sealers.
        let _seal = self.journal_seal.lock().unwrap_or_else(PoisonError::into_inner);
        let database_path = self
            .workspace_registry
            .lock()
            .unwrap()
            .session_journal_database_path()
            .context("journal segment sealing requires a persistent session")?;
        let reader = crate::workspace_registry::SessionJournalReader::open(&database_path)?;
        for _ in 0..4 {
            let start = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .begin_journal_segment_seal(through_sequence, origin, idempotency_key)?;
            let plan = match start {
                crate::workspace_registry::JournalSegmentSealStart::Replay(commit) => {
                    return Ok(commit);
                }
                crate::workspace_registry::JournalSegmentSealStart::Prepare(plan) => plan,
            };
            #[cfg(test)]
            if let Some(hook) = self.journal_segment_prepare_hook.lock().unwrap().take() {
                hook();
            }
            let prepared = plan.prepare(&reader)?;
            let commit = self
                .workspace_registry
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .commit_journal_segment_seal(prepared, origin, idempotency_key)?;
            if let Some(commit) = commit {
                if !commit.journal.replayed {
                    self.publish_journal_event();
                }
                return Ok(commit);
            }
        }
        anyhow::bail!("journal segment boundary changed repeatedly during sealing")
    }

    /// One maintenance tick, as the worker runs it; true when it settled
    /// (the worker would then sleep until the journal changes).
    #[cfg(test)]
    pub(crate) fn run_journal_maintenance_tick_for_test(&self) -> bool {
        let mut ledgers = ledger_maintenance::LedgerMaintenance::default();
        self.run_journal_maintenance(&mut ledgers) == TickOutcome::Settled
    }

    #[cfg(test)]
    pub(crate) fn set_screen_created_hook_for_test(
        &self,
        hook: impl FnOnce(SurfaceId) + Send + 'static,
    ) {
        *self.screen_created_hook.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(Box::new(hook));
    }

    #[cfg(test)]
    pub(crate) fn set_journal_segment_prepare_hook_for_test(
        &self,
        hook: impl FnOnce() + Send + 'static,
    ) {
        *self.journal_segment_prepare_hook.lock().unwrap() = Some(Box::new(hook));
    }

    #[cfg(test)]
    pub(crate) fn journal_database_reader_count_for_test(&self) -> u64 {
        self.journal_kernel.database_reader_count()
    }

    #[cfg(test)]
    pub(crate) fn resource_mutation_count_for_test(&self) -> anyhow::Result<u64> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .resource_mutation_count_for_test()
    }

    #[cfg(test)]
    pub(crate) fn resource_agent_projection_count_for_test(&self) -> anyhow::Result<u64> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .resource_agent_projection_count_for_test()
    }

    #[cfg(test)]
    pub(crate) fn corrupt_agent_projection_for_test(&self, terminal_id: &TerminalPublicId) {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .corrupt_agent_projection_for_test(terminal_id);
    }

    #[cfg(test)]
    pub(crate) fn reject_resource_effect_commits_for_test(&self) {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .reject_resource_effect_commits_for_test();
    }
}

#[cfg(test)]
#[path = "journal_maintenance_maintenance_steps_tests.rs"]
mod maintenance_steps_tests;
