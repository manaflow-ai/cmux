//! Reaping of unplaced terminals (`terminal-reap-v1`).
//!
//! Terminals are session-owned: closing a tab/pane/screen/workspace detaches them. The owner
//! ends one unplaced for the reap grace unless `keep` (`set-terminal-keep`, or on create). A
//! placement restored in the grace (restart, relaunch, undo) cancels it. Event-driven, no polling.
//!
//! At most [`MAX_TERMINALS_IN_REAP_GRACE`] detached terminals wait: each holds a PTY (STATUS
//! 7998). Past it the longest-closed ends; attached ones don't count (re-checked under locks).
//!
//! [`ReapSchedule::relaunch_hold`]: while a served frontend is gone, and one grace after it
//! returns, the cap stands down (Restart to Update killed agents, exit 143) and graces pause,
//! restarting on reconnect, up to [`MAX_FRONTEND_AWAY_HOLD`].
//!
//! Cold adoption: a new owner inherits terminals the app kept alive by attaching, long past
//! grace (2026-11-24: 18 of 18 ended 3.5 s after the owner change). Each inherited unplaced one
//! gets one hold, [`COLD_ADOPTION_HOLD`] or one grace after a frontend connects, uncounted by
//! the cap. Its start is durable (`terminal_unplaced_adopted`), renewed only after an attach,
//! placement or keep. Until holds are read, the PTY reclaim ends no closed tab's terminal.
//!
//! The grace spans owner restarts via the stored first-unplaced wall-clock time
//! (`workspace_registry/terminal_unplaced_store.rs`); per-start counting under ~14 s restore-fuzz
//! kills vs a 30 s grace reaped nothing (P0 TERMINAL-HOST LEAK, 2026-10-31). Clock skew can end
//! a closed terminal early, never a placed or `keep` one: the close re-checks both atomically.

use std::sync::mpsc::RecvTimeoutError;
use std::thread::JoinHandle;

use super::*;
use crate::state::kept_tab_store::{KeptTab, LastCommand, kept_title};
pub(crate) use announce::TerminalReaperSlot;
use attached::over_grace_cap;

/// Default reap grace period for a terminal with no placement.
pub const DEFAULT_TERMINAL_REAP_GRACE: Duration = Duration::from_secs(30);

/// Max closed terminals in grace (STATUS 7998); beyond, the longest-closed is reaped now.
pub(crate) const MAX_TERMINALS_IN_REAP_GRACE: usize = 16;
/// Largest accepted reap grace period: one week.
pub const MAX_TERMINAL_REAP_GRACE: Duration = Duration::from_secs(7 * 24 * 60 * 60);

/// How long graces stay held while the frontend is away; then each ends at its own grace.
pub(crate) const MAX_FRONTEND_AWAY_HOLD: Duration = Duration::from_secs(24 * 60 * 60);

/// Cold-adoption wait for reattach with no frontend connected; once per terminal, not per start.
pub(crate) const COLD_ADOPTION_HOLD: Duration = Duration::from_secs(5 * 60);

const TERMINAL_REAP_MUTATION_ORIGIN: &str = "cmux-tui-terminal-reap";
pub(super) const END_TERMINALS_MUTATION_ORIGIN: &str = "cmux-tui-end-terminals";

/// Result of one reap attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReapOutcome {
    /// The terminal was ended.
    Reaped,
    /// A client holds an attach stream on the unplaced terminal.
    Attached,
    /// The terminal gained a placement, was marked `keep`, or is gone.
    Retained,
}

/// Per-terminal reap deadlines, driven by an injected clock.
#[derive(Debug, Default)]
pub(crate) struct ReapSchedule {
    deadlines: HashMap<String, Instant>,
    /// Next-attempt floor per `Retained`/`Reaped` terminal while reapable.
    retry_floors: HashMap<String, Instant>,
    /// Consecutive failed reapable-set scans (retry spacing).
    scan_failures: u32,
    /// No stored unplaced times; skip registry if none unplaced.
    unplaced_rows_empty: bool,
    /// Frontend connected since; `None` if absent (relaunch hold).
    frontend_since: Option<Instant>,
    /// Served frontend gone since; else `None`.
    frontend_gone_since: Option<Instant>,
    /// This owner has read the adoption holds of the terminals it inherited.
    adoption_read: bool,
    /// Adoption-held terminals → hold end.
    adopted: HashMap<String, Instant>,
    /// The adopted terminals whose deadline already carries the hold.
    adoption_applied: HashSet<String>,
    /// A frontend was connected at an earlier pass of this owner.
    adoption_frontend: bool,
    /// Durable adoption times; an attach clears one so the next owner holds anew.
    adoption_rows: HashSet<String>,
    /// Retry after a failed adoption read, not the next topology event.
    adoption_retry: Option<Instant>,
}

impl ReapSchedule {
    /// Failed scan: push due deadlines out by a capped, growing delay; past-due ones made the
    /// reaper hot-loop.
    pub(crate) fn defer_due_after_failed_scan(&mut self, now: Instant) -> Instant {
        let delay = SCAN_RETRY_INITIAL
            .saturating_mul(1_u32 << self.scan_failures.min(10))
            .min(SCAN_RETRY_MAX);
        self.scan_failures = self.scan_failures.saturating_add(1);
        let until = now + delay;
        for deadline in self.deadlines.values_mut() {
            if *deadline <= now {
                *deadline = until;
            }
        }
        until
    }

    /// Sync with reapable terminals and unplaced times (across restarts): new get
    /// `now + grace - unplaced_for`; gone lose their deadline.
    pub(crate) fn observe_unplaced(
        &mut self,
        now: Instant,
        grace: Duration,
        reapable: &HashMap<String, Duration>,
    ) {
        self.scan_failures = 0;
        self.deadlines.retain(|terminal_id, _| reapable.contains_key(terminal_id));
        self.retry_floors.retain(|terminal_id, _| reapable.contains_key(terminal_id));
        for (terminal_id, unplaced_for) in reapable {
            let floor = self.retry_floors.get(terminal_id).copied();
            self.deadlines.entry(terminal_id.clone()).or_insert_with(|| {
                let deadline = deadline_after(now, grace.saturating_sub(*unplaced_for));
                floor.map_or(deadline, |floor| deadline.max(floor))
            });
        }
    }

    /// Cap stands down for a relaunch. `seen`: had a role-main connection; `connected`: has one.
    /// Held while a served frontend is gone (graces paused, up to [`MAX_FRONTEND_AWAY_HOLD`]) and
    /// one `grace` after reconnect. Headless owners keep the cap.
    pub(crate) fn relaunch_hold(
        &mut self,
        now: Instant,
        grace: Duration,
        seen: bool,
        connected: bool,
    ) -> bool {
        if !connected {
            self.frontend_since = None;
            if !seen {
                return false;
            }
            let gone = *self.frontend_gone_since.get_or_insert(now);
            let held = now.saturating_duration_since(gone) < MAX_FRONTEND_AWAY_HOLD;
            if held {
                self.hold_deadlines(deadline_after(now, grace.max(MIN_RETRY)));
            }
            return held;
        }
        if self.frontend_gone_since.take().is_some() {
            // The app is back: its window gets one whole grace to place its tabs again.
            self.hold_deadlines(deadline_after(now, grace.max(MIN_RETRY)));
        }
        let since = *self.frontend_since.get_or_insert(now);
        now.saturating_duration_since(since) < grace
    }

    /// First-pass adoption holds, as age (`adopted_for`).
    pub(crate) fn adopt(&mut self, now: Instant, adopted_for: HashMap<String, Duration>) {
        self.adoption_read = true;
        self.adoption_retry = None;
        self.adoption_rows = adopted_for.keys().cloned().collect();
        self.adopted = adopted_for
            .into_iter()
            .filter(|(_, held_for)| *held_for < COLD_ADOPTION_HOLD)
            .map(|(terminal_id, held_for)| {
                (terminal_id, deadline_after(now, COLD_ADOPTION_HOLD.saturating_sub(held_for)))
            })
            .collect();
    }

    /// Apply adoption holds after [`ReapSchedule::observe_unplaced`]: no frontend, wait to hold
    /// end; once one connects, one `grace` capped at hold end. Late adoptions start from first listing.
    pub(crate) fn hold_adopted(&mut self, now: Instant, grace: Duration, connected: bool) {
        self.adopted.retain(|_, limit| *limit > now);
        self.adoption_applied.retain(|terminal_id| self.adopted.contains_key(terminal_id));
        if self.adopted.is_empty() {
            return;
        }
        let arrived = connected && !self.adoption_frontend;
        self.adoption_frontend |= connected;
        let reattach = deadline_after(now, grace.max(MIN_RETRY));
        for (terminal_id, limit) in &self.adopted {
            let Some(deadline) = self.deadlines.get_mut(terminal_id) else { continue };
            let first = self.adoption_applied.insert(terminal_id.clone());
            if first || arrived {
                *deadline = if self.adoption_frontend { reattach.min(*limit) } else { *limit };
            }
        }
    }

    /// Held now; cap and PTY reclaim skip.
    pub(crate) fn adoption_held(&self, now: Instant) -> HashSet<String> {
        self.adopted
            .iter()
            .filter(|(terminal_id, limit)| {
                **limit > now
                    && self.deadlines.get(*terminal_id).is_none_or(|deadline| *deadline > now)
            })
            .map(|(terminal_id, _)| terminal_id.clone())
            .collect()
    }

    /// [`ReapSchedule::adoption_held`] is complete.
    pub(crate) fn adoption_read(&self) -> bool {
        self.adoption_read
    }

    /// Attached or ended: hold over.
    fn end_adoption(&mut self, terminal_id: &str) {
        self.adopted.remove(terminal_id);
        self.adoption_applied.remove(terminal_id);
        self.adoption_rows.remove(terminal_id);
    }

    /// Push deadlines before `until` to it, not drop, so the reaper never spins.
    fn hold_deadlines(&mut self, until: Instant) {
        for deadline in self.deadlines.values_mut() {
            if *deadline < until {
                *deadline = until;
            }
        }
    }

    /// [`ReapSchedule::observe_unplaced`] for terminals unplaced just now.
    #[cfg(test)]
    pub(crate) fn observe(&mut self, now: Instant, grace: Duration, reapable: &HashSet<String>) {
        let reapable = reapable.iter().map(|id| (id.clone(), Duration::ZERO)).collect();
        self.observe_unplaced(now, grace, &reapable);
    }

    /// Terminals whose deadline is at or before `now`, in a stable order.
    pub(crate) fn due(&self, now: Instant) -> Vec<String> {
        let mut due: Vec<String> = self
            .deadlines
            .iter()
            .filter(|(_, deadline)| **deadline <= now)
            .map(|(terminal_id, _)| terminal_id.clone())
            .collect();
        due.sort_unstable();
        due
    }

    pub(crate) fn postpone(&mut self, terminal_id: &str, until: Instant) {
        if let Some(deadline) = self.deadlines.get_mut(terminal_id) {
            *deadline = until;
        }
    }

    pub(crate) fn forget(&mut self, terminal_id: &str) {
        self.deadlines.remove(terminal_id);
    }

    /// Reap tried at `now`; `None` outcome = failed.
    pub(crate) fn tried(
        &mut self,
        terminal_id: &str,
        outcome: Option<ReapOutcome>,
        now: Instant,
        grace: Duration,
    ) {
        let retry = deadline_after(now, grace.max(MIN_RETRY));
        match outcome {
            // Drop the deadline so re-placement then close gets a fresh grace. Keep the floor: a
            // still-reapable terminal re-adds past-due and the reaper spun (headless owner 150% CPU).
            Some(ReapOutcome::Reaped | ReapOutcome::Retained) => {
                self.forget(terminal_id);
                self.retry_floors.insert(terminal_id.to_string(), retry);
            }
            // Attached: full grace more; detach emits no event.
            Some(ReapOutcome::Attached) | None => self.postpone(terminal_id, retry),
        }
    }

    pub(crate) fn next_deadline(&self) -> Option<Instant> {
        let earliest = self.deadlines.values().min().copied();
        match (earliest, self.adoption_retry) {
            (Some(deadline), Some(retry)) => Some(deadline.min(retry)),
            (deadline, retry) => deadline.or(retry),
        }
    }

    #[cfg(test)]
    pub(crate) fn deadline(&self, terminal_id: &str) -> Option<Instant> {
        self.deadlines.get(terminal_id).copied()
    }
}

fn deadline_after(now: Instant, grace: Duration) -> Instant {
    now.checked_add(grace).unwrap_or_else(|| now + MAX_TERMINAL_REAP_GRACE)
}

/// Validate a reap grace period supplied by a command line or a caller.
pub fn validate_terminal_reap_grace(grace: Duration) -> anyhow::Result<Duration> {
    anyhow::ensure!(
        grace <= MAX_TERMINAL_REAP_GRACE,
        "terminal reap grace must be at most {} seconds",
        MAX_TERMINAL_REAP_GRACE.as_secs()
    );
    Ok(grace)
}

impl Mux {
    /// The grace period an unplaced terminal survives before it is reaped.
    pub fn terminal_reap_grace(&self) -> Duration {
        Duration::from_millis(self.terminal_reap_grace_ms.load(Ordering::Acquire))
    }

    /// 0 reaps at once; pending deadlines unchanged.
    pub fn set_terminal_reap_grace(&self, grace: Duration) -> anyhow::Result<()> {
        let grace = validate_terminal_reap_grace(grace)?;
        let millis = u64::try_from(grace.as_millis()).unwrap_or(u64::MAX);
        self.terminal_reap_grace_ms.store(millis, Ordering::Release);
        self.wake_terminal_reaper();
        Ok(())
    }

    /// Set `keep` by host id; kept lives unplaced until `terminal.close`/`close-terminal`.
    pub fn set_terminal_keep(&self, terminal_id: &str, keep: bool) -> anyhow::Result<()> {
        self.workspace_registry.lock().unwrap().set_terminal_keep(terminal_id, keep)?;
        if !keep {
            self.wake_terminal_reaper();
        }
        Ok(())
    }

    /// Whether one hosted terminal is marked `keep`.
    pub fn terminal_keep(&self, terminal_id: &str) -> anyhow::Result<bool> {
        self.workspace_registry.lock().unwrap().terminal_keep(terminal_id)
    }

    /// Streamed (`terminal attach`); reaper and `if_unplaced` close spare it.
    pub(crate) fn terminal_attached(&self, public_id: &TerminalPublicId) -> bool {
        self.resource_surface_for_terminal(public_id)
            .is_some_and(|runtime| self.clients.attach_observation(&[runtime]).0)
    }

    pub(super) fn wake_terminal_reaper(&self) {
        if let Some(events) = self.terminal_reaper.lock().unwrap().events.as_ref() {
            events.wake();
        }
    }

    /// Host ids: reapable (unplaced, not `keep`) and retained (placed or kept; unplaced times cleared).
    pub(crate) fn reapable_and_retained_terminals(
        &self,
    ) -> anyhow::Result<(HashSet<String>, HashSet<String>)> {
        let (mut unplaced, mut retained) = self.unplaced_and_placed_terminals();
        if unplaced.is_empty() {
            return Ok((unplaced, retained));
        }
        let kept = {
            let mut registry = self.workspace_registry.lock().unwrap();
            if let Err(error) = registry.prune_terminal_keep() {
                self.report_internal_diagnostic(format!("terminal keep prune failed: {error}"));
            }
            if let Err(error) = registry.prune_terminal_resume_commands() {
                self.report_internal_diagnostic(format!("resume command prune failed: {error}"));
            }
            if let Err(error) = registry.prune_program_resume(program_resume::now_ms()) {
                self.report_internal_diagnostic(format!("program resume prune failed: {error}"));
            }
            registry.kept_terminals()?
        };
        unplaced.retain(|terminal_id| {
            let keep = kept.contains(terminal_id);
            if keep {
                retained.insert(terminal_id.clone());
            }
            !keep
        });
        Ok((unplaced, retained))
    }

    /// Unplaced and placed host ids, state lock only (no registry).
    pub(crate) fn unplaced_and_placed_terminals(&self) -> (HashSet<String>, HashSet<String>) {
        let state = self.state.lock().unwrap();
        let placed_runtimes: HashSet<SurfaceId> =
            state.surfaces.values().filter_map(|view| view.terminal_runtime_id()).collect();
        let mut unplaced = HashSet::new();
        let mut placed = HashSet::new();
        for (public_id, runtime) in &state.terminal_catalog {
            let Some(identity) = self.resource_terminal_host_identity(runtime) else {
                continue;
            };
            let content_id = ContentPublicId::Terminal(public_id.clone());
            if runtime.terminal_runtime_id().is_some_and(|id| placed_runtimes.contains(&id))
                || !state.placements_of_content(&content_id).is_empty()
            {
                placed.insert(identity.terminal_id);
            } else {
                unplaced.insert(identity.terminal_id);
            }
        }
        (unplaced, placed)
    }

    /// Reapable terminals' unplaced age by durable time (`terminal_unplaced_store.rs`); no registry
    /// read if none and `unplaced_rows_empty`.
    pub(super) fn reapable_terminals_unplaced_for(
        &self,
        unplaced_rows_empty: &mut bool,
    ) -> anyhow::Result<HashMap<String, Duration>> {
        let (unplaced, retained) = self.reapable_and_retained_terminals()?;
        if unplaced.is_empty() && *unplaced_rows_empty {
            return Ok(HashMap::new());
        }
        let wall_ms = now_ms();
        let synced = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .sync_terminal_unplaced(&unplaced, &retained, wall_ms)?;
        *unplaced_rows_empty = !synced.rows_left;
        Ok(synced
            .since_ms
            .into_iter()
            .map(|(terminal_id, since_ms)| {
                (terminal_id, Duration::from_millis(wall_ms.saturating_sub(since_ms)))
            })
            .collect())
    }

    /// First read of inherited unplaced times: each hold's age (zero if given now). Zero grace
    /// holds nothing.
    fn adopt_inherited_unplaced(
        &self,
        grace: Duration,
    ) -> anyhow::Result<HashMap<String, Duration>> {
        if grace.is_zero() {
            return Ok(HashMap::new());
        }
        let wall_ms = now_ms();
        let adopted = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .adopt_terminal_unplaced(wall_ms)?;
        Ok(adopted
            .into_iter()
            .map(|(terminal_id, adopted_ms)| {
                (terminal_id, Duration::from_millis(wall_ms.saturating_sub(adopted_ms)))
            })
            .collect())
    }

    /// Durably end the hold of each inherited terminal seen attached, even one whose hold already
    /// ran out, so the next owner holds it anew. No read once no adoption times remain.
    fn end_adoption_of_attached(&self, schedule: &mut ReapSchedule) {
        if schedule.adoption_rows.is_empty() {
            return;
        }
        let attached: Vec<String> =
            self.attached_among(schedule.adoption_rows.iter()).into_iter().collect();
        if attached.is_empty() {
            return;
        }
        if let Err(error) = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .release_terminal_adoption(&attached)
        {
            self.report_internal_diagnostic(format!("terminal adoption release failed: {error}"));
            return;
        }
        for terminal_id in &attached {
            schedule.end_adoption(terminal_id);
        }
    }

    /// End one unplaced terminal; placement, `keep` and attach re-checked atomically with the close.
    pub(crate) fn reap_unplaced_terminal(&self, terminal_id: &str) -> anyhow::Result<ReapOutcome> {
        let (runtime_view, public_id) = {
            let state = self.state.lock().unwrap();
            let found = state.terminal_catalog.iter().find(|(_, runtime)| {
                self.resource_terminal_host_identity(runtime)
                    .is_some_and(|identity| identity.terminal_id == terminal_id)
            });
            match found {
                Some((public_id, runtime)) => (Some(runtime.id), Some(public_id.clone())),
                None => (None, None),
            }
        };
        let Some(runtime_view) = runtime_view else { return Ok(ReapOutcome::Retained) };
        if self.clients.attach_observation(&[runtime_view]).0 {
            return Ok(ReapOutcome::Attached);
        }
        // ARCHIVE-1: capture screen and program before close; store only if it commits.
        let archives = public_id
            .as_ref()
            .and_then(|public_id| self.terminal_resource_surface(public_id))
            .map(|runtime| self.capture_terminal_archives(&[runtime]))
            .unwrap_or_default();
        match self.close_terminal_guarded(
            terminal_id,
            None,
            None,
            None,
            &WorkspaceMutation::daemon_local(TERMINAL_REAP_MUTATION_ORIGIN),
            TerminalCloseGuard::UnplacedNotKeptAndDetached,
        ) {
            Ok(result) => {
                if !result.already_closed {
                    self.store_terminal_archives(archives);
                    self.emit(MuxEvent::TerminalReaped {
                        terminal_id: terminal_id.to_string(),
                        terminal: public_id.map(|public_id| public_id.as_str().to_string()),
                        grace_ms: u64::try_from(self.terminal_reap_grace().as_millis())
                            .unwrap_or(u64::MAX),
                    });
                }
                Ok(ReapOutcome::Reaped)
            }
            Err(error) => match error.downcast_ref::<TerminalCloseGuardFailed>().copied() {
                Some(TerminalCloseGuardFailed::Attached) => Ok(ReapOutcome::Attached),
                Some(TerminalCloseGuardFailed::PlacedOrKept) => Ok(ReapOutcome::Retained),
                None => Err(error),
            },
        }
    }

    /// One step: reconcile `schedule`, end due terminals in parallel on the work pool (a burst
    /// takes grace + slowest reap, not the sum). Returns ended host ids.
    pub(crate) fn reap_unplaced_terminals(
        self: &Arc<Self>,
        schedule: &mut ReapSchedule,
        now: Instant,
    ) -> Vec<String> {
        let grace = self.terminal_reap_grace();
        if !schedule.adoption_read {
            // Before the scan stamps new times.
            match self.adopt_inherited_unplaced(grace) {
                Ok(adopted_for) => schedule.adopt(now, adopted_for),
                Err(error) => {
                    self.report_internal_diagnostic(format!(
                        "terminal reap adoption read failed: {error}"
                    ));
                    schedule.adoption_retry = Some(schedule.defer_due_after_failed_scan(now));
                    return Vec::new();
                }
            }
        }
        let over_cap = match self.reapable_terminals_unplaced_for(&mut schedule.unplaced_rows_empty)
        {
            Ok(mut reapable) => {
                schedule.observe_unplaced(now, grace, &reapable);
                let connected = self.clients.main_frontend_connected();
                let relaunching =
                    schedule.relaunch_hold(now, grace, self.clients.frontend_seen(), connected);
                schedule.hold_adopted(now, grace, connected);
                self.end_adoption_of_attached(schedule);
                if relaunching {
                    Vec::new()
                } else {
                    let held = schedule.adoption_held(now);
                    reapable.retain(|terminal_id, _| !held.contains(terminal_id));
                    over_grace_cap(&reapable, &self.attached_reap_candidates(&reapable))
                }
            }
            Err(error) => {
                self.report_internal_diagnostic(format!("terminal reap scan failed: {error}"));
                let _ = schedule.defer_due_after_failed_scan(now);
                return Vec::new();
            }
        };
        let mut due = schedule.due(now);
        for terminal_id in over_cap {
            if !due.contains(&terminal_id) {
                due.push(terminal_id);
            }
        }
        let outcomes: Vec<anyhow::Result<ReapOutcome>> = if due.len() <= 1 {
            due.iter().map(|terminal_id| self.reap_unplaced_terminal(terminal_id)).collect()
        } else {
            let jobs = due
                .iter()
                .map(|terminal_id| {
                    let mux = self.clone();
                    let terminal_id = terminal_id.clone();
                    Box::new(move || mux.reap_unplaced_terminal(&terminal_id))
                        as Box<dyn FnOnce() -> anyhow::Result<ReapOutcome> + Send>
                })
                .collect();
            self.terminal_work
                .run_all(jobs)
                .into_iter()
                .map(|outcome| {
                    outcome.unwrap_or_else(|_| Err(anyhow::anyhow!("reap job panicked")))
                })
                .collect()
        };
        let mut reaped = Vec::new();
        for (terminal_id, outcome) in due.into_iter().zip(outcomes) {
            let outcome = outcome
                .inspect_err(|error| {
                    self.report_internal_diagnostic(format!(
                        "reap of unplaced terminal {terminal_id} failed: {error}"
                    ));
                })
                .ok();
            schedule.tried(&terminal_id, outcome, now, grace);
            if outcome == Some(ReapOutcome::Reaped) {
                schedule.end_adoption(&terminal_id);
                reaped.push(terminal_id);
            }
        }
        reaped
    }

    /// Reap pass, then PTY reclaim after the adoption read (an empty held set let it end
    /// unclassified inherited terminals). Returns reaped ids.
    pub(crate) fn reaper_turn(
        self: &Arc<Self>,
        schedule: &mut ReapSchedule,
        reclaim: &mut pty_reclaim::ReclaimClock,
        now: Instant,
    ) -> Vec<String> {
        let reaped = self.reap_unplaced_terminals(schedule, now);
        if schedule.adoption_read() {
            self.reclaim_ptys_if_low_leaving(reclaim, &schedule.adoption_held(now));
        }
        reaped
    }

    /// End all terminals and placements (`shutdown-daemon` `end_terminals`, tests). Returns ended ids.
    pub fn end_all_terminals(&self) -> anyhow::Result<Vec<String>> {
        self.end_terminals(false)
    }

    /// `shutdown-daemon` `end_terminals` + `keep_layout` (`end-terminals-keep-layout-v1`): end all
    /// terminals, keeping placed tabs, recorded with cwd in `kept_tabs` first. The next owner shows
    /// them dead with `relaunch: {cwd}`; a frontend restarts each on first show (`on_show`), agents
    /// at connect. Others: [`Self::end_all_terminals`].
    pub fn end_all_terminals_keeping_layout(&self) -> anyhow::Result<Vec<String>> {
        self.end_terminals(true)
    }

    fn end_terminals(&self, keep_layout: bool) -> anyhow::Result<Vec<String>> {
        // Skip checkpoints on teardown (nx-scale S4, mux/journal_retention.rs).
        let _teardown = self.begin_terminal_teardown();
        let terminals = self.workspace_registry.lock().unwrap().terminal_snapshot()?.terminals;
        // Record kept tabs before any end so no exit removes one (invariant 3,
        // plans/cmux-next/OWNERSHIP-PRINCIPLES.md). Plain shells start on first show (all at connect
        // took a PTY each, a913); agents at connect to resume.
        let kept = if keep_layout {
            self.record_kept_tabs(&terminals, KeptStart::OnShowUnlessAgent)?
        } else {
            HashSet::new()
        };
        let mut ended = Vec::new();
        let mut failures = Vec::new();
        let mut to_close = Vec::new();
        for terminal in terminals {
            if terminal.lifecycle == TerminalLifecycle::Tombstoned {
                continue;
            }
            if !kept.contains(&terminal.terminal_id) {
                to_close.push(terminal.terminal_id);
                continue;
            }
            match self.end_terminal_keeping_tabs(&terminal) {
                Ok(()) => ended.push(terminal.terminal_id),
                Err(error) => failures.push(format!("{}: {error}", terminal.terminal_id)),
            }
        }
        // One projection and commit for all (O(N), nx-scale 1b); the per-terminal close handles what
        // the batch can't.
        let mutation = WorkspaceMutation::daemon_local(END_TERMINALS_MUTATION_ORIGIN);
        let one_by_one = match self.end_terminals_in_one_commit(&to_close, &mutation) {
            Ok(batch) => {
                ended.extend(batch.ended);
                batch.remaining
            }
            Err(error) => {
                eprintln!("cmux-tui: batched end_terminals failed; ending one by one: {error:#}");
                to_close
            }
        };
        for terminal_id in one_by_one {
            match self.close_terminal_with_mutation(
                &terminal_id,
                None,
                None,
                None,
                &WorkspaceMutation::daemon_local(END_TERMINALS_MUTATION_ORIGIN),
            ) {
                Ok(_) => ended.push(terminal_id),
                Err(error) => failures.push(format!("{terminal_id}: {error}")),
            }
        }
        // Wait so no host outlives this call.
        let drained = self.wait_for_terminal_host_closes(
            TERMINAL_HOST_CLOSE_WAIT,
            Instant::now() + END_TERMINALS_CLOSE_CEILING,
        );
        if !failures.is_empty() && !kept.is_empty() {
            // Handoff cancelled: survivors drop keep-layout records, else their exit keeps tabs.
            let alive = kept.iter().filter(|id| !ended.contains(*id)).cloned().collect::<Vec<_>>();
            if let Err(error) = self.forget_kept_tabs_of(&alive) {
                eprintln!("cmux-tui: could not forget keep-layout records: {error:#}");
            }
        }
        anyhow::ensure!(
            failures.is_empty(),
            "could not end {} terminal(s): {}",
            failures.len(),
            failures.join("; ")
        );
        if !drained {
            eprintln!("cmux-tui: some ended terminal hosts had not exited by the close deadline");
        }
        // A host past its deadline goes to a retry thread that dies with the daemon; prove every
        // host ended first.
        #[cfg(any(unix, windows))]
        if let Some(root) = self.surface_options.lock().unwrap().terminal_host_root.clone() {
            let survivors =
                end_surviving_terminal_hosts(&root, Instant::now() + END_TERMINALS_SURVIVOR_WAIT);
            anyhow::ensure!(
                survivors.is_empty(),
                "terminal host(s) still running after end_terminals: {}",
                survivors.join(", ")
            );
        }
        Ok(ended)
    }
}

impl Mux {
    /// Write `kept_tabs` for each tab of live placed terminals: shell cwd (foreground process,
    /// else OSC 7 or launch dir) and title. Returns their host ids.
    /// `start`: when a frontend restarts each.
    fn record_kept_tabs(
        &self,
        terminals: &[RegistryTerminal],
        start: KeptStart,
    ) -> anyhow::Result<HashSet<String>> {
        // Tab ids and process ids under the locks; directories after.
        let mut placed = Vec::new();
        {
            let registry = self.workspace_registry.lock().unwrap();
            let state = self.lock_state_pinned(&registry).unwrap();
            for terminal in terminals {
                if terminal.lifecycle == TerminalLifecycle::Tombstoned {
                    continue;
                }
                let Some(public_id) = registry.terminal_resource_id(&terminal.terminal_id)? else {
                    continue;
                };
                let tab_ids = Self::terminal_tab_ids(&state, &public_id);
                if tab_ids.is_empty() {
                    continue;
                }
                let runtime = state.terminal_catalog.get(&public_id).cloned();
                let on_show = match start {
                    KeptStart::OnShow => true,
                    // A failed read keeps the old start at connect: an agent is never left unresumed.
                    KeptStart::OnShowUnlessAgent => registry
                        .terminal_relaunch_record(&terminal.terminal_id)
                        .is_ok_and(|record| record.is_none_or(|record| record.agent.is_none())),
                };
                placed.push((terminal.terminal_id.clone(), tab_ids, runtime, on_show));
            }
        }
        let mut rows = Vec::new();
        let mut kept = HashSet::new();
        for (terminal_id, tab_ids, runtime, on_show) in placed {
            let cwd = runtime.as_ref().and_then(|surface| {
                surface
                    .process_id()
                    .and_then(crate::platform::foreground_cwd)
                    .or_else(|| surface.local_cwd())
            });
            // The title the tab shows now; the next owner has no surface to
            // ask once the terminal ended.
            let title = runtime.as_ref().and_then(|surface| kept_title(&surface.title()));
            // The command it runs (a park ends it; the freed shell types it
            // again) or last finished, for the restored marker line; an
            // incognito terminal keeps none.
            let last_command = runtime
                .as_ref()
                .filter(|surface| {
                    surface
                        .terminal_public_id()
                        .is_some_and(|id| !self.output_store.is_private(self, id))
                })
                .and_then(|surface| surface.kept_command())
                .as_ref()
                .and_then(LastCommand::from_finished);
            rows.extend(tab_ids.into_iter().map(|tab_id| KeptTab {
                tab_id,
                cwd: cwd.clone(),
                title: title.clone(),
                on_show,
                last_command: last_command.clone(),
            }));
            kept.insert(terminal_id);
        }
        self.commit_kept_tabs(&rows)?;
        Ok(kept)
    }

    /// `park-tabs` (`tab-park-v1`): ends the shells of the terminals the tabs
    /// at `surfaces` show and keeps their tabs, recorded first, as
    /// [`Self::end_all_terminals_keeping_layout`] does for every terminal.
    /// Tabs that show no live terminal are skipped. Returns the surfaces whose
    /// terminal was parked.
    pub(crate) fn park_terminal_tabs(
        &self,
        surfaces: &[SurfaceId],
    ) -> anyhow::Result<Vec<SurfaceId>> {
        let by_content: Vec<(SurfaceId, TerminalPublicId)> = self.with_state(|state| {
            surfaces
                .iter()
                .filter_map(|surface| match state.resource_indexes.content_ids.get(surface) {
                    Some(ContentPublicId::Terminal(id)) => Some((*surface, id.clone())),
                    _ => None,
                })
                .collect()
        });
        if by_content.is_empty() {
            return Ok(Vec::new());
        }
        let terminals = self.workspace_registry.lock().unwrap().terminal_snapshot()?.terminals;
        let mut chosen = Vec::new();
        let mut parked_surfaces = Vec::new();
        let mut parked_ids = Vec::new();
        {
            let registry = self.workspace_registry.lock().unwrap();
            for terminal in terminals {
                if !matches!(
                    terminal.lifecycle,
                    TerminalLifecycle::Running
                        | TerminalLifecycle::Launching
                        | TerminalLifecycle::Adopting
                ) {
                    continue;
                }
                let Some(public_id) = registry.terminal_resource_id(&terminal.terminal_id)? else {
                    continue;
                };
                let mine: Vec<SurfaceId> = by_content
                    .iter()
                    .filter(|(_, id)| *id == public_id)
                    .map(|(surface, _)| *surface)
                    .collect();
                if mine.is_empty() {
                    continue;
                }
                parked_surfaces.extend(mine);
                parked_ids.push(public_id);
                chosen.push(terminal);
            }
        }
        // Each shell saves its state for its tab's restart (`shell_state`),
        // with no lock held, before its record is written. The freeing
        // policy parks only a shell whose save succeeded
        // (`shell_state_saved`); that save is fresh and not asked again.
        let _ = self.save_shell_states(&parked_ids);
        // Every tab is recorded before any shell is asked to exit, so no exit removes one.
        let kept = self.record_kept_tabs(&chosen, KeptStart::OnShow)?;
        let mut failures = Vec::new();
        for terminal in chosen.iter().filter(|terminal| kept.contains(&terminal.terminal_id)) {
            if let Err(error) = self.end_terminal_keeping_tabs(terminal) {
                failures.push(terminal.terminal_id.clone());
                eprintln!("cmux-tui: could not park terminal {}: {error:#}", terminal.terminal_id);
            }
        }
        if !failures.is_empty() {
            // A terminal that still runs must not keep a record, or its later exit would keep its tab.
            self.forget_kept_tabs_of(&failures)?;
        }
        Ok(parked_surfaces)
    }

    /// Removes the keep-layout records of the tabs of `terminal_ids`.
    fn forget_kept_tabs_of(&self, terminal_ids: &[String]) -> anyhow::Result<()> {
        let tab_ids = {
            let registry = self.workspace_registry.lock().unwrap();
            let state = self.lock_state_pinned(&registry).unwrap();
            let mut tab_ids = Vec::new();
            for terminal_id in terminal_ids {
                if let Some(public_id) = registry.terminal_resource_id(terminal_id)? {
                    tab_ids.extend(Self::terminal_tab_ids(&state, &public_id));
                }
            }
            tab_ids
        };
        self.forget_kept_tabs(&tab_ids)
    }

    /// Public ids of the tabs that show `public_id`.
    fn terminal_tab_ids(state: &State, public_id: &TerminalPublicId) -> Vec<String> {
        state
            .placements_of_content(&ContentPublicId::Terminal(public_id.clone()))
            .iter()
            .filter_map(|slot| state.resource_indexes.tab_ids.get(slot).map(|id| id.to_string()))
            .collect()
    }

    /// Asks the host of a terminal whose tabs the store keeps to exit. The
    /// host's own exit event records the terminal's outcome (a session-host
    /// fact); the store's records keep its tabs.
    fn end_terminal_keeping_tabs(&self, terminal: &RegistryTerminal) -> anyhow::Result<()> {
        let runtime = {
            let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
            let public_id = registry.terminal_resource_id(&terminal.terminal_id)?;
            drop(registry);
            let state = self.state.lock().unwrap();
            public_id.and_then(|public_id| state.terminal_catalog.get(&public_id).cloned())
        };
        match runtime {
            Some(runtime) => self.terminate_terminal_runtime(&runtime),
            None => self.terminate_discovered_terminal_host(
                &terminal.terminal_id,
                terminal.incarnation.as_deref(),
            ),
        }
        Ok(())
    }

    /// Of `ids`, the parked terminals (`output_store/parked_trim.rs`): the workspace store keeps a tab of
    /// each (`kept_tabs`) and no shell of it runs (no catalog surface, as after a daemon restart, or a dead one).
    /// A terminal whose facts cannot be read is not parked.
    pub(crate) fn parked_terminal_ids(
        &self,
        ids: impl IntoIterator<Item = TerminalPublicId>,
    ) -> HashSet<TerminalPublicId> {
        // Registry, then connection, then state (`lock_rank`): the kept-tab
        // read below queries the registry database while state is held.
        let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let state = self.lock_state_pinned(&registry).unwrap_or_else(PoisonError::into_inner);
        let ended: Vec<(Vec<String>, TerminalPublicId)> = ids
            .into_iter()
            .filter(|id| state.terminal_catalog.get(id).is_none_or(|surface| surface.is_dead()))
            .map(|id| (Self::terminal_tab_ids(&state, &id), id))
            .filter(|(tab_ids, _)| !tab_ids.is_empty())
            .collect();
        // One statement reads the kept tabs for each terminal of the session; no ended terminal, no statement.
        let kept = if ended.is_empty() {
            HashSet::new()
        } else {
            let read = registry.kept_tab_ids();
            if let Err(error) = &read {
                eprintln!("cmux-tui: the kept tabs were not read, no parked trim: {error:#}");
            }
            read.unwrap_or_default()
        };
        ended
            .into_iter()
            .filter(|(tab_ids, _)| tab_ids.iter().any(|tab_id| kept.contains(tab_id)))
            .map(|(_, id)| id)
            .collect()
    }

    /// Whether the workspace store keeps any tab of `public_id`
    /// (`kept_tabs`). Callers hold the registry and state locks.
    pub(super) fn terminal_tabs_kept_locked(
        registry: &WorkspaceRegistry,
        state: &State,
        public_id: &TerminalPublicId,
    ) -> anyhow::Result<bool> {
        let tab_ids = Self::terminal_tab_ids(state, public_id);
        if tab_ids.is_empty() {
            return Ok(false);
        }
        registry.any_kept_tab(&tab_ids)
    }
}

/// When a frontend starts a kept tab (`kept_tabs`) again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum KeptStart {
    /// When its workspace is first shown (`relaunch.on_show`): `park-tabs`.
    OnShow,
    /// On first show, except a terminal whose relaunch record names an agent
    /// session: that one restarts when a frontend connects, so the agent
    /// resumes (End Sessions, Keep Layout).
    OnShowUnlessAgent,
}

/// Longest `end_all_terminals` waits for a progressing host-close pool
/// before it kills the survivors; the CLI allows the whole call 120 s.
const END_TERMINALS_CLOSE_CEILING: Duration = Duration::from_secs(60);

/// How long `end_all_terminals` waits for hosts that outlived their close
/// deadline to die after `SIGKILL`.
#[cfg(any(unix, windows))]
const END_TERMINALS_SURVIVOR_WAIT: Duration = Duration::from_secs(5);

/// Forcibly ends every terminal host of this session (the host root is
/// per session) that is still running after the cooperative close, and
/// waits until each is provably dead. Returns the terminal ids of hosts that
/// are still live or unprovable at `deadline`.
///
/// Only a host whose exact incarnation still holds its start-nonce lock is
/// signaled, so a reused PID is never killed. Records are reloaded on every
/// pass, so a host that appeared during the shutdown is ended too.
#[cfg(any(unix, windows))]
fn end_surviving_terminal_hosts(root: &Path, deadline: Instant) -> Vec<String> {
    use crate::terminal_host_runtime::{TerminalHostLiveness, terminal_host_record_liveness};
    let mut signaled = HashSet::new();
    loop {
        let Ok(records) = crate::terminal_host_runtime::load_terminal_host_records(root) else {
            return Vec::new();
        };
        let mut survivors = Vec::new();
        for (path, record) in records {
            match terminal_host_record_liveness(&path, &record) {
                Ok(TerminalHostLiveness::Dead) => {
                    let _ = cleanup_terminal_host_record(&record, &path);
                }
                Ok(TerminalHostLiveness::Live) => {
                    if let Ok(pid) = i32::try_from(record.host_pid)
                        && pid > 0
                        && signaled.insert(record.incarnation.clone())
                    {
                        eprintln!(
                            "cmux-tui: terminal {} host ignored termination; killing it",
                            record.terminal_id
                        );
                        // SAFETY: the live start-nonce lock proves `pid` is
                        // this host incarnation; SIGKILL has no other effect.
                        #[cfg(unix)]
                        unsafe {
                            libc::kill(pid, libc::SIGKILL)
                        };
                        #[cfg(windows)]
                        let _ = crate::terminal_host_runtime::kill_process_group(record.host_pid);
                    }
                    survivors.push(record.terminal_id);
                }
                Ok(TerminalHostLiveness::Indeterminate) | Err(_) => {
                    survivors.push(record.terminal_id);
                }
            }
        }
        if survivors.is_empty() || Instant::now() >= deadline {
            return survivors;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Retry delay for an attached or failed reap when the grace period is zero.
const MIN_RETRY: Duration = Duration::from_secs(1);
/// Retry spacing after a failed reapable-set scan.
const SCAN_RETRY_INITIAL: Duration = Duration::from_secs(1);
const SCAN_RETRY_MAX: Duration = Duration::from_secs(60);

/// Owner-side reaper thread. `stop` wakes and joins it; dropping the handle
/// wakes it without joining.
pub struct TerminalReaper {
    stop: Arc<AtomicBool>,
    /// The receiver the thread currently waits on; it changes when an
    /// overflowed subscription is replaced.
    events: Arc<Mutex<MuxEventReceiver>>,
    thread: Option<JoinHandle<()>>,
}

impl TerminalReaper {
    pub fn stop(mut self) {
        self.signal_stop();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }

    fn signal_stop(&self) {
        self.stop.store(true, Ordering::Release);
        self.events.lock().unwrap().close();
    }
}

impl Drop for TerminalReaper {
    fn drop(&mut self) {
        self.signal_stop();
    }
}

/// Start the unplaced-terminal reaper for an owner with the mux's current
/// grace period. It runs until stopped or the mux is gone.
pub fn start_terminal_reaper(mux: &Arc<Mux>) -> std::io::Result<TerminalReaper> {
    let stop = Arc::new(AtomicBool::new(false));
    let events = Arc::new(Mutex::new(mux.subscribe_terminal_reaper()));
    let weak = Arc::downgrade(mux);
    let thread_stop = stop.clone();
    let shared_events = events.clone();
    let mut thread_events = events.lock().unwrap().clone();
    let thread = std::thread::Builder::new().name("mux-terminal-reap".into()).spawn(move || {
        let mut schedule = ReapSchedule::default();
        let mut reclaim = pty_reclaim::ReclaimClock::default();
        loop {
            if thread_stop.load(Ordering::Acquire) {
                break;
            }
            let Some(mux) = weak.upgrade() else { break };
            let now = Instant::now();
            mux.reaper_turn(&mut schedule, &mut reclaim, now);
            // Never hold the mux across the wait: the thread must not keep
            // the mux alive after its other owners are gone.
            drop(mux);
            let wait =
                schedule.next_deadline().map(|at| at.saturating_duration_since(Instant::now()));
            let event = match wait {
                Some(wait) => thread_events.recv_timeout(wait),
                None => thread_events.recv().map_err(|_| RecvTimeoutError::Disconnected),
            };
            match event {
                Ok(_) | Err(RecvTimeoutError::Timeout) => {
                    // Coalesce a burst of topology events into one scan. A
                    // disconnect surfaces at the next wait.
                    while thread_events.try_recv().is_ok() {}
                }
                Err(RecvTimeoutError::Disconnected) => {
                    if thread_stop.load(Ordering::Acquire) {
                        break;
                    }
                    // The mailbox overflowed: resubscribe, then rescan. The
                    // loop checks `stop` again before it next waits.
                    let Some(mux) = weak.upgrade() else { break };
                    thread_events = mux.subscribe_terminal_reaper();
                    *shared_events.lock().unwrap() = thread_events.clone();
                }
            }
        }
        // Stopped: `identify` no longer advertises a running reaper.
        if let Some(mux) = weak.upgrade() {
            mux.end_terminal_reaper();
        }
    });
    let thread = match thread {
        Ok(thread) => thread,
        Err(error) => {
            mux.end_terminal_reaper();
            return Err(error);
        }
    };
    Ok(TerminalReaper { stop, events, thread: Some(thread) })
}

impl Mux {
    /// Whether this owner's unplaced-terminal reaper runs
    /// (`terminal-reaper-active-v1`).
    pub fn terminal_reaper_running(&self) -> bool {
        self.terminal_reaper.lock().unwrap_or_else(PoisonError::into_inner).events.is_some()
    }

    /// Subscribe the reaper to the events that can change the reapable set,
    /// and keep a handle so keep and grace changes can wake it.
    fn subscribe_terminal_reaper(&self) -> MuxEventReceiver {
        let events = self.subscribers.subscribe_terminal_topology();
        self.terminal_reaper.lock().unwrap().events = Some(events.clone());
        events
    }
}

mod announce;
mod attached;
#[cfg(test)]
mod tests;
