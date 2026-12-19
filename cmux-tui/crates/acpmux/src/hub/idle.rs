//! Part of `Hub`; see `hub/mod.rs`. An idle session hibernates: its harness exits.
//!
//! Every new session used to keep its adapter alive until the daemon
//! stopped: after about 25 sessions, 36 adapters, 187 processes and 9.4 GB,
//! with switches slowing as they piled up. A session is idle when no turn
//! runs or waits, nothing is queued, no permission or question is pending, no
//! start holds its spawn lock, no background command or subagent runs, and
//! nothing was logged for `idle_child` (2 min, `IDLE_CHILD`;
//! `ACPMUX_IDLE_CHILD_SECS`; 30 s for background work while the sr2 model pool sheds,
//! `pool_pressure.rs`). A client attached to it, the open chat on screen
//! included, does not keep it awake: the chat stays where it is and only the
//! agent goes. Neither does looking at it: only a person's client arriving
//! to show it, or letting go of it, starts the period again (`seen.rs`
//! `attach_count_from`); an agent's CLI or tool reading it, a peer daemon's
//! link, and the bookkeeping records a look or a restart writes do not
//! ([`bookkeeping`]). Its harness is then stopped through `detach_child`: the record
//! and the agent session id stay, so the next prompt resumes it
//! (`session/load`, `claude --resume`). It is stopped only while nothing but
//! its MCP servers runs under it (`idle_census.rs`): a stop ends its group and
//! what runs under it, the MCP servers included.
//!
//! One exception to "nothing is queued": a chat its account's rate limit holds or parks until
//! further away than its idle period sleeps with its queue and its waiting continuation kept,
//! and the hold's timer wakes it at the reset (`rate_hold.rs`, "A held chat sleeps").
//!
//! The period is bounded by the chat's next known event (`idle_governor.rs`, RFD 0177): at least
//! 7 min while a background task runs that will bring its end to the chat, 30 s while its cut
//! turn's continuation is due later than that (it sleeps with that continuation waiting, whose
//! prompt starts it again, [`Hub::sleep_eligible`]).
//!
//! A wake is the next start of a hibernated session's agent: a prompt, a
//! person typing into the chat (`_acpmux/typing`, `wake_for_typing`, so the
//! agent is up by the time they send), or any request that needs the agent.
//! Every hibernation and every wake is logged with its cause and duration: a prompt's wake names
//! its sender (`person`, `agent-msg`, `bg-notice`, `outbox`, `auto_resume`, `rate-hold`, `notice`,
//! `trigger`, `unverified`, else `prompt`; `idle_governor.rs` `prompt_wake_cause`).
//! A wake that fails fails its prompt like any start that fails (its
//! `turn_error`, which the chat shows with Retry).
//!
//! The same task ends a running turn whose model has said nothing for
//! `stalledTurnEndMs` (`stalled_turn.rs`), and an agent a mode write moved
//! into full access while MDM forces it off (`full_access_bound.rs`).
//!
//! One task per hub waits on the injected clock for the earliest deadline
//! and on a wake signal for a new child; it never polls, so idle costs no
//! CPU. Activity only moves deadlines later, so the task wakes at most once
//! per idle period per live child. It sleeps without a deadline when no
//! session has a live child, and ends with the hub (its weak reference) or
//! for good once shutdown starts (`stop_idle_reaper`).

/// How long a session's harness may sit unused (no turn, nothing queued, no
/// question waiting, no activity) before it hibernates: it exits and the
/// session resumes on its next prompt (this file).
pub const IDLE_CHILD: std::time::Duration = std::time::Duration::from_secs(2 * 60);

use super::*;
use cmux_json::JsonSet as _;
use futures::StreamExt as _;

/// Whether a record is bookkeeping, which never starts a chat's idle period again (`Hub::append`):
/// what its harness spent (`usage_view.rs`), a restarted daemon taking its agent's host back
/// (`hosts.rs`), and a read mark (`seen.rs` `mark_seen`), written when any client shows the chat,
/// an agent reading it included. Each such record used to give the harness a full idle period
/// again, so a chat that was only read, or whose daemon restarted, never slept.
pub(super) fn bookkeeping(dir: &str, kind: &str, msg: &Value) -> bool {
    dir == "mux"
        && (kind == super::usage_view::RECORD_KIND
            || kind == "host_adopted"
            || (kind == "status" && msg.get("read") == Some(&Value::Bool(true)))
            // A daemon task's row (`bg_registry.rs`): its task never keeps the chat awake, so its
            // start, its end and a listing's repair of it start no idle period either. One that
            // brings its end to the chat (`notify`) does so as a turn of its own.
            || (kind == "process_update"
                && msg.pointer("/process/daemonTask") == Some(&Value::Bool(true))))
}

/// How many due harnesses one idle pass ends at once (`stop_idle_children`).
const IDLE_EXITS_AT_ONCE: usize = 16;

/// How long an agent marked to restart when quiet (`Session::respawn_when_quiet`) logs nothing
/// before the idle pass ends it. While it is at work each pass that finds it busy starts the
/// period again, so a marked agent costs at most one gate check (and census) per period.
const QUIET_RESPAWN: std::time::Duration = std::time::Duration::from_secs(30);
const CLOUD_V2_WAKE_EVERY_NS: u64 = 30 * 1_000_000_000;
// timeout: cloud wake is best-effort; a slow bridge must not hold the local focus or typing path.
const CLOUD_V2_WAKE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// [`QUIET_RESPAWN`]; debug builds read `ACPMUX_TEST_QUIET_RESPAWN_MS` (the integration tests'
/// seam). Release builds have no seam.
pub(super) fn quiet_respawn() -> std::time::Duration {
    #[cfg(debug_assertions)]
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_QUIET_RESPAWN_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        return std::time::Duration::from_millis(ms);
    }
    QUIET_RESPAWN
}

/// One agent request on its way to its answer (`Session::agent_requests`): counted from when the
/// inbound loop reads it until its task ends.
pub(super) struct AgentRequest(Arc<Session>);

impl AgentRequest {
    pub(super) fn new(session: &Arc<Session>) -> Self {
        session.agent_requests.fetch_add(1, Ordering::SeqCst);
        Self(session.clone())
    }
}

impl Drop for AgentRequest {
    fn drop(&mut self) {
        self.0.agent_requests.fetch_sub(1, Ordering::SeqCst);
    }
}

impl Hub {
    /// The hub clock's time, as stored in `Session::last_active`.
    pub(super) fn clock_now(&self) -> u64 {
        self.clock.lock().unwrap().now().as_nanos() as u64
    }

    /// Something happened in `session`: its idle period starts again.
    pub(super) fn touch(&self, session: &Session) {
        session.last_active.store(self.clock_now(), Ordering::SeqCst);
    }

    /// Unused right now, read while the caller holds its `turn_lock`, `harness_use` and
    /// `spawn_lock` leases (so no prompt, mode change or start begins until the harness is gone).
    /// A turn or permission an adopted host's recovery rebuilt (`hosts.rs` `recover_work`) counts
    /// like a live one: it sets `session.turn` (and holds `turn_lock` until the answer), registers
    /// the permission as pending, and moves the status off ready.
    /// Work runs below `session` that its harness's exit would end, with or without a turn open
    /// (the summary's `workingBelow`, which an app update that installs when idle waits for).
    pub(super) fn holds_work_below(&self, session: &Session) -> bool {
        // A harness's own background process (a dev server, a watcher) ends with the harness:
        // never reap it for idleness. A task the daemon owns (`bg_tasks.rs`) is not in this
        // table and outlives the harness.
        self.any_process_running(session) || Self::work_below_but_shells(session)
    }

    /// [`Self::holds_work_below`] apart from the harness's own background shells.
    fn work_below_but_shells(session: &Session) -> bool {
        // A background subagent, which the harness's exit would end too.
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running() > 0
            // A sub-session or background subagent at work (`work_below.rs`).
            || session.work_below_since.lock().is_ok_and(|v| *v != 0)
    }

    /// Whether `session`'s harness may hibernate now, and the waits it hands the daemon first:
    /// `Some(empty)` when [`Self::sleep_eligible`]; under `adaptive-v1`, `Some(waits)` when only
    /// its running background shells keep it up and each is a wait (`wait_handoff.rs`).
    pub(super) fn idle_ready(
        &self,
        session: &Session,
    ) -> Option<Vec<super::wait_handoff::Handoff>> {
        if self.sleep_eligible(session) {
            return Some(Vec::new());
        }
        if !self.eligible(session, true, false, false, false) {
            return None;
        }
        self.wait_handoffs(session)
    }

    /// [`Self::holds_work_below`] for a summary (the list's `workingBelow`): from the process
    /// table this daemon has read already, never a log scan. A summary is read for every chat a
    /// list shows: the scan read the log of each chat not loaded yet, and an archived chat's read
    /// brought its log back from its cold archive (`cold_archive.rs`), so listing an archived chat
    /// undid its archive. A chat whose process table is unread counts none here.
    pub(super) fn holds_work_below_read(&self, session: &Session) -> bool {
        self.running_processes_read(session) > 0
            || session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running() > 0
            || session.work_below_since.lock().is_ok_and(|v| *v != 0)
    }

    /// What under `session` keeps its harness up at its idle deadline. `static`: all of
    /// [`Self::holds_work_below`]. `adaptive-v1`: only what the harness's exit would end, its own
    /// processes and background subagents. An open sub-session child runs in its own harness and
    /// outlives its parent's: a parent whose turn ended while only its children work sleeps
    /// through their work, and whatever reaches it from them (a report, a question, a send) is a
    /// prompt, which wakes it as any prompt does. Nothing prompts a parent when a child's turn
    /// ends (`subsession_results.rs`), awake or not, so its agent loses nothing by sleeping.
    /// `shells`: whether the harness's running background shells count; `false` only when they
    /// may all be handed to the daemon as waits (`wait_handoff.rs`, `adaptive-v1` alone).
    fn idle_holds_work(&self, session: &Session, shells: bool) -> bool {
        match self.idle_policy() {
            IdlePolicyKind::Static => self.holds_work_below(session),
            IdlePolicyKind::AdaptiveV1 => {
                (shells && self.any_process_running(session))
                    || session
                        .subagents
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .background_running()
                        > 0
            }
        }
    }

    pub(super) fn idle_eligible(&self, session: &Session) -> bool {
        self.eligible(session, false, false, false, true)
    }

    /// [`Self::idle_eligible`] for the idle reaper's own exit: a chat whose continuation is due
    /// later than `idle_governor::FAR_RESUME` sleeps too, as its period says (`idle_governor.rs`):
    /// the continuation's prompt starts it again when due.
    pub(super) fn sleep_eligible(&self, session: &Session) -> bool {
        self.eligible(session, true, false, false, true)
    }

    /// The currently firing retry may replace its stale proxy process before sending its
    /// prompt. Its own continuation is the only idle gate it may omit; all work stays protected.
    pub(super) fn retry_restart_eligible(&self, session: &Session) -> bool {
        self.eligible(session, false, true, false, true)
    }

    /// The next prompt already owns the turn. Queued prompts keep their places while the
    /// old child exits, and the new child will take them in order.
    pub(super) fn prompt_restart_eligible(&self, session: &Session) -> bool {
        self.eligible(session, false, false, true, true)
    }

    /// A retry mark can briefly outlive its scheduler when automatic retries are disabled. The
    /// mark is settled by that scheduler and cannot fire a continuation, so it must not keep a
    /// required quiet restart from hibernating the old environment.
    fn retries_disabled(&self) -> bool {
        self.auto_resume_disabled.load(Ordering::SeqCst)
    }

    fn eligible(
        &self,
        session: &Session,
        far_resume_sleeps: bool,
        firing_retry: bool,
        claimed_prompt: bool,
        shells: bool,
    ) -> bool {
        // A chat its rate limit holds past its idle period sleeps through the hold, its queue
        // and its waiting continuation kept: the hold's own timer wakes it (`rate_hold.rs`
        // `sleeps_through_hold`).
        let sleeps_held = self.sleeps_through_hold(session);
        let required_restart = session.respawn_required.load(Ordering::SeqCst)
            && session.respawn_when_quiet.load(Ordering::SeqCst);
        !self.stopping.load(Ordering::SeqCst)
            && matches!(session.status(), SessionStatus::Ready | SessionStatus::Idle)
            && session.turn().is_none()
            && !session.harness_turn.load(Ordering::SeqCst)
            && session.asks_in_flight.load(Ordering::SeqCst) == 0
            && !self.secrets.waiting_in(&session.id)
            // A firing continuation owns the aside entries held by its cut turn. They remain
            // queued until the continuation succeeds, so treating every queued entry as a
            // blocker would make a required quiet handoff wait for its own retry forever.
            && (claimed_prompt
                || session.queued() == 0
                || sleeps_held
                || (firing_retry && {
                    let queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
                    // The count also reserves prompts waiting for the turn lock, before
                    // they have an entry. Only exempt fully accounted-for held entries;
                    // an empty (or partly held) snapshot must not hide an arriving prompt.
                    queue.len() as u64 == session.queued() && queue.iter().all(|q| q.aside())
                }))
            && session.pending_permissions().is_empty()
            && !self.idle_holds_work(session, shells)
            // Nor one whose agent waits on a request of its own (a permission not shown yet).
            && session.agent_requests.load(Ordering::SeqCst) == 0
            // Nor one whose cut turn's automatic continuation waits or starts (`auto_resume.rs`).
            && (firing_retry
                || !self.continuation_pending(session)
                || self.retries_disabled()
                || required_restart
                || sleeps_held
                || (far_resume_sleeps
                    && self.continuation_waits_far(session, super::idle_governor::FAR_RESUME)))
            // Nor one whose agent holds a timer not yet fired (a /loop's wakeup or cron): the
            // harness's exit would end the loop (`agent_timer.rs`).
            && self.pending_timer(session, crate::store::now_ms()).is_none()
            // A Claude chat with turns but none stored would wake as a fresh conversation with
            // its transcript restored into the prompt (`claude_resume_refusal`): kept awake when
            // its agent did work there; one that only got agent errors loses nothing (cmux#48917).
            && !session.read_meta(|m| m.keeps_unstored_awake())
    }

    /// A Claude chat kept awake as unstored (`SessionMeta::keeps_unstored_awake`) whose
    /// conversation is in its Claude store after all is stored: its flags clear, so it sleeps
    /// and its next wake resumes it (`claude_resume_refusal` finds it). Claude writes a
    /// conversation as it streams, so a first turn that worked and then failed (a 429, a
    /// sign-out) is usually stored; only a turn ending Ok cleared the flags, and such a chat
    /// stayed awake until the daemon stopped (one for 14 h). One Claude never stored stays awake.
    pub(super) async fn confirm_claude_stored(&self, session: &Session) {
        let meta = session.meta();
        if !meta.keeps_unstored_awake() {
            return;
        }
        let Some(sid) = meta.agent_session_id.clone() else { return };
        let profile = {
            let cfg = self.config.read().await;
            super::resolve::session_profile(&cfg, &meta.harness, &meta.cwd, meta.remote_origin)
        };
        let Ok(profile) = profile else { return };
        let store = meta.claude_store(&profile.env);
        let cwd = meta.cwd.clone();
        let probe = sid.clone();
        let stored = tokio::task::spawn_blocking(move || {
            crate::adopt::claude_session_exists_near(&store, &probe, &cwd)
        })
        .await
        .unwrap_or(false);
        if !stored {
            return;
        }
        let cleared = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            // A new conversation started meanwhile is not this one.
            let same = m.agent_session_id.as_deref() == Some(sid.as_str());
            let clear = same && m.claude_unstored;
            if clear {
                m.claude_unstored = false;
                m.claude_unstored_work = false;
            }
            clear
        };
        if cleared {
            tracing::info!(session = %session.id, agent_session = %sid, "an unstored Claude conversation is in its store: it may sleep");
            self.save_meta(session);
        }
    }

    /// What a host this daemon starts does once no daemon controls it (`agent_host::OrphanExit`;
    /// its servers come from `LaunchServers::orphan_exit`): it waits [`crate::agent_host::ORPHAN_IDLE`], or this daemon's
    /// own idle period when that is longer, and never ends while idle hibernation is off
    /// (`ACPMUX_IDLE_CHILD_SECS=0`): an agent this daemon would keep, its host keeps too.
    pub(super) fn orphan_exit(&self) -> Option<crate::agent_host::OrphanExit> {
        let idle = (*self.idle_child.lock().unwrap_or_else(|e| e.into_inner()))?;
        #[cfg_attr(not(debug_assertions), allow(unused_mut))]
        let mut wait = idle.max(crate::agent_host::ORPHAN_IDLE);
        // Debug builds only: `ACPMUX_TEST_HOST_ORPHAN_IDLE_MS` replaces the wait, so the
        // integration tests can drive a host's own end. Release builds have no seam.
        #[cfg(debug_assertions)]
        if let Some(ms) = std::env::var("ACPMUX_TEST_HOST_ORPHAN_IDLE_MS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
        {
            wait = std::time::Duration::from_millis(ms);
        }
        Some(crate::agent_host::OrphanExit {
            idle_ms: u64::try_from(wait.as_millis()).unwrap_or(u64::MAX),
            servers: Vec::new(),
            path: String::new(),
            cwd: std::path::PathBuf::new(),
        })
    }

    /// The daemon is stopping (`_acpmux/shutdown`, SIGTERM, then
    /// `shutdown_all`): the idle reaper never stops a harness again.
    pub fn stop_idle_reaper(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        self.peer_notices_stop.send_replace(true);
        // Reads of peer chats ahead of an open end too, before the last flush (`peer_snapshot/warm.rs`).
        self.peer_snapshots.stop_warming();
        self.idle_wake.notify_one();
    }

    /// The agent of `session` restarts once nothing runs in it (`Session::respawn_when_quiet`):
    /// its host moves as a host below this build's level does (`host_level.rs` `host_moves`),
    /// after [`quiet_respawn`] with nothing logged, under every gate an idle exit has, the census
    /// of what runs under it included, and its next prompt starts it again.
    pub(super) fn respawn_when_quiet(self: &Arc<Self>, session: &Session) {
        if !session.respawn_when_quiet.swap(true, Ordering::SeqCst) {
            session.state_seq.fetch_add(1, Ordering::SeqCst);
            self.events.row_changed(session);
        }
        self.wake_idle_reaper();
    }

    /// Mark a restart whose replacement environment is required by the next prompt. The
    /// quiet mark remains shared with opportunistic stale/profile restarts for the idle reaper.
    pub(super) fn respawn_when_quiet_required(self: &Arc<Self>, session: &Session) {
        session.respawn_required.store(true, Ordering::SeqCst);
        self.respawn_when_quiet(session);
    }

    /// A child was published: make sure the reaper runs and sees it.
    pub(super) fn wake_idle_reaper(self: &Arc<Self>) {
        if !self.idle_reaper.swap(true, Ordering::SeqCst) {
            let weak = Arc::downgrade(self);
            let wake = self.idle_wake.clone();
            self.scope.spawn_until_cancelled("idle-reaper", Self::idle_reaper_loop(weak, wake));
        }
        self.idle_wake.notify_one();
    }

    async fn idle_reaper_loop(weak: std::sync::Weak<Self>, wake: Arc<Notify>) {
        loop {
            let (next, clock) = {
                let Some(hub) = weak.upgrade() else { return };
                if hub.stopping.load(Ordering::SeqCst) {
                    return;
                }
                let clock = hub.clock.lock().unwrap().clone();
                // The same task ends stalled turns (`stalled_turn.rs`).
                let stalled = hub.config.read().await.stalled_turn_end();
                let stalled = stalled.and_then(|s| hub.next_stalled_deadline(s));
                let next = match (hub.next_idle_deadline(), stalled) {
                    (Some(a), Some(b)) => Some(a.min(b)),
                    (a, b) => a.or(b),
                };
                // The same task evicts idle chats from memory (`evict.rs`).
                let next = match (next, hub.next_evict_deadline()) {
                    (Some(a), Some(b)) => Some(a.min(b)),
                    (a, b) => a.or(b),
                };
                (next, clock)
            };
            match next {
                Some(at) => {
                    tokio::select! {
                        _ = clock.sleep_until(at) => {}
                        _ = wake.notified() => {}
                    }
                }
                None => wake.notified().await,
            }
            let Some(hub) = weak.upgrade() else { return };
            hub.end_every_managed_full_access(hub.full_access_managed_off()).await;
            if let Some(stalled) = hub.config.read().await.stalled_turn_end() {
                hub.settle_stalled_turns(stalled);
            }
            hub.stop_idle_children().await;
            // Eviction waits on each chat's store flush barrier (`meta_barrier`) and packs rows
            // synchronously: run off the async runtime workers so `idle-reaper` never stalls RPCs.
            let _ = tokio::task::spawn_blocking(move || {
                hub.evict_idle_chats();
                hub.evict_over_cap();
            })
            .await;
        }
    }

    /// When the first live child's idle period ends, on the hub clock.
    pub(super) fn next_idle_deadline(&self) -> Option<std::time::Duration> {
        let idle = (*self.idle_child.lock().unwrap())?;
        // The live sessions, unsorted: this runs on every wake of the reaper (each turn's start
        // and end, each sign of a model), and sorting every session's record, closed ones
        // included, to take a minimum cost O(N log N) with ~3,000 chats.
        self.live_session_handles()
            .iter()
            .filter(|s| s.child.try_lock().map(|c| c.is_some()).unwrap_or(true))
            .map(|s| {
                std::time::Duration::from_nanos(s.last_active.load(Ordering::Relaxed))
                    + self.idle_period_for(s, idle)
            })
            .min()
    }

    async fn stop_idle_children(&self) {
        // Shutdown owns every child from its first step: hosted ones are
        // handed off or ended there, never terminated here meanwhile.
        let _pass = self.idle_pass.lock().await;
        if self.stopping.load(Ordering::SeqCst) {
            return;
        }
        let Some(idle) = *self.idle_child.lock().unwrap() else { return };
        let now = self.clock_now();
        // Each session's own period: shorter for one whose host moves (`host_level.rs`).
        // And under `adaptive-v1`, its own rhythm's (`residency.rs`).
        let period = |s: &Session| self.idle_period_for(s, idle).as_nanos() as u64;
        // The live sessions past their deadline, newest first as before: only those are sorted.
        let due = newest_first(
            self.live_session_handles()
                .into_iter()
                .filter(|s| s.last_active.load(Ordering::Relaxed).saturating_add(period(s)) <= now)
                .collect(),
        );
        // Each due harness on its own, several at once: an exit waits on its harness (or its host)
        // to end, tens of ms, and one after another 1,000 idle agents took minutes (cmux#43143).
        // Each holds its own session's leases; the pass lock above keeps passes apart.
        futures::stream::iter(due)
            .for_each_concurrent(IDLE_EXITS_AT_ONCE, |session| {
                let moving = self.host_moves(&session);
                let pressed = !moving && self.pool_pressure_sleeps(&session);
                let idle = period(&session);
                self.idle_exit(session, idle, now, moving, pressed)
            })
            .await;
    }

    /// One due session of [`Self::stop_idle_children`]: its harness exits when it is still idle,
    /// nothing but its MCP servers runs under it, and nothing moved its deadline meanwhile.
    /// `moving`: its host is below this build's level and moves onto the installed one
    /// (`host_level.rs`), after `idle`, its shorter period. `pressed`: it sleeps sooner while the
    /// sr2 pool sheds (`pool_pressure.rs`), logged as cause `pool-pressure`.
    async fn idle_exit(
        &self,
        session: Arc<Session>,
        idle: u64,
        now: u64,
        moving: bool,
        pressed: bool,
    ) {
        if session.last_active.load(Ordering::Relaxed).saturating_add(idle) > now {
            return;
        }
        let has_child = session.child.try_lock().map(|c| c.is_some()).unwrap_or(true);
        if !has_child {
            return;
        }
        // In use at its deadline: a full idle period starts now.
        let busy = session.turn_lock.try_lock().is_err()
            || session.spawn_lock.try_lock().is_err()
            || session.harness_use.try_write().is_err();
        // An unstored conversation Claude stored after all no longer holds it awake.
        if !busy {
            self.confirm_claude_stored(&session).await;
        }
        // A recap the person will want is asked before the process goes (`away_recap.rs`), and
        // an armed cache compaction runs now, into this live harness, while its cache is warm:
        // one into the respawned harness rewrites the whole context (`cache_compact.rs`).
        if busy
            || self.idle_ready(&session).is_none()
            || self.recap_before_sleep(&session)
            || self.cache_compact_before_reap(&session)
        {
            self.touch(&session);
            return;
        }
        // Its MCP servers, read before the leases: the configs are files (`idle_census.rs`).
        let Some(child) = session.child.lock().await.clone() else { return };
        let sidecars = self.sidecars(&session, &child).await;
        // Held until the harness is ended: no turn, start, mode change, fork or stop
        // begins meanwhile, and one that already began keeps the harness up.
        let turn = session.turn_lock.try_lock();
        let using = session.harness_use.try_write();
        let spawning = session.spawn_lock.try_lock();
        let same = session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &child));
        if turn.is_err()
            || using.is_err()
            || spawning.is_err()
            || !same
            || self.idle_ready(&session).is_none()
        {
            // In use at its deadline: a full idle period starts now.
            self.touch(&session);
            return;
        }
        // Nothing it did not report may end with it (`idle_census.rs`); while it hands its waits
        // to the daemon, their shells and wait programs under it are reported.
        let handing = self.idle_ready(&session).is_some_and(|h| !h.is_empty());
        let census = self.idle_census(child.pid, sidecars, handing).await;
        if !matches!(census, super::idle_census::Census::Clear) {
            self.note_refusal(&session, &census);
            // What keeps it up now would at every try: it waits for the normal period instead.
            if moving {
                self.host_move_settled(&session);
            }
            self.touch(&session);
            return;
        }
        // Anything that happened while the census ran moved the deadline.
        if session.last_active.load(Ordering::SeqCst).saturating_add(idle) > self.clock_now()
            || self.idle_ready(&session).is_none()
        {
            return;
        }
        let idle_for = now.saturating_sub(session.last_active.load(Ordering::SeqCst));
        let began = std::time::Instant::now();
        // A hosted child whose link is closed cannot take a Terminate
        // frame: end its host with the nonce proof, as closing does.
        let link_lost = child.host_record().is_some() && !child.is_alive().await;
        // Marked before the harness ends: typing or a click while it ends wakes it again,
        // its start waiting for the spawn lock this pass holds. One that came between the
        // deadline read above and the mark either sees the mark (and wakes it) or moved
        // `last_active`, read again here after the mark (both SeqCst): then the session is in
        // use and stays up. What the agent sent and the reader already queued (a turn Claude
        // Code starts itself, its `system/init`) is handled first and counts: drained, then
        // every gate read again. An exit the drain handles is no hibernation's (the mark is
        // set after it).
        let seen = session.last_active.load(Ordering::SeqCst);
        // Read before the agent ends: its end clears the mark (`settle_profile_respawn`).
        let quiet = session.respawn_when_quiet.load(Ordering::SeqCst);
        Self::drain_inbound(&session).await;
        let ready = self.idle_ready(&session);
        if session.last_active.load(Ordering::SeqCst) != seen
            || seen.saturating_add(idle) > self.clock_now()
            || ready.is_none()
        {
            self.touch(&session);
            return;
        }
        // Arm daemon-owned replacement waits BEFORE ending the harness so a crash or restart while
        // the harness is stopping cannot lose them (`wait_handoff.rs`). If arming fails or
        // hibernation aborts, cancel the armed waits quietly and keep the harness running.
        match self
            .hibernate_with_handoffs(
                &session,
                ready.unwrap_or_default(),
                link_lost,
                Some(seen),
                None,
            )
            .await
        {
            Ok(true) => {}
            Ok(false) => return,
            Err(()) => {
                self.touch(&session);
                return;
            }
        }
        if moving {
            self.host_move_settled(&session);
        }
        drop((turn, using, spawning));
        // RFD 0158 §10: the git state it will want on wake, as a file (`idle_digest.rs`).
        self.idle_digest(&session, super::idle_digest::Moment::Sleep);
        tracing::info!(
            session = %session.id,
            cause = if pressed {
                "pool-pressure"
            } else if !moving {
                "idle"
            } else if quiet {
                "restart-when-quiet"
            } else {
                "host-level"
            },
            idle_secs = idle_for / 1_000_000_000,
            policy = self.idle_policy().name(),
            exit_ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX),
            "hibernated: no turn, nothing queued, no question pending, nothing but its MCP \
             servers running under it; the harness and its MCP servers exited and the session \
             wakes on its next prompt"
        );
    }

    /// Ends `session`'s harness as a hibernation, under the `turn_lock`, `harness_use` and
    /// `spawn_lock` leases the caller holds (the idle pass, `pause.rs`): marked first, so typing or
    /// a click while it ends wakes it again (its start waits for the spawn lock the caller holds),
    /// then the harness ends and the stored mark keeps it hibernated across a daemon restart. The
    /// record and the agent session id stay: its next start resumes the conversation. `seen`: the
    /// activity the caller read; one that moved since keeps the session up. `link_lost`: a hosted
    /// harness whose link is closed, whose host is ended with the nonce proof. False when it did
    /// not hibernate.
    pub(super) async fn hibernate_held(
        &self,
        session: &Arc<Session>,
        link_lost: bool,
        seen: Option<u64>,
        firing_retry: Option<u64>,
    ) -> bool {
        session.hibernated_at.store(self.clock_now().max(1), Ordering::SeqCst);
        if seen.is_some_and(|seen| session.last_active.load(Ordering::SeqCst) != seen) {
            self.clear_hibernation(session);
            return false;
        }
        if !self.detach_child_if_current(session, firing_retry).await {
            self.clear_hibernation(session);
            return false;
        }
        if link_lost {
            self.end_unadopted_host(session).await;
        }
        // Stopped meanwhile (`kill` clears the mark): its next start is no wake, and this
        // was no hibernation. The leases stay held through the stored mark, so no Stop (it
        // takes `harness_use`) and no wake (it takes `spawn_lock`) clears it in between.
        if session.status() == SessionStatus::Closed
            || session.hibernated_at.load(Ordering::SeqCst) == 0
        {
            self.clear_hibernation(session);
            tracing::info!(session = %session.id, "stopped while its harness ended: not hibernated");
            return false;
        }
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).hibernated_ms =
            crate::store::now_ms().max(1);
        self.save_meta(session);
        // Its sent login outlives a daemon that ends while it sleeps (`kept_credential.rs`); kept
        // again here so its kernel timeout counts from the sleep.
        self.keep_held_credential(session);
        // Its `cmux` server, which the daemon runs (`mcp_gateway.rs`), goes with the harness.
        crate::mcp_gateway::hibernated(&session.id);
        true
    }

    /// `session` is no longer hibernated (woken, stopped, or its hibernation given up): its
    /// mark, the cause a wake recorded, and the stored flag go.
    pub(super) fn clear_hibernation(&self, session: &Session) {
        session.hibernated_at.store(0, Ordering::SeqCst);
        session.wake_cause.lock().unwrap_or_else(|e| e.into_inner()).take();
        let was = std::mem::take(
            &mut session.meta.lock().unwrap_or_else(|e| e.into_inner()).hibernated_ms,
        );
        // Its kept credential stays while the chat holds it (`keep_held_credential`): a woken
        // agent that crashes, or a daemon that ends before the wake's start, still has it.
        if was != 0 {
            self.save_meta(session);
        }
    }

    /// What asks for a hibernated session's agent: told to the wake's log (`wake_began`).
    /// Only the first cause counts until the wake is done.
    pub(super) fn wake_cause(&self, session: &Session, cause: &'static str) {
        if session.hibernated_at.load(Ordering::SeqCst) != 0 {
            session.wake_cause.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert(cause);
        }
    }

    /// Whether a start of `session`'s agent now is a wake from hibernation: its `resumed` record
    /// says so, and the transcript draws no row for it (`transcript.rs`).
    pub(super) fn waking(&self, session: &Session) -> bool {
        session.hibernated_at.load(Ordering::SeqCst) != 0
    }

    /// `record` (a `resumed` one) with `"wake": true` when the start is a wake (`waking`).
    pub(super) fn wake_marked(&self, session: &Session, mut record: Value) -> Value {
        if self.waking(session) {
            record.set("wake", json!(true));
        }
        record
    }

    /// A start of `session`'s agent begins (`ensure_child`): timed for hibernation wakes and for
    /// resuming existing sessions (`idle_governor::SLOW_RESUME_THRESHOLD_MS`).
    pub(super) fn wake_began(&self, session: &Session) -> WakeSpan {
        // Wall time (Unix ms) it hibernated at, kept across a restart; 0 when not stored yet.
        let (at, has_session) =
            session.read_meta(|m| (m.hibernated_ms, m.agent_session_id.is_some()));
        let hibernated = session.hibernated_at.load(Ordering::SeqCst) != 0;
        WakeSpan {
            began: std::time::Instant::now(),
            hibernated_at: hibernated.then_some(at),
            resuming: hibernated || has_session,
        }
    }

    /// The start `wake_began` timed ended: records resume duration for slow-resume idle retention,
    /// and logs hibernation wakes with their cause and duration. A failed wake stays hibernated.
    pub(super) fn wake_ended(
        self: &Arc<Self>,
        session: &Session,
        span: WakeSpan,
        failed: Option<&RpcError>,
    ) {
        let took_ms = u64::try_from(span.began.elapsed().as_millis()).unwrap_or(u64::MAX);
        if failed.is_none() && span.resuming {
            session.idle_rhythm.lock().unwrap_or_else(|e| e.into_inner()).record_resume_ms(took_ms);
            if took_ms >= super::idle_governor::SLOW_RESUME_THRESHOLD_MS {
                self.wake_idle_reaper();
            }
        }
        // `at`: the mark when the wake began (a stop meanwhile clears the session's).
        let Some(at) = span.hibernated_at else { return };
        let slept_secs = (at != 0).then(|| crate::store::now_ms().saturating_sub(at) / 1000);
        let cause = *session.wake_cause.lock().unwrap_or_else(|e| e.into_inner());
        let cause = cause.unwrap_or("request");
        match failed {
            None => {
                self.clear_hibernation(session);
                tracing::info!(session = %session.id, cause, took_ms, ?slept_secs, "woke");
                // What moved while it slept, written over the sleep's digest (`idle_digest.rs`).
                self.idle_digest(session, super::idle_digest::Moment::Wake);
            }
            Some(e) => {
                tracing::warn!(session = %session.id, cause, took_ms, ?slept_secs, "wake failed: {}", e.message)
            }
        }
    }

    /// A person typed into `session` (`_acpmux/typing` on, sent again every 5 s while typing goes
    /// on, cause `typing`) or opened it on screen (`_acpmux/attach` or `_acpmux/view` visible,
    /// cause `click`): its idle period starts again, and a hibernated session wakes now, so its
    /// agent is up by the time they send. Nothing for a session that was not hibernated, is
    /// closed, is watched (no agent until Take Over, `watch.rs`), or whose folder has no Trust
    /// answer (`warm.rs`); and no open wakes one an earlier daemon hibernated
    /// (`slept_before_this_daemon`): after a restart the viewers attach and show every chat they
    /// had open again, and each of those opens started a harness at once (8 on a 2-vCPU host,
    /// load 20, at every one of ten restarts in 42 minutes). Such a chat starts its agent for its
    /// next turn (a prompt, a queued one, a question), or when the person types into it, and
    /// shows its transcript, models and state from the store meanwhile. The wake runs on its own
    /// task under the stop count read here, so a Stop that comes first is never undone by it
    /// (`ensure_child`). A failure is logged and the prompt that follows starts the agent itself
    /// (and shows its error, with Retry, if that fails too).
    pub fn wake_for(self: &Arc<Self>, session: &Arc<Session>, web: bool, cause: &'static str) {
        // Use: a chat being typed into or opened does not hibernate meanwhile.
        self.touch(session);
        // A person's: the agent it starts suggests next prompts (`host_level.rs`).
        session.start_for.store(super::host_level::FOR_A_PERSON, Ordering::SeqCst);
        // The person asked for it: what a daemon start held in its protected folder goes on.
        self.release_protected_hold(session);
        if session.read_meta(|m| m.harness == crate::config::CLOUD_V2_PROFILE) {
            self.wake_cloud_v2(session, web, cause);
            return;
        }
        let stops = session.stops.load(Ordering::SeqCst);
        if session.hibernated_at.load(Ordering::SeqCst) == 0
            || session.status() == SessionStatus::Closed
            || session.read_meta(|m| m.watching.clone()).is_some()
            || self.stopping.load(Ordering::SeqCst)
        {
            return;
        }
        if cause == "click" && self.slept_before_this_daemon(session) {
            tracing::debug!(session = %session.id, "opened after a restart: wakes for its turn");
            return;
        }
        let hub = self.clone();
        let session = session.clone();
        self.scope.spawn_until_cancelled("wake-for-cause", async move {
            if !hub.folder_trusted(&session, web).await
                || session.stops.load(Ordering::SeqCst) != stops
                || session.status() == SessionStatus::Closed
            {
                return;
            }
            hub.wake_cause(&session, cause);
            let _ = hub.child_for_since(&session, stops).await;
        });
    }

    /// Wakes a `cloud-v2` chat's bridge (if hibernated) and sends `cloud_wake` so its remote Cloud
    /// machine starts waking as soon as the person focuses, opens or types into the chat, before
    /// the next prompt. Runs directly from the daemon on `_acpmux/attach`, `_acpmux/view`
    /// (attending) and `_acpmux/typing`, so focusing a workspace needs no pane gesture ticket.
    fn wake_cloud_v2(self: &Arc<Self>, session: &Arc<Session>, web: bool, cause: &'static str) {
        if session.status() == SessionStatus::Closed
            || self.stopping.load(Ordering::SeqCst)
            || session.moving().is_some()
            || session.read_meta(|m| m.watching.is_some() || m.agent_session_id.is_none())
        {
            return;
        }
        let hibernated = session.hibernated_at.load(Ordering::SeqCst) != 0;
        let now = self.clock_now();
        let prev = session.cloud_wake_at.load(Ordering::SeqCst);
        let in_cooldown = prev != 0 && now.saturating_sub(prev - 1) < CLOUD_V2_WAKE_EVERY_NS;
        if !hibernated && in_cooldown {
            return;
        }
        let stops = session.stops.load(Ordering::SeqCst);
        let hub = self.clone();
        let session = session.clone();
        self.scope.spawn_until_cancelled("wake-cloud-v2", async move {
            if !hub.folder_trusted(&session, web).await
                || session.stops.load(Ordering::SeqCst) != stops
                || session.status() == SessionStatus::Closed
                || session.moving().is_some()
            {
                return;
            }
            if session.hibernated_at.load(Ordering::SeqCst) != 0 {
                hub.wake_cause(&session, cause);
            }
            let child = match hub.child_for_since(&session, stops).await {
                Ok(child) => child,
                Err(e) => {
                    tracing::debug!(
                        session = %session.id,
                        cause,
                        "cloud-v2 wake: bridge unavailable: {}",
                        e.message
                    );
                    return;
                }
            };
            if session.stops.load(Ordering::SeqCst) != stops
                || session.status() == SessionStatus::Closed
                || session.moving().is_some()
            {
                return;
            }
            let Some(agent_sid) = session.read_meta(|m| m.agent_session_id.clone()) else {
                return;
            };
            let _use = session.harness_use.read().await;
            let attached =
                session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &child));
            if !attached {
                return;
            }
            let at = hub.clock_now();
            let mut last = session.cloud_wake_at.load(Ordering::SeqCst);
            loop {
                if last != 0 && at.saturating_sub(last - 1) < CLOUD_V2_WAKE_EVERY_NS {
                    return;
                }
                match session.cloud_wake_at.compare_exchange_weak(
                    last,
                    at.saturating_add(1),
                    Ordering::SeqCst,
                    Ordering::SeqCst,
                ) {
                    Ok(_) => break,
                    Err(actual) => last = actual,
                }
            }
            let params = json!({
                "sessionId": agent_sid,
                "configId": "cloud_wake",
                "value": cause,
            });
            match child
                .request_within(method::SESSION_SET_CONFIG_OPTION, params, CLOUD_V2_WAKE_TIMEOUT)
                .await
            {
                Some(Ok(_)) => {}
                Some(Err(e)) => {
                    tracing::debug!(session = %session.id, cause, "cloud-v2 wake: {}", e.message)
                }
                None => tracing::debug!(session = %session.id, cause, "cloud-v2 wake timed out"),
            }
        });
    }

    /// Whether `session` hibernated under an earlier daemon: its stored hibernation (wall time)
    /// is older than this daemon's start. One that hibernated under this daemon is newer.
    fn slept_before_this_daemon(&self, session: &Session) -> bool {
        let at = session.read_meta(|m| m.hibernated_ms);
        at != 0 && at < self.started_at
    }

    /// What keeps this daemon in use with no client (`daemon/unused_exit.rs`), or None: its
    /// startup, store and chat-log load or adoption still running, a peer link, a listener another machine reaches it by
    /// (the mesh relay, WireGuard, the tailnet, a WebSocket listener off loopback), an
    /// undelivered message or a watch, a running agent or agent host (adopted or not), a turn or
    /// anything one waits on, a background task, or a move to another machine under way.
    pub(crate) async fn in_use(&self) -> Option<&'static str> {
        // Still loading: queued prompts and cut turns the last daemon left resume from the chat
        // logs, and adoption reattaches running agents.
        if !self.startup_settled() {
            return Some("its startup");
        }
        // A link this daemon keeps to a peer may carry work for that peer's agents (the GitHub
        // broker, a relay): it never passes through `serve_connection_from` here.
        if !self.connected_peers().is_empty() {
            return Some("a peer link");
        }
        if self.mesh.get().is_some() {
            return Some("the mesh relay");
        }
        if self.wireguard.is_some() {
            return Some("WireGuard");
        }
        #[cfg(all(unix, feature = "tailnet"))]
        if self.tailnet_controller.get().is_some_and(|c| c.node().is_some()) {
            return Some("the tailnet listener");
        }
        let listen = self.config.read().await.websocket.as_ref().map(|w| w.listen.clone());
        if listen.is_some_and(|l| !on_loopback(&l)) {
            return Some("a WebSocket listener off loopback");
        }
        if self.outbox.unsettled() > 0 {
            return Some("an undelivered message");
        }
        if !self.watches.is_empty() {
            return Some("a watch");
        }
        for session in self.sessions() {
            // A move to another machine not yet committed or aborted: its watch still settles
            // it, and the chat stays frozen here until it does (`transfer_watch.rs`).
            if session.moving().is_some() && session.read_meta(|m| m.moved_to.clone()).is_none() {
                return Some("a move under way");
            }
            // A child being published or ended holds the lock: counted as running.
            if session.child.try_lock().map(|c| c.is_some()).unwrap_or(true) {
                return Some("a running agent");
            }
            if self.turn_at_work(&session) {
                return Some("a turn");
            }
            if self.bg_running(&session) {
                return Some("a background task");
            }
        }
        // An agent host still running, adopted or not, would lose its daemon; records that
        // cannot be read may hide one.
        let live = tokio::task::spawn_blocking(Self::read_live_host_sessions).await.ok().flatten();
        if live.is_none_or(|live| !live.is_empty()) {
            return Some("an agent host");
        }
        None
    }
}

impl Hub {
    /// Whether this daemon's startup has settled: the store and chat logs are loaded, startup
    /// ran and adoption reattached the agents that outlived the last daemon. Until then a turn
    /// a surviving agent host still runs, or a cut turn about to resume, is not counted yet.
    pub(crate) fn startup_settled(&self) -> bool {
        self.store_loaded()
            && *self.startup_ready.borrow()
            && *self.adoption_ready.borrow()
            && *self.logs_ready.borrow()
    }

    /// A turn or anything one waits on: running (by acpmux or by the harness), queued, a
    /// permission or question pending, an agent request on its way, or a continuation of a cut
    /// turn still due.
    fn turn_at_work(&self, session: &Session) -> bool {
        session.turn().is_some()
            || session.harness_turn.load(Ordering::SeqCst)
            || session.queued() > 0
            || !session.pending_permissions().is_empty()
            || session.asks_in_flight.load(Ordering::SeqCst) > 0
            || session.agent_requests.load(Ordering::SeqCst) > 0
            || self.continuation_pending(session)
    }

    /// This daemon's own sessions at work: a turn or anything one waits on, a background task
    /// running, a background process the harness started (a Claude background shell) still
    /// running, a background subagent or sub-session at work, or a move off this machine under
    /// way. A Cloud machine counts them as open sessions in its activity report
    /// (`daemon/cloud_activity.rs`), so it is never paused for idleness mid-turn, mid-move or
    /// under a command a turn left running. Reads each chat's background-task and process
    /// records, so call it off the async workers.
    #[cfg(test)]
    pub(crate) fn sessions_at_work(&self) -> usize {
        let now = crate::store::now_ms();
        self.sessions().iter().filter(|s| self.at_work(s, now).is_some()).count()
    }

    /// Each of this daemon's own sessions at work ([`Self::sessions_at_work`]) with what holds
    /// it, for the Cloud activity report's phases (`daemon/cloud_activity.rs`). Reads the same
    /// records, so call it off the async workers as well.
    pub(crate) fn sessions_at_work_detail(&self) -> Vec<SessionAtWork> {
        self.sessions_at_work_detail_at(crate::store::now_ms())
    }

    /// [`Self::sessions_at_work_detail`] as of `now_ms` (Unix ms), the time an agent's pending
    /// timer is read against (`agent_timer.rs`).
    pub(crate) fn sessions_at_work_detail_at(&self, now_ms: u64) -> Vec<SessionAtWork> {
        self.sessions().iter().filter_map(|s| self.at_work(s, now_ms)).collect()
    }

    /// What holds `session` at work at `now_ms`, or None when nothing does.
    pub(super) fn at_work(&self, session: &Session, now_ms: u64) -> Option<SessionAtWork> {
        let turn = self.turn_at_work(session);
        let subagents =
            session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running();
        let below = session.work_below_since.lock().map_or(true, |v| *v != 0);
        let processes = self.running_processes(session) + self.bg_running_count(session);
        // A move off this machine not yet committed or aborted: the chat stays frozen here until
        // its watch settles it, so a pause now would strand it mid-move.
        // Auto's own freeze is no move: a chat another holder runs has no work here.
        let moving = session.moving().is_some_and(|mark| mark != super::AUTO_AWAY)
            && session.read_meta(|m| m.moved_to.clone()).is_none();
        // A timer its agent set that has not fired: the machine must be up when it is due.
        let timer = self.pending_timer(session, now_ms);
        if !(turn || subagents > 0 || below || processes > 0 || moving || timer.is_some()) {
            return None;
        }
        Some(SessionAtWork {
            id: session.id.clone(),
            turn,
            person: !session.pending_permissions().is_empty()
                || session.asks_in_flight.load(Ordering::SeqCst) > 0,
            processes,
            below: subagents > 0 || below,
            shown: self.shown(session),
            timer,
        })
    }
}

/// Timing context for one `ensure_child` start ([`Hub::wake_began`], [`Hub::wake_ended`]).
pub(super) struct WakeSpan {
    began: std::time::Instant,
    hibernated_at: Option<u64>,
    resuming: bool,
}

/// One session at work and what holds it ([`Hub::sessions_at_work_detail`]).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct SessionAtWork {
    pub id: String,
    /// A turn runs or waits ([`Hub::turn_at_work`]).
    pub turn: bool,
    /// The turn waits on the person: a permission or a question is pending.
    pub person: bool,
    /// Processes the agent left running outside its turn's own tool calls: the harness's
    /// background shells and this chat's background tasks.
    pub processes: usize,
    /// A background subagent or sub-session is at work.
    pub below: bool,
    /// An attached client shows the chat.
    pub shown: bool,
    /// A timer its agent set has not fired yet (`agent_timer.rs`).
    pub timer: Option<super::agent_timer::PendingTimer>,
}

/// Whether a listen address (`127.0.0.1:47811`, `[::1]:0`, `localhost:8080`) is loopback only;
/// one that does not parse is not.
fn on_loopback(listen: &str) -> bool {
    listen.parse::<std::net::SocketAddr>().is_ok_and(|a| a.ip().is_loopback())
        || listen.strip_prefix("localhost:").is_some_and(|port| port.parse::<u16>().is_ok())
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "idle_tests.rs"]
mod idle_tests;
// Compact an idle Claude chat before its prompt cache expires.
#[path = "cache_compact.rs"]
pub(super) mod cache_compact;
