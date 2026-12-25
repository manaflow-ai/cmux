//! Part of `Hub`; see `hub/mod.rs`. Stopping every agent when the daemon
//! stops: detach agents under hosts, or end them (`_acpmux/shutdown endAgents`).

use super::*;

/// The shutdown's decision about hosted agents (`Hub::shutdown_plan`).
#[derive(Default)]
pub(crate) struct ShutdownPlan {
    /// The shutdown read this plan; it can no longer change.
    started: bool,
    end_agents: bool,
    keep: std::collections::HashSet<String>,
}

/// How long the hub's own tasks, and its peers', get to end once cancelled at shutdown
/// (`Hub::close_owned_tasks`).
/// The daemon's hard stop budget. A peer that ignores cancellation is aborted at this boundary;
/// it must never serialize the next daemon's start behind remote links.
pub(crate) const OWNED_TASKS_CLOSE: std::time::Duration = std::time::Duration::from_secs(1);

impl Hub {
    /// The coming shutdown ends hosted agents too (the app's Quit
    /// Everything), except those of the sessions in `keep` (the app's Home
    /// Chief), which detach; without it a shutdown detaches every one.
    /// Refused once a shutdown has started: it already handed the agents
    /// off, and nothing would end them.
    pub fn end_agents_at_shutdown(
        &self,
        keep: std::collections::HashSet<String>,
    ) -> Result<(), RpcError> {
        let mut plan = self.shutdown_plan.lock().unwrap();
        if plan.started {
            return Err(RpcError::internal(
                "the daemon is already shutting down and hands its agents off; endAgents comes too late",
            ));
        }
        plan.end_agents = true;
        plan.keep = keep;
        Ok(())
    }

    /// The shutdown has begun (it read its plan): no agent may start from
    /// here on, or it would outlive the daemon with nothing to end it.
    /// Whether a shutdown began that hands `session`'s agent to the next daemon (no `endAgents`
    /// for it): a turn its agent's end cuts from now on is that daemon's to continue
    /// (`restart_resume.rs`). The shutdown ends or detaches agents only after `started` is set, so
    /// an end it caused reads this true. One read true may also have come on its own just before:
    /// that turn was cut too, and the next daemon continues it as this one would have.
    pub(crate) fn hands_off(&self, session: &Session) -> bool {
        let plan = self.shutdown_plan.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        plan.started && (!plan.end_agents || plan.keep.contains(&session.id))
    }

    /// `f`, unless a shutdown began, under the shutdown's plan: the shutdown begins wholly before
    /// or after it. For a record the next daemon acts on (a scheduled retry, `auto_resume.rs`),
    /// which a check before writing it would leave to a shutdown beginning in between.
    pub(super) fn before_shutdown<T>(&self, f: impl FnOnce() -> T) -> Option<T> {
        let plan = self.shutdown_plan.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        (!plan.started).then(f)
    }

    /// Whether the shutdown that began ends hosted agents (Quit Everything, `endAgents`): its
    /// plan is fixed once [`Self::begin_shutdown`] ran. The daemon gives such a shutdown the
    /// time its agents' ends take (`daemon::shutdown_budget`).
    pub(crate) fn ends_agents_at_shutdown(&self) -> bool {
        self.shutdown_plan.lock().unwrap_or_else(std::sync::PoisonError::into_inner).end_agents
    }

    pub(crate) fn shutting_down(&self) -> bool {
        // A poisoned plan still says whether the shutdown began.
        self.shutdown_plan.lock().unwrap_or_else(std::sync::PoisonError::into_inner).started
    }

    /// The hub's own tasks end, after its agents (`daemon.rs`). Stop every peer first so a
    /// reconnect cannot reopen while its scope is being joined, then cancel and join all peer
    /// scopes and the hub scope in parallel under one absolute deadline. A task still running
    /// then is aborted and named at warn.
    #[allow(dead_code, reason = "the standalone hub shutdown bench uses the default budget")]
    pub(crate) async fn close_owned_tasks(&self) -> Vec<cmux_scope::CloseReport> {
        self.close_owned_tasks_until(tokio::time::Instant::now() + OWNED_TASKS_CLOSE).await
    }

    /// [`Self::close_owned_tasks`] with the daemon's already-running absolute shutdown deadline.
    /// This prevents a late task close from extending the one-second handoff budget.
    pub(crate) async fn close_owned_tasks_until(
        &self,
        deadline: tokio::time::Instant,
    ) -> Vec<cmux_scope::CloseReport> {
        let peers: Vec<_> = self.peers.load().values().cloned().collect();
        // Cancellation alone is insufficient for a peer's ssh child: `stop` also kills the
        // tunnel, which prevents the retry loop from opening another link during handoff.
        for peer in &peers {
            peer.stop();
        }
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        let (reports, hub_report) = tokio::join!(
            futures::future::join_all(peers.iter().map(|peer| peer.close_tasks(left))),
            self.scope.close(left),
        );
        let mut reports = reports;
        reports.push(hub_report);
        for report in &reports {
            if report.joined() {
                tracing::debug!("{report}");
            } else {
                tracing::warn!("{report}");
            }
        }
        reports
    }

    /// SIGKILL to the process group of every agent this daemon runs as its own child, for the
    /// stop's hard exit (`daemon/stop_watchdog.rs`): the process ends right after, and nothing
    /// else would end them. An agent under a host stays, for the next daemon to adopt. Waits for
    /// no lock, since the stop that holds one is the stop that did not end: a session whose lock
    /// is held is skipped, and a child the shutdown already took to end (`end_sessions`) is not
    /// seen here. Returns how many it signalled.
    pub(crate) fn kill_children_at_exit(&self) -> usize {
        let Ok(sessions) = self.sessions.try_lock() else { return 0 };
        let mut killed = 0;
        for session in sessions.values() {
            let Ok(slot) = session.child.try_lock() else { continue };
            let direct = slot.as_ref().filter(|child| child.host_record().is_none());
            // Never group 0 or 1: those name this daemon's own group and every process.
            let group = direct.and_then(|child| child.pid).filter(|group| *group > 1);
            let Some(group) = group.and_then(|group| i32::try_from(group).ok()) else { continue };
            // SAFETY: killpg takes a process group id and a signal; the group is this daemon's
            // own child's, which it has not reaped (its `ChildAgent` is still in its slot).
            #[cfg(unix)]
            unsafe {
                libc::killpg(group, libc::SIGKILL);
            }
            // Off Unix an agent's job ends with the daemon that holds it (`job.rs`).
            killed += usize::from(cfg!(unix) && group > 1);
        }
        killed
    }

    /// Fences new turns and automatic continuations before transports begin draining.
    pub(crate) fn begin_shutdown(&self) {
        self.start_shutdown();
        self.wake_start_retries();
        // Stop reconnecting at the fence, not after the session drain: otherwise a peer
        // could reopen ssh throughout the entire shutdown grace.
        for peer in self.peers.load().values() {
            peer.stop();
        }
    }

    /// Marks the shutdown begun, under the lock an unstarted turn's end is decided and written
    /// under (`start_retry.rs` `fail_unless_shutdown_settles`): that end is wholly before the
    /// shutdown began, or sees it. Returns the plan's `end_agents` and `keep`.
    fn start_shutdown(&self) -> (bool, std::collections::HashSet<String>) {
        let (end_agents, keep) = {
            let _ends = self.settled_by_shutdown.write().unwrap_or_else(|e| e.into_inner());
            let mut plan = self.shutdown_plan.lock().unwrap_or_else(|e| e.into_inner());
            plan.started = true;
            (plan.end_agents, plan.keep.clone())
        };
        let ids: Vec<String> = self.sessions().into_iter().map(|s| s.id.clone()).collect();
        super::steer_end::mark_handoffs_for_handoff(&ids, end_agents, &keep);
        (end_agents, keep)
    }

    /// Stop every agent at once and save. Each agent's process group gets
    /// SIGTERM, then SIGKILL after `SHUTDOWN_GRACE`; every wait here has a
    /// deadline, so this returns within about `SHUTDOWN_GRACE` + 1 s.
    /// Agents under hosts are detached and keep running, unless
    /// `end_agents_at_shutdown` asked to end them: then they end through
    /// their host (else by nonce proof), and a turn in progress is recorded
    /// as cancelled. Returns how many hosted agents it left running for the
    /// next daemon (the local router stays for them).
    pub async fn shutdown_all(&self) -> usize {
        self.shutdown_all_with_auto_resume(false).await
    }

    /// Shutdown for a supervisor handoff: keep durable provider retries so the next daemon
    /// restores them at their recorded reset deadline.
    pub(crate) async fn shutdown_all_with_auto_resume(&self, preserve_auto_resume: bool) -> usize {
        // Pooled sessions are hidden, never user sessions: they end with the
        // daemon, alongside the sessions below.
        let ((), kept) =
            tokio::join!(self.stop_pool(), self.shutdown_sessions(preserve_auto_resume, true));
        // Its tasks' ends are the next daemon's to send (`bg_notify_resume`).
        self.bg_unwatch_all();
        self.seal();
        kept
    }

    /// The session part of a daemon handoff. Persistence is a separate, unconditional step:
    /// timing out this work must never skip closing the store, cost ledger or audit writer.
    pub(crate) async fn shutdown_for_handoff(&self, preserve_auto_resume: bool) -> usize {
        let ((), kept) =
            tokio::join!(self.stop_pool(), self.shutdown_sessions(preserve_auto_resume, false),);
        kept
    }

    /// Keep the normal store fence and drains, off the runtime and in parallel. Returns only
    /// once all three have finished writing: a writer past `deadline` is warned about and then
    /// waited for, since the daemon holds its home lock and stays alive until this returns
    /// (`daemon.rs`), and an exit under a writer loses what it had yet to write (Codex review
    /// of #42296).
    pub(crate) async fn persist_for_handoff(self: Arc<Self>, deadline: tokio::time::Instant) {
        // Cancelling session cleanup may have dropped its metadata task handle. The blocking
        // index read still owns the sessions it will publish; include them before the fence.
        let began = std::time::Instant::now();
        self.wait_store().await;
        let store_wait = began.elapsed();
        let (metadata_done, metadata_saved) = tokio::sync::oneshot::channel::<()>();
        let store = {
            let hub = self.clone();
            tokio::task::spawn_blocking(move || {
                let mut steps = Vec::with_capacity(6);
                let mut at = std::time::Instant::now();
                let mut lap = |name: &'static str| {
                    steps.push((name, at.elapsed()));
                    at = std::time::Instant::now();
                };
                for session in hub.sessions() {
                    // A cancelled async log loader can leave its blocking restore running.
                    // It may append recovered events and save metadata: join that chat's
                    // restore before draining it. Shutdown prevents new restores under this
                    // lock, so earlier chats cannot start writing again before the seal.
                    let _restored = session.log_load.lock().unwrap_or_else(|e| e.into_inner());
                    let _ = hub.store_deferred(&session);
                    // Every mutation already queued its snapshot. Wait for those writes;
                    // rewriting every unchanged chat adds one durable commit per chat.
                    if let Err(error) = hub.meta_barrier(&session) {
                        tracing::error!(session = %session.id, "save meta at shutdown: {error}");
                    }
                }
                // Saving a changed title/repository also updates its ledger entry. Close
                // that writer after these updates, while the store seals independently.
                lap("chat metadata");
                let _ = metadata_done.send(());
                hub.store.seal();
                if let Err(error) = hub.store.flush() {
                    tracing::warn!("store flush failed: {error}");
                }
                lap("store flush");
                hub.outbox.compact();
                lap("outbox compact");
                flush_disk_writer();
                lap("disk writer");
                hub.peer_snapshots.flush_now();
                lap("peer snapshots");
                steps
            })
        };
        let ledger = {
            let hub = self.clone();
            async move {
                let _ = metadata_saved.await;
                let at = std::time::Instant::now();
                let _ = tokio::task::spawn_blocking(move || {
                    let left = deadline.saturating_duration_since(tokio::time::Instant::now());
                    if !hub.ledger.close(left) {
                        tracing::warn!(
                            "cost ledger did not drain before the shutdown deadline; waiting for it"
                        );
                        hub.ledger.wait_closed();
                    }
                })
                .await;
                at.elapsed()
            }
        };
        // Every audit line was written at its event (`audit_log.rs`): this only joins the
        // thread's last sync, or a purge it is running, which holds the home lock until it ends.
        let audit = tokio::task::spawn_blocking(move || {
            let at = std::time::Instant::now();
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if !self.audit.close(left) {
                tracing::warn!(
                    "approvals audit sync not done by the shutdown deadline; waiting for it"
                );
                self.audit.wait_closed();
            }
            at.elapsed()
        });
        let (store, ledger, audit) = tokio::join!(store, ledger, audit);
        // Which writer held the home past the deadline: the next daemon waits on this lock.
        if tokio::time::Instant::now() > deadline {
            let mut phases = format!("store wait {} ms", store_wait.as_millis());
            for (name, took) in store.unwrap_or_default() {
                phases.push_str(&format!(", {name} {} ms", took.as_millis()));
            }
            if let Ok(took) = audit {
                phases.push_str(&format!(", audit {} ms", took.as_millis()));
            }
            phases.push_str(&format!(", ledger {} ms", ledger.as_millis()));
            tracing::warn!(
                "persistence ran {} ms past the shutdown deadline: {phases}",
                tokio::time::Instant::now().saturating_duration_since(deadline).as_millis()
            );
        }
    }

    /// Nothing this daemon does from here on reaches the log: the next daemon may read it before
    /// this process exits, and finds a turn whose end came later cut, not ended, and continues it
    /// (`restart_resume.rs`). Synced again for what came in after the last flush.
    pub fn seal(&self) {
        self.store.seal();
        if let Err(e) = self.store.flush() {
            tracing::warn!("store flush failed: {e}");
        }
        // The cost ledger's last lines too: its writer drains its queue and ends (`hub/ledger`).
        self.ledger.close(LEDGER_DRAIN);
    }

    async fn shutdown_sessions(&self, preserve_auto_resume: bool, flush: bool) -> usize {
        // How long the turn ends under way get to land (`settle_ends`), within the grace.
        let now = tokio::time::Instant::now();
        let ends_by = now.checked_add(SHUTDOWN_GRACE).unwrap_or(now);
        // The idle reaper must not end a hosted agent this shutdown hands off.
        self.stop_idle_reaper();
        // Fence new sessions and agent starts before draining the notice loop. The drain can take
        // up to its cache-write deadline; a start admitted in that window would be absent from the
        // snapshot below and outlive this daemon.
        let (end_agents, keep) = self.start_shutdown();
        // The notice loop owns the trailing cache flush; join its bounded exit before the
        // shutdown budget can tear down the Tokio runtime. Beside the agents' ends, never ahead
        // of them: its drain may take its whole bound (`OWNED_TASKS_CLOSE`), longer than the
        // daemon's restart cutoff, and Quit Everything's ends must not wait behind a peer cache
        // write (Codex review of #42296).
        let ((), kept) = tokio::join!(
            self.wait_peer_notice_loop(),
            self.end_sessions(preserve_auto_resume, end_agents, &keep, ends_by),
        );
        if flush {
            self.flush();
        }
        kept
    }

    /// The retry stop of every chat in `order` (marked chats first), until `by`. Each stop reads
    /// the chat's log back to its last turn boundary; one at a time, that cost a daemon's update
    /// handoff 3 ms a chat (190 ms of a 205 ms stop at 60 chats, `reconnect_bench` update case).
    /// A few threads take the chats in order, so a cut budget still leaves the unmarked ones.
    fn stop_retries_at_shutdown(&self, order: &[&Arc<Session>], by: std::time::Instant) {
        let began = std::time::Instant::now();
        let next = std::sync::atomic::AtomicUsize::new(0);
        let stopped = std::sync::atomic::AtomicUsize::new(0);
        // A stop may append a record, whose writers can spawn on the runtime: each thread enters it.
        let runtime = tokio::runtime::Handle::try_current().ok();
        let work = || loop {
            let _runtime = runtime.as_ref().map(tokio::runtime::Handle::enter);
            if std::time::Instant::now() >= by {
                break;
            }
            let Some(s) = order.get(next.fetch_add(1, Ordering::SeqCst)) else { break };
            self.stop_retry_at_shutdown(s, by);
            stopped.fetch_add(1, Ordering::SeqCst);
        };
        let threads = std::thread::available_parallelism()
            .map_or(1, |n| n.get())
            .min(RETRY_STOP_THREADS)
            .min(order.len());
        if threads <= 1 {
            work();
        } else {
            std::thread::scope(|scope| {
                for _ in 1..threads {
                    let _ = std::thread::Builder::new()
                        .name("shutdown-retry-stop".into())
                        .spawn_scoped(scope, work);
                }
                work();
            });
        }
        let done = stopped.into_inner();
        if done < order.len() {
            tracing::warn!(
                "shutdown stopped the retries of {done} of {} chats within {RETRY_STOP_BUDGET:?}; leaving the rest",
                order.len()
            );
        }
        tracing::debug!(
            target: crate::daemon::HANDOFF_TIMING,
            chats = done,
            threads,
            ms = began.elapsed().as_millis() as u64,
            "handoff timing: retries stopped"
        );
    }

    /// The agents' part of [`Self::shutdown_sessions`], after the shutdown fence.
    async fn end_sessions(
        &self,
        preserve_auto_resume: bool,
        end_agents: bool,
        keep: &std::collections::HashSet<String>,
        ends_by: tokio::time::Instant,
    ) -> usize {
        const LOCK: std::time::Duration = std::time::Duration::from_millis(200);
        // A pass that already started finishes first (bounded by its kills).
        drop(self.idle_pass.lock().await);
        // A start that waits to be tried again ends its wait (`start_retry.rs`).
        self.wake_start_retries();
        // The log retention worker sees the shutdown begun and ends (`retention.rs`).
        self.retention_wake.notify_one();
        // So does the lifecycle worker (`session_lifecycle.rs`).
        self.lifecycle_wake.notify_one();
        // So does the cold archive's preview worker (`cold_archive.rs`).
        self.cold_wake.notify_one();
        // So does the cold segments' worker (`cold_segments.rs`).
        self.cold_sealed_wake.notify_one();
        // So does the worker that packs chats' logs as they grow (`pack_as_it_grows.rs`).
        self.pack_grown_wake.notify_one();
        let sessions = self.sessions();
        // A scheduled provider retry must not survive an explicit daemon shutdown: settle it
        // before teardown so restart restoration cannot replay it. A turn this shutdown cuts
        // is still the next daemon's to continue (`restart_resume.rs`).
        // Each stop reads the chat's log back to its last turn boundary, synchronously: one
        // pass over every chat of a large store took minutes, and since nothing yielded, the
        // daemon's own shutdown deadline could not end it (a NIGHTLY daemon sat with its lock
        // held and its socket already removed, 2026-11-02). So chats with a retry mark go
        // first, each stop yields, and the pass ends at its own budget, which each scan also
        // checks line by line; a chat left over, or whose scan was cut short, keeps only a
        // retry its journal held that the startup had not restored yet.
        // An update's handover (the app's version handoff included, `supervision::shutdown_cause`)
        // keeps them for the next daemon as a restart does: settled here, a rate-limited chat's
        // wait was gone for good (2026-12-02 07:47Z: 15 chats stranded for 21 h).
        if !preserve_auto_resume && !crate::daemon::supervision::handing_over() {
            let budget = tokio::time::Instant::now() + RETRY_STOP_BUDGET;
            // A cold-archived chat holds no retry (`cold_archive.rs` archives none with a mark),
            // and a read of its log would bring it back.
            let (marked, unmarked): (Vec<_>, Vec<_>) = sessions
                .iter()
                .filter(|s| s.meta.lock().unwrap_or_else(|e| e.into_inner()).cold.is_none())
                .partition(|s| self.has_auto_resume_mark(s));
            let order: Vec<&Arc<Session>> = marked.into_iter().chain(unmarked).collect();
            self.stop_retries_at_shutdown(&order, budget.into_std());
            tokio::task::yield_now().await;
        }
        // Startup may have been cancelled before adoption reached these hosts. Keep their
        // state and router on an ordinary restart, even when no child link exists yet.
        let live = tokio::task::spawn_blocking(Self::read_live_host_sessions).await.ok().flatten();
        let mut children = Vec::new();
        let mut hosted = Vec::new();
        // Sessions whose agent host must end without its link: no child
        // here (an unadopted host), a lock that timed out, or a hosted child
        // whose link may be closed. `end_unadopted_host` ends it with nonce
        // proof, the same fallback as closing the session.
        let mut host_fallback = Vec::new();
        let mut unreached = 0;
        for s in &sessions {
            let ends = end_agents && !keep.contains(&s.id);
            let reached = match tokio::time::timeout(LOCK, s.child.lock()).await {
                Ok(slot) => Some(slot),
                // A detach that decided before the shutdown began is ending this agent
                // (`detach_child`): the agent is not kept. Wait for that end (router review of
                // #28503). The detach's own kill bounds it; a guess at its length (kill grace plus
                // 200 ms) ran out on a loaded machine before the kill's reap, and the shutdown
                // went on with the agent alive. So the wait ends with the detach, or at the
                // shutdown's own deadline.
                Err(_) if s.detaching.load(Ordering::SeqCst) => {
                    tokio::time::timeout_at(ends_by, s.child.lock()).await.ok()
                }
                Err(_) => None,
            };
            let Some(mut slot) = reached else {
                // The child cannot be reached here. Detach mode leaves it and
                // its permission prompts alone for the next daemon.
                if ends {
                    host_fallback.push(s.clone());
                    self.settle_cancelled(s);
                } else {
                    // It may run under a host: count it as kept.
                    unreached += 1;
                }
                continue;
            };
            if !ends && slot.is_none() && live.as_ref().is_none_or(|live| live.contains(&s.id)) {
                unreached += 1;
                continue;
            }
            let is_hosted = slot.as_ref().is_some_and(|c| c.host_record().is_some());
            // An agent under a host keeps running, with its turn and its
            // permission prompts, for the next daemon to adopt.
            if !ends && is_hosted {
                hosted.extend(slot.as_ref().cloned());
                continue;
            }
            let taken = slot.take();
            drop(slot);
            if ends && (taken.is_none() || is_hosted) {
                host_fallback.push(s.clone());
            }
            self.revoke_permission_chat(s);
            self.cancel_pending_permissions(s);
            children.extend(taken);
            if ends {
                self.settle_cancelled(s);
            } else {
                // Handed to the next daemon, which continues it (`restart_resume.rs`): its
                // prompt future ends with the agent and must write no end of its own, or a
                // next daemon that reads the log after it finds no cut turn. The shutdown's lock
                // first, as `finish_turn` takes them.
                let mut settled =
                    self.settled_by_shutdown.write().unwrap_or_else(|e| e.into_inner());
                let turn = s.turn.lock().unwrap_or_else(|e| e.into_inner()).take();
                settled.extend(turn.map(|t| t.turn_id));
            }
            if s.status() != SessionStatus::Closed {
                self.set_status(s, NotWaiting::Idle);
            }
        }
        let detach = futures::future::join_all(hosted.iter().map(|c| c.detach(SHUTDOWN_GRACE)));
        let _ = tokio::time::timeout(SHUTDOWN_GRACE + LOCK * 2, detach).await;
        let stop = futures::future::join_all(children.iter().map(|c| c.terminate(SHUTDOWN_GRACE)));
        if tokio::time::timeout(SHUTDOWN_GRACE + LOCK * 2, stop).await.is_err() {
            tracing::warn!("agents did not stop within {SHUTDOWN_GRACE:?}");
        }
        let ids: Vec<String> = sessions.iter().map(|s| s.id.clone()).collect();
        super::steer_end::clear_handoffs_for_handoff(&ids, end_agents, keep);
        let fallback =
            futures::future::join_all(host_fallback.iter().map(|s| self.end_unadopted_host(s)));
        if tokio::time::timeout(SHUTDOWN_GRACE + LOCK * 2, fallback).await.is_err() {
            tracing::warn!("agent hosts did not end within {SHUTDOWN_GRACE:?}");
        }
        self.settle_ends(&sessions, end_agents, keep, ends_by).await;
        for s in &sessions {
            let _ = self.store_deferred(s);
        }
        hosted.len() + unreached
    }

    /// Turns whose end `finish_turn` took before the shutdown took them get until `by` to write
    /// it; the shutdown settles the rest as it settled the turns it took (Sol review of #28503):
    /// cancelled for Quit Everything, else handed on. Under the shutdown's lock, which a turn's
    /// end holds while it writes: each turn gets one end.
    async fn settle_ends(
        &self,
        sessions: &[Arc<Session>],
        end_agents: bool,
        keep: &std::collections::HashSet<String>,
        by: tokio::time::Instant,
    ) {
        let under_way = |s: &Arc<Session>| {
            s.ending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some()
        };
        loop {
            let moved = self.ends_moved.notified();
            tokio::pin!(moved);
            moved.as_mut().enable();
            if !sessions.iter().any(under_way) {
                break;
            }
            if tokio::time::timeout_at(by, moved).await.is_err() {
                break;
            }
        }
        let mut settled = self.settled_by_shutdown.write().unwrap_or_else(|e| e.into_inner());
        for s in sessions {
            let ending = s.ending.lock().unwrap_or_else(|e| e.into_inner()).take();
            let Some(turn) = ending else { continue };
            settled.insert(turn.turn_id.clone());
            if end_agents && !keep.contains(&s.id) {
                self.write_cancelled(s, &turn);
            }
        }
    }

    /// Quit Everything: the turn in progress ends as cancelled (one
    /// `turn_result`, the record every reader treats as the turn's end), and
    /// its prompt future writes nothing more.
    fn settle_cancelled(&self, s: &Arc<Session>) {
        // The shutdown's lock first, as `finish_turn` takes them.
        let mut settled = self.settled_by_shutdown.write().unwrap_or_else(|e| e.into_inner());
        let Some(turn) = s.turn.lock().unwrap_or_else(|e| e.into_inner()).take() else { return };
        settled.insert(turn.turn_id.clone());
        drop(settled);
        self.write_cancelled(s, &turn);
    }

    /// The cancelled end Quit Everything gives a turn in progress (`settle_cancelled`).
    fn write_cancelled(&self, s: &Arc<Session>, turn: &TurnInfo) {
        let mut result = json!({"status": "cancelled", "stopReason": "cancelled", "detail": "quit", "stopCause": super::stop_cause::StopCause::Quit.as_str(), "turnId": turn.turn_id, "promptId": turn.prompt_id, "turnSeq": turn.turn_seq, "trigger": turn.trigger});
        Self::stamp_turn_harness(s, &mut result);
        self.end_trigger_background(s, &turn.turn_id);
        // Trigger results stay in the journal without moving the human-facing last turn.
        self.record_last_turn(s, &result);
        self.append(s, "mux", "turn_result", result);
    }

    /// Save changed metadata and sync the event log to disk.
    pub fn flush(&self) {
        // Each chat's last change is on disk before this returns, also while another save of it
        // runs: the seal that follows refuses every later write.
        for s in self.sessions() {
            if !s.meta_writer.needs_flush(&s, &*self.store) {
                continue;
            }
            if let Err(e) = self.write_meta(&s) {
                tracing::error!(session = %s.id, "save meta at shutdown failed: {e}");
            }
        }
        if let Err(e) = self.store.flush() {
            tracing::warn!("store flush failed: {e}");
        }
        // The outbox's journal folded into its snapshot (`hub/outbox.rs`): the next daemon to
        // start, an older one too, reads every delivery from `outbox.json` alone.
        self.outbox.compact();
        flush_disk_writer();
        // What peers' sessions streamed in the last seconds (`peer_snapshot.rs`): the shutdown's
        // is its last step, after the teardown, and a shutdown past its budget calls it too.
        self.peer_snapshots.flush_now();
        // The approvals audit trail: every answer is written already; its last lines are synced.
        self.audit.close(AUDIT_DRAIN);
    }
}

/// How long the shutdown waits for the disk writer (`disk_writer.rs`) to write what waits.
const DISK_WRITER_DRAIN: std::time::Duration = std::time::Duration::from_secs(2);

/// Writes what the disk writer holds (caches, views, the outbox's saves no caller waited on),
/// within [`DISK_WRITER_DRAIN`]: a disk that stopped never holds the shutdown.
fn flush_disk_writer() {
    if !crate::disk_writer::flush(DISK_WRITER_DRAIN) {
        tracing::warn!("disk writer: writes still waiting at shutdown after {DISK_WRITER_DRAIN:?}");
    }
}

/// How long the shutdown waits for the audit sync thread (`audit_log.rs`) to finish.
const AUDIT_DRAIN: std::time::Duration = std::time::Duration::from_secs(2);

/// How long the shutdown waits for the cost ledger's writer to drain.
const LEDGER_DRAIN: std::time::Duration = std::time::Duration::from_secs(2);

pub use crate::recovery::SHUTTING_DOWN;

/// The refusal of a spawn once the shutdown has begun.
pub(crate) fn shutting_down_error() -> RpcError {
    RpcError::internal(SHUTTING_DOWN)
}

/// The key a refusal sets to false when nothing was made: a create refused before its session
/// was inserted, so the caller may send it again to the next daemon without making a second one.
pub const CREATED: &str = "created";

/// [`shutting_down_error`] for a create refused before anything was made (`created: false`).
pub(crate) fn shutting_down_before_create() -> RpcError {
    shutting_down_error().with_data(serde_json::json!({ CREATED: false }))
}

/// How long an explicit shutdown spends stopping provider retries before it ends agents
/// (`shutdown_sessions`): a part of the daemon's own shutdown budget.
const RETRY_STOP_BUDGET: std::time::Duration = std::time::Duration::from_secs(1);
/// How many threads read chats' logs back for [`Hub::stop_retries_at_shutdown`].
const RETRY_STOP_THREADS: usize = 8;

/// How long agents get between SIGTERM and SIGKILL when the daemon stops.
pub const SHUTDOWN_GRACE: std::time::Duration = std::time::Duration::from_secs(2);

/// The longest [`Hub::shutdown_for_handoff`] takes to end every agent when the shutdown ends
/// them (Quit Everything): the retry stops, then the direct agents' and the hosts' ends, each
/// within `SHUTDOWN_GRACE` and its child-lock waits, and a margin. The daemon's restart cutoff
/// is far shorter; an end it cut would leave the agent running (Codex review of #42296).
pub(crate) const AGENT_END_BUDGET: std::time::Duration = RETRY_STOP_BUDGET
    .saturating_add(SHUTDOWN_GRACE.saturating_mul(2))
    // timeout: margin of the outer cutoff when a shutdown ends its agents, no event to wait for; when passed the daemon warns, exits, and a cut agent can keep running
    .saturating_add(std::time::Duration::from_secs(2));
