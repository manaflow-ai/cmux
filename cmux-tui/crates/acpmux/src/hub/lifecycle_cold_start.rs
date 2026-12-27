//! Part of `Hub`; see `hub/mod.rs`. An agent's cold start: spawn, initialize, load or create
//! its session and replay its config, and what a failed or timed-out start leaves (split out of
//! `lifecycle.rs`).

use super::*;

/// A cold start that failed, with the harness state sampled before `end_cold_start` detached it
/// so `reach_or_start` can still retry a failure that ran at background CPU class (`cpu_class.rs`).
pub(super) struct ColdStartFailure {
    pub(super) error: RpcError,
    pub(super) harness: crate::cpu_class::HarnessSeen,
}

impl ColdStartFailure {
    fn before_child(error: RpcError) -> Self {
        Self { error, harness: crate::cpu_class::HarnessSeen::NotStarted }
    }
}

/// Owns a cold start (or pooled cap check) while its future runs under `spawn_lock`. If the
/// enclosing future is cancelled or panics before finishing, `Drop` immediately detaches any
/// child this start installed (while `spawn_lock` is still held) and spawns generation-fenced
/// teardown so no half-initialized child can ever remain in `session.child`.
pub(super) struct ColdStartGuard {
    hub: Arc<Hub>,
    session: Arc<Session>,
    before_gen: u64,
    armed: bool,
}

impl ColdStartGuard {
    pub(super) fn new(hub: Arc<Hub>, session: Arc<Session>) -> Self {
        let before_gen = session.floor.installed_child_generation.load(Ordering::SeqCst);
        Self { hub, session, before_gen, armed: true }
    }

    pub(super) fn disarm(mut self) {
        self.armed = false;
    }
}

impl Drop for ColdStartGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        self.session.loading.store(false, Ordering::SeqCst);
        let cancel_gen = self.session.floor.installed_child_generation.load(Ordering::SeqCst);
        let detached = if cancel_gen > self.before_gen {
            self.session.child.try_lock().ok().and_then(|mut slot| {
                slot.as_ref()
                    .is_some_and(|c| c.generation == cancel_gen)
                    .then(|| slot.take())
                    .flatten()
            })
        } else {
            None
        };
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let hub = self.hub.clone();
        let session = self.session.clone();
        let before_gen = self.before_gen;
        handle.spawn(async move {
            let child = match detached {
                Some(child) => Some(child),
                None if cancel_gen > before_gen => {
                    let mut slot = session.child.lock().await;
                    if slot.as_ref().is_some_and(|c| c.generation == cancel_gen) {
                        slot.take()
                    } else {
                        None
                    }
                }
                None => None,
            };
            if let Some(child) = child {
                child.terminate(super::shutdown::SHUTDOWN_GRACE).await;
            }
            if session.floor.installed_child_generation.load(Ordering::SeqCst) == cancel_gen
                && session.child.lock().await.is_none()
            {
                if Hub::host_record_live(&session.id) {
                    hub.end_unadopted_host(&session).await;
                }
                if cancel_gen > before_gen && session.status() != SessionStatus::Closed {
                    hub.set_status(&session, NotWaiting::Idle);
                }
            }
        });
    }
}

impl Hub {
    /// Its starting harness while the start itself is not being polled: the start may hold the
    /// locks this reads, so a held one answers None (nothing known this tick) rather than waiting.
    async fn harness_now(session: &Session) -> Option<crate::cpu_class::HarnessSeen> {
        let child = session.child.try_lock().ok()?.clone();
        let Some(child) = child else {
            return Some(crate::cpu_class::HarnessSeen::NotStarted);
        };
        tokio::time::timeout(std::time::Duration::from_secs(1), child.harness_seen()).await.ok()
    }

    /// Its starting harness, as a deadline error says it (`cpu_class::HarnessSeen`).
    pub(super) async fn starting_harness(session: &Session) -> crate::cpu_class::HarnessSeen {
        let child = session.child.lock().await.clone();
        match child {
            Some(child) => child.harness_seen().await,
            None => crate::cpu_class::HarnessSeen::NotStarted,
        }
    }

    /// End what a failed cold start left before it is retried: as `abandon_cold_start`, with no
    /// event of its own (the retry logs one).
    pub(super) async fn end_cold_start(self: &Arc<Self>, session: &Arc<Session>) {
        let started = session.child.lock().await.take();
        if let Some(child) = &started {
            child.terminate(super::shutdown::SHUTDOWN_GRACE).await;
        }
        if Self::host_record_live(&session.id) {
            self.end_unadopted_host(session).await;
        }
        session.loading.store(false, Ordering::SeqCst);
        if session.status() != SessionStatus::Closed {
            self.set_status(session, NotWaiting::Idle);
        }
    }

    /// The person's agent start (`Session::person`) has no deadline: a loaded host may take
    /// minutes, and Leo: "I tshouldn't matter if my computer is loaded" / "I should be
    /// always able to satrt new chats". It ends as the start does: answered, or failed
    /// because its harness exited, its spawn failed or a stop ended it; or when its harness did
    /// no work at all for `START_HUNG` (`StartWatch`, no-hangs 2026-11-24: a harness waiting on
    /// input or a lock held the person's new chat "starting" forever, and Linux read no harness
    /// state, so nothing ended it there). A loaded host still does work, so it still waits. Every `START_PROGRESS`
    /// (sooner when `agentStartTimeoutMs` is shorter) its log says it is still starting
    /// (`agent_start_waiting`, `waitedMs`), so the app can show that the host is busy. An agent's
    /// or a lane's start keeps `agentStartTimeoutMs` (cx-m5up).
    ///
    /// A start that asked to wait on its harness (`Session::wait_start`) waits the same way. Under
    /// `watch` it answers None when its harness stopped working (`StartWatch`), which the caller
    /// ends as `harness_hung`.
    pub(super) async fn waiting_start<T>(
        &self,
        session: &Arc<Session>,
        budget: std::time::Duration,
        start: impl std::future::Future<Output = T>,
        mut watch: Option<StartWatch>,
    ) -> Option<T> {
        let every = START_PROGRESS.min(budget).max(std::time::Duration::from_millis(100));
        let began = tokio::time::Instant::now();
        let mut tick = tokio::time::interval_at(began + every, every);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        tokio::pin!(start);
        let mut said = false;
        loop {
            tokio::select! {
                done = &mut start => return Some(done),
                _ = tick.tick() => {
                    let waited = began.elapsed();
                    if !said && waited >= budget {
                        said = true;
                        tracing::warn!(
                            session = %session.id,
                            "the agent start is past {budget:?}; it keeps waiting"
                        );
                    }
                    if let Some(watch) = &mut watch
                        && let Some(seen) = Self::harness_now(session).await
                        && watch.hung(&seen, waited)
                    {
                        tracing::warn!(session = %session.id, "the agent start's harness stopped working ({seen:?})");
                        return None;
                    }
                    let waited_ms = u64::try_from(waited.as_millis()).unwrap_or(u64::MAX);
                    let waiting = json!({"waitedMs": waited_ms});
                    self.append(session, "mux", "agent_start_waiting", waiting);
                }
            }
        }
    }

    /// End what a cold start that missed its budget left: the agent it
    /// spawned (in `session.child` or only as a live host record) and its
    /// half-way flags. The session stays open and idle; a later request
    /// starts the agent again.
    pub(super) async fn abandon_cold_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        budget: std::time::Duration,
    ) {
        self.end_cold_start(session).await;
        self.append(
            session,
            "mux",
            "agent_start_timed_out",
            json!({"timeoutMs": u64::try_from(budget.as_millis()).unwrap_or(u64::MAX)}),
        );
    }

    /// The cold-start half of `ensure_child`, under `spawn_lock`: spawn the
    /// agent, initialize it, load or create its session, replay its config.
    ///
    /// Guarantees that any error returned after installing `child` into `session.child`
    /// has already detached and terminated that child via `end_cold_start`.
    pub(super) async fn cold_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        profile: &HarnessProfile,
        stops: u64,
        off: &super::full_access_bound::OffLatch,
    ) -> Result<Arc<ChildAgent>, ColdStartFailure> {
        // Its worktree back if cleanup reclaimed it, and reopened if stopped.
        self.ready_to_start(session, stops).await.map_err(ColdStartFailure::before_child)?;
        let meta = session.meta();
        // Its requests say interactive (the person's chat, a coordinator) or background
        // (subrouter_priority.rs), so the gateways keep a share for the chats Leo talks to. A chat
        // opened in the app for the person is theirs here too (`host_level.rs`).
        let for_person = super::host_level::starts_as_persons(
            meta.created_by.as_ref(),
            session.person.load(std::sync::atomic::Ordering::SeqCst),
            meta.opened_for_person,
        );
        // A lane started while a coordinator waits on it asks at the coordinator's class
        // (`wait_edges.rs`).
        // fleet-only-ok: the existing priority module's own value; it is sent only through a gateway (`via_gateway`), so a person's own login sends nothing
        let own = self.subrouter_priority(session, &meta, for_person);
        let priority = self.inherit_priority(session, own);
        // fleet-only-ok: the existing priority module's own value; it is sent only through a gateway (`via_gateway`), so a person's own login sends nothing
        let mut launch = crate::subrouter_priority::profile_with(profile, priority);
        super::muse_effort::at_spawn(&mut launch.argv, &meta);
        let profile = &launch;
        let tap = self.session_tap(session);
        let is_claude = profile.kind == crate::config::HarnessKind::ClaudeStdio;
        let mut existing_sid = session.read_meta(|m| m.agent_session_id.clone());
        // Cleared only once the fork has started; a failed start retries it.
        let fork_from = session.fork_from.lock().unwrap().clone();
        let claude_store = is_claude.then(|| meta.claude_store(&profile.env));
        *session.claude_store.lock_or_recover() = claude_store.clone();
        // Claude deletes transcripts past its retention: the kept copy goes
        // back before the resume (or the fork) looks for it (claude_keep.rs).
        // A resume only to the store that ran it; a failover's other store is
        // refused below.
        let resumes = fork_from.clone().or_else(|| {
            existing_sid
                .clone()
                .filter(|_| meta.claude_profile.as_deref().is_none_or(|p| p == meta.harness))
        });
        if let (Some(store), Some(sid)) = (claude_store, resumes) {
            self.restore_claude_transcript(session, store, sid, fork_from.is_none()).await;
        }
        // A transcript past its bound continues on a fresh one before anything resumes it
        // (`transcript_rollover.rs`); a turn cut by a move goes on from its own file.
        if is_claude
            && fork_from.is_none()
            && !session.resume_cut_ask.load(Ordering::SeqCst)
            && let Some(sid) = existing_sid.clone()
            && let Some(to) = self.rollover_at_start(session, &sid).await
        {
            existing_sid = Some(to);
        }
        // Resume a Claude conversation only from a store that has it: one
        // that never finished a turn may not be stored at all, one that
        // another profile ran lives in that profile's store (a failover onto
        // a fallback with its own CLAUDE_CONFIG_DIR), and a transcript can be
        // gone from its own profile's store (the compactor deletes one it
        // folded; a store can be pruned or deleted). Else a fresh one starts
        // with the restored transcript, never a turn failed on `--resume`.
        if is_claude
            && fork_from.is_none()
            && let Some(why) =
                existing_sid.as_deref().and_then(|sid| claude_resume_refusal(&meta, profile, sid))
            && let Some(sid) = existing_sid.take()
        {
            tracing::info!(session = %session.id, agent_session = %sid, "starting a fresh Claude conversation: {why}");
            // A chat woken from hibernation had no turn when it hibernated (`idle.rs` keeps one
            // with turns but none stored awake), so it has nothing to restore: it starts fresh
            // with no row and no restored transcript. (The prompt waking it is counted already.)
            let untouched = self.waking(session);
            if !untouched {
                self.append(
                    session,
                    "mux",
                    "resume_failed",
                    json!({"error": format!("Claude conversation {sid} {why}, so a fresh one starts")}),
                );
            }
            {
                let mut m = session.meta.lock().unwrap();
                m.set_agent_session_id(None, "claude");
                m.claude_unstored = false;
                m.claude_unstored_work = false;
            }
            if !untouched {
                session.mark_rehydrate();
            }
        }
        // The --permission-mode acpmux started a Claude process in.
        let mut started_mode = None;
        // What a Claude process was started in: its profile's argv and the mode it was given.
        let mut spawned = super::full_access_bound::FullAccessView::default();
        let child = if is_claude {
            // Claude carries its own session in the process: resume by id, or
            // fork from a parent id into a fresh session.
            let (resume, fork) = match (&fork_from, &existing_sid) {
                (Some(parent), _) => (Some(parent.as_str()), true),
                (None, Some(sid)) => (Some(sid.as_str()), false),
                (None, None) => (None, false),
            };
            let fresh_id =
                if resume.is_none() { Some(uuid::Uuid::now_v7().to_string()) } else { None };
            let effort = spawn_effort(&meta).unwrap_or_else(|| "default".into());
            let fast = current_option(&meta, "fast-mode").as_deref() == Some("on");
            let suggestions = crate::claude_stdio::prompt_suggestions::chat_pick(current_option(
                &meta,
                crate::claude_stdio::prompt_suggestions::OPTION,
            ));
            let recap = current_option(&meta, crate::claude_stdio::RECAP_OPTION);
            let mode = meta
                .modes
                .as_ref()
                .and_then(|m| m.get("currentModeId"))
                .and_then(Value::as_str)
                // A Web start begins in Manual until the remote guard settles it; else the mode
                // the profile starts a chat in (its own skip flag's Bypass permissions, else Auto).
                .unwrap_or(if meta.remote_origin {
                    "default"
                } else {
                    crate::claude_stdio::unchosen_mode(profile)
                })
                .to_owned();
            // A remote chain never runs in full access (remote_sandbox.rs),
            // even when a transfer moved a full-access chat here.
            let mode = if meta.remote_origin && mode == "bypassPermissions" {
                "default".to_owned()
            } else {
                mode
            };
            // Nor does any chat saved in full access while sessions.allowFullAccess is off.
            // A profile pinning --permission-mode keeps it (spawn_plan adds none), so its record does too.
            let saved_mode = mode.clone();
            let mode = if super::start_mode::profile_sets_mode(profile) {
                mode
            } else {
                super::start_mode::resumable_mode(mode, "default", off.allows_full_access())
            };
            if mode != saved_mode {
                tracing::info!(session = %session.id, "resume: full access is off; {saved_mode} runs as {mode}");
                self.write_mode_state(session, [ModeWrite::CurrentMode(json!(mode))]);
            }
            // Nor does a chat whose policy is narrower than approve-all start in a mode that never
            // asks (`policy_mode.rs`); a pinned argv mode is moved after the start.
            let default = self.config.read().await.permission_policy;
            let mode = match super::policy_mode::claude_spawn_mode(&meta, default, &mode) {
                Some(asking) => {
                    self.write_mode_state(session, [ModeWrite::CurrentMode(json!(asking))]);
                    asking
                }
                None => mode,
            };
            if !super::start_mode::profile_sets_mode(profile) {
                started_mode = Some(mode.clone());
            }
            spawned = super::full_access_bound::FullAccessView {
                argv: profile.argv.clone(),
                mode: Some(mode.clone()),
                ..Default::default()
            };
            let model = current_model(&meta).unwrap_or_else(|| "default".into());
            let plan = crate::claude_stdio::spawn_plan(
                profile,
                resume,
                fork,
                fresh_id.as_deref(),
                Some(&effort),
                &mode,
                Some(&model),
            );
            // The translator starts in the mode the process runs in, also over a profile that
            // pins its own: Claude Code reports it only with the first turn's `system/init`.
            let run_mode = crate::claude_stdio::spawn_mode(profile, &mode).to_owned();
            // The chat's Sources (`additional_dirs.rs`), at every start.
            let mut plan = plan;
            plan.args.extend(super::additional_dirs::claude_args(&meta));
            // Its stop condition, at every start (a resume or respawn too: `stop_condition.rs`).
            if !super::spawn::launch_requires_claude_machine_login(&meta) {
                super::stop_condition::add_claude_args(&mut plan.args, &meta);
            }
            // A restricted chat's folder settings and MCP servers stay off (`restricted.rs`).
            plan.args.extend(super::restricted::claude_args(&meta));
            let (plan, mut profile) = self
                .remote_chain_plan(session, profile, plan)
                .await
                .map_err(ColdStartFailure::before_child)?;
            // The continuation of a turn a move cut at a tool boundary starts this process: it
            // goes on from its own transcript, once the Stop's line is out of it
            // (`claude_stdio/resume_cut.rs`). A transcript that does not end at a tool result
            // keeps the continuation's text.
            let resumes_cut_turn = session.resume_cut_ask.load(Ordering::SeqCst)
                && resume.is_some()
                && !fork
                && crate::native::locate(&meta).into_iter().any(|(label, path)| {
                    label == "claude-project"
                        && crate::claude_stdio::resume_cut::prepare(&path).unwrap_or(false)
                });
            session.resumed_cut.store(resumes_cut_turn, Ordering::SeqCst);
            if resumes_cut_turn {
                let env = &mut profile.to_mut().env;
                for (key, value) in crate::claude_stdio::resume_cut::env() {
                    env.insert(key.into(), value.into());
                }
            }
            // A fresh process was given its id; a resumed one already has it.
            let known = if fork { None } else { fresh_id.clone().or_else(|| existing_sid.clone()) };
            if self.agent_hosts_enabled() {
                let translator = crate::agent_host::TranslatorSpec {
                    acp_session_id: session.id.clone(),
                    mode: run_mode.clone(),
                    model: model.clone(),
                    effort: effort.clone(),
                    fast,
                    prompt_suggestions: suggestions,
                    recap: recap.clone(),
                    claude_session_id: known.clone(),
                    resumes_cut_turn,
                    stop_condition: meta.stop_condition.is_some(),
                };
                self.spawn_hosted_child(
                    session,
                    &profile,
                    &meta,
                    Some((plan.program.clone(), plan.args.clone())),
                    Some(translator),
                    tap,
                )
                .await
                .map_err(ColdStartFailure::before_child)?
            } else {
                let tr = crate::claude_stdio::Translator::new(
                    session.id.clone(),
                    &run_mode,
                    &model,
                    &effort,
                );
                *tr.fast.lock().await = fast;
                tr.prompt_suggestions.store(suggestions, std::sync::atomic::Ordering::SeqCst);
                tr.stop_condition.store(meta.stop_condition.is_some(), Ordering::Relaxed);
                tr.set_recap(recap.as_deref());
                if resumes_cut_turn {
                    tr.owe_resumed();
                }
                if let Some(sid) = known {
                    *tr.session_id.lock().await = Some(sid);
                }
                let program = plan.program.clone();
                ChildAgent::spawn_with(
                    &meta.harness,
                    &profile,
                    &meta.cwd,
                    session.inbound_tx().clone(),
                    tap,
                    Some((plan.program, plan.args)),
                    Some(tr),
                    Some((&session.id, &meta.name)),
                )
                .await
                .map_err(|e| {
                    ColdStartFailure::before_child(crate::launch_policy::spawn_error(e, |e| {
                        crate::recovery::spawn_failed(&e, &meta.harness, &program, &meta.cwd)
                    }))
                })?
            }
        } else if self.agent_hosts_enabled() {
            self.spawn_hosted_child(session, profile, &meta, None, None, tap)
                .await
                .map_err(ColdStartFailure::before_child)?
        } else {
            ChildAgent::spawn_with_codex(
                &meta.harness,
                profile,
                &meta.cwd,
                session.inbound_tx().clone(),
                tap,
                None,
                None,
                Some((&session.id, &meta.name)),
                self.for_a_person(session),
            )
            .await
            .map_err(|e| {
                ColdStartFailure::before_child(crate::launch_policy::spawn_error(e, |e| {
                    let program = profile.argv.first().map(String::as_str).unwrap_or_default();
                    crate::recovery::spawn_failed(&e, &meta.harness, program, &meta.cwd)
                }))
            })?
        };
        // An agent with no host ends with this run, so no earlier run's token is its own
        // (`caller_registry.rs`).
        if !self.agent_hosts_enabled() {
            self.caller_registry.forget(&session.id);
        }
        // A direct start records the format its command was pinned to (a host's: hosts.rs).
        if let Some(format) = child.preview_format {
            self.record_preview_format(session, format);
        }
        {
            // The shutdown marks itself started, then takes each session's
            // child: checked under that lock, either the shutdown finds this
            // child or this spawn sees the shutdown and ends what it started.
            let mut slot = session.child.lock().await;
            if self.shutting_down() {
                drop(slot);
                child.terminate(super::shutdown::SHUTDOWN_GRACE).await;
                if child.host_record().is_some() {
                    self.end_unadopted_host(session).await;
                }
                return Err(ColdStartFailure::before_child(super::shutdown::shutting_down_error()));
            }
            session.set_child(&mut slot, child.clone());
        }
        // Every post-install step runs inside this block so ANY early `Err` (including `?`)
        // deterministically cleans up `session.child` via `end_cold_start` before `cold_start`
        // returns. No half-initialized child can survive a failed start.
        let init_result: Result<(), RpcError> = async {
        // A new harness runs none of the background subagents of one it replaced.
        self.end_background_subagents(session);
        // Nor has its sandbox refused anything yet (`harness_sandbox.rs`).
        self.harness_sandbox_recovered(session, "respawn");
        self.wake_idle_reaper();

        // A sandboxed Claude Code that writes nothing is stopped, not left hanging.
        if meta.remote_origin && is_claude {
            let tap = session.taps.load(Ordering::SeqCst);
            self.watch_remote_start(
                session,
                &child,
                tap,
                super::remote_start_bound::REMOTE_START_BOUND,
            );
        }
        // Start the inbound loop for this session once.
        self.spawn_inbound_loop(session).await;

        let init = match super::acp_version::initialize(&child, self.start_params(session)).await {
            Ok(v) => v,
            Err(e) => {
                // An agent CLI that refuses to start signed out exits before it answers
                // `initialize` ("agent process closed (grok): Authentication required"): typed
                // the same as a `session/new` auth_required, so the start names it (hq#11225).
                let mut e = Self::explain_start_failure(session, e).await;
                if !session
                    .credential
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .as_ref()
                    .and_then(crate::agent_credentials::AgentCredential::key_provider)
                    .is_some_and(|provider| crate::recovery::start_connection_key(&mut e, provider))
                    && Self::start_sign_in_or_ended(session, &mut e, &meta.harness).await
                {
                    self.record_start_refusal(&meta.harness, e.message.clone()).await;
                }
                return Err(e);
            }
        };
        // An agent signed in by its key says so before its session (`acp_key_auth.rs`); one
        // that refuses it names the sign-in as `initialize`'s failure does.
        let family = crate::config::derive_family(&meta.harness, profile);
        if let Some(params) = crate::acp_key_auth::authenticate_params(&family, &init, |k| {
            crate::acp_key_auth::launch_var(&profile.env, &family, k)
        }) && let Err(e) = child.request(method::AUTHENTICATE, params).await
        {
            let mut e = Self::explain_start_failure(session, e).await;
            if Self::start_sign_in_or_ended(session, &mut e, &meta.harness).await {
                self.record_start_refusal(&meta.harness, e.message.clone()).await;
            }
            return Err(e);
        }
        let supports_load = init
            .get("agentCapabilities")
            .and_then(|c| c.get("loadSession"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let supports_resume = init
            .pointer("/agentCapabilities/sessionCapabilities/resume")
            .is_some_and(|v| !v.is_null());
        let steering = super::steer_end::record_init_steering(session, &init);
        {
            let mut m = session.meta.lock().unwrap();
            m.agent_info = init.get("agentInfo").cloned().map(Into::into);
            m.agent_capabilities = init.get("agentCapabilities").cloned().map(Into::into);
            m.steering = steering;
        }
        // What it says about asking before its tools, and whether acpmux believes it.
        self.note_asks_claim(session).await;

        if is_claude {
            // MDM may have forced full access off since `ensure_child` checked the profile: the
            // process runs nothing, not even a fork's priming turn, in full access (review 31).
            self.refuse_started_in_full_access(session, off, &spawned).await?;
            // A forked process only learns its new id from system/init on the
            // first turn. Prime it then; fresh and resumed ids are known already.
            let known = child.claude_state().await.and_then(|state| state.session_id);
            if known.is_none() {
                let hold = ReplayHold::start(session, &child);
                session.loading.store(true, Ordering::SeqCst);
                let primed = child
                    .request(method::SESSION_PROMPT, json!({"sessionId": session.id, "prompt": [{"type": "text", "text": "This session was just forked. Reply with exactly: ready"}]}))
                    .await;
                session.loading.store(false, Ordering::SeqCst);
                hold.end().await;
                if let Err(e) = primed {
                    let e = Self::explain_start_failure(session, e).await;
                    return Err(RpcError::internal(format!("claude did not start: {}", e.message)));
                }
            }
            // A hosted agent's host that did not answer (the shutdown detached it, or it ended)
            // told nothing of its session: the start fails, never recording no id over the one
            // it was given and handing out an agent with none ("no agent session").
            let Some(state) = child.claude_state().await else {
                return Err(if self.shutting_down() {
                    super::shutdown::shutting_down_error()
                } else {
                    RpcError::internal("the agent host did not answer as its agent started")
                });
            };
            let (sid, modes, opts) = (state.session_id, state.modes, state.config_options);
            {
                let mut m = session.meta.lock().unwrap();
                let level = if fork_from.is_some() {
                    "fork"
                } else if existing_sid.is_some() {
                    "exact"
                } else {
                    "new"
                };
                m.set_agent_session_id(sid.clone(), "claude");
                m.claude_unstored = level == "new";
                m.claude_unstored_work = false;
                if level != "exact" {
                    m.claude_profile = Some(m.harness.clone());
                }
                drop(m);
                self.write_mode_state(
                    session,
                    [ModeWrite::Modes(modes), ModeWrite::ConfigOptions(opts)],
                );
                if let Some(mode) = started_mode.as_deref() {
                    self.restore_mode_mark(session, mode);
                }
                if fork_from.is_some() {
                    session.fork_resumed();
                }
                if level != "new" {
                    self.append(
                        session,
                        "mux",
                        "resumed",
                        self.wake_marked(session, json!({"level": level})),
                    );
                }
            }
            // Nor is it handed out in full access by any form it now reports (`cap_full_access`).
            self.refuse_started_in_full_access(
                session,
                off,
                &super::full_access_bound::FullAccessView::of_session(session),
            )
            .await?;
            // A profile that pins its mode in argv (`--permission-mode`, a skip flag) started in it.
            // An agent that cannot keep the chat's policy is stopped and the start fails.
            let pinned = super::start_mode::profile_sets_mode(profile);
            if let Err(e) = self.hold_policy_mode(session, &child, pinned).await {
                let record = refusal_record(&e);
                self.stop_started_agent(session, false, "policy_refused", record).await;
                return Err(e);
            }
            self.set_status(session, NotWaiting::Ready);
            self.note_launch(session, &child);
            self.note_start_level(session, &child, true);
            self.save_meta(session);
            let meta_now = session.meta();
            self.clear_probe_error(&meta_now.harness).await;
            self.remember_models(&meta_now.harness, &meta_now);
            return Ok(());
        }
        let existing = session.read_meta(|m| m.agent_session_id.clone());
        // This start's answer for the person's own `cmux` entry (`record_spawn_inputs`).
        let codex_answer = session.codex_answer.lock().unwrap_or_else(|e| e.into_inner()).clone();
        // What the user had chosen before; replayed after load or new.
        let saved = session.meta();
        let (id, ca) = (&session.id, &codex_answer);
        // A fresh OpenCode fork: its own agent forks the chat's agent session now
        // (`fork_own_process.rs`). One that fails starts a new session fed the fork's transcript.
        let own_fork = if existing.is_none() && session.agent_fork_parent().is_some() {
            let mut params = self.acp_params(id, &meta, profile, None, &child, ca, &init).await;
            attach_cloud_v2_chat_id(&mut params, &session.id, &family);
            self.fork_in_own_process(session, &child, params).await
        } else {
            None
        };
        let forked_here = match own_fork {
            Some(Ok(v)) => {
                let sid = v.get("sessionId").and_then(Value::as_str).unwrap_or_default().to_owned();
                session
                    .meta
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .set_agent_session_id(Some(sid), "non-claude");
                self.absorb_session_response(session, &v);
                self.append(
                    session,
                    "mux",
                    "resumed",
                    self.wake_marked(session, json!({"level": "fork"})),
                );
                true
            }
            Some(Err(e)) => {
                tracing::warn!(session = %session.id, "the fork's own session/fork failed, starting from its transcript: {e}");
                self.append(
                    session,
                    "mux",
                    "resume_failed",
                    json!({"error": format!("{} could not fork the chat ({}), so this fork's agent starts from its transcript", meta.harness, e.message)}),
                );
                session.mark_rehydrate();
                false
            }
            None => false,
        };
        let loaded = match existing {
            Some(sid) if supports_load || supports_resume => {
                let hold = ReplayHold::start(session, &child);
                // A store acpmux does not read as turns: a chat that shows nothing yet (an
                // adopt), and one whose conversation a terminal had, show the turns they miss
                // from this load's replay, which is held for the load's length
                // (`load_history.rs`). Any other load's replay holds nothing new.
                let store = crate::config::store_family(&meta.harness, profile);
                let shows_replay = crate::adopt::has_store(&store)
                    && !crate::adopt::reads_transcript(&store)
                    && (session.terminal_ran.load(Ordering::SeqCst)
                        || !self.shows_history(session));
                // Prefer `session/resume` when we do not need the agent's replayed history and
                // the agent advertises `sessionCapabilities.resume` (ACP v1: resumes without
                // replaying message history). Cloud v2 threads can have multi-megabyte logs
                // that `session/load` would download and ReplayHold would discard anyway.
                let use_resume = supports_resume && !(shows_replay && supports_load);
                let mut used_load = !use_resume;
                if shows_replay && used_load {
                    super::load_history::collect(session);
                }
                let mut params =
                    self.acp_params(id, &meta, profile, Some(&sid), &child, ca, &init).await;
                attach_cloud_v2_chat_id(&mut params, &session.id, &family);
                session.loading.store(true, Ordering::SeqCst);
                let res = if use_resume {
                    match child.request(method::SESSION_RESUME, params.clone()).await {
                        Err(e) if e.code == -32601 && supports_load => {
                            used_load = true;
                            if shows_replay {
                                super::load_history::collect(session);
                            }
                            child.request(method::SESSION_LOAD, params).await
                        }
                        other => other,
                    }
                } else {
                    child.request(method::SESSION_LOAD, params).await
                };
                session.loading.store(false, Ordering::SeqCst);
                hold.end().await;
                match res {
                    Ok(v) => {
                        self.absorb_session_response(session, &v);
                        self.health.record_acp_auth_success(
                            &meta.harness,
                            if used_load {
                                "ACP session/load authenticated the harness"
                            } else {
                                "ACP session/resume authenticated the harness"
                            },
                        );
                        self.append(
                            session,
                            "mux",
                            "resumed",
                            self.wake_marked(session, json!({"level": "exact"})),
                        );
                        if shows_replay && used_load {
                            self.show_loaded(session);
                            session.terminal_ran.store(false, Ordering::SeqCst);
                        }
                        true
                    }
                    Err(e) => {
                        // A load that failed shows nothing of what it replayed.
                        drop(super::load_history::take(session));
                        let op =
                            if used_load { method::SESSION_LOAD } else { method::SESSION_RESUME };
                        tracing::warn!(session = %session.id, "{op} failed: {e}");
                        if let Some(e) = super::adoption::unavailable_resume(&e) {
                            self.note_load_failed(session, &e);
                            return Err(e);
                        }
                        self.note_load_failed(session, &e);
                        if meta.harness == "cmux-harness" {
                            return Err(Self::explain_start_failure(session, e).await);
                        }
                        if family == "cloud-v2" && !cloud_v2_unstarted_missing(&meta, &e) {
                            return Err(Self::explain_start_failure(session, e).await);
                        }
                        false
                    }
                }
            }
            Some(_) => false,
            None => false,
        };
        let loaded = forked_here || loaded;
        if !loaded {
            let had_history = session.read_meta(|m| m.agent_session_id.clone()).is_some();
            let mut params = self.acp_params(id, &meta, profile, None, &child, ca, &init).await;
            attach_cloud_v2_chat_id(&mut params, &session.id, &family);
            // The new session keeps cmux's rules, for a harness that takes them with it.
            let rules = crate::context_inventory::sends_session_rules(&params);
            let res = match child.request(method::SESSION_NEW, params).await {
                Ok(v) => v,
                Err(e) => {
                    // An agent with no sign-in answers with ACP's auth_required: typed, so the
                    // start names the agent and its sign-in, not a bare refusal (hq#11225).
                    let mut e = Self::explain_start_failure(session, e).await;
                    if !session
                        .credential
                        .lock()
                        .unwrap_or_else(|p| p.into_inner())
                        .as_ref()
                        .and_then(crate::agent_credentials::AgentCredential::key_provider)
                        .is_some_and(|provider| {
                            crate::recovery::start_connection_key(&mut e, provider)
                        })
                        && Self::start_sign_in_or_ended(session, &mut e, &meta.harness).await
                    {
                        self.record_start_refusal(&meta.harness, e.message.clone()).await;
                    }
                    return Err(e);
                }
            };
            let sid = res
                .get("sessionId")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::internal("session/new returned no sessionId"))?
                .to_owned();
            {
                let mut m = session.meta.lock().unwrap();
                m.cmux_rules_session = rules.then(|| sid.clone());
                m.set_agent_session_id(Some(sid), "non-claude");
            }
            self.absorb_session_response(session, &res);
            self.health.record_acp_auth_success(
                &meta.harness,
                "ACP session/new authenticated the harness",
            );
            if had_history {
                session.mark_rehydrate();
                self.append(
                    session,
                    "mux",
                    "resumed",
                    self.wake_marked(session, json!({"level": "rehydrate"})),
                );
            } else if saved.parent_id.is_some() && saved.fork_seq.is_some() {
                // An unstarted fork recovered after daemon restart still carries its transcript.
                session.mark_rehydrate();
            }
        }
        // A guarded relay import retires the source ACP id when its native agent files are
        // absent. Its carried choices still need replaying after the fresh session/new, just as
        // they do for an ordinary respawn or fork. The retired id says so: the person's own move
        // is not `remote_origin`, so without it their model, effort and mode went back to the
        // agent's defaults on the new machine.
        // A transcript fork has no agent session yet, but its first agent still inherits
        // its parent's settings; the same applies to a fork of that fork.
        let replays = saved.agent_session_id.is_some()
            || !saved.retired_agent_session_ids.is_empty()
            || saved.fork_before.is_some()
            || saved.remote_origin
            || forked_here
            || (saved.parent_id.is_some()
                && (saved.modes.is_some()
                    || saved.config_options.is_some()
                    || saved.models.is_some()));
        if replays && self.replay_config(session, &child, &saved, off).await {
            // Its account had not loaded: every prompt would fail on a model it does offer. This
            // agent ends, the chat keeps the modes and options it had (not this agent's reports
            // of them), and the start is tried again (`start_retry.rs`).
            {
                let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                m.modes = saved.modes.clone();
                m.config_options = saved.config_options.clone();
            }
            self.save_meta(session);
            self.stop_started_agent(session, false, "agent_unready", json!({})).await;
            return Err(super::held_mode::agent_unready(&meta.harness));
        }
        self.cap_full_access(session, &child, profile, off).await?;
        self.set_status(session, NotWaiting::Ready);
        self.note_launch(session, &child);
        self.note_start_level(session, &child, true);
        self.save_meta(session);
        let meta_now = session.meta();
        self.clear_probe_error(&meta_now.harness).await;
        self.remember_models(&meta_now.harness, &meta_now);
        Ok(())
        }
        .await;
        match init_result {
            Ok(()) => Ok(child),
            Err(error) => {
                let still_installed = session
                    .child
                    .lock()
                    .await
                    .as_ref()
                    .is_some_and(|current| Arc::ptr_eq(current, &child));
                let harness = if still_installed {
                    child.harness_seen().await
                } else {
                    crate::cpu_class::HarnessSeen::NotStarted
                };
                if still_installed
                    || Self::host_record_live(&session.id)
                    || session.loading.load(Ordering::SeqCst)
                {
                    self.end_cold_start(session).await;
                }
                Err(ColdStartFailure { error, harness })
            }
        }
    }

    /// Marks `mode` as set by cmux again when it is the mode cmux had put the
    /// last agent in and this agent now reports it (`fresh_agent`).
    fn restore_mode_mark(&self, session: &Session, mode: &str) {
        let last = session.applied.lock().unwrap_or_else(|e| e.into_inner()).replay_mark.clone();
        let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        if last.as_deref() == Some(mode) && crate::web_modes::mode_of(&m).as_deref() == Some(mode) {
            m.mode_set_by_cmux = last;
        }
    }

    /// Re-assert the saved mode, then model, then every config option on a
    /// respawned ACP session, in that order. The model is sent even when
    /// unchanged: its acknowledgement reconciles sibling options such as
    /// Codex's reasoning effort. Failures are logged, never fatal; a refused mode is held for
    /// the next start (`held_mode.rs`). True when the agent came up without its models
    /// (`held_mode::started_without_models`).
    async fn replay_config(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        saved: &SessionMeta,
        off: &super::full_access_bound::OffLatch,
    ) -> bool {
        let Some(sid) = session.read_meta(|m| m.agent_session_id.clone()) else { return false };
        // The chat's mode from before this start, or the one it holds since a start that did not
        // take it (`held_mode.rs`). A resumed chat saved in a full-access mode does not get it
        // back while the setting is off, nor keeps holding it.
        let last = session.applied.lock().unwrap_or_else(|e| e.into_inner()).replay_mark.clone();
        let replayed_mode = super::held_mode::mode_to_replay(saved, last.as_deref());
        if let Some((mode, by_cmux)) = &replayed_mode {
            if !super::start_mode::is_full_access(mode) || off.allows_full_access() {
                self.replay_mode(session, child, &sid, mode, *by_cmux).await;
            } else {
                session.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_held = None;
            }
        }
        let opts: Vec<(String, Value)> = saved
            .config_options
            .as_deref()
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter(|o| {
                        !super::muse_effort::synthetic(o) && !super::meta_effort::synthetic(o)
                    })
                    .filter_map(|o| {
                        Some((o.get("id")?.as_str()?.to_owned(), o.get("currentValue")?.clone()))
                    })
                    .collect()
            })
            .unwrap_or_default();
        // A legacy ACP model report is the selected model for harnesses such as Codex. It can
        // coexist with a config-option model that only reflects the fresh harness's default, so
        // let the carried report win and skip that stale option.
        let legacy_model = saved
            .models
            .as_ref()
            .and_then(|m| m.get("currentModelId"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        let mut model_refused = false;
        if let Some(model) = legacy_model.as_deref() {
            match child
                .request(method::SESSION_SET_MODEL, {
                    // A level the model lists on itself goes with it (`meta_effort.rs`).
                    let mut params = json!({"sessionId": sid, "modelId": model});
                    if let Some(tier) = super::meta_effort::current(saved) {
                        params["_meta"] = json!({"reasoningEffort": tier});
                    }
                    params
                })
                .await
            {
                Ok(res) => {
                    let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(reported) = res.get("models").filter(|v| !v.is_null()) {
                        meta.models = Some(reported.clone().into());
                    }
                    if let Some(models) = meta.models.as_deref_mut().and_then(Value::as_object_mut)
                    {
                        models.insert("currentModelId".into(), json!(model));
                    } else {
                        meta.models = Some(json!({"currentModelId": model}).into());
                    }
                }
                Err(e) => {
                    model_refused = true;
                    tracing::warn!(session = %session.id, "replay model {model}: {}", e.message)
                }
            }
        }
        // The `mode` option is the mode replayed above: the agent's own report of it, which a
        // start that did not take the mode left at its start mode, would undo that replay.
        let ordered: Vec<(String, Value)> = opts
            .iter()
            .filter(|(k, _)| legacy_model.is_none() || k != "model")
            .filter(|(k, _)| replayed_mode.is_none() || k != "mode")
            .cloned()
            .collect();
        for (id, value) in ordered {
            if value.is_null() {
                continue;
            }
            if value.as_str().is_some_and(super::start_mode::is_full_access)
                && !off.allows_full_access()
            {
                tracing::info!(session = %session.id, "replay {id}: full access is off; kept the harness's own mode");
                continue;
            }
            let params = json!({"sessionId": sid, "configId": id, "value": value});
            let asked = super::full_access_bound::asked_option(&params);
            match child.request(method::SESSION_SET_CONFIG_OPTION, params).await {
                Ok(res) => {
                    // A bare answer took the value asked, as a client's does: under an MDM off
                    // pushed while it was asked, `cap_full_access` then counts it (#26340).
                    super::full_access_bound::record_option_answer(session, &res, asked);
                    if let Some(o) = res.get("configOptions") {
                        self.write_mode_state(session, [ModeWrite::ConfigOptions(o.clone())]);
                    }
                    // A mode that is its `mode` option is cmux's again once this agent runs it.
                    if id == "mode"
                        && let Some(mode) = value.as_str()
                    {
                        self.restore_mode_mark(session, mode);
                    }
                }
                Err(e) => tracing::warn!(session = %session.id, "replay {id}: {}", e.message),
            }
        }
        // The harness may announce its defaults on a model set, then only acknowledge
        // the restored options in RPC replies. Send the final options to attached clients.
        if let Some(options) = session.read_meta(|m| m.config_options.clone()) {
            let update = json!({
                "sessionUpdate": "config_option_update",
                "configOptions": options,
            });
            let msg = json!({
                "jsonrpc": "2.0",
                "method": method::SESSION_UPDATE,
                "params": {"sessionId": sid, "update": update},
            });
            self.append(session, "in", "config_option_update", msg);
        }
        self.append(session, "mux", "config", json!({"replayed": true}));
        super::held_mode::started_without_models(saved, &session.meta(), model_refused)
    }
}

/// A Cloud v2 chat that never finished a turn (nor ran past its first prompt) and whose
/// local draft record is absent (`-32002 no session ...` after the control plane also
/// confirmed no thread for its `clientRef`) has no remote VM or files to lose, so it may
/// start a fresh draft session. Every other failure on a Cloud v2 chat must keep its
/// `agent_session_id` rather than silently detaching onto an empty Cloud machine.
fn cloud_v2_unstarted_missing(meta: &SessionMeta, e: &RpcError) -> bool {
    meta.last_turn.is_none()
        && meta.turn_count <= 1
        && e.code == -32002
        && e.message.starts_with("no session ")
}

/// Cloud v2 binds each session to its acpmux chat id so a fallback or recovery can always
/// rejoin the original remote thread and machine without relying on inherited shell env.
fn attach_cloud_v2_chat_id(params: &mut Value, chat_id: &str, family: &str) {
    if family != "cloud-v2" {
        return;
    }
    let meta_obj = params
        .as_object_mut()
        .map(|root| root.entry("_meta").or_insert_with(|| json!({})))
        .filter(|v| v.is_object())
        .and_then(Value::as_object_mut);
    if let Some(meta_obj) = meta_obj {
        let acpmux = meta_obj.entry("acpmux").or_insert_with(|| json!({}));
        if let Some(acpmux) = acpmux.as_object_mut() {
            acpmux.insert("chatId".into(), json!(chat_id));
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "lifecycle_cold_start_tests.rs"]
mod tests;
