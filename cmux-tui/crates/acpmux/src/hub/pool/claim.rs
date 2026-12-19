//! Claim, return and attach a pooled session to its new chat.

use super::*;
use cmux_json::JsonSet as _;

impl Hub {
    /// Hold a claimed entry for `session/new` until `ensure_child` takes it.
    pub(in crate::hub) fn pool_claim_guard(self: &Arc<Self>, id: String) -> ClaimGuard {
        ClaimGuard { hub: self.clone(), id }
    }

    /// A claimed entry nobody took (the create failed or was cancelled):
    /// back to the pool while its key is still wanted, else it ends.
    pub(super) fn pool_return_claimed(self: &Arc<Self>, id: &str) {
        let Some(p) = self.pool_take_claimed(id) else { return };
        if self.pool.stopping.load(Ordering::SeqCst) {
            self.pool_discard(vec![p]);
            return;
        }
        let now = lock(&self.clock).now();
        let key = p.key.clone();
        let restored = {
            // MDM forces full access off (#23322, review 27): a claimed entry never goes back,
            // since the push's drain may have passed it while it was claimed. Judged under the
            // pool lock, as at completion (`pool_want`), so a drain after this one finds it.
            let latch = self.off_latch();
            let mut pool = lock(&self.pool.pool);
            if latch.off()
                || p.lived_through_off()
                || p.reported_off.load(Ordering::SeqCst)
                || self.pool_harness_gen(&key.harness) != p.harness_epoch
            {
                Some(p)
            } else {
                pool.restore(&key, p, now)
            }
        };
        match restored {
            Some(p) => self.pool_discard(vec![p]),
            None => {
                tracing::info!(harness = %key.harness, "an unused claimed session went back to the pool");
                // Park it again and check the cap, as for a new entry.
                let hub = self.clone();
                if let Ok(rt) = tokio::runtime::Handle::try_current() {
                    rt.spawn(async move { hub.pool_after_ready().await });
                }
            }
        }
    }

    /// A pooled agent no chat took yet reported full access (`holding_tap`): under MDM's off its
    /// entry keeps that (`reported_off`), and it ends (`pool_end_reported`).
    pub(in crate::hub) fn pool_reported(&self, id: &str, reported_off: &AtomicBool) {
        // The report's one read of MDM's off (reviews 73, 75 and 77 of #23322), before any pool
        // lock (review 76).
        let off = self.off_latch();
        if off.off() {
            reported_off.store(true, Ordering::SeqCst);
        }
        self.pool_end_reported(id, &off);
    }

    /// A pooled agent no chat took yet reported full access (`holding_tap`). Under MDM's off it
    /// ends now, ready or claimed, where nothing caps it until a chat takes it (review 46 of
    /// #23322); one still starting is judged when it completes (`pool_want`). Its argv was
    /// judged before it started (`spawn_pooled`).
    fn pool_end_reported(&self, id: &str, off: &crate::hub::full_access_bound::OffLatch) {
        if !off.off() {
            return;
        }
        let ready =
            lock(&self.pool.pool).remove_ready(|p| p.session_id == id && p.runs_full_access(&[]));
        let claimed = {
            let mut claimed = lock(&self.pool.claimed);
            let reported = claimed.get(id).is_some_and(|p| p.runs_full_access(&[]));
            if reported { claimed.remove(id) } else { None }
        };
        let ended: Vec<Pooled> = ready.into_iter().chain(claimed).collect();
        if !ended.is_empty() {
            tracing::info!(session = %id, "a pooled session reported full access, which MDM forces off: it ends");
        }
        self.pool_discard(ended);
    }

    /// `session/new` for `meta`: claim the pooled session of exactly this
    /// shape, waiting for one that is starting. Returns its reserved id,
    /// which the new session takes; None starts cold.
    /// `asked`: the answer the claim's spec asked for the person's own `cmux` entry, with its
    /// launch, whether or not a spare was found, so the session's first start reuses it.
    /// `missed`: on None, which way the claim missed ([`claim_miss`]), so a cold start's
    /// `startPoolWhy` says why it paid the agent boot (a Cloud start's row, goal M3 4 s p95).
    pub(in crate::hub) async fn pool_claim(
        &self,
        meta: &mut SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
        asked: &mut Option<crate::agent_tools::AskedFor>,
        missed: &mut Option<String>,
    ) -> Option<String> {
        let taken = self.try_claim(meta, profile, defaults_env, credential, asked, missed).await;
        // A warm start may have waited for a long session/new and rejected
        // the spare precisely because its native instructions changed. A
        // cold process reads the current files, so refresh just the folder
        // block, keeping the rest of the creation snapshot frozen.
        if taken.is_none()
            && !meta.remote_origin
            && crate::config::store_family(&meta.harness, profile) == "pi"
        {
            refresh_pi_folder(meta).await;
        }
        taken
    }

    async fn try_claim(
        &self,
        meta: &mut SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
        asked: &mut Option<crate::agent_tools::AskedFor>,
        missed: &mut Option<String>,
    ) -> Option<String> {
        // MDM's off as this claim begins: its one read, first, before any await or pool lock
        // (reviews 76 and 122), kept with the entry it claims (`Pooled::claimed_under`, review 121
        // of #23322).
        let off = self.off_latch();
        // MDM's off comes and goes as the claim begins (reviews 120, 122 and 124).
        #[cfg(debug_assertions)]
        self.claim_blip_seam().await;
        // REMOTE-FLOOR v3: a remote-origin chain is never served.
        if meta.remote_origin || !self.pool_enabled().await {
            *missed = Some("pool_off".into());
            return None;
        }
        // A preset with a start mode or an approval starts cold: the approval
        // holds for the contents this session's own spawn reads, not the ones
        // a pooled harness started with (`hub/start_gate/preset_bind.rs`). Only
        // the person sets an approval, so no client can clear it for a claim
        // and get it back for the start.
        let approved = |p: &crate::config::Preset| p.mode.is_some() || p.mode_approval.is_some();
        if let Some(name) = &meta.preset
            && self.config.read().await.presets.get(name).is_some_and(approved)
        {
            *missed = Some("preset_approval".into());
            return None;
        }
        let Ok(spec) = self.pool_spec_for(meta, profile, defaults_env, credential).await else {
            *missed = Some("no_spec".into());
            return None;
        };
        // Match the first-message fallback to this spare's selection too.
        // All filesystem work precedes taking ownership. The check below
        // rejects the spare if its native selection changed in the meantime.
        #[cfg(unix)]
        if spec.pi_context.is_some() {
            refresh_pi_folder(meta).await;
        }
        if spec.answer.get().is_some() {
            *asked = Some(crate::agent_tools::AskedFor {
                cwd: spec.draft.cwd.clone(),
                argv: spec.spawn.argv.clone(),
                env: spec.spawn.env.clone(),
                answer: spec.answer.clone(),
            });
        }
        loop {
            // A credentialed start (cmux#45953) never ends another key's entry: only one
            // warmed with its own credential is its, and the folder's spare stays.
            // A Claude auth choice is the same: its entry is the hint's, never the plain spare.
            let plain = credential.is_none() && crate::session_env::bare(&meta.session_env);
            let Some((took, harness_epoch)) =
                spec.take_if_current(|| self.pool_take_with_epoch(&spec.key, plain)).await
            else {
                *missed = Some("folder_context_changed".into());
                return None;
            };
            match took {
                Take::Ready(mut p) => {
                    #[cfg(debug_assertions)]
                    self.claim_gap_report(&p);
                    #[cfg(debug_assertions)]
                    self.claim_off_seam();
                    // A dead host is ended; the session starts on a fresh host
                    // (`spawn_hosted_child`). A live host is kept even when its
                    // optional health query is slow: that query is a health
                    // observation, and must not turn a busy-machine wake into
                    // a cold-start failure.
                    // The link ends only once the reader sees the closed socket: a host
                    // killed just before this claim still looks live there, so its live lock
                    // decides too.
                    let lock_free =
                        p.child.host_record().is_some_and(|r| crate::agent_host::host_dead_now(&r));
                    if lock_free || !p.child.is_alive().await || p.child.is_stopped() {
                        tracing::warn!(
                            harness = %spec.key.harness,
                            "a pooled agent host is no longer live; it ends and the session starts on a fresh host"
                        );
                        self.pool_discard(vec![p]);
                        *missed = Some("host_not_live".into());
                        return None;
                    }
                    // A delivery or revocation since its key was made (also
                    // while this claim waited on its start): a cold start
                    // reads the machine's secrets afresh.
                    if p.key.machine != crate::vault::machine_stamp() {
                        tracing::info!(harness = %spec.key.harness, "pooled session discarded: the machine's delivered secrets changed");
                        self.pool_discard(vec![p]);
                        *missed = Some("secrets_changed".into());
                        return None;
                    }
                    // `stop_pool` may have drained the pool and the claims
                    // while the entry was out of both.
                    if self.pool.stopping.load(Ordering::SeqCst) {
                        self.pool_discard(vec![p]);
                        *missed = Some("pool_stopping".into());
                        return None;
                    }
                    #[cfg(unix)]
                    if p.parked {
                        signal_harness(&p.record, libc::SIGCONT);
                        p.parked = false;
                    }
                    let id = p.session_id.clone();
                    p.claimed_under = Some(off.clone());
                    p.codex_answer = Some(spec.answer.clone());
                    if let Err(p) = self.pool_insert_claimed(id.clone(), p, harness_epoch) {
                        self.pool_discard(vec![p]);
                        *missed = Some("auth_evicted".into());
                        return None;
                    }
                    // A home chat took the machine's reserved warm agent: the next home chat's
                    // folder is reserved and warmed now, so it starts warm too.
                    let (reserved, ended) = lock(&self.pool.pool).end_reserved(&spec.key);
                    self.pool_discard(ended);
                    if reserved {
                        self.refill_reserved_home(spec.key.cwd.clone());
                    }
                    return Some(id);
                }
                Take::Discard(old, fields) => {
                    tracing::info!(harness = %spec.key.harness, differing = %fields.join(","), "pooled session discarded: its key changed");
                    *missed = Some(claim_miss_key_changed(&fields));
                    self.pool_discard(old.into_iter().collect());
                    return None;
                }
                Take::Miss => {
                    *missed = Some("no_entry".into());
                    return None;
                }
                Take::Warming(mut settled) => {
                    // A live warming start is still the session the caller
                    // asked for. Wait for its process to settle; a failed or
                    // exited start notifies this watcher and the next pass
                    // falls back to a cold start. While it waits, the entry's
                    // warm call is not waited on (`claim_waits`).
                    let _waiting = self.pool_claim_waiting(&spec.key);
                    if settled.changed().await.is_err() {
                        *missed = Some("warming_ended".into());
                        return None;
                    }
                }
            }
        }
    }

    /// Count a claim waiting on `key`'s warming entry until the guard drops, and wake a warm
    /// call under way for it (`start.rs` `warm_claude`).
    pub(super) fn pool_claim_waiting(&self, key: &PoolKey) -> ClaimWaiting<'_> {
        *lock(&self.pool.claim_waits).entry(key.clone()).or_insert(0) += 1;
        self.pool.claim_arrived.notify_waiters();
        ClaimWaiting { hub: self, key: key.clone() }
    }

    /// Whether a `session/new` claim waits on `key`'s warming entry now.
    pub(in crate::hub) fn pool_claim_waits(&self, key: &PoolKey) -> bool {
        lock(&self.pool.claim_waits).get(key).is_some_and(|n| *n > 0)
    }

    /// The name the claimed pooled session for `id` was started with.
    pub(in crate::hub) fn pool_claimed_name(&self, id: &str) -> Option<String> {
        lock(&self.pool.claimed).get(id).map(|p| p.name.clone())
    }

    /// The answer the claim of the pooled session for `id` asked for the person's own `cmux`
    /// entry (`Pooled::codex_answer`), if `session/new` claimed one.
    pub(in crate::hub) fn pool_claimed_codex_answer(
        &self,
        id: &str,
    ) -> Option<crate::agent_tools::CodexAnswer> {
        lock(&self.pool.claimed).get(id).and_then(|p| p.codex_answer.clone())
    }

    /// The claimed pooled session for `id`, if `session/new` claimed one.
    pub(in crate::hub) fn pool_take_claimed(&self, id: &str) -> Option<Pooled> {
        lock(&self.pool.claimed).remove(id)
    }

    /// The claimed pooled session for `id`, when it asks OpenCode to ask as `spawn` does
    /// (`opencode_ask.rs`) and runs the model and effort the chat `meta` now asks for. One
    /// claimed before the chat's policy, model or effort changed is ended, and the session
    /// starts cold: a pooled Claude Code never switches the model it was started on.
    pub(in crate::hub) fn pool_take_claimed_for(
        &self,
        id: &str,
        spawn: &HarnessProfile,
        meta: &SessionMeta,
        off: &crate::hub::full_access_bound::OffLatch,
    ) -> Option<Pooled> {
        let p = self.pool_take_claimed(id)?;
        let (model, effort) = started_on(spawn, meta);
        if p.key.model != model || p.key.effort != effort {
            tracing::info!(
                session = %id,
                pooled = ?p.key.model,
                asked = ?model,
                "pooled session not taken: it runs another model or effort than the chat asks for"
            );
            self.pool_discard(vec![p]);
            return None;
        }
        // MDM forces full access off (#23322, review 32): an entry in full access by what it
        // reported while held (a mode its harness declares none for, an option) is not taken,
        // since `cap_full_access` may read the session before those reports reach it. Nor is one
        // that reported it while the off held, though it is unset now (review 76). The chat
        // starts cold under the bound.
        if p.reported_off.load(Ordering::SeqCst)
            || ((off.off() || p.lived_through_off()) && p.runs_full_access(&spawn.argv))
        {
            tracing::info!(session = %id, "pooled session not taken: it runs in full access, which MDM forces off");
            self.pool_discard(vec![p]);
            return None;
        }
        // Nor is one an off passed by while it was claimed (review 69). An off from here on finds
        // the agent once the chat runs it (`end_every_managed_full_access`).
        if p.off_since_claim() {
            tracing::info!(session = %id, "pooled session not taken: MDM forced full access off since its claim");
            self.pool_discard(vec![p]);
            return None;
        }
        if p.opencode_asks == spawn.env.contains_key(crate::opencode_ask::MARKER) {
            return Some(p);
        }
        tracing::info!(session = %id, "pooled session not taken: the chat's policy changed since the claim");
        self.pool_discard(vec![p]);
        None
    }

    /// `ensure_child` takes a claimed pooled session for `session`: move its
    /// record into the hosts directory, log its host start and held lines,
    /// switch it live, and record what its harness answered. An entry that
    /// cannot be promoted is ended and the caller starts cold. Also whether its
    /// held lines report full access (review 71 of #23322), read as they go live.
    pub(in crate::hub) async fn adopt_pooled(
        self: &Arc<Self>,
        session: &Arc<Session>,
        mut p: Pooled,
    ) -> anyhow::Result<(Arc<ChildAgent>, bool)> {
        // As in `start_hosted`: the session's old host is gone, so a host this build could not
        // speak to no longer counts, cleared before the pooled record goes live so no off push in
        // between ends the pooled agent for it (#26337).
        session.floor.new_host_here();
        if let Err(e) = agent_host::promote(&pool_dir(), &agent_host::hosts_dir(), &p.record) {
            self.scope.spawn_named("end-pooled", end_pooled(p));
            return Err(e);
        }
        // Its record is in the hosts directory now (`host_view.rs`).
        self.hosts_changed(None);
        self.forget_adopted_caller(&session.id, &p.record.incarnation);
        self.record_preview_format(session, p.preview);
        let tap = self.session_tap(session);
        let mut started = json!({
            "incarnation": p.record.incarnation.clone(),
            "hostPid": p.record.host_pid,
            "hostBuild": p.record.host_build.clone()
        });
        if session.read_meta(|m| m.remote_origin) {
            started.set("remoteEnvPolicy", crate::agent::REMOTE_ENV_POLICY_ID.into());
        }
        self.append_host_started(session, started);
        // Its first adoption resumes from a checkpoint, not the whole log (`checkpoint.rs`).
        self.prime_adoption_checkpoint(session, &p.record.incarnation);
        // A new host: its log is read back again under MDM's off, no end is pending for it, and
        // none of its reports waits (`full_access_bound.rs`).
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        session.floor.full_access_end_pending.store(false, Ordering::SeqCst);
        session.floor.unapplied_full_access.store(0, Ordering::SeqCst);
        #[cfg(debug_assertions)]
        self.adopt_report(&p);
        let reported = {
            let mut slot = p.tap.lock().unwrap_or_else(|e| e.into_inner());
            let mut reported = false;
            if let TapSlot::Held(held) = &mut *slot {
                reported = start::held_reports_full_access(held, p.new_result.as_ref());
                for (dir, msg, host_seq) in held.drain(..) {
                    tap(dir, &msg, host_seq);
                }
            }
            *slot = TapSlot::Live(tap);
            reported
        };
        if let Some(target) = p.target.take() {
            let _ = target.send(session.inbound_tx().clone());
        }
        let child = p.child.clone();
        *session.child.lock().await = Some(child.clone());
        self.wake_idle_reaper();
        self.spawn_inbound_loop(session).await;
        let init = &p.init;
        let steering = crate::hub::steer_end::init_supports_steering(init);
        session.steering.store(steering, Ordering::SeqCst);
        {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            m.agent_info = init.get("agentInfo").cloned();
            m.agent_capabilities = init.get("agentCapabilities").cloned();
            m.steering = steering;
        }
        // What it says about asking before its tools, and whether acpmux believes it.
        self.note_asks_claim(session).await;
        if p.claude {
            let state = child.claude_state().await.unwrap_or_default();
            {
                let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                m.set_agent_session_id(state.session_id, "claude");
                // The pooled process started a fresh conversation: unstored
                // until its first turn ends.
                m.claude_unstored = true;
                m.claude_unstored_work = false;
                m.claude_profile = Some(m.harness.clone());
            }
            self.note_claude_store(session).await;
            self.write_mode_state(
                session,
                [ModeWrite::Modes(state.modes), ModeWrite::ConfigOptions(state.config_options)],
            );
        } else if let Some(res) = &p.new_result {
            let sid = res.get("sessionId").and_then(Value::as_str).map(str::to_owned);
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            // Its `session/new` carried the rules this chat captured (the key matched).
            m.cmux_rules_session = sid.clone().filter(|_| p.key.session_rules.is_some());
            m.set_agent_session_id(sid, "non-claude");
            drop(m);
            self.absorb_session_response(session, res);
        }
        self.append(session, "mux", "pool_taken", json!({"rssBytes": p.rss}));
        self.set_status(session, NotWaiting::Ready);
        self.note_launch(session, &child);
        // It started with the person's suggestions (`initialize_params`): right for theirs only.
        let asked_right = self.for_a_person(session);
        self.note_start_level(session, &child, asked_right);
        self.save_meta(session);
        let meta_now = session.meta();
        self.remember_models(&meta_now.harness, &meta_now);
        Ok((child, reported))
    }
}

async fn refresh_pi_folder(meta: &mut SessionMeta) {
    let Some(parts) = meta.cmux_context.as_mut() else { return };
    let cwd = meta.cwd.clone();
    if let Ok(folder) =
        tokio::task::spawn_blocking(move || crate::folder_instructions::part("pi", &cwd)).await
    {
        let index = parts.iter().position(|p| p.source == crate::folder_instructions::SOURCE);
        if let Some(i) = index {
            parts.remove(i);
        }
        if let Some(folder) = folder {
            parts.insert(index.unwrap_or(parts.len()), folder);
        }
    }
}
