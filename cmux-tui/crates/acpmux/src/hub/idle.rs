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

use super::*;
use cmux_json::JsonSet as _;
use futures::StreamExt as _;

/// Records that restart no idle period (`Hub::append`): usage (`usage_view.rs`), host
/// takeback (`hosts.rs`), read marks (`seen.rs` `mark_seen`), else read chats never slept.
pub(super) fn bookkeeping(dir: &str, kind: &str, msg: &Value) -> bool {
    dir == "mux"
        && (kind == super::usage_view::RECORD_KIND
            || kind == "host_adopted"
            || (kind == "status" && msg.get("read") == Some(&Value::Bool(true)))
            // Daemon task rows (`bg_registry.rs`) never wake the chat; a `notify` one reports in its
            // own turn.
            || (kind == "process_update"
                && msg.pointer("/process/daemonTask") == Some(&Value::Bool(true))))
}

/// How many due harnesses one idle pass ends at once (`stop_idle_children`).
const IDLE_EXITS_AT_ONCE: usize = 16;

/// Quiet time before the idle pass ends a `respawn_when_quiet` agent; a busy pass resets
/// it, so one gate check per period.
const QUIET_RESPAWN: std::time::Duration = std::time::Duration::from_secs(30);

/// [`QUIET_RESPAWN`], or debug `ACPMUX_TEST_QUIET_RESPAWN_MS`.
pub(super) fn quiet_respawn() -> std::time::Duration {
    #[cfg(debug_assertions)]
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_QUIET_RESPAWN_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        return std::time::Duration::from_millis(ms);
    }
    QUIET_RESPAWN
}

/// Agent request, read to task end (`Session::agent_requests`).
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

    /// Whether work below `session` would end with its harness (`workingBelow`, which idle app
    /// updates wait for). Read under `turn_lock`, `harness_use` and `spawn_lock` leases; a turn
    /// or permission `hosts.rs` `recover_work` rebuilt counts as live.
    pub(super) fn holds_work_below(&self, session: &Session) -> bool {
        // Its own processes die with it, so not idle;
        // `bg_tasks.rs` tasks outlive it.
        self.any_process_running(session) || Self::work_below_but_shells(session)
    }

    /// [`Self::holds_work_below`] apart from the harness's own background shells.
    fn work_below_but_shells(session: &Session) -> bool {
        // A background subagent, which the harness's exit would end too.
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running() > 0
            // A sub-session or background subagent at work (`work_below.rs`).
            || session.work_below_since.lock().is_ok_and(|v| *v != 0)
    }

    /// `Some(empty)` if [`Self::sleep_eligible`]; `adaptive-v1`: `Some(waits)`
    /// when only wait shells hold it (`wait_handoff.rs`).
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

    /// [`Self::holds_work_below`] for a summary (`workingBelow`) from the already-read process
    /// table, never a log scan: scanning an archived chat undid its cold archive
    /// (`cold_archive.rs`). An unread table counts none.
    pub(super) fn holds_work_below_read(&self, session: &Session) -> bool {
        self.running_processes_read(session) > 0
            || session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running() > 0
            || session.work_below_since.lock().is_ok_and(|v| *v != 0)
    }

    /// What keeps the harness up at its idle deadline. `static`: [`Self::holds_work_below`].
    /// `adaptive-v1`: only what its exit ends (own processes, background subagents); sub-session
    /// children outlive it, and what they send is a prompt that wakes it (`subsession_results.rs`).
    /// `shells`: `false` only when all may be handed off as waits (`wait_handoff.rs`).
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

    /// [`Self::idle_eligible`], but a continuation due past `idle_governor::FAR_RESUME`
    /// sleeps; its prompt wakes it.
    pub(super) fn sleep_eligible(&self, session: &Session) -> bool {
        self.eligible(session, true, false, false, true)
    }

    /// A firing retry may replace its stale proxy; only its own continuation gate is skipped.
    pub(super) fn retry_restart_eligible(&self, session: &Session) -> bool {
        self.eligible(session, false, true, false, true)
    }

    /// The next prompt owns the turn; the queue passes in order to the new child.
    pub(super) fn prompt_restart_eligible(&self, session: &Session) -> bool {
        self.eligible(session, false, false, true, true)
    }

    /// With retries disabled, a stale retry mark can't fire, so it mustn't block a required
    /// quiet restart.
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
        // Rate-held: sleeps with its queue; the hold's timer wakes it (`rate_hold.rs`).
        let sleeps_held = self.sleeps_through_hold(session);
        let required_restart = session.respawn_required.load(Ordering::SeqCst)
            && session.respawn_when_quiet.load(Ordering::SeqCst);
        !self.stopping.load(Ordering::SeqCst)
            && matches!(session.status(), SessionStatus::Ready | SessionStatus::Idle)
            && session.turn().is_none()
            && !session.harness_turn.load(Ordering::SeqCst)
            && session.asks_in_flight.load(Ordering::SeqCst) == 0
            && !self.secrets.waiting_in(&session.id)
            // A firing continuation's aside entries stay queued till it succeeds: counting them
            // deadlocks a quiet handoff.
            && (claimed_prompt
                || session.queued() == 0
                || sleeps_held
                || (firing_retry && {
                    let queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
                    // `queued()` counts prompts awaiting the turn lock too; exempt only fully held queues.
                    queue.len() as u64 == session.queued() && queue.iter().all(|q| q.aside())
                }))
            && session.pending_permissions().is_empty()
            && !self.idle_holds_work(session, shells)
            // Nor with an agent request pending.
            && session.agent_requests.load(Ordering::SeqCst) == 0
            // Nor a due retry (`auto_resume.rs`).
            && (firing_retry
                || !self.continuation_pending(session)
                || self.retries_disabled()
                || required_restart
                || sleeps_held
                || (far_resume_sleeps
                    && self.continuation_waits_far(session, super::idle_governor::FAR_RESUME)))
            // Nor a pending /loop timer: exit ends it (`agent_timer.rs`).
            && self.pending_timer(session, crate::store::now_ms()).is_none()
            // Unstored Claude chat that did work would wake fresh (`claude_resume_refusal`);
            // errors-only may sleep (cmux#48917).
            && !session.meta().keeps_unstored_awake()
    }

    /// A chat kept awake as unstored (`SessionMeta::keeps_unstored_awake`) but in its Claude
    /// store: flags clear, so it sleeps. Claude stores while streaming, so a failed first turn
    /// (429, sign-out) is usually stored; one stayed awake 14 h.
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

    /// An orphaned host's exit (`agent_host::OrphanExit`, `LaunchServers::orphan_exit`): after
    /// max([`crate::agent_host::ORPHAN_IDLE`], idle period); never if `ACPMUX_IDLE_CHILD_SECS=0`.
    pub(super) fn orphan_exit(&self) -> Option<crate::agent_host::OrphanExit> {
        let idle = (*self.idle_child.lock().unwrap_or_else(|e| e.into_inner()))?;
        #[cfg_attr(not(debug_assertions), allow(unused_mut))]
        let mut wait = idle.max(crate::agent_host::ORPHAN_IDLE);
        // Debug-only test seam: replaces the wait for integration tests.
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

    /// Daemon stopping: the reaper never stops a harness again.
    pub fn stop_idle_reaper(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        self.peer_notices_stop.send_replace(true);
        // Stop peer warming (`peer_snapshot/warm.rs`).
        self.peer_snapshots.stop_warming();
        self.idle_wake.notify_one();
    }

    /// Restart the agent once quiet: host moves (`host_level.rs` `host_moves`) after
    /// [`quiet_respawn`], unlogged, under every idle gate; next prompt starts it.
    pub(super) fn respawn_when_quiet(self: &Arc<Self>, session: &Session) {
        if !session.respawn_when_quiet.swap(true, Ordering::SeqCst) {
            session.state_seq.fetch_add(1, Ordering::SeqCst);
            self.events.row_changed(session);
        }
        self.wake_idle_reaper();
    }

    /// A quiet restart the next prompt needs; shares the quiet mark with idle restarts.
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
            hub.evict_idle_chats();
            hub.evict_over_cap();
        }
    }

    /// When the first live child's idle period ends, on the hub clock.
    pub(super) fn next_idle_deadline(&self) -> Option<std::time::Duration> {
        let idle = (*self.idle_child.lock().unwrap())?;
        // Unsorted: runs on every reaper wake; sorting all ~3,000 chats was O(N log N).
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
        // Shutdown owns every child; never end one here.
        let _pass = self.idle_pass.lock().await;
        if self.stopping.load(Ordering::SeqCst) {
            return;
        }
        let Some(idle) = *self.idle_child.lock().unwrap() else { return };
        let now = self.clock_now();
        // Per-session period (`host_level.rs`, `residency.rs`).
        let period = |s: &Session| self.idle_period_for(s, idle).as_nanos() as u64;
        // Only due sessions sorted, newest first.
        let due = newest_first(
            self.live_session_handles()
                .into_iter()
                .filter(|s| s.last_active.load(Ordering::Relaxed).saturating_add(period(s)) <= now)
                .collect(),
        );
        // Concurrent: each exit waits tens of ms; serially 1,000 took minutes (cmux#43143).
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
        // Ask a recap first (`away_recap.rs`); run armed compaction now while cache is warm
        // (`cache_compact.rs`).
        if busy
            || self.idle_ready(&session).is_none()
            || self.recap_before_sleep(&session)
            || self.cache_compact_before_reap(&session)
        {
            self.touch(&session);
            return;
        }
        // MCP config files (`idle_census.rs`).
        let Some(child) = session.child.lock().await.clone() else { return };
        let sidecars = self.sidecars(&session, &child).await;
        // Held till it ends: nothing new starts; anything started keeps it.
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
        // Only reported work may die with it; handoff waits count (`idle_census.rs`).
        let handing = self.idle_ready(&session).is_some_and(|h| !h.is_empty());
        let census = self.idle_census(child.pid, sidecars, handing).await;
        if !matches!(census, super::idle_census::Census::Clear) {
            self.note_refusal(&session, &census);
            // Blocked now: wait the normal period.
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
        // Closed link: end its host with the nonce proof.
        let link_lost = child.host_record().is_some() && !child.is_alive().await;
        // Marked before it ends: a wake during the end waits on our spawn lock. Activity between
        // the deadline read and the mark sees the mark or moves `last_active` (re-read, SeqCst):
        // then it stays up. Inbound already queued (a self-started turn, `system/init`) is drained
        // first and every gate re-read.
        let seen = session.last_active.load(Ordering::SeqCst);
        // Read first: its end clears the mark.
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
        if !self.hibernate_held(&session, link_lost, Some(seen), None).await {
            return;
        }
        // Waits continue in the daemon (`wait_handoff.rs`).
        self.start_handoffs(&session, ready.unwrap_or_default()).await;
        if moving {
            self.host_move_settled(&session);
        }
        drop((turn, using, spawning));
        // RFD 0158 §10 (`idle_digest.rs`).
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

    /// Hibernates the harness under the caller's `turn_lock`, `harness_use`, `spawn_lock` (idle
    /// pass, `pause.rs`): marked first so a click wakes it; the stored mark survives restarts;
    /// record and agent session id stay for resume. `seen`: activity read (moved: stays up).
    /// `link_lost`: end host with nonce proof. False if not hibernated.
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
        // Stopped meanwhile (`kill` clears the mark): no hibernation. Held leases block Stop and
        // wake till stored.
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
        // Keep login (`kept_credential.rs`).
        self.keep_hibernated_credential(session);
        // `mcp_gateway.rs` server goes too.
        crate::mcp_gateway::hibernated(&session.id);
        true
    }

    /// Not hibernated anymore: mark, wake cause, stored flag go.
    pub(super) fn clear_hibernation(&self, session: &Session) {
        session.hibernated_at.store(0, Ordering::SeqCst);
        session.wake_cause.lock().unwrap_or_else(|e| e.into_inner()).take();
        let was = std::mem::take(
            &mut session.meta.lock().unwrap_or_else(|e| e.into_inner()).hibernated_ms,
        );
        if was != 0 {
            self.save_meta(session);
            crate::kept_credential::forget(&session.id);
        }
    }

    /// Records a wake's cause for `wake_began`; first one wins.
    pub(super) fn wake_cause(&self, session: &Session, cause: &'static str) {
        if session.hibernated_at.load(Ordering::SeqCst) != 0 {
            session.wake_cause.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert(cause);
        }
    }

    /// A start now is a wake (`resumed` record; no row in `transcript.rs`).
    pub(super) fn waking(&self, session: &Session) -> bool {
        session.hibernated_at.load(Ordering::SeqCst) != 0
    }

    pub(super) fn wake_marked(&self, session: &Session, mut record: Value) -> Value {
        if self.waking(session) {
            record.set("wake", json!(true));
        }
        record
    }

    /// An agent start (`ensure_child`); timed if a wake.
    pub(super) fn wake_began(&self, session: &Session) -> Option<(std::time::Instant, u64)> {
        // Unix ms, stored; 0 if not yet.
        let at = session.read_meta(|m| m.hibernated_ms);
        (session.hibernated_at.load(Ordering::SeqCst) != 0).then(|| (std::time::Instant::now(), at))
    }

    /// Logs the wake's cause and time; a failed one stays hibernated.
    pub(super) fn wake_ended(
        &self,
        session: &Session,
        began: Option<(std::time::Instant, u64)>,
        failed: Option<&RpcError>,
    ) {
        // `at`: the mark when the wake began (a stop meanwhile clears the session's).
        let Some((began, at)) = began else { return };
        let took_ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
        let slept_secs = (at != 0).then(|| crate::store::now_ms().saturating_sub(at) / 1000);
        let cause = *session.wake_cause.lock().unwrap_or_else(|e| e.into_inner());
        let cause = cause.unwrap_or("request");
        match failed {
            None => {
                self.clear_hibernation(session);
                tracing::info!(session = %session.id, cause, took_ms, ?slept_secs, "woke");
                // Wake digest (`idle_digest.rs`).
                self.idle_digest(session, super::idle_digest::Moment::Wake);
            }
            Some(e) => {
                tracing::warn!(session = %session.id, cause, took_ms, ?slept_secs, "wake failed: {}", e.message)
            }
        }
    }

    /// A person typed (`_acpmux/typing`, resent every 5 s, cause `typing`) or opened `session`
    /// (`_acpmux/attach`/`_acpmux/view` visible, cause `click`): its idle period restarts and a
    /// hibernated one wakes now. Not for one closed, watched (`watch.rs`), lacking a Trust answer
    /// (`warm.rs`), or, on open, hibernated by an earlier daemon (`slept_before_this_daemon`):
    /// viewers reopening after restarts started a harness each (8 on a 2-vCPU host, load 20,
    /// at each of ten restarts in 42 minutes). Its own task runs the wake; an earlier Stop wins
    /// (`ensure_child`). Failure is logged; the next prompt starts the agent (error with Retry).
    pub fn wake_for(self: &Arc<Self>, session: &Arc<Session>, web: bool, cause: &'static str) {
        // Use: a chat being typed into or opened does not hibernate meanwhile.
        self.touch(session);
        // A person's: the agent it starts suggests next prompts (`host_level.rs`).
        session.start_for.store(super::host_level::FOR_A_PERSON, Ordering::SeqCst);
        // Asked for: release protected hold.
        self.release_protected_hold(session);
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

    /// Hibernated under an earlier daemon (stored time before our start).
    fn slept_before_this_daemon(&self, session: &Session) -> bool {
        let at = session.read_meta(|m| m.hibernated_ms);
        at != 0 && at < self.started_at
    }

    /// Why the daemon is in use clientless (`daemon/unused_exit.rs`): startup, a peer link, a
    /// remote listener (mesh, WireGuard, tailnet, non-loopback WebSocket), pending message or
    /// watch, agent or host, turn, task, or move.
    pub(crate) async fn in_use(&self) -> Option<&'static str> {
        // Still loading: resumes and adoption pending.
        if !self.startup_settled() {
            return Some("its startup");
        }
        // A peer link may carry peers' agents' work (GitHub broker, relay).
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
            // Move pending: frozen till its watch settles (`transfer_watch.rs`).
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
        // Live host (or unreadable records) would be orphaned.
        let live = tokio::task::spawn_blocking(Self::read_live_host_sessions).await.ok().flatten();
        if live.is_none_or(|live| !live.is_empty()) {
            return Some("an agent host");
        }
        None
    }
}

impl Hub {
    /// Store and logs loaded, startup ran, adoption done; until then, surviving turns and
    /// pending resumes aren't counted.
    pub(crate) fn startup_settled(&self) -> bool {
        self.store_loaded()
            && *self.startup_ready.borrow()
            && *self.adoption_ready.borrow()
            && *self.logs_ready.borrow()
    }

    /// A turn running, queued, or awaited (permission, request, due continuation).
    fn turn_at_work(&self, session: &Session) -> bool {
        session.turn().is_some()
            || session.harness_turn.load(Ordering::SeqCst)
            || session.queued() > 0
            || !session.pending_permissions().is_empty()
            || session.asks_in_flight.load(Ordering::SeqCst) > 0
            || session.agent_requests.load(Ordering::SeqCst) > 0
            || self.continuation_pending(session)
    }

    /// Own sessions at work (turn, background task/process/subagent, outbound move). Cloud reports
    /// them as open sessions (`daemon/cloud_activity.rs`) so it never pauses mid-work. Reads
    /// records: call off the async workers.
    #[cfg(test)]
    pub(crate) fn sessions_at_work(&self) -> usize {
        let now = crate::store::now_ms();
        self.sessions().iter().filter(|s| self.at_work(s, now).is_some()).count()
    }

    /// [`Self::sessions_at_work`] with each hold, for Cloud phases; off async workers too.
    pub(crate) fn sessions_at_work_detail(&self) -> Vec<SessionAtWork> {
        self.sessions_at_work_detail_at(crate::store::now_ms())
    }

    /// As of `now_ms`, for pending timers (`agent_timer.rs`).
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
        // An uncommitted move: a pause would strand it. Auto's freeze (`AUTO_AWAY`) is no move.
        let moving = session.moving().is_some_and(|mark| mark != super::AUTO_AWAY)
            && session.read_meta(|m| m.moved_to.clone()).is_none();
        // Unfired agent timer: stay up for it.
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

/// One session at work and what holds it ([`Hub::sessions_at_work_detail`]).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct SessionAtWork {
    pub id: String,
    /// A turn runs or waits ([`Hub::turn_at_work`]).
    pub turn: bool,
    /// The turn waits on the person: a permission or a question is pending.
    pub person: bool,
    /// Harness background shells and this chat's background tasks.
    pub processes: usize,
    /// A background subagent or sub-session is at work.
    pub below: bool,
    /// An attached client shows the chat.
    pub shown: bool,
    /// A timer its agent set has not fired yet (`agent_timer.rs`).
    pub timer: Option<super::agent_timer::PendingTimer>,
}

/// Loopback-only listen address; unparsable is not.
fn on_loopback(listen: &str) -> bool {
    listen.parse::<std::net::SocketAddr>().is_ok_and(|a| a.ip().is_loopback())
        || listen.strip_prefix("localhost:").is_some_and(|port| port.parse::<u16>().is_ok())
}

#[cfg(test)]
#[path = "idle_tests.rs"]
mod idle_tests;
// Compact an idle Claude chat before its prompt cache expires.
#[path = "cache_compact.rs"]
pub(super) mod cache_compact;
