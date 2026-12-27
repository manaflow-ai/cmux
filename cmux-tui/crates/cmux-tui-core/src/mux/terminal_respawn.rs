//! Respawn of a placed terminal whose shell was lost with its host
//! (cx-6so.49 L2).
//!
//! When a host loss (never a process end, a close, End Sessions, a session
//! shutdown or this daemon's own shutdown) ends a terminal that still has a
//! tab, the owner starts a new shell for the same terminal id, so tabs,
//! splits, pins and agent references keep pointing at it. The live host
//! death path, startup reconciliation and the adoption loop all commit that
//! loss through `persist_terminal_exit`, which decides the respawn in its
//! commit's critical section ([`Mux::plan_terminal_respawn_locked`]) and
//! starts it with no lock held ([`Mux::start_terminal_respawn`]); the owner
//! start sweep uses [`Mux::schedule_terminal_respawn`].
//!
//! The decision runs synchronously: it checks the cause and asks the
//! supervisor (`terminal_respawn/supervisor.rs`) for the attempt's backoff
//! delay, takes the dead runtime out of the tabs (they stay, surfaceless)
//! and marks the terminal [`PendingTerminal::Respawning`], so no tree push
//! shows the tab dead. A worker waits out the delay, then reopens the
//! registry row (`terminal_respawn_store`), launches a host through the
//! normal launch path with the previous screen as its seed and one dim
//! marker line, and commits the new incarnation. A launch failure records
//! the loss again as `restart_failed` and is tried again a bounded number of
//! times (`terminal_respawn/retry.rs`); the tabs stay respawning meanwhile.
//! A terminal whose launch tries all failed stays `restart_failed`; one that
//! used up its attempts ends as `restart_exhausted`. Neither respawns again,
//! and the tab shows that typed end instead of a generic host loss. A launch
//! that found no free PTY (more terminals than `kern.tty.ptmx_max` after a
//! reboot) is not tried again: it also parks the tabs (`relaunch.on_show`),
//! so the app starts the shell when its workspace is shown. A failed launch
//! leaves the row with no incarnation; the next try and the manual restart
//! take such a row too.
//!
//! The launch and seed (`terminal_respawn/launch.rs`) and the pre-fill
//! (`terminal_respawn/prefill.rs`): an agent session's resume runs at the
//! shell's own empty prompt ("Resume Agents After Restart", on by default),
//! through the launcher and with the flags it was started with (`sr2 claude
//! --resume <id> ...`); a resume command a person set is typed without
//! Return; a command never runs again, and the marker line names it. The manual
//! restart of a tab this path leaves dead (`terminal_respawn/manual.rs`,
//! `restart-tab`) runs the same worker, in the same gate: a frontend restarts
//! every kept tab of a restored session at its connect, and those launches
//! take turns too.

#[cfg(any(unix, windows))]
pub(super) mod launch;
pub(crate) mod lazy;
pub(crate) mod manual;
#[cfg(any(unix, windows))]
mod prefill;
#[cfg(any(unix, windows))]
mod retry;
pub(crate) mod shown;
mod supervisor;
#[cfg(any(unix, windows))]
mod worker;

use std::time::{Duration, Instant};

use super::*;
#[cfg(any(unix, windows))]
use crate::state::kept_tab_store::KeptTab;
#[cfg(any(unix, windows))]
use crate::terminal_host_protocol::TerminalExit;
#[cfg(any(unix, windows))]
use crate::terminal_loss_log::Prefilled;

pub(crate) use supervisor::RespawnGuard;

/// Disables respawn for a daemon (tests that exercise dead tabs).
const DISABLE_ENV: &str = "CMUX_TUI_TEST_DISABLE_RESPAWN";
/// Holds a scheduled respawn this long before it starts (tests of a close
/// that races the respawn).
const DELAY_ENV: &str = "CMUX_TUI_TEST_RESPAWN_DELAY_MS";
/// Test override of the respawn gate's slots (default: available
/// parallelism).
const SLOTS_ENV: &str = "CMUX_TUI_TEST_RESPAWN_SLOTS";
/// Fails this many respawn launches after the row reopened, as a launch that
/// found no free PTY does (tests of a tab left `restart_failed`).
const LAUNCH_FAILURES_ENV: &str = "CMUX_TUI_TEST_RESPAWN_LAUNCH_FAILURES";
/// Debug builds: fails this many respawn launches after the row reopened
/// with a launch error that is not a full PTY table, as a PTY master open
/// that the kernel refused for a moment does (tests of a failed launch that
/// can pass on the next try). Release builds ignore it.
#[cfg(debug_assertions)]
const LAUNCH_ERRORS_ENV: &str = "CMUX_TUI_TEST_RESPAWN_LAUNCH_ERRORS";

/// The respawn gate: first respawn attempts take turns in the order they
/// were scheduled, at most one per CPU at once. A terminal the person sees
/// or asked for does not wait for that line (`terminal_respawn/worker.rs`).
/// A respawn replays its seed (the previous screen, up to several MB) in
/// the daemon's mirror and in its new host; after a kill of everything all
/// of them used to start at once and the visible terminals waited behind
/// the hidden ones for the CPU (STATUS 5931).
pub(in crate::mux) fn respawn_gate() -> startup_adoption_gate::StartupAdoptionGate {
    let slots = std::env::var(SLOTS_ENV)
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or_else(|| std::thread::available_parallelism().map_or(4, usize::from));
    startup_adoption_gate::StartupAdoptionGate::with_slots(slots)
}

/// Host-loss reasons (`TerminalEnd::wire_json` `reason`) that respawn.
const RESPAWN_REASONS: &[&str] = &[
    "dead_before_adoption",
    "died_during_adoption",
    "died_without_exit_status",
    "missing_record",
    "incarnation_mismatch",
    // A signal or an exit status that ended the shell while the owner shut
    // down (logout, a restart, a daemon stop): the next owner's start sweep
    // respawns it.
    "session_shutdown",
    // A host that ended its shell because no owner served it for the orphan
    // grace, or a SIGTERM reached it while orphaned (cx-3ryj): a host that
    // died without a daemon, so the next owner respawns it.
    "owner_gone",
    // A host this owner could not adopt (an earlier build's, after an
    // update) that died without recording its shell's end (#21088). A host
    // whose shell ended by itself leaves an exit record and stays ended.
    "unadoptable_host_ended",
];

/// The owner's respawn state.
#[derive(Debug)]
pub(crate) struct TerminalRespawns {
    disabled: bool,
    delay: Option<Duration>,
    guard: Mutex<RespawnGuard>,
    /// Wakes respawn workers that wait out a backoff delay when the owner
    /// shuts down ([`TerminalRespawns::wake_all`]).
    wake: (Mutex<()>, Condvar),
    /// Full argv of command terminals this daemon process launched. A later
    /// daemon reads the relaunch record's argv instead, which leaves out
    /// credential-like arguments. Entries go when their terminal is closed;
    /// [`ARGV_LIMIT`] bounds the rest.
    argv: Mutex<ArgvMemory>,
    /// VT replay a new terminal's host applies before its shell's first
    /// byte, by the reserved terminal id of a creation that has not launched
    /// yet (Reopen Closed of an archived terminal, ARCHIVE-1). The launch
    /// takes it; the creator removes it when the creation fails.
    seeds: Mutex<HashMap<String, Vec<u8>>>,
    /// What the tabs of the terminals being started again list (`shown.rs`).
    shown: shown::RespawnShown,
    /// Respawn launches still to fail on purpose ([`LAUNCH_FAILURES_ENV`]).
    injected_launch_failures: AtomicU64,
    /// Respawn launches still to fail on purpose with a launch error
    /// (`CMUX_TUI_TEST_RESPAWN_LAUNCH_ERRORS`, debug builds).
    injected_launch_errors: AtomicU64,
    /// Lazy start (`terminal_respawn/lazy.rs`, `CMUX_TUI_LAZY_START`, on
    /// by default, `0` turns it off): a lost plain shell of a workspace
    /// nobody shows is parked, not respawned, and starts on its first need.
    lazy_start: AtomicBool,
    /// Never-started lazy tabs by host terminal id (`lazy.rs`): their
    /// placeholder runtime is placed, and their park is pending or done.
    lazy_created: Mutex<HashMap<String, lazy::LazyCreated>>,
    /// One park of a never-started tab at a time (`lazy.rs`).
    lazy_finish: Mutex<()>,
}

/// At most this many command argvs are kept; the oldest goes first.
pub(crate) const ARGV_LIMIT: usize = 512;

#[derive(Debug, Default)]
struct ArgvMemory {
    by_terminal: HashMap<String, Vec<String>>,
    order: VecDeque<String>,
}

impl ArgvMemory {
    fn insert(&mut self, terminal_id: &str, argv: &[String]) {
        if self.by_terminal.insert(terminal_id.to_string(), argv.to_vec()).is_none() {
            self.order.push_back(terminal_id.to_string());
        }
        while self.order.len() > ARGV_LIMIT {
            if let Some(oldest) = self.order.pop_front() {
                self.by_terminal.remove(&oldest);
            }
        }
    }

    fn remove(&mut self, terminal_id: &str) {
        if self.by_terminal.remove(terminal_id).is_some() {
            self.order.retain(|id| id != terminal_id);
        }
    }
}

/// The launch errors a test asked for (`CMUX_TUI_TEST_RESPAWN_LAUNCH_ERRORS`);
/// 0 in release builds.
fn injected_launch_errors() -> u64 {
    #[cfg(debug_assertions)]
    if let Some(count) = std::env::var(LAUNCH_ERRORS_ENV).ok().and_then(|value| value.parse().ok())
    {
        return count;
    }
    0
}

impl TerminalRespawns {
    pub(crate) fn from_env() -> Self {
        Self {
            // Unit tests of this crate model a host loss as a dead tab
            // (invariant 3); the respawn is covered by the daemon's
            // integration tests (`tests/terminal_host_recovery/terminal_respawn.rs`).
            disabled: cfg!(test) || std::env::var(DISABLE_ENV).is_ok_and(|value| value == "1"),
            delay: std::env::var(DELAY_ENV)
                .ok()
                .and_then(|value| value.parse().ok())
                .map(Duration::from_millis),
            guard: Mutex::new(RespawnGuard::from_env()),
            wake: (Mutex::new(()), Condvar::new()),
            argv: Mutex::default(),
            seeds: Mutex::default(),
            shown: shown::RespawnShown::default(),
            injected_launch_failures: AtomicU64::new(
                std::env::var(LAUNCH_FAILURES_ENV)
                    .ok()
                    .and_then(|value| value.parse().ok())
                    .unwrap_or(0),
            ),
            injected_launch_errors: AtomicU64::new(injected_launch_errors()),
            lazy_start: AtomicBool::new(lazy::lazy_start_from_env()),
            lazy_created: Mutex::default(),
            lazy_finish: Mutex::new(()),
        }
    }

    /// Whether this launch fails on purpose ([`LAUNCH_FAILURES_ENV`]).
    fn take_injected_launch_failure(&self) -> bool {
        self.injected_launch_failures
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |left| left.checked_sub(1))
            .is_ok()
    }

    /// Whether this launch fails on purpose with a launch error
    /// (`CMUX_TUI_TEST_RESPAWN_LAUNCH_ERRORS`, debug builds).
    fn take_injected_launch_error(&self) -> bool {
        self.injected_launch_errors
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |left| left.checked_sub(1))
            .is_ok()
    }

    /// Give the launch of reserved terminal `terminal_id` the seed `seed`.
    pub(crate) fn stash_seed(&self, terminal_id: &str, seed: Vec<u8>) {
        self.seeds.lock().unwrap_or_else(PoisonError::into_inner).insert(terminal_id.into(), seed);
    }

    /// The seed of reserved terminal `terminal_id`, once.
    pub(crate) fn take_seed(&self, terminal_id: &str) -> Option<Vec<u8>> {
        self.seeds.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id)
    }

    /// Remember the argv of command terminal `terminal_id`.
    pub(crate) fn remember_argv(&self, terminal_id: &str, argv: &[String]) {
        self.argv.lock().unwrap_or_else(PoisonError::into_inner).insert(terminal_id, argv);
    }

    /// Forget the argv and the respawn attempts of a closed terminal.
    pub(crate) fn forget_argv(&self, terminal_id: &str) {
        self.argv.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id);
        self.guard.lock().unwrap_or_else(PoisonError::into_inner).forget(terminal_id);
        self.lazy_created.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id);
    }

    pub(crate) fn argv(&self, terminal_id: &str) -> Option<Vec<String>> {
        self.argv
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .by_terminal
            .get(terminal_id)
            .cloned()
    }
}

/// What the respawn decision found for a committed host loss.
#[cfg(any(unix, windows))]
pub(super) enum RespawnDecision {
    /// Respawn after the plan's delay.
    Planned(Box<RespawnPlan>),
    /// The terminal used every attempt of the window.
    Exhausted(TerminalPublicId),
    /// Lazy start: a plain shell of a workspace nobody shows. Its tabs are
    /// parked (`relaunch.on_show`) and it starts on its first need
    /// (`terminal_respawn/lazy.rs`).
    Park(TerminalPublicId),
}

/// What is left for a respawn worker when its try ends, to do with its turn
/// in the respawn gate given back.
#[cfg(any(unix, windows))]
enum AfterTurn {
    Nothing,
    /// The terminal runs: type this on its new prompt. The wait for that
    /// prompt must hold no turn.
    Prefill(Arc<Surface>, prefill::Prefill),
    /// The launch failed: start this next try (`retry.rs`).
    Again(Box<RespawnPlan>),
}

/// One respawn, decided by [`Mux::plan_terminal_respawn_locked`].
#[cfg(any(unix, windows))]
pub(super) struct RespawnPlan {
    pub(super) terminal_id: String,
    pub(super) public_id: TerminalPublicId,
    /// The incarnation this attempt replaces. None only for a user restart
    /// of a terminal whose earlier respawn launch failed after its row
    /// reopened (`restart_failed`): that row has no incarnation left.
    pub(super) old_incarnation: Option<String>,
    /// The `host_lost` reason.
    pub(super) cause: String,
    /// The first placement: the new runtime's slot and tab identity.
    pub(super) slot: SurfaceId,
    pub(super) identity: TabResourceIdentity,
    /// The dead runtime taken out of the tabs, for its geometry and budget.
    pub(super) old_runtime: Option<Arc<Surface>>,
    /// The supervisor's backoff before this attempt starts.
    pub(super) delay: Duration,
    /// The committed host-loss receipt this attempt answers.
    pub(super) recorded: TerminalExit,
    /// An explicit user restart (`restart-tab`, `manual.rs`): any end of
    /// the incarnation reopens, not only a host loss.
    pub(super) user_restart: bool,
    /// A `restart-tab` that is not the restore of a session (`manual.rs`,
    /// `Mux::restart_dead_tab`): the person asked for this terminal, so it
    /// does not wait for the respawn gate's line, in a hidden workspace too.
    pub(super) asked: bool,
    /// The keep-layout rows (`kept_tabs`, `tab-restart-kept-layout-v1`) of
    /// the terminal's tabs when a user restart reopens a kept tab, the
    /// restarted tab's first: the new shell starts in its directory, and once
    /// the new runtime is in the tabs the worker forgets the rows, so the tabs
    /// are ordinary terminal tabs again. Empty for every automatic respawn
    /// (kept tabs never respawn by themselves).
    pub(super) kept: Vec<KeptTab>,
    /// The incarnation whose last screen seeds the new shell:
    /// `old_incarnation`, or, for the next try after a failed launch reopened
    /// the row, the incarnation that first try replaced.
    pub(super) screen_incarnation: Option<String>,
    /// The launches of this restart that failed so far
    /// (`terminal_respawn/retry.rs`). After one, the row may have no
    /// incarnation left, and any end of it reopens.
    pub(super) failed_launches: u32,
}

impl Mux {
    /// After a committed host loss of `terminal_id`: when the terminal is
    /// placed and the loss qualifies, take its dead runtime out of the tabs,
    /// mark it respawning and start the respawn worker. Never fails the exit
    /// commit; a refused respawn leaves the tab dead.
    #[cfg(any(unix, windows))]
    pub(super) fn schedule_terminal_respawn(
        &self,
        terminal_id: &str,
        incarnation: Option<&str>,
        end: &TerminalEnd,
    ) {
        if let Some(decision) = self.plan_terminal_respawn(terminal_id, incarnation, end) {
            self.start_terminal_respawn(terminal_id, end, decision);
        }
    }

    /// Act on a decision made under the registry and state locks: start the
    /// respawn worker, or end a terminal that used up its attempts. Runs
    /// with no lock held.
    #[cfg(any(unix, windows))]
    pub(super) fn start_terminal_respawn(
        &self,
        terminal_id: &str,
        end: &TerminalEnd,
        decision: RespawnDecision,
    ) {
        let plan = match decision {
            RespawnDecision::Planned(plan) => *plan,
            RespawnDecision::Exhausted(public_id) => {
                self.end_terminal_respawn_exhausted(terminal_id, end, &public_id);
                return;
            }
            RespawnDecision::Park(public_id) => {
                self.park_lazy_restored_terminal(&public_id);
                return;
            }
        };
        match self.exit_settles.owner() {
            Some(mux) => Self::spawn_respawn_worker(mux, plan),
            None => self.abandon_terminal_respawn(terminal_id),
        }
    }

    /// Whether the tab `slot` (a respawn's first placement) is in the
    /// workspace the person sees. Takes the state lock: never call it under
    /// the respawn gate's lock.
    #[cfg(any(unix, windows))]
    fn respawn_slot_shown(&self, slot: SurfaceId) -> bool {
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        state
            .pane_of(slot)
            .and_then(|pane| state.screen_of(pane))
            .is_some_and(|(workspace, _)| workspace == state.active_workspace)
    }

    #[cfg(any(unix, windows))]
    fn respawn_enabled(&self) -> bool {
        !self.terminal_respawns.disabled
            && !self.shutting_down.load(Ordering::Acquire)
            && !self.session_shutdown.began()
            && self.terminal_host_root().is_some()
    }

    /// The checks that need no lock: a host loss with a respawnable reason,
    /// an incarnation, and an owner that respawns. `(cause, incarnation)`.
    ///
    /// A start finds a row with no incarnation and no record when the owner
    /// before it stopped between the reopen of the row and its launch (an app
    /// that replaces its daemon right after a reboot): that launch is tried
    /// again. It used to leave the tab dead for good, its shell and agent lost.
    #[cfg(any(unix, windows))]
    pub(super) fn respawn_candidate(
        &self,
        incarnation: Option<&str>,
        end: &TerminalEnd,
    ) -> Option<(String, Option<String>)> {
        let TerminalEnd::HostLost(_) = end else { return None };
        let cause = end.wire_json()["reason"].as_str()?.to_string();
        if !RESPAWN_REASONS.contains(&cause.as_str()) || !self.respawn_enabled() {
            return None;
        }
        if incarnation.is_none() && cause != "missing_record" {
            return None;
        }
        Some((cause, incarnation.map(str::to_string)))
    }

    #[cfg(any(unix, windows))]
    fn plan_terminal_respawn(
        &self,
        terminal_id: &str,
        incarnation: Option<&str>,
        end: &TerminalEnd,
    ) -> Option<RespawnDecision> {
        let (cause, old_incarnation) = self.respawn_candidate(incarnation, end)?;
        let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let mut state = self.lock_state_pinned(&registry).unwrap_or_else(PoisonError::into_inner);
        self.plan_terminal_respawn_locked(
            &registry,
            &mut state,
            terminal_id,
            (cause, old_incarnation),
            end,
        )
    }

    /// Decide a respawn under the registry and state locks. The exit commit
    /// calls it in its own critical section, so no tree read ever sees the
    /// dead runtime of a terminal that respawns: the tabs read adopting from
    /// the commit on.
    #[cfg(any(unix, windows))]
    pub(super) fn plan_terminal_respawn_locked(
        &self,
        registry: &WorkspaceRegistry,
        state: &mut State,
        terminal_id: &str,
        (cause, old_incarnation): (String, Option<String>),
        end: &TerminalEnd,
    ) -> Option<RespawnDecision> {
        // Act only on the loss this caller saw. A stale caller (the start
        // sweep, an adoption thread) must not touch a terminal that another
        // respawn already reopened or that ended in another way meanwhile.
        let record = registry.terminal_record(terminal_id).ok()??;
        if record.lifecycle != TerminalLifecycle::Exited
            || record.incarnation != old_incarnation
            || TerminalEnd::from_receipt(record.exit.as_ref()).exit() != end.exit()
        {
            return None;
        }
        let public_id = registry.terminal_resource_id(terminal_id).ok()??;
        // Kept-layout tabs (`end_terminals` + `keep_layout`, `kept_tabs`)
        // stay dead on purpose: a frontend starts their new shell.
        if Self::terminal_tabs_kept_locked(registry, state, &public_id).unwrap_or(true) {
            return None;
        }
        let content = ContentPublicId::Terminal(public_id.clone());
        let placements = state.placements_of_content(&content).to_vec();
        let slot = *placements.first()?;
        let tab_id = state.resource_indexes.tab_ids.get(&slot)?.clone();
        let mut pending = self.pending_terminals.lock().unwrap_or_else(PoisonError::into_inner);
        if pending
            .values()
            .any(|(id, marker)| id == terminal_id && *marker == PendingTerminal::Respawning)
        {
            return None;
        }
        // Lazy start: a plain shell nobody shows waits for its first need.
        if self.lazy_restore_parks(registry, state, terminal_id, slot) {
            return Some(RespawnDecision::Park(public_id));
        }
        let admitted = self
            .terminal_respawns
            .guard
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .admit(terminal_id, Instant::now());
        let Some(delay) = admitted else {
            return Some(RespawnDecision::Exhausted(public_id));
        };
        pending.insert(
            public_id.as_str().to_string(),
            (terminal_id.to_string(), PendingTerminal::Respawning),
        );
        drop(pending);
        // The tabs stay; only the dead runtime leaves them, so they read as
        // respawning, not dead, until the new runtime takes its place.
        let old_runtime = state.remove_catalog_terminal(&public_id);
        let title = old_runtime.as_ref().map(|runtime| runtime.title()).filter(|t| !t.is_empty());
        self.note_pending_shown_in(registry, public_id.as_str(), terminal_id, title);
        for placement in &placements {
            state.surfaces.remove(placement);
        }
        Some(RespawnDecision::Planned(Box::new(RespawnPlan {
            terminal_id: terminal_id.to_string(),
            public_id,
            // The launch that was cut off counts as a failed one: its row has
            // no incarnation left to match.
            failed_launches: u32::from(old_incarnation.is_none()),
            screen_incarnation: old_incarnation.clone(),
            old_incarnation,
            cause,
            slot,
            identity: TabResourceIdentity::new(tab_id, content),
            old_runtime,
            delay,
            recorded: end.exit().clone(),
            user_restart: false,
            asked: false,
            kept: Vec::new(),
        })))
    }

    /// One respawn try, inside the worker's turn in the respawn gate. A
    /// refused respawn shows the terminal ended. A failed launch is tried
    /// again by the rule of `retry.rs` (the tab stays restarting meanwhile);
    /// when that rule gives no further try, the tab shows the terminal ended,
    /// with the cause. Returns what is left for the worker once its turn is
    /// given back: the pre-fill of the new prompt, or the next try.
    #[cfg(any(unix, windows))]
    fn run_terminal_respawn(self: &Arc<Self>, plan: RespawnPlan) -> AfterTurn {
        let terminal_id = plan.terminal_id.clone();
        let public_id = plan.public_id.clone();
        let (old_incarnation, cause) = (plan.old_incarnation.clone(), plan.cause.clone());
        let recorded = plan.recorded.clone();
        let user_restart = plan.user_restart;
        // A tab parked to start on show stays parked when this start fails.
        let parked = plan.kept.iter().any(|kept| kept.on_show);
        let again = plan.after_failed_launch();
        let outcome = self.respawn_terminal(plan);
        // The respawning mark of a failed launch stays until the retry rule
        // decided: a tab that gets a next try never reads dead in between.
        let clear_mark = || {
            self.pending_terminals.lock().unwrap_or_else(PoisonError::into_inner).retain(
                |_, (id, pending)| id != &terminal_id || *pending != PendingTerminal::Respawning,
            );
        };
        if outcome.is_ok() {
            clear_mark();
        }
        match outcome {
            Ok(Some((surface, prefill))) => {
                self.forget_terminal_end(public_id.as_str());
                self.emit(MuxEvent::TreeChanged);
                let new_incarnation =
                    surface.terminal_host_identity().map(|identity| identity.incarnation);
                let prefilled = prefill.as_ref().map_or(Prefilled::None, |prefill| prefill.kind);
                if let Some(root) = self.terminal_host_root() {
                    crate::terminal_loss_log::record_terminal_respawned(
                        &root,
                        &terminal_id,
                        (
                            old_incarnation.as_deref().unwrap_or_default(),
                            new_incarnation.as_deref().unwrap_or_default(),
                        ),
                        &cause,
                        prefilled,
                    );
                }
                prefill.map_or(AfterTurn::Nothing, |prefill| AfterTurn::Prefill(surface, prefill))
            }
            Ok(None) => {
                self.forget_pending_shown(public_id.as_str());
                self.record_terminal_end(&terminal_id);
                self.emit(MuxEvent::TreeChanged);
                AfterTurn::Nothing
            }
            Err(error) => {
                eprintln!("cmux-tui: terminal {terminal_id} was not respawned: {error:#}");
                // No free PTY (a respawn of every terminal after a reboot or a
                // kill of everything, more than `kern.tty.ptmx_max`): park the
                // tabs, recorded before the end commit, as PTY reclaim parks
                // idle shells, so the app starts each one when its workspace
                // is shown instead of leaving it dead. The end names that
                // cause, so a client can say what the person can do.
                let no_pty = pty_reclaim::is_pty_exhaustion(&error);
                let lost = TerminalEnd::host_lost(crate::terminal_end::respawn_failed_detail(
                    &error, no_pty,
                ));
                let mut parked = parked;
                if no_pty {
                    self.note_pty_exhausted();
                    if !user_restart {
                        self.park_tabs_without_pty(&public_id);
                        parked = true;
                    }
                }
                // A failure before the row reopened leaves the respawnable
                // receipt: rewrite it, so no later owner retries forever. A
                // reopened (launching) row takes a normal exit commit. A
                // launch that gets a next try commits the same end first: an
                // owner that stops during the wait leaves the terminal ended
                // with this cause, never launching.
                self.rewrite_lost_receipt(&terminal_id, &recorded, lost.exit());
                if let Err(error) = self.persist_terminal_exit(&terminal_id, None, &lost) {
                    eprintln!("cmux-tui: could not record terminal {terminal_id} end: {error:#}");
                }
                // A full PTY table does not pass on a next try: the tab is
                // parked or shows its end, as before.
                if !no_pty && let Some(again) = self.plan_launch_retry(again) {
                    eprintln!(
                        "cmux-tui: terminal {terminal_id} launches again in {:?} (try {})",
                        again.delay,
                        again.failed_launches + 1
                    );
                    return AfterTurn::Again(Box::new(again));
                }
                clear_mark();
                // A tab that stays parked lists what it listed parked: its title and
                // directory (`shown.rs`). Forgotten here, the folder line of a parked
                // shell whose start found no free PTY went from "~" to nothing until
                // the next daemon start (2 of 256 per run, pair 2026-12-16).
                if !parked {
                    self.forget_pending_shown(public_id.as_str());
                }
                self.record_terminal_end(&terminal_id);
                self.emit(MuxEvent::TreeChanged);
                AfterTurn::Nothing
            }
        }
    }

    /// Keep the tabs of `public_id`, whose respawn found no free PTY, as
    /// parked (`relaunch: {on_show}`): the app starts the shell on the
    /// workspace's next show, in the launch record's directory.
    #[cfg(any(unix, windows))]
    fn park_tabs_without_pty(&self, public_id: &TerminalPublicId) {
        let content = ContentPublicId::Terminal(public_id.clone());
        let tabs = self.with_state(|state| {
            state
                .placements_of_content(&content)
                .iter()
                .filter_map(|slot| state.resource_indexes.tab_ids.get(slot))
                .map(|tab_id| KeptTab {
                    tab_id: tab_id.to_string(),
                    cwd: None,
                    title: None,
                    on_show: true,
                    last_command: None,
                })
                .collect::<Vec<_>>()
        });
        if let Err(error) = self.commit_kept_tabs(&tabs) {
            eprintln!("cmux-tui: could not park terminal {public_id} after no free PTY: {error:#}");
        }
    }

    #[cfg(any(unix, windows))]
    fn terminal_host_root(&self) -> Option<std::path::PathBuf> {
        let options = self.surface_options.lock().unwrap_or_else(PoisonError::into_inner);
        options.terminal_host_root.clone()
    }

    /// Reopen the row, launch the new host and put it in the tabs. `None`
    /// when a close or another end won, or the owner is shutting down.
    #[cfg(any(unix, windows))]
    fn respawn_terminal(
        self: &Arc<Self>,
        mut plan: RespawnPlan,
    ) -> anyhow::Result<Option<(Arc<Surface>, Option<prefill::Prefill>)>> {
        if self.shutting_down.load(Ordering::Acquire) {
            return Ok(None);
        }
        // Owners that exited before this moment (past the exit grace) are
        // not resumed; a new shell's prompt may note the lost ones after it.
        let started_ms = program_resume::now_ms();
        let old_runtime = plan.old_runtime.take();
        // A user restart may replace a runtime whose host still runs (a
        // process end kept by `on_exit` keep keeps its host until the last
        // client stream leaves): end it, then wait below for its exit.
        if plan.user_restart
            && let Some(old) = old_runtime.as_ref()
        {
            old.kill();
        }
        let geometry = old_runtime.as_ref().map(|old| (old.size(), old.cell_pixel_size()));
        if let Some(old) = old_runtime.as_ref() {
            self.unregister_kitty_image_surface(old)?;
        }
        drop(old_runtime);
        let record = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .terminal_relaunch_record(&plan.terminal_id)?;
        // Its own short registry holds: the rebuild runs with no lock.
        // A never-started lazy tab (`lazy.rs`) has no previous screen: its
        // first shell starts as a new tab's does, with no marker line.
        let never_started = self.lazy_never_started(&plan.terminal_id);
        let initial_launch =
            if never_started { self.lazy_initial_launch(&plan.terminal_id) } else { None };
        let seed_source = if never_started { None } else { self.previous_screen(&plan) };
        let program = self.program_resume_candidate(&plan.terminal_id, started_ms);
        let mut launch =
            self.respawn_launch(&plan, record.as_ref(), program.as_ref(), seed_source, geometry);
        if never_started {
            launch.seed.clear();
            if let Some(initial) = initial_launch {
                // Always restore both initial env and command (including empty/None) so
                // `shell_launch` integrates the default shell once against `initial.env`
                // without double-integrating or leaking shell-integration env into custom commands.
                launch.options.extra_env = initial.env;
                launch.options.command = initial.command;
            }
        }
        let workspace_key = {
            let mut registry =
                self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(revision) = registry.begin_terminal_respawn(
                &plan.terminal_id,
                plan.old_incarnation.as_deref(),
                plan.user_restart || plan.failed_launches > 0,
            )?
            else {
                return Ok(None);
            };
            self.emit_terminal_registry_changed(&registry, revision);
            registry.terminal_record(&plan.terminal_id)?.map(|terminal| terminal.workspace_key)
        };
        if let Some(root) = self.terminal_host_root() {
            // Only a Unix owner restarts a dead tab (`manual.rs`).
            #[cfg(unix)]
            if plan.user_restart {
                wait_for_old_hosts(&root, &plan.terminal_id);
            }
            remove_dead_host_records(&root, &plan.terminal_id);
            // Another thread (startup reconciliation, an adoption thread)
            // may be between removing the old record and its endpoint: the
            // launch below would refuse the endpoint, or that removal would
            // delete the new host's endpoint. Wait for it to finish; a later
            // removal finds no old record and touches nothing.
            crate::terminal_host_runtime::wait_for_terminal_host_record_removals();
        }
        let terminal_id = TerminalId::from_hex(&plan.terminal_id)
            .context("terminal id is not a canonical UUIDv4")?;
        if self.terminal_respawns.take_injected_launch_failure() {
            use crate::terminal_host_protocol::{HostLaunchFailure, HostLaunchFailureKind};
            return Err(HostLaunchFailure::bounded(
                HostLaunchFailureKind::PtyCapacityExhausted,
                "injected: PTY capacity exhausted".into(),
            )
            .into());
        }
        if self.terminal_respawns.take_injected_launch_error() {
            use crate::terminal_host_protocol::{HostLaunchFailure, HostLaunchFailureKind};
            return Err(HostLaunchFailure::bounded(
                HostLaunchFailureKind::LaunchFailed,
                "injected: terminal launch failed: failed to open PTY: os error -6".into(),
            )
            .into());
        }
        let surface = Surface::respawn_hosted(
            plan.slot,
            launch.options,
            Arc::downgrade(self),
            terminal_id,
            plan.identity.clone(),
            launch.cell_pixels,
            &launch.seed,
        )?;
        let _pending_host_release = PendingTerminalHostRelease(surface.clone());
        let mut forgot_kept = false;
        let activated = match self.install_respawned_runtime(&plan, &surface) {
            Ok(true) => {
                // A restarted kept tab is an ordinary terminal tab again: its
                // exit closes it, a host loss respawns it, and no frontend
                // restarts it on its next connect. Forgotten before the launch
                // stream starts (the new shell's exit and a host loss arrive
                // through it), so neither can see the record.
                if !plan.kept.is_empty() {
                    let tab_ids =
                        plan.kept.iter().map(|kept| kept.tab_id.clone()).collect::<Vec<_>>();
                    match self.forget_kept_tabs(&tab_ids) {
                        Ok(()) => forgot_kept = true,
                        Err(error) => eprintln!(
                            "cmux-tui: restarted terminal {} keeps its keep-layout record: {error:#}",
                            plan.terminal_id
                        ),
                    }
                }
                // Output the lost host read but never delivered is not in
                // the journal: the new generation starts with a marked gap,
                // before the new shell's first output can be captured.
                surface.journal_respawn_gap(self);
                surface.activate_hosted_launch_stream().map(drop)
            }
            Ok(false) => {
                surface.kill();
                return Ok(None);
            }
            Err(error) => Err(error),
        };
        if let Err(error) = activated {
            surface.kill();
            // A failed launch leaves a kept tab kept (dead, for the next
            // frontend to restart), as a failure before the install does.
            if forgot_kept && let Err(error) = self.commit_kept_tabs(&plan.kept) {
                eprintln!(
                    "cmux-tui: terminal {} lost its keep-layout record: {error:#}",
                    plan.terminal_id
                );
            }
            return Err(error);
        }
        if never_started {
            // From its first activated start on it is an ordinary terminal.
            self.forget_lazy_created(&plan.terminal_id);
        }
        if let Some(workspace_key) = workspace_key.as_deref() {
            // Deprecated recovery mirror only; SQLite is placement authority.
            let _ = surface.persist_host_workspace(workspace_key);
        }
        self.publish_resource_event();
        let _ = self.retry_pending_agent_hooks_for_terminal(&plan.public_id);
        self.reconcile_agent_roster_projections_for_terminal(&plan.public_id);
        // Only a shell the freeing tier parked offers its last command again.
        let freed_last = plan
            .kept
            .iter()
            .filter(|kept| kept.on_show)
            .find_map(|kept| kept.last_command.as_ref())
            .map(|last| last.command.as_str());
        let prefill = self.respawn_prefill(
            &plan.terminal_id,
            record.as_ref(),
            crate::user_settings::resume_agents(),
            program.as_ref().filter(|_| crate::user_settings::resume_agents()),
            freed_last,
        );
        if let Some(program) = program.as_ref() {
            let kind = prefill.as_ref().map(|prefill| prefill.kind);
            eprintln!(
                "cmux-tui: terminal {} has a program resume record; respawn prefills {kind:?}",
                plan.terminal_id
            );
            // The agent's own resume (its hooks' relaunch record) and the
            // pane's OSC 7577 record of the same session (the agent reporting
            // through its hooks: its argv names the session id) are one
            // resume: the record is marked as resuming too, so a later
            // restart never runs that session a second time (the resumed
            // agent reports again; a resume that failed is not retried).
            // Another program's record (a Neovim started later) is left alone.
            let same_session = record
                .as_ref()
                .and_then(|record| record.agent.as_ref())
                .is_some_and(|(_, session)| program.argv.iter().skip(1).any(|arg| arg == session));
            if kind == Some(Prefilled::Program)
                || (kind == Some(Prefilled::Harness) && same_session)
            {
                self.mark_program_resuming(&plan.terminal_id, program.owner_pid);
            }
        }
        Ok(Some((surface, prefill)))
    }

    /// Put the new runtime in the terminal's tabs and commit the new
    /// incarnation in one registry + state critical section. False when a
    /// close won.
    #[cfg(any(unix, windows))]
    pub(super) fn install_respawned_runtime(
        &self,
        plan: &RespawnPlan,
        surface: &Arc<Surface>,
    ) -> anyhow::Result<bool> {
        let incarnation = surface
            .terminal_host_identity()
            .context("respawned terminal has no host identity")?
            .incarnation;
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let mut state = self.lock_state_pinned(&registry).unwrap_or_else(PoisonError::into_inner);
        let Some(mut durable) = registry.terminal_record(&plan.terminal_id)? else {
            return Ok(false);
        };
        if durable.lifecycle != TerminalLifecycle::Launching {
            return Ok(false);
        }
        // A tab's name lives on its durable tab row, not on the runtime: the
        // new runtime starts unnamed, and the dead one is gone (after a
        // reboot it never existed in this owner).
        let tab_names = registry
            .resource_tabs_of_content(plan.public_id.as_str())?
            .into_iter()
            .filter_map(|tab| Some((tab.public_id, tab.name?)))
            .collect::<HashMap<_, _>>();
        let before = state.clone();
        insert_restored_terminal_runtime_checked(&mut state, surface.clone())?;
        let content = ContentPublicId::Terminal(plan.public_id.clone());
        {
            let mut restored =
                self.restored_tab_names.lock().unwrap_or_else(PoisonError::into_inner);
            for slot in state.placements_of_content(&content) {
                restored.remove(slot);
                let name = state
                    .resource_indexes
                    .tab_ids
                    .get(slot)
                    .and_then(|tab_id| tab_names.get(tab_id))
                    .cloned();
                if let Some(placed) = state.surfaces.get(slot) {
                    placed.set_name(name);
                }
            }
        }
        let tab_ids = state
            .placements_of_content(&content)
            .iter()
            .filter_map(|slot| state.resource_indexes.tab_ids.get(slot).cloned())
            .collect::<Vec<_>>();
        durable.lifecycle = TerminalLifecycle::Running;
        durable.incarnation = Some(incarnation.clone());
        let committed = crate::resource_api::public_terminal_snapshot(
            &plan.public_id,
            &durable,
            Some(surface.as_ref()),
            tab_ids,
        )
        .and_then(|snapshot| {
            registry.commit_terminal_respawned(&plan.terminal_id, &incarnation, snapshot)
        });
        match committed {
            Ok(Some((terminal_revision, resource_revision))) => {
                state.resource_revision = resource_revision;
                #[cfg(test)]
                test_hooks::run_committed_before_route_publish_hook();
                drop(state);
                self.emit_terminal_registry_changed(&registry, terminal_revision);
                Ok(true)
            }
            Ok(None) => {
                *state = before;
                Ok(false)
            }
            Err(error) => {
                *state = before;
                Err(error)
            }
        }
    }
}

/// Remove the dead host records of `terminal_id` under `root`, so the new
/// host can publish its own. A live record is left alone (the launch then
/// fails and the loss stands).
#[cfg(any(unix, windows))]
fn remove_dead_host_records(root: &Path, terminal_id: &str) {
    let Ok(records) = crate::terminal_host_runtime::load_terminal_host_records(root) else {
        return;
    };
    for (path, record) in records.iter().filter(|(_, record)| record.terminal_id == terminal_id) {
        let _ = crate::terminal_host_runtime::remove_stale_terminal_host_record(path, record);
    }
}

/// Wait for every host of `terminal_id` under `root` to exit (its live
/// marker's lease is the exit event), so the new host can take the
/// terminal's identity. A user restart ended them first.
#[cfg(unix)]
fn wait_for_old_hosts(root: &Path, terminal_id: &str) {
    let Ok(records) = crate::terminal_host_runtime::load_terminal_host_records(root) else {
        return;
    };
    for (path, record) in records.iter().filter(|(_, record)| record.terminal_id == terminal_id) {
        if let Err(error) = crate::terminal_host_runtime::wait_for_terminal_host_exit(path, record)
        {
            eprintln!("cmux-tui: could not wait for the old host of {terminal_id}: {error:#}");
        }
    }
}

#[cfg(test)]
#[path = "terminal_respawn_tests.rs"]
mod tests;
