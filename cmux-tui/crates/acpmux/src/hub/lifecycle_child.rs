//! Starting, reopening and cleaning up the child of a session.
use super::*;

impl Hub {
    /// The session's agent, for a request that came when the session had been stopped `stops`
    /// times ([`Session::stops`]): a stopped session reopens for it, and a stop since then ends
    /// the agent it started (`acpmux session stop` must leave it closed, ergo-walk2).
    pub(in crate::hub) async fn ensure_child(
        self: &Arc<Self>,
        session: &Arc<Session>,
        launch: (
            &crate::config::HarnessProfile,
            String,
            &std::collections::BTreeMap<String, String>,
        ),
        stops: u64,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        // MDM's off as this start begins: its one read, before it waits on anything (review 123),
        // which every check of the start takes, so an off that comes and goes while it starts
        // still holds for it (reviews 73, 75 and 77 of #23322).
        let off = self.off_latch();
        #[cfg(test)]
        crate::hub::full_access_bound::operation_entry(self);
        // One spawn at a time per session; a caller that waited here finds
        // the child the previous holder started. The idle pass never ends the harness meanwhile.
        self.touch(session);
        let _using = session.harness_use.read().await;
        let _spawning = self.spawn_lease(session).await;
        if session.read_meta(crate::hub::credentials::claude_login_needs_restart) {
            let child = session.child.lock().await.clone();
            if let Some(child) = child
                && child.is_alive().await
            {
                return Err(crate::hub::credentials::claude_login_busy());
            }
            if !Self::host_record_gone(&session.id) {
                return Err(crate::hub::credentials::claude_login_busy());
            }
        }
        let (profile, digest, defaults) = launch;
        let spawn = self.spawn_profile(session, profile, digest, defaults).await?;
        let profile = &spawn;
        // Harness startup can itself run repository hooks and write files. A harness that gates
        // every tool on the sync itself starts at the repository's head (repo_sync.rs).
        let head_ok = crate::hub::repo_sync::gates_its_tools(profile);
        let cwd = session.read_meta(|m| m.cwd.clone());
        let _repo_ready = crate::hub::repo_sync::wait_for_start(session, cwd, head_ok, || {
            session.stops.load(Ordering::SeqCst) != stops
        })
        .await?;
        // Stopped since the request: it starts nothing and touches no agent. One a later request
        // started after the stop is that request's (it reopened the session).
        // A chat being deleted starts nothing either, whatever stop count its request read
        // (`Session::purging`).
        if session.stops.load(Ordering::SeqCst) != stops || session.purging.load(Ordering::SeqCst) {
            return Err(stopped_while_starting());
        }
        // A start its policy refused, with nothing it depends on changed since, fails as it did and
        // starts nothing (`policy_mode.rs` `RefusalLatch`): no harness, no log line per wake.
        let refusal_key = crate::hub::policy_mode::refusal_key(
            &session.meta(),
            self.config.read().await.permission_policy,
            &profile.launch_digest,
        );
        // Only while nothing of the chat still runs: an agent or host a failed stop left behind is
        // reached below, which ends or adopts it and holds it to the policy again (review F1).
        // A harness that exited while it started, with the same error again, is not started
        // again on every wake until its window passed (`launch_backoff.rs`).
        let held = session.policy_refusal.held(&refusal_key);
        let held = held.or_else(|| session.launch_backoff.held(std::time::Instant::now()));
        if let Some(e) = held {
            let child = session.child.lock().await.clone();
            let alive = match child {
                Some(child) => child.is_alive().await,
                None => false,
            };
            if !alive && !Self::host_record_live(&session.id) {
                return Err(e);
            }
        }
        // A transcript a cloud offload removed comes back before the agent resumes from it
        // (`transcript_offload.rs`): one `stat` when none ever was.
        self.restore_transcripts(session).await;
        // A wake on a lane host past its cap or held: where placement would start it instead,
        // logged as `wake-place` (`wake_place.rs`, RFD 0181 B6); it still starts here.
        if self.waking(session) {
            let _ = Box::pin(self.wake_place(session)).await;
        }
        // Boxed: a start is a deep future, and the stack a caller polls it on is not.
        let wake = self.wake_began(session);
        let child = match Box::pin(self.reach_or_start(session, profile, stops, &off)).await {
            Ok(child) => child,
            Err(e) if crate::hub::policy_mode::is_unenforceable(&e) => {
                // Keyed by the chat as the refused start left it (its agent reports its mode).
                let key = crate::hub::policy_mode::refusal_key(
                    &session.meta(),
                    self.config.read().await.permission_policy,
                    &profile.launch_digest,
                );
                if session.policy_refusal.hold(key, &e) {
                    tracing::warn!(session = %session.id, "not started until its policy, mode or harness changes or the person writes to it: {}", e.message);
                }
                self.wake_ended(session, wake, Some(&e));
                return Err(e);
            }
            Err(e) => {
                self.wake_ended(session, wake, Some(&e));
                if crate::hub::launch_backoff::is_launch_failure(&e)
                    && let Some((fails, hold)) =
                        session.launch_backoff.failed(&e, std::time::Instant::now())
                {
                    tracing::warn!(session = %session.id, fails, hold_secs = hold.as_secs(), "the same launch failure again: not started for {}s unless the person writes to it: {}", hold.as_secs(), e.message);
                }
                return Err(e);
            }
        };
        // Stopped while this agent started (no other start can run while this one holds the
        // spawn lock): the stop found no agent to end yet, or the start went on after it. The
        // agent is ended here and the session stays closed.
        if session.stops.load(Ordering::SeqCst) != stops
            || session.status() == SessionStatus::Closed
            || session.purging.load(Ordering::SeqCst)
        {
            if let Some(started) = session.child.lock().await.take() {
                started.terminate(crate::hub::shutdown::SHUTDOWN_GRACE).await;
            }
            if Self::host_record_live(&session.id) {
                self.end_unadopted_host(session).await;
            }
            child.kill().await;
            // A chat deleted while this agent started: what the start made after the delete
            // removed the chat's own goes too (its temporary folder, its caller token, its MCP
            // config), or it outlived the chat.
            if session.purging.load(Ordering::SeqCst) {
                self.forget_start_leftovers(session).await;
            }
            session.loading.store(false, Ordering::SeqCst);
            // As `kill` left it: a start above may have cleared it.
            session.closing.store(true, Ordering::SeqCst);
            self.append(session, "mux", "stopped_while_starting", json!({}));
            let e = stopped_while_starting();
            self.wake_ended(session, wake, Some(&e));
            return Err(e);
        }
        self.wake_ended(session, wake, None);
        session.launch_backoff.clear();
        // The start is over: its harness runs at its CPU class from now on (`cpu_class.rs`); an
        // AutoCloud-placed chat at the background class, below the owner's own work.
        child.enter_run_class(session.read_meta(|m| m.placed_by.is_some())).await;
        // A Codex that went ahead at the head but started without the repository hook gets no
        // prompt before the whole checkout is in (repo_sync.rs).
        if crate::hub::repo_sync::start_waits_for_all(head_ok, profile, &child) {
            let _repo_ready =
                crate::hub::repo_sync::wait(session, session.read_meta(|m| m.cwd.clone()), || {
                    session.stops.load(Ordering::SeqCst) != stops
                })
                .await?;
        }
        Ok(child)
    }

    /// What an agent start of `session` writes beside the chat's own folder, removed again for a
    /// start that ended because the chat is being deleted (`ensure_child`): the delete may have
    /// removed them before the start wrote them.
    async fn forget_start_leftovers(&self, session: &Session) {
        crate::agent_tools::remove_mcp_config(&crate::config::home(), &session.id);
        self.caller_registry.forget(&session.id);
        #[cfg(unix)]
        {
            let id = session.id.clone();
            let _ =
                tokio::task::spawn_blocking(move || crate::agent::session_tmp::remove_session(&id))
                    .await;
        }
    }

    /// A creation that failed (`new_session`) leaves no session behind, unless a stop came
    /// during it and a request after that stop reopened the session: that one is the later
    /// request's, and its agent keeps running. The spawn lock, which every reopen holds
    /// (`ensure_child`), is held from the read to the end of the purge (`kill` never takes it).
    pub(in crate::hub) async fn discard_failed_creation(
        &self,
        session: &Arc<Session>,
        created_stops: u64,
    ) {
        let inline = self.inline_btw_owner(session);
        self.discard_failed_creation_owned(session, created_stops, inline).await;
    }

    /// The inline `/btw` request's mark on this session (`btw.rs` `InlineOwned`), if any.
    pub(in crate::hub) fn inline_btw_owner(
        &self,
        session: &Session,
    ) -> Option<crate::hub::InlineBtwOwner> {
        self.inline_btw
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&session.read_meta(|m| m.name.clone()))
            .cloned()
    }

    /// `discard_failed_creation` with the inline owner already read: an inline /btw's
    /// session takes its harness transcript with it.
    pub(in crate::hub) async fn discard_failed_creation_owned(
        &self,
        session: &Arc<Session>,
        created_stops: u64,
        inline: Option<crate::hub::InlineBtwOwner>,
    ) {
        if session.purged.load(Ordering::SeqCst) {
            return;
        }
        let _spawning = session.spawn_lock.lock().await;
        // A cancelled creation may be cleaned up long after an import or another
        // creation took its id. Its guard owns this Arc, never the new incarnation.
        if session.purged.load(Ordering::SeqCst)
            || session.replaced.load(Ordering::SeqCst)
            || !self
                .sessions
                .lock()
                .unwrap()
                .get(&session.id)
                .is_some_and(|current| Arc::ptr_eq(current, session))
        {
            return;
        }
        let reopened_since = session.stops.load(Ordering::SeqCst) != created_stops
            && session.status() != SessionStatus::Closed;
        if !reopened_since {
            // An inline /btw's session takes its harness transcript with it (`btw.rs`).
            match inline {
                Some((family, env)) => Box::pin(self.btw_cleanup(session, &family, &env)).await,
                None => {
                    // A start that continued the chat on a copy of its transcript
                    // (`transcript_rollover.rs`) leaves no unused copy behind: what it made is
                    // read from the chat's log before the purge takes the log.
                    let rollovers = self.rollovers(session);
                    let _ = self.kill(session, true).await;
                    self.remove_unused_continuations(session, &rollovers);
                }
            }
        }
    }

    /// A stopped session reopens for a request that came after its last stop (`ensure_child`);
    /// one stopped since refuses the start.
    pub(in crate::hub) fn reopen_to_start(
        &self,
        session: &Session,
        stops: u64,
    ) -> Result<(), RpcError> {
        if let Some(to) = session.read_meta(|m| m.moved_to.clone()) {
            return Err(crate::hub::transfer_out::moved_error(&to));
        }
        if session.status() == SessionStatus::Closed && !self.reopen(session, stops) {
            return Err(stopped_while_starting());
        }
        Ok(())
    }

    /// Before an agent start: a start under way ends `closing`, unless a stop came since the
    /// start's request (it stays set for that stop, `ensure_child`).
    fn starting(session: &Session, stops: u64) {
        if session.stops.load(Ordering::SeqCst) == stops {
            session.closing.store(false, Ordering::SeqCst);
        }
    }

    /// `ensure_child` under `spawn_lock`: the live agent, the agent host reached again, a pooled
    /// session or a cold start.
    async fn reach_or_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        profile: &crate::hub::spawn::Spawn,
        stops: u64,
        off: &crate::hub::full_access_bound::OffLatch,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        if self.shutting_down() {
            return Err(crate::hub::shutdown::shutting_down_error());
        }
        self.refuse_cleared_host(session).await?;
        // MDM forces full access off (#23322): an agent still in it, live or left by a restart,
        // ends here and is never reached again; the start below asks, or refuses a pinned profile.
        // A host whose end failed may still run in it: the chat is refused until it ends (review 51).
        // Under the start's one read of the off (`off`).
        if self.end_if_runs_full_access(session, off.off()).await == FullAccessEnd::StillRunning {
            return Err(crate::hub::start_mode::full_access_off());
        }
        let live = session.child.lock().await.clone();
        if let Some(child) = live
            && child.is_alive().await
        {
            // A closed session with a live agent: a host the daemon adopted at its start that
            // outlived the stop. It reopens for this request, ready.
            if session.status() == SessionStatus::Closed {
                self.reopen_to_start(session, stops)?;
                self.set_status(session, NotWaiting::Ready);
            }
            return Ok(child);
        }
        // A running agent host for this session is reached again, never
        // started or initialized a second time.
        if Self::host_record_live(&session.id) {
            Self::starting(session, stops);
            // A stopped session whose host outlived the stop reopens, as a cold start does.
            self.reopen_to_start(session, stops)?;
            match self.readopt(session).await {
                Some(child) if child.is_alive().await => {
                    // Reached again, not started: no start below decides its Ctrl-B.
                    self.note_host_kind(session, &child, Some(profile.kind)).await;
                    return Ok(child);
                }
                // The host ended meanwhile: start a fresh agent below.
                _ if !Self::host_record_live(&session.id) => {}
                // Live but unreachable even after a reconnect: end it (nonce
                // proof) and start a fresh agent, so the session never locks.
                _ => {
                    self.end_unadopted_host(session).await;
                    if Self::host_record_live(&session.id) {
                        return Err(RpcError::internal(
                            "this session's agent host is still running, cannot be reached and did not end; close the session to end it",
                        ));
                    }
                    self.append(session, "mux", "host_unreachable_ended", json!({}));
                }
            }
        }

        // Every start below (pooled, cold, resumed, a fork or sub-session) runs this profile.
        if let Err(e) = self.refuse_pinned_full_access(off, profile) {
            self.append(session, "mux", "full_access_refused", json!({}));
            return Err(e);
        }
        let current = self.opencode_ask_now(session, profile).await;
        let profile = current.as_ref().unwrap_or(profile);
        self.record_spawn_inputs_if_peer_serves(session, profile).await?;
        // What the agent runs is this argv, not the creation's (`FullAccessView::of_session`). On
        // disk before the agent starts: a daemon that dies while it starts leaves a host the next
        // one judges by this argv (review 44 of #23322). Not left to the folder check's save, which
        // a slow git read skips.
        // So is the digest of the profile it starts from (`profile_respawn.rs`): an agent host
        // the next daemon adopts is judged by it, and this start settles a respawn that waited.
        let argv_changed = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            let changed = m.spawn_argv.as_ref() != Some(&profile.argv)
                || m.launch_digest.as_ref() != Some(&profile.launch_digest);
            // What another launch's agent said at `initialize` (a fork's or a failover's copy)
            // is not this one's: an `asksBeforeTools` claim must come from the agent this start
            // runs (`policy_mode.rs` `claim_distrust`), which `initialize` records again.
            if m.launch_digest.as_ref() != Some(&profile.launch_digest) {
                m.agent_capabilities = None;
            }
            m.spawn_argv = Some(profile.argv.clone());
            m.launch_digest = Some(profile.launch_digest.clone());
            changed
        };
        self.settle_profile_respawn(session);
        if argv_changed {
            self.save_meta(session);
        }
        *session.launch_env.lock().unwrap_or_else(|e| e.into_inner()) = Some(profile.env.clone());
        // A start after a move or a fork's first that lacks env its first start had (a key this
        // machine has none of): logged by name, never value (`session_manifest.rs`).
        let missing = session.read_meta(|m| {
            crate::session_manifest::check_env(
                m.manifest.as_ref(),
                std::path::Path::new(&m.cwd),
                &profile.env,
            )
        });
        if !missing.is_empty() {
            tracing::warn!(session = %session.id, ?missing, "manifest-env: start lacks env");
        }
        // A port its processes served that something else holds on this machine (a move's
        // target, or a fork beside its parent's server): logged, never freed (`session_manifest.rs`).
        // The process table is read only when there is a port to check: its first read may scan
        // the log (`process_table`), and a start with the switch off or no port never pays it.
        let recorded = crate::session_manifest::on()
            && session.read_meta(|m| m.manifest.as_ref().is_some_and(|m| !m.ports.is_empty()));
        if recorded {
            let own: Vec<u16> =
                self.running_for_move(session).into_iter().filter_map(|(.., port)| port).collect();
            let taken = session.read_meta(|m| {
                crate::session_manifest::check_ports(
                    m.manifest.as_ref(),
                    std::path::Path::new(&m.cwd),
                    &own,
                )
            });
            if !taken.is_empty() {
                tracing::warn!(session = %session.id, ?taken, "manifest-ports: recorded port is taken");
            }
        }
        let moves = crate::hub::processes::backgrounds_work(profile.kind);
        session.backgrounds_work.store(moves, Ordering::SeqCst);
        // A fresh agent: what acpmux set on the last one is replayed, not assumed.
        self.fresh_agent(session, profile);
        Self::starting(session, stops);
        // A pooled session claimed for this id (`pool/`): its host already
        // runs with the harness initialized and its session created.
        // The name its Claude Code was started under (`--name`), before the claim is taken.
        let pooled_name = self.pool_claimed_name(&session.id);
        if let Some(pooled) = self.pool_take_claimed_for(&session.id, profile, &session.meta(), off)
        {
            #[cfg(debug_assertions)]
            self.take_off_seam();
            // Reopened before it is taken, so the pooled start's Ready lands on an open session.
            if let Err(e) = self.reopen_to_start(session, stops) {
                crate::hub::pool::end_pooled(pooled).await;
                return Err(e);
            }
            let reported_off = pooled.reported_off();
            // The chat judges the entry under MDM's off as the entry saw it too, from its start
            // and its claim on (review 122 of #23322): an off it lived through holds for the take,
            // the report check and the cap, though an unset followed.
            let off = off.merge(&pooled.lived_off());
            let pooled_guard =
                super::cold_start::ColdStartGuard::new(self.clone(), session.clone());
            match self.adopt_pooled(session, pooled).await {
                // MDM forces full access off (#23322, reviews 71 and 77): a report of full access
                // held past the take's check may not have reached the chat when its start is
                // capped, and one made while the off held counts though it is unset by now.
                Ok((_, reported))
                    if reported_off.load(Ordering::SeqCst) || (reported && off.off()) =>
                {
                    self.stop_full_access_agent(session, true).await;
                    pooled_guard.disarm();
                    return Err(crate::hub::start_mode::full_access_off());
                }
                // A harness whose own settings started it in full access: capped like a cold
                // start, under the same budget. Its `session/set_mode` would otherwise wait
                // forever on a harness that stays alive but never answers, holding `spawn_lock`.
                Ok((child, _)) => {
                    // Taken under another name than it started with: its Claude Code takes it.
                    if pooled_name.is_some_and(|n| n != session.read_meta(|m| m.name.clone())) {
                        self.rename_live_claude(session);
                    }
                    let budget = self.config.read().await.agent_start_timeout();
                    return match tokio::time::timeout(
                        budget,
                        self.cap_full_access(session, &child, profile, &off),
                    )
                    .await
                    {
                        Ok(result) => {
                            pooled_guard.disarm();
                            result.map(|()| self.keep_account_home(session, profile, child))
                        }
                        Err(_) => {
                            let harness = Self::starting_harness(session).await;
                            self.abandon_cold_start(session, budget).await;
                            pooled_guard.disarm();
                            Err(start_deadline_exceeded(budget, &harness))
                        }
                    };
                }
                // Not promotable: it was ended; start cold below.
                Err(e) => {
                    pooled_guard.disarm();
                    tracing::warn!(session = %session.id, "pooled session not taken: {e:#}");
                }
            }
        }

        // A cold start is bounded (cx-m5up): an agent that stays alive but
        // never answers `initialize`, `session/load` or `session/new` would
        // otherwise hold `spawn_lock`, and every later request of this
        // session, forever. Re-adoption and pool adoption above keep their
        // own bounds: they serve agents that may be mid-turn.
        let budget = self.config.read().await.agent_start_timeout();
        let cold_guard = super::cold_start::ColdStartGuard::new(self.clone(), session.clone());
        let mut retried = false;
        loop {
            // Boxed: a cold start is a deep future, and this loop keeps it beside the retry's
            // state on the stack its caller polls it on.
            let started = Box::pin(self.cold_start(session, profile, stops, off));
            // The person's start has no deadline, nor has one that asked to wait on its harness:
            // both end when the harness stops working (`waiting_start`, `StartWatch`); an
            // agent's or a lane's has a deadline.
            let hung_after = *self.start_hung.lock().unwrap_or_else(|e| e.into_inner());
            let waited = async {
                if waits_on_harness(session) {
                    let watch = StartWatch::after(hung_after);
                    self.waiting_start(session, budget, started, Some(watch)).await
                } else {
                    tokio::time::timeout(budget, started).await.ok()
                }
            };
            // A retry's start ends at its turn's Stop (`start_retry.rs`), however it waits (the
            // person may have taken the chat since its first try), as any start ends at a stop
            // of the chat: what it started is ended, and nothing runs after it.
            let raced = tokio::select! {
                started = waited => Some(started),
                () = crate::hub::start_retry::stopped_during_retry(session) => None,
            };
            let Some(started) = raced else {
                self.end_cold_start(session).await;
                cold_guard.disarm();
                self.append(session, "mux", "agent_start_stopped", json!({}));
                return Err(crate::hub::turns::stopped_before_prompt());
            };
            let (failed, harness) = match started {
                Some(Ok(child)) => {
                    cold_guard.disarm();
                    return Ok(self.keep_account_home(session, profile, child));
                }
                // `cold_start` already sampled `harness` and ran `end_cold_start` on failure.
                Some(Err(failure)) => (Some(failure.error), failure.harness),
                // Timed out or hung: `cold_start` was dropped before cleanup, so sample before
                // ending it.
                None => (None, Self::starting_harness(session).await),
            };
            // A start that failed with its harness at background class anyway (set again during
            // the start by another process: acpmux clears it at the spawn) runs once more
            // (`cpu_class.rs`, item 3). Each try has the whole budget: a caller waits up to twice
            // that (Chief's `SESSION_NEW_DEADLINE`).
            // A start that waits on its harness ends with None only when its harness did no work
            // for `START_HUNG` (`StartWatch`): said apart from a missed deadline, so its caller
            // does not wait on it again; Chief starts a fresh harness (`turn::is_hung_start`).
            let hung = waits_on_harness(session);
            // A policy refusal is no start failure: the same agent would be refused again.
            let refused = failed.as_ref().is_some_and(|e| {
                e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str)
                    == Some("policy_unenforceable")
            });
            if let Some(state) = harness.background().filter(|_| !retried && !refused) {
                self.end_cold_start(session).await;
                let why = match (&failed, hung) {
                    (Some(_), _) => "failed",
                    (None, true) => "did no work",
                    (None, false) => "missed its deadline",
                };
                tracing::warn!(session = %session.id, "the agent start {why} at background CPU class ({state}); starting it once more");
                self.append(
                    session,
                    "mux",
                    "agent_start_retried_at_normal",
                    json!({"timedOut": failed.is_none() && !hung, "hung": failed.is_none() && hung, "harness": state}),
                );
                retried = true;
                continue;
            }
            return Err(match failed {
                Some(e) => {
                    if session.child.lock().await.is_some()
                        || Self::host_record_live(&session.id)
                        || session.loading.load(Ordering::SeqCst)
                    {
                        self.end_cold_start(session).await;
                    }
                    cold_guard.disarm();
                    e
                }
                None => {
                    self.abandon_cold_start(session, budget).await;
                    cold_guard.disarm();
                    if hung {
                        start_hung(&harness, hung_after)
                    } else {
                        start_deadline_exceeded(budget, &harness)
                    }
                }
            });
        }
    }

    pub(in crate::hub) fn absorb_session_response(&self, session: &Session, v: &Value) {
        let present = |k: &str| v.get(k).filter(|x| !x.is_null()).cloned();
        let mut writes = Vec::new();
        writes.extend(present("modes").map(ModeWrite::Modes));
        writes.extend(present("configOptions").map(ModeWrite::ConfigOptions));
        self.write_mode_state(session, writes);
        if let Some(models) = present("models") {
            session.meta.lock().unwrap().models = Some(models.into());
        }
    }

    /// How many requests wait on the agent of the session `key` now; None when it has none
    /// running.
    pub async fn agent_pending_requests(&self, key: &str) -> Option<usize> {
        let session = self.resolve(key).ok()?;
        let child = session.child.lock().await.clone()?;
        Some(child.pending_requests().await)
    }

    /// How many client requests this hub's connections serve now, each holding its work slot
    /// on its connection (`server/in_flight.rs`): a cancelled one leaves at once.
    pub fn requests_in_flight(&self) -> usize {
        self.requests_in_flight.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub(in crate::hub) async fn child_for(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        // A step of a request that read the count earlier (`REQUEST_STOPS`), else now.
        let stops = REQUEST_STOPS
            .try_with(|(id, stops)| (*id == session.id).then_some(*stops))
            .ok()
            .flatten()
            .unwrap_or_else(|| session.stops.load(Ordering::SeqCst));
        self.child_for_since(session, stops).await
    }

    /// `child_for` for a request that came when the session had been stopped `stops` times
    /// ([`Session::stops`], `ensure_child`).
    pub(in crate::hub) async fn child_for_since(
        self: &Arc<Self>,
        session: &Arc<Session>,
        stops: u64,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        // A live full-access harness may execute tools without permission RPCs.
        // Wait before handing it a new prompt, including the already-live path; one that gates
        // every tool on the sync itself gets its prompt at the repository's head (repo_sync.rs).
        // A running agent is judged by what it speaks (a reload may change the profile's harness
        // without replacing it); one started below waits again in `ensure_child`, by its profile.
        let live = session.child.lock().await.clone();
        let head_ok = match live {
            Some(child) => crate::hub::repo_sync::child_gates_its_tools(&child),
            None => self
                .waking_profile(&session.meta())
                .await
                .is_ok_and(|(p, _)| crate::hub::repo_sync::gates_its_tools(&p)),
        };
        let cwd = session.read_meta(|m| m.cwd.clone());
        let _repo_ready = crate::hub::repo_sync::wait_for_start(session, cwd, head_ok, || {
            session.stops.load(Ordering::SeqCst) != stops
        })
        .await?;
        // A watched chat starts no agent until Take Over: every lazy start (warm, model, mode, fork).
        if session.read_meta(|m| m.watching.clone()).is_some() {
            return Err(crate::hub::watch::read_only());
        }
        // `ensure_child` publishes the child before `initialize` and
        // `session/load` answer (the inbound loop needs it to answer the
        // agent's own requests meanwhile). A live child is ready only while
        // no start holds the spawn lock; otherwise wait for that start below.
        // A closed session, or one stopped since the request, goes through `ensure_child`.
        // Under MDM's off, a host whose replay is not all in the log is not handed out here either:
        // `ensure_child` judges it first, as the off's teardown does (review 3 of #26057).
        let off = self.off_latch();
        if session.status() != SessionStatus::Closed
            && session.stops.load(Ordering::SeqCst) == stops
            && let Ok(_idle) = session.spawn_lock.try_lock()
            && !self.managed_off_runs_full_access(&off, session)
            && let Some(child) = session.child.lock().await.as_ref()
            && child.is_alive().await
            && !(off.off() && child.replay_pending())
            // Under MDM's off an agent whose reader stopped is not heard: `ensure_child` ends it
            // (`host_unheard`, review 68 of #23322).
            && !(child.is_stopped() && self.full_access_managed_off())
        {
            // Read credential changes under the spawn lock, when handing the child to the caller.
            if session.read_meta(|meta| meta.credential_withdrawn) {
                return Err(crate::hub::credentials::credential_needed());
            }
            if session.read_meta(crate::hub::credentials::claude_login_needs_restart) {
                return Err(crate::hub::credentials::claude_login_busy());
            }
            return Ok(child.clone());
        }
        // Its own host first, when one ran at the start (a second agent would take its turn),
        // then what any agent start needs; never every other chat's adoption (`startup.rs`).
        self.wait_adopted(session).await;
        self.wait_spawn_ready().await;
        // A chat on the owner's Cloud credential this daemon no longer holds (it restarted)
        // waits for the owner's Mac to send it again, and never starts on the machine's route.
        self.owner_credential_ready(session).await?;
        let meta = session.meta();
        let (profile, defaults) = self.waking_profile(&meta).await?;
        let digest = profile.launch_digest();
        self.ensure_child(session, (&profile, digest, &defaults.env), stops).await
    }
}
