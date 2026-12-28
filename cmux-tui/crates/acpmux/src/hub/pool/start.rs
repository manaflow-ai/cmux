//! Owns pooled host startup, initialization, and discard lifecycle.

use super::*;

impl Pooled {
    /// Whether this agent, started from `argv`, runs in full access (`runs_full_access`): its
    /// argv, the mode and config options its harness session came up in, and what it reported
    /// for that session since it started (`StartReports`), held until a chat takes it
    /// (`held.rs`; reviews 32 and 46 of #23322).
    pub(super) fn runs_full_access(&self, argv: &[String]) -> bool {
        use crate::hub::full_access_bound::{FullAccessView, runs_full_access};
        let new = self.new_result.as_ref();
        let mut view = FullAccessView::of_session_new(argv, new);
        if let TapSlot::Held(held) = &*self.tap.lock().unwrap_or_else(|e| e.into_inner()) {
            view.reported = held_reports_full_access(held, new);
        }
        runs_full_access(&view).is_some()
    }
}

/// Whether the lines `held` for a pooled agent whose harness answered `session/new` with `new`
/// report full access for its session (`StartReports`).
pub(in crate::hub) fn held_reports_full_access(
    held: &[(Direction, Message, Option<u64>)],
    new: Option<&Value>,
) -> bool {
    let mut reports = crate::hub::full_access_bound::StartReports::default();
    for (dir, msg, _) in held {
        if let (Direction::In, Message::Notification { method: m, params: Some(p) }) = (dir, msg)
            && m == crate::rpc::method::SESSION_UPDATE
        {
            reports.note(p);
        }
    }
    reports.of_answer(new)
}

/// How long a pooled Claude Code's warm call may take before the pool stops waiting for it.
const WARM_BOUND: std::time::Duration = std::time::Duration::from_secs(8);

/// Warm a pooled Claude Code before a chat can take it (`claude_stdio::WARM`): one tiny side
/// question, so the person's first prompt does not pay for the first API connection and first-call
/// setup. It is bounded by [`WARM_BOUND`], and a refusal or timeout leaves the agent as it was
/// (a Claude Code with no `side_question` simply starts unwarmed).
///
/// An answer that is Claude Code's own API error ("(API error: Your account can't receive
/// replies...)") is `Err` with its text: the agent's route cannot answer, so the pool ends it
/// rather than hand it to a chat, whose first turn would retry for minutes and fail (12-18: a
/// phone chat took such a spare; a fresh agent on the same route answered in 4 s).
///
/// The call is for an agent no one waits on yet (a spare, a hint ahead of its chat). A person's
/// `session/new` already waiting on this entry (`Hub::pool_claim_waits`) skips it, and one that
/// starts waiting while it runs stops it being waited on: the claim would otherwise pay the warm
/// call's API round trip, up to `WARM_BOUND`, on top of the boot (run 46309451110: a warm
/// `session_new` of 7532 ms against 1.7 to 3.7 s cold).
async fn warm_claude(hub: &Hub, key: &PoolKey, p: &Pooled) -> Result<(), String> {
    let claimed = || hub.pool_claim_waits(key);
    if claimed() {
        tracing::debug!(session = %p.session_id, "pooled claude warm skipped: a start waits on it");
        return Ok(());
    }
    let started = std::time::Instant::now();
    let warm = p.child.request_within(crate::claude_stdio::WARM, json!({}), WARM_BOUND);
    let claim = async {
        loop {
            let arrived = hub.pool.claim_arrived.notified();
            if claimed() {
                return;
            }
            arrived.await;
        }
    };
    let answer = tokio::select! {
        answer = warm => answer,
        () = claim => {
            tracing::debug!(session = %p.session_id, "pooled claude warm left: a start waits on it");
            return Ok(());
        }
    };
    match answer {
        Some(Ok(reply)) => {
            if let Some(said) = warm_api_error(&reply) {
                return Err(said);
            }
            tracing::debug!(
                session = %p.session_id,
                ms = started.elapsed().as_millis() as u64,
                "pooled claude warmed"
            )
        }
        Some(Err(e)) => {
            tracing::debug!(session = %p.session_id, "pooled claude warm refused: {}", e.message)
        }
        None => tracing::debug!(session = %p.session_id, "pooled claude warm timed out"),
    }
    Ok(())
}

/// The text of a warm answer (`{response}`) that is Claude Code's own API error, which its side
/// question words "(API error: ...)" (2.1.348) and its main loop "API Error: ..."; None for a
/// reply.
pub(super) fn warm_api_error(reply: &Value) -> Option<String> {
    let said = reply.get("response").and_then(Value::as_str)?.trim();
    let bare = said.strip_prefix('(').unwrap_or(said);
    bare.get(..9)
        .filter(|head| head.eq_ignore_ascii_case("api error"))
        .map(|_| said.chars().take(300).collect())
}

fn pooled_host_spec(
    session_id: &str,
    draft: &SessionMeta,
    profile: &HarnessProfile,
    std_cmd: &std::process::Command,
    env: Vec<(String, String)>,
    translator: Option<agent_host::TranslatorSpec>,
    codex_prompt_suggestions: bool,
) -> agent_host::SpawnSpec {
    let dir = pool_dir();
    let claude = profile.kind == crate::config::HarnessKind::ClaudeStdio;
    let codex_bridge = !claude && crate::codex_app_server::is_profile_launch(&profile.argv);
    agent_host::SpawnSpec {
        session_id: session_id.to_owned(),
        program: std_cmd.get_program().to_string_lossy().into_owned(),
        args: std_cmd.get_args().map(|a| a.to_string_lossy().into_owned()).collect(),
        env,
        cwd: draft.cwd.clone(),
        codex_bridge,
        codex_prompt_suggestions,
        codex_broker_cache: if codex_bridge {
            crate::codex_app_server::broker_cache::local_root(draft.remote_origin)
        } else {
            None
        },
        translator,
        socket: agent_host::socket_path(&dir, session_id),
        hosts_dir: dir,
        buffer_cap: agent_host::DEFAULT_BUFFER_CAP,
        // Never a sub-session's checked folder: a sub-session start takes no pooled harness.
        cwd_pin: None,
        orphan_exit: None,
        interrupt_servers: Vec::new(),
        prompt_suggestions_managed: crate::claude_stdio::prompt_suggestions::managed(),
        holder: None,
        copilot_scratch: None,
        local_chatgpt_expiry: None,
        local_kimi_expiry: profile
            .env
            .get(crate::subscriptions::LOCAL_KIMI_EXPIRY)
            .and_then(|expiry| expiry.parse().ok()),
    }
}

impl Hub {
    /// Start one hidden session for `spec` under a fresh reserved id: its
    /// host in the pool directory, `initialize`, then the harness session.
    /// `off`: MDM's off as the pooled start began (`pool_want`), the start's one read of it.
    pub(super) async fn spawn_pooled(
        self: &Arc<Self>,
        spec: &PoolSpec,
        off: &crate::hub::full_access_bound::OffLatch,
    ) -> anyhow::Result<Pooled> {
        let session_id = uuid::Uuid::now_v7().to_string();
        let draft = &spec.draft;
        let name = self.unique_name(&draft.harness);
        let profile = &spec.spawn;
        // MDM forces full access off (#23322): a profile pinning it is never prewarmed.
        if self.refuse_pinned_full_access(off, profile).is_err() {
            anyhow::bail!("{} pins full access, which MDM forces off", draft.harness);
        }
        #[cfg(debug_assertions)]
        self.off_blip_seam();
        let claude = profile.kind == crate::config::HarnessKind::ClaudeStdio;
        let (command_line, translator) = if claude {
            // As `ensure_child` starts a fresh Claude session.
            let fresh_id = uuid::Uuid::now_v7().to_string();
            let effort = current_effort(draft).unwrap_or_else(|| "default".into());
            // The mode a chat on this profile starts in when nothing chose one: a pooled spare of a
            // profile that passes `--dangerously-skip-permissions` waits in Bypass permissions, as
            // acpmux sets no start mode over that pin when the spare is taken.
            let mode = crate::claude_stdio::unchosen_mode(profile).to_owned();
            let model = current_model(draft).unwrap_or_else(|| "default".into());
            let plan = crate::claude_stdio::spawn_plan(
                profile,
                None,
                false,
                Some(&fresh_id),
                Some(&effort),
                &mode,
                Some(&model),
            );
            // The mode the process runs in: a profile may pin its own (`spawn_mode`).
            let mode = crate::claude_stdio::spawn_mode(profile, &mode).to_owned();
            (
                Some((plan.program, plan.args)),
                Some(agent_host::TranslatorSpec {
                    acp_session_id: session_id.clone(),
                    mode,
                    model,
                    effort,
                    fast: current_option(draft, "fast-mode").as_deref() == Some("on"),
                    prompt_suggestions: crate::claude_stdio::prompt_suggestions::chat_pick(
                        current_option(draft, crate::claude_stdio::prompt_suggestions::OPTION),
                    ),
                    recap: current_option(draft, crate::claude_stdio::RECAP_OPTION),
                    claude_session_id: Some(fresh_id),
                    stop_condition: false,
                    resumes_cut_turn: false,
                }),
            )
        } else {
            (None, None)
        };
        // A delivery may have changed the machine's secrets since the last
        // login read: a prewarmed agent never starts on stale or revoked values.
        anyhow::ensure!(
            draft.remote_origin || crate::login_env::machine_env_fresh_before_spawn().await,
            "machine environment changed; login env refresh failed"
        );
        let (cmd, scratch) = crate::agent::harness_command_ready(
            &draft.harness,
            profile,
            &draft.cwd,
            command_line,
            Some((&session_id, &name)),
        )
        .await?;
        anyhow::ensure!(scratch.is_none(), "GitHub Copilot needs a dedicated launch");
        let preview = crate::agent::pinned_preview_format(&cmd);
        let std_cmd = cmd.as_std();
        let env = if draft.remote_origin {
            crate::agent::command_env_cleared(&cmd)
        } else {
            crate::agent::command_env(&cmd)
        };
        // The class it runs at once a chat's start took it, from the harness's own env: its
        // profile's value as resolved (`cpu_class.rs`). Until then it stays at normal class.
        let run_class = crate::cpu_class::CpuClass::for_session(
            profile.kind,
            &profile.argv,
            env.iter().map(|(k, v)| (k.as_str(), v.as_str())),
        );
        let mut host_spec = pooled_host_spec(
            &session_id,
            draft,
            profile,
            std_cmd,
            env,
            translator,
            // A person can claim this bridge only under the same setting it was warmed with.
            spec.key.prompt_suggestions == Some(true),
        );
        // The agent holder (`agent_host/custody.rs`), as for a session's own host.
        #[cfg(unix)]
        if crate::agent_host::custody::holder_on()
            && host_spec.translator.is_none()
            && !host_spec.codex_bridge
        {
            host_spec.holder = Some(agent_host::HolderSpec::default());
        }
        // No host starts once `stop_pool` began: it could not end it.
        if self.pool.stopping.load(Ordering::SeqCst) {
            anyhow::bail!("the daemon is stopping");
        }
        let launcher = agent_host::link::HostLauncher::current()?;
        // Its MCP configs are read before it starts, never after (`hub/idle_census.rs`).
        let launch = crate::agent::Launch::new(
            &host_spec.program,
            &host_spec.args,
            &host_spec.env,
            &host_spec.cwd,
        );
        let servers = crate::hub::LaunchServers::read(
            &launch,
            spec.draft.family.clone().unwrap_or_default(),
            spec.spawn.kind,
        )
        .await;
        servers.configure_host(&mut host_spec, self.orphan_exit());
        // `link::spawn` waits for the host while its process is alive. Do not
        // wrap that wait in a wall-clock cutoff: a loaded machine can take
        // minutes to schedule the host and that is still a valid start. The
        // host exits (or daemon shutdown) remain the terminal conditions.
        let record = agent_host::program_wait::spawn(&launcher, &host_spec).await?;
        // Not at a background class another process set (`cpu_class.rs`, item 1). Its host reaps
        // it: a harness that already ended leaves the pid to a process of this user at most.
        if let Some(pid) = record.harness_pid {
            crate::cpu_class::clear_running(pid);
        }
        lock(&self.pool.starting).insert(session_id.clone(), record.clone());
        let started =
            self.start_pooled(session_id.clone(), name, record.clone(), spec, claude, off).await;
        let started = started.map(|p| {
            p.child.record_launch(servers);
            p.child.set_run_class(run_class);
            Pooled { preview, ..p }
        });
        if started.is_err() {
            lock(&self.pool.starting).remove(&session_id);
        }
        started
    }

    /// The rest of `spawn_pooled` once its host runs: attach, `initialize`,
    /// and the harness session. A live process is allowed to finish; the
    /// progress-aware wait only ends a process that has received CPU but made
    /// no answer for the real wedged-peer hazard bound. On failure the host is
    /// ended.
    async fn start_pooled(
        self: &Arc<Self>,
        session_id: String,
        name: String,
        record: HostRecord,
        spec: &PoolSpec,
        claude: bool,
        latch: &crate::hub::full_access_bound::OffLatch,
    ) -> anyhow::Result<Pooled> {
        let draft = &spec.draft;
        if self.pool.stopping.load(Ordering::SeqCst) {
            end_pooled_host(&record).await;
            anyhow::bail!("the daemon is stopping");
        }
        // MDM's off as this start began (`latch`, reviews 71, 73 and 77 of #23322): a report of
        // full access while it starts ends it then, an unset after the off too, not at its answer.
        let reported = Arc::new(tokio::sync::Notify::new());
        let reported_off = Arc::new(AtomicBool::new(false));
        let (hub, notify, flag) = (Arc::downgrade(self), reported.clone(), reported_off.clone());
        let id = session_id.clone();
        let (tap, slot) = holding_tap(move || {
            notify.notify_one();
            if let Some(hub) = hub.upgrade() {
                hub.pool_reported(&id, &flag);
            }
        });
        let (inbound, target) = holding_inbound();
        let attach =
            ChildAgent::attach_hosted(&draft.harness, record.clone(), 0, Vec::new(), inbound, tap);
        // `agent_host::link::connect` owns the hello/liveness decision. An
        // outer 90 s timeout used to turn a slow but live host into a failed
        // prewarm, so let the link settle or report its peer exit.
        let attached = attach.await;
        let child = match attached {
            Ok(Attached::Ready(child, _, _)) => child,
            Ok(Attached::Incompatible { .. }) => {
                end_pooled_host(&record).await;
                anyhow::bail!("a host of this build refused its controller")
            }
            Err(e) => {
                end_pooled_host(&record).await;
                return Err(e);
            }
        };
        let started = async {
            let init =
                crate::hub::acp_version::initialize(&child, initialize_params(), draft).await?;
            // An agent signed in by its key says so first (`acp_key_auth.rs`).
            let family = crate::config::derive_family(&draft.harness, &spec.spawn);
            if let Some(params) = crate::acp_key_auth::authenticate_params(&family, &init, |k| {
                crate::acp_key_auth::launch_var(&spec.spawn.env, &family, k)
            }) {
                child.request(method::AUTHENTICATE, params).await?;
            }
            let new_result = if claude {
                None
            } else {
                Some(
                    child
                        .request(
                            method::SESSION_NEW,
                            self.acp_params(
                                &session_id,
                                draft,
                                &spec.spawn,
                                None,
                                &child,
                                &spec.answer,
                                &init,
                            )
                            .await,
                        )
                        .await?,
                )
            };
            Ok::<_, RpcError>((init, new_result))
        };
        let held = slot.clone();
        let held_full = move || {
            let slot = held.lock().unwrap_or_else(|e| e.into_inner());
            matches!(&*slot, TapSlot::Held(h) if held_reports_full_access(h, None))
        };
        let outcome = tokio::select! {
            started = Self::wait_for_start(&child, started) => {
                started.map_err(|e| anyhow::anyhow!("{}", e.message))
            }
            () = latch.reported_under_off(&reported, held_full) => {
                Err(anyhow::anyhow!("its harness reported full access, which MDM forces off"))
            }
        };
        let (init, new_result) = match outcome {
            Ok(v) => v,
            Err(e) => {
                let _ = tokio::time::timeout(END_GRACE, child.terminate(END_GRACE)).await;
                end_pooled_host(&record).await;
                return Err(e);
            }
        };
        let p = Pooled {
            session_id,
            name,
            key: spec.key.clone(),
            child,
            record,
            claude,
            init,
            new_result,
            tap: slot,
            target: Some(target),
            rss: 0,
            parked: false,
            opencode_asks: spec.spawn.env.contains_key(crate::opencode_ask::MARKER),
            preview: Default::default(),
            reported_off,
            started: latch.clone(),
            claimed_under: None,
            codex_answer: None,
            ready_at: Duration::ZERO,
            harness_epoch: 0,
        };
        if !spec.context_current().await {
            end_pooled(p).await;
            anyhow::bail!("the folder instructions changed while the session was warming");
        }
        // An off this start began under, or that began while it ran, holds though an unset
        // followed (review 73): an agent that came up in full access then is not kept.
        if latch.off() && p.runs_full_access(&spec.spawn.argv) {
            end_pooled(p).await;
            anyhow::bail!("it came up in full access, which MDM forces off");
        }
        if claude && crate::config::spare_warm_enabled() {
            if let Err(said) = warm_claude(self, &spec.key, &p).await {
                end_pooled(p).await;
                anyhow::bail!("its warm call answered with an API error: {said}");
            }
        }
        Ok(p)
    }

    /// Wait for a pooled harness request while observing its process. A machine
    /// under load may leave the harness with no CPU for a while; that is progress
    /// waiting, not a failed start. Once the process has received CPU, the long
    /// hazard bound protects the pool from a genuinely wedged peer. Every tick is
    /// also a visible progress record for diagnostics and the warming status.
    async fn wait_for_start<T>(
        child: &ChildAgent,
        start: impl std::future::Future<Output = Result<T, RpcError>>,
    ) -> Result<T, RpcError> {
        let began = tokio::time::Instant::now();
        let mut tick = tokio::time::interval_at(began + START_PROGRESS, START_PROGRESS);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        tokio::pin!(start);
        let mut last_cpu_ms = None;
        // The last read of a harness macOS can read: what it did since is judged over its whole
        // process tree, page-ins too (`HarnessState::worked_since`).
        let mut last_state: Option<(crate::cpu_class::HarnessState, tokio::time::Instant)> = None;
        let mut no_progress_since = None;
        let mut unread_since = None;
        loop {
            tokio::select! {
                done = &mut start => return done,
                _ = tick.tick() => {
                    if !child.is_alive().await {
                        return Err(RpcError::internal("agent process closed during pooled start"));
                    }
                    let seen = child.harness_seen().await;
                    let waited = began.elapsed();
                    match seen {
                        crate::cpu_class::HarnessSeen::Running(state) => {
                            unread_since = None;
                            let worked = last_state
                                .as_ref()
                                .is_some_and(|(last, at)| state.worked_since(last, at.elapsed()));
                            if state.cpu_ms > 0 && !worked {
                                let since = *no_progress_since.get_or_insert(tokio::time::Instant::now());
                                if since.elapsed() >= START_HAZARD {
                                    return Err(RpcError::internal(format!(
                                        "pooled agent made no progress for {START_HAZARD:?}: {state}"
                                    )));
                                }
                            } else {
                                no_progress_since = None;
                            }
                            last_cpu_ms = Some(state.cpu_ms);
                            tracing::info!(
                                waited_ms = waited.as_millis() as u64,
                                cpu_ms = state.cpu_ms,
                                threads_running = state.threads_running,
                                processes = state.processes,
                                pageins = state.pageins,
                                "pooled agent start waiting; machine busy"
                            );
                            last_state = Some((state, tokio::time::Instant::now()));
                        }
                        // A hosted child can be alive before it reports a harness
                        // pid. Keep waiting in that state; `is_alive` above is the
                        // terminal process-liveness check.
                        crate::cpu_class::HarnessSeen::Unread => {
                            last_state = None;
                            let cpu_ticks = child
                                .pid
                                .and_then(crate::cpu_class::harness_cpu_ticks);
                            if let Some(cpu_ticks) = cpu_ticks {
                                unread_since = None;
                                let cpu_progressed =
                                    last_cpu_ms.is_some_and(|last| cpu_ticks > last);
                                if cpu_ticks > 0 && !cpu_progressed {
                                    let since = *no_progress_since
                                        .get_or_insert(tokio::time::Instant::now());
                                    if since.elapsed() >= START_HAZARD {
                                        return Err(RpcError::internal(format!(
                                            "pooled agent made no progress for {START_HAZARD:?} (Linux CPU ticks: {cpu_ticks})"
                                        )));
                                    }
                                } else {
                                    no_progress_since = None;
                                }
                                last_cpu_ms = Some(cpu_ticks);
                                tracing::info!(
                                    waited_ms = waited.as_millis() as u64,
                                    cpu_ticks,
                                    "pooled agent start waiting; machine busy"
                                );
                            } else {
                                last_cpu_ms = None;
                                last_state = None;
                                no_progress_since = None;
                                let since =
                                    *unread_since.get_or_insert(tokio::time::Instant::now());
                                if since.elapsed() >= START_UNREAD_HAZARD {
                                    return Err(RpcError::internal(format!(
                                        "pooled agent has no progress signal for {START_UNREAD_HAZARD:?}"
                                    )));
                                }
                                tracing::info!(
                                    waited_ms = waited.as_millis() as u64,
                                    "pooled agent start waiting; progress signal unavailable"
                                );
                            }
                        }
                        crate::cpu_class::HarnessSeen::NotStarted
                        | crate::cpu_class::HarnessSeen::Ended => {
                            unread_since = None;
                            no_progress_since = None;
                            last_cpu_ms = None;
                            last_state = None;
                            tracing::info!(
                                waited_ms = waited.as_millis() as u64,
                                "pooled agent start waiting; machine busy"
                            );
                        }
                    }
                }
            }
        }
    }

    /// End entries nobody will take (in the background).
    /// End entries no chat took (evicted, released, idled out, over the cap, dead): each one
    /// that ends soon after it became ready is churn for the start breaker (`breaker.rs`).
    pub(super) fn pool_end_unused(&self, entries: Vec<Pooled>) {
        if !entries.is_empty() {
            let now = lock(&self.clock).now();
            let mut breaker = lock(&self.pool.breaker);
            for p in &entries {
                breaker.note_unused_end(&p.key.harness, p.ready_at, now);
            }
        }
        self.pool_discard(entries);
    }

    /// Whether a start of `harness` no person asked for may run now (`breaker.rs`).
    pub(in crate::hub) fn background_start_admitted(&self, harness: &str) -> bool {
        let now = lock(&self.clock).now();
        lock(&self.pool.breaker).admit(harness, now)
    }

    pub(super) fn pool_discard(&self, entries: Vec<Pooled>) {
        // Also called from a drop (`ClaimGuard`): without a runtime the
        // next daemon's sweep ends the host.
        let Ok(rt) = tokio::runtime::Handle::try_current() else { return };
        for p in entries {
            rt.spawn(end_pooled(p));
        }
    }

    /// Snapshot of every harness's current invalidation epoch (`pool_evict_harness`).
    pub(super) fn pool_harness_epochs(&self) -> HashMap<String, u64> {
        lock(&self.pool.harness_gen).clone()
    }

    /// Current invalidation epoch for `harness` (`0` until evicted).
    pub(super) fn pool_harness_gen(&self, harness: &str) -> u64 {
        lock(&self.pool.harness_gen).get(harness).copied().unwrap_or(0)
    }

    /// Whether `harness` was evicted since `epochs` was captured.
    pub(super) fn pool_harness_evicted(
        &self,
        harness: &str,
        epochs: &HashMap<String, u64>,
    ) -> bool {
        let expected = epochs.get(harness).copied().unwrap_or(0);
        self.pool_harness_gen(harness) != expected
    }

    /// Atomically take a ready entry for `key` and read its harness's invalidation epoch under
    /// the pool lock so a concurrent `pool_evict_harness` cannot slip between take and claim.
    pub(super) fn pool_take_with_epoch(
        &self,
        key: &PoolKey,
        discard_other: bool,
    ) -> (Take<Pooled>, u64) {
        let mut pool = lock(&self.pool.pool);
        let epoch = self.pool_harness_gen(&key.harness);
        (pool.take_or_keep(key, discard_other), epoch)
    }

    /// Insert `p` into `claimed` iff `p.key.harness` was not evicted since `expected_epoch`.
    /// Returns `Err(p)` to be discarded when an auth eviction happened while `p` was out of the
    /// pool during liveness checks.
    pub(super) fn pool_insert_claimed(
        &self,
        id: String,
        mut p: Pooled,
        expected_epoch: u64,
    ) -> Result<(), Pooled> {
        let mut claimed = lock(&self.pool.claimed);
        if self.pool_harness_gen(&p.key.harness) != expected_epoch {
            return Err(p);
        }
        p.harness_epoch = expected_epoch;
        claimed.insert(id, p);
        Ok(())
    }

    /// Evict every pooled or claimed entry whose key `pick` chooses. When `bump_harness` is set,
    /// its invalidation epoch advances under the same lock order (`pool` -> `claimed` ->
    /// `harness_gen`) so no in-flight prewarm, start, claim or return for that harness can insert
    /// a stale process afterward, while unrelated harnesses stay untouched.
    pub(super) fn pool_evict_where(
        &self,
        bump_harness: Option<&str>,
        pick: impl Fn(&PoolKey) -> bool,
    ) {
        let ended = {
            let mut pool = lock(&self.pool.pool);
            let mut claimed = lock(&self.pool.claimed);
            if let Some(harness) = bump_harness {
                let mut gens = lock(&self.pool.harness_gen);
                *gens.entry(harness.to_owned()).or_insert(0) += 1;
            }
            let mut ended = pool.remove_keys(&pick);
            let ids: Vec<String> =
                claimed.iter().filter(|(_, p)| pick(&p.key)).map(|(id, _)| id.clone()).collect();
            ended.extend(ids.iter().filter_map(|id| claimed.remove(id)));
            ended
        };
        self.pool_discard(ended);
    }

    /// A turn failed on a sign-in error (`auth.signed_out`, `auth.expired`): drop pooled entries
    /// for `harness` (ready, warming or claimed) and advance only `harness`'s invalidation epoch
    /// so a retry after re-authenticating never picks up a process warmed under the expired
    /// session, without cancelling unrelated harnesses' prewarms.
    pub(crate) fn pool_evict_harness(&self, harness: &str) {
        self.pool_evict_where(Some(harness), |key| key.harness == harness);
    }
}

/// End one pooled session: continue a parked harness, end it through its
/// host, then by nonce proof if the host still runs.
pub(in crate::hub) async fn end_pooled(p: Pooled) {
    #[cfg(unix)]
    if p.parked {
        signal_harness(&p.record, libc::SIGCONT);
    }
    let _ = tokio::time::timeout(END_GRACE, p.child.terminate(END_GRACE)).await;
    end_pooled_host_only(&p.record).await;
    // Its `cmux` server, which the daemon runs (`mcp_gateway.rs`), goes with the harness.
    crate::mcp_gateway::pooled_ended(
        &crate::config::home(),
        &p.session_id,
        p.claimed_under.is_some(),
    );
}

/// End a pooled host by nonce proof (when it still runs) and remove its
/// pool-directory files.
pub(in crate::hub) async fn end_pooled_host(record: &HostRecord) {
    end_pooled_host_only(record).await;
    // No chat claimed it: its `cmux` server and MCP config go too (`mcp_gateway::pooled_ended`).
    crate::mcp_gateway::pooled_ended(&crate::config::home(), &record.session_id, false);
}

/// [`end_pooled_host`] without the session's MCP side, for [`end_pooled`], which knows whether a
/// chat claimed it.
pub(super) async fn end_pooled_host_only(record: &HostRecord) {
    let dir = pool_dir();
    if agent_host::liveness(&dir, &record.session_id, &record.start_nonce) != Liveness::Dead {
        super::hosts::end_host_blocking(
            dir.clone(),
            record.session_id.clone(),
            Some(record.start_nonce.clone()),
            Some(record.host_pid),
        )
        .await;
    }
    // A host killed outright ended nothing under it, and its harness exits on the closed pipe:
    // a helper that left the group is found only by the host's mark.
    let nonce = record.start_nonce.clone();
    let _ = tokio::task::spawn_blocking(move || agent_host::end_left_behind(&nonce)).await;
    agent_host::remove_artifacts(&dir, record);
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "start_tests.rs"]
mod tests;
