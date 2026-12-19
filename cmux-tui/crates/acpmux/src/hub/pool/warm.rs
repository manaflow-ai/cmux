//! Construct the launch key and manage prewarming and replacement.

use super::*;

impl Hub {
    /// The key and spawn line a new session drafted as `draft` would get.
    pub(super) async fn pool_spec_for(
        &self,
        draft: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
    ) -> Result<PoolSpec, RpcError> {
        // The credential goes into the spawn as the session's own would (`spawn_profile_read`),
        // so the key's auth fingerprint below hashes it: only the same credential matches.
        let spawn = self.spawn_profile_with(draft, profile, defaults_env, credential).await?;
        let sha = match &draft.preset {
            Some(name) => self
                .config
                .read()
                .await
                .presets
                .get(name)
                .and_then(|p| p.system_prompt_sha256.clone()),
            None => None,
        };
        let family = draft.family.clone().unwrap_or_default();
        let (credentials, account) = self.pool.auth.fingerprint(&family, &spawn.env);
        let mut h = std::collections::hash_map::DefaultHasher::new();
        key_env(&spawn.env).hash(&mut h);
        credentials.hash(&mut h);
        // The start's Claude auth choice keys it even where the spawn env drops it (a team route).
        draft.session_env.get(crate::claude_cloud_auth::AUTH).hash(&mut h);
        #[cfg(unix)]
        let pi_context = if !draft.remote_origin
            && crate::config::store_family(&draft.harness, profile) == "pi"
        {
            let context = PoolSpec::read_pi_context(draft.cwd.clone()).await?;
            context.hash(&mut h);
            Some(context)
        } else {
            None
        };
        let answer = crate::agent_tools::CodexAnswer::default();
        let codex = crate::agent_tools::is_codex(draft, Some(profile));
        let family = crate::agent_tools::harness_family(draft, Some(&spawn));
        if codex {
            crate::agent_tools::warm_codex_answer(&draft.cwd, &spawn.argv, &spawn.env, &answer)
                .await;
        }
        let (model, effort) = started_on(&spawn, draft);
        let key = PoolKey {
            origin: if draft.remote_origin { Origin::Remote } else { Origin::Local },
            cwd: draft.cwd.clone(),
            harness: draft.harness.clone(),
            preset: draft.preset.clone(),
            args: spawn.argv.clone(),
            system_prompt_sha256: sha,
            auth: format!("{:016x}", h.finish()),
            account,
            machine: crate::vault::machine_stamp(),
            prompt_suggestions: suggestions_at_start(
                &spawn,
                crate::claude_stdio::prompt_suggestions::enabled_in_settings,
            ),
            settings_file: crate::user_settings::resolved_path(),
            tool_servers: tool_servers(
                crate::agent_tools::current(),
                &spawn.env,
                codex.then_some(crate::agent_tools::CodexLaunch {
                    cwd: &draft.cwd,
                    argv: &spawn.argv,
                    answer: Some(&answer),
                }),
                family.as_deref(),
            ),
            model,
            effort,
            binding: credential.and_then(|c| c.connection()).map(str::to_owned),
            session_rules: crate::context_inventory::new_session_rules(draft, &spawn),
        };
        Ok(PoolSpec {
            key,
            spawn,
            draft: draft.clone(),
            answer,
            #[cfg(unix)]
            pi_context,
        })
    }

    /// The spec for a new local session of `harness`/`preset` in `cwd`.
    pub(super) async fn pool_spec(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        cwd: PathBuf,
    ) -> Result<PoolSpec, RpcError> {
        self.pool_spec_in(harness, preset, cwd, None, &PrewarmShape::default()).await
    }

    /// `pool_spec`; a `spare` (the shape of a session the person started in `cwd`, `Some` with
    /// that session's model request) asks for that model and may also start in the home folder
    /// off macOS (`protected_folders::spare_refusal`). `shape`: what a hinted chat's own
    /// `session/new` will name (its pinned model, workspace and credential), as that start reads them.
    pub(super) async fn pool_spec_in(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        cwd: PathBuf,
        spare: Option<Option<String>>,
        shape: &PrewarmShape,
    ) -> Result<PoolSpec, RpcError> {
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        let r = {
            let cfg = self.config.read().await;
            self.resolve_new(&cfg, harness, &preset, None, false, None)?
        };
        let family = crate::config::derive_family(&r.agent, &r.profile);
        // A pooled agent starts before anyone asks for it: never in the home
        // folder, `/` or a privacy-protected folder.
        let refusal = if spare.is_some() {
            crate::protected_folders::spare_refusal(&cwd)
        } else {
            crate::protected_folders::unasked_refusal(&cwd)
        };
        if let Some(reason) = refusal {
            return Err(RpcError::invalid_params(reason));
        }
        let (cwd, _) = crate::hub::adoption::session_cwd(Some(cwd), None, &family, &[])?;
        let spawn_model = profile_takes_model_at_spawn(&r.profile)
            || r.defaults.env.values().any(|v| v.contains("${model}"));
        // The model a new chat here would start on (`new_session`): a spare keeps its session's;
        // a plain chat takes the start value (`start_defaults.rs`), which the key now carries
        // (`started_on`), so a prewarmed agent runs the model the chat it serves would.
        let start_model = || {
            let plain = r.preset_name.is_none()
                && r.folder_root.is_none()
                && r.profile.model.is_none()
                && !crate::hub::start_defaults::profile_sets_model(&r.profile, &r.defaults.env);
            if plain {
                self.start_defaults(&r.agent, &r.profile, &r.defaults, None).0.map(|s| s.value)
            } else {
                r.defaults.model.clone()
            }
        };
        let mut draft = crate::hub::resolve::draft_meta(crate::hub::resolve::Draft {
            id: String::new(),
            agent: &r.agent,
            profile: &r.profile,
            family: &family,
            preset: r.preset_name.clone(),
            // A model the chat pins is its spawn model, as `session/new` takes a request's
            // (`model_pinned`, lifecycle.rs).
            model_request: match (spawn_model, spare, &shape.model) {
                (false, ..) => None,
                (true, Some(model), _) => model,
                (true, None, Some(pinned)) => Some(pinned.clone()),
                (true, None, None) => start_model(),
            },
            cwd,
            agent_session_id: None,
            policy: r.defaults.policy,
            remote: false,
        });
        {
            let cfg = self.config.read().await;
            draft.cmux_preset_prompt = crate::context_inventory::preset_override(&draft, &cfg);
            // The rules a new chat captures go on its command line (`launch_args`): a pooled
            // agent started with the same ones has the same key, so the chat can take it.
            draft.cmux_context = Some(crate::context_inventory::snapshot_session(&draft, &cfg));
        }
        draft.workspace_id = shape.workspace_id.clone();
        if r.profile.kind == crate::config::HarnessKind::ClaudeStdio || family == "claude" {
            draft.session_env = shape.claude_auth.clone();
        }
        // Pooled entries start as a person's chat (`sr2_priority::mark`, `key_env`).
        draft.created_by = Some(crate::store::CreatedBy {
            kind: crate::store::CreatorKind::Person,
            workspace: shape.workspace_id.clone(),
            session: None,
            by: None,
            via: None,
        });
        self.pool_spec_for(&draft, &r.profile, &r.defaults.env, shape.credential.as_ref()).await
    }

    /// `_acpmux/prewarm`: accepted at once; after the debounce, the newest
    /// hint (and nothing older) starts warming in the background.
    pub async fn prewarm(self: &Arc<Self>, req: PrewarmRequest) -> Result<Value, RpcError> {
        if req.remote {
            return Err(RpcError::invalid_params(
                "a remote-origin connection never uses the session pool",
            ));
        }
        if req.release {
            return Ok(self.pool_release(req).await);
        }
        // Cloud opt-out and Disconnect reach bound sessions and, by the key's `binding`, the
        // entries warmed for them (`pool_withdraw_bindings`). A key or token with no binding has
        // nothing for a withdrawal to reach, and an endpoint credential is checked at launch:
        // both stay out of the pool, as Gemini and Grok credentials do.
        if req.shape.credential.as_ref().is_some_and(|credential| {
            let secret =
                credential.key_provider().is_some() || credential.uses_claude_subscription_token();
            matches!(credential.family(), CredentialFamily::Gemini | CredentialFamily::Grok)
                || credential.check_launch_destination().is_err()
                || (secret && credential.connection().is_none())
        }) {
            return Ok(json!({"accepted": false}));
        }
        if crate::launch_policy::agent_launch_disabled() {
            return Ok(
                json!({"accepted": false, "reason": crate::launch_policy::DISABLED_MESSAGE}),
            );
        }
        if !self.pool_enabled().await {
            return Ok(json!({"accepted": false, "reason": "the session pool is off"}));
        }
        // No folder named, no pooled agent: never the home folder or `/` by
        // default (LAUNCH-NO-TCC-PROMPTS).
        let Some(cwd) = req.cwd.clone().or_else(|| {
            self.sessions()
                .into_iter()
                .find(|s| !s.read_meta(|m| m.remote_origin))
                .map(|s| s.read_meta(|m| m.cwd.clone()))
        }) else {
            return Ok(json!({"accepted": false, "reason": "no folder to prewarm in"}));
        };
        if let Some(reason) = crate::protected_folders::unasked_refusal(&cwd) {
            return Ok(json!({"accepted": false, "reason": reason}));
        }
        let generation = self.pool.hint_gen.fetch_add(1, Ordering::SeqCst) + 1;
        let epochs = self.pool_harness_epochs();
        let debounce = if req.immediate {
            Duration::ZERO
        } else {
            Duration::from_millis(self.config.read().await.pool.debounce_ms)
        };
        let hub = self.clone();
        let PrewarmRequest { harness, preset, wait, trust_gate, trust_web, shape, .. } = req;
        let task = tokio::spawn(async move {
            if !debounce.is_zero() {
                let clock = lock(&hub.clock).clone();
                let at = clock.now() + debounce;
                clock.sleep_until(at).await;
            }
            if hub.pool.hint_gen.load(Ordering::SeqCst) != generation
                || harness.as_deref().is_some_and(|h| hub.pool_harness_evicted(h, &epochs))
            {
                return Ok(None);
            }
            hub.wait_startup().await;
            let spec = hub.pool_spec_in(harness, preset, cwd, None, &shape).await?;
            if trust_gate && let Some(paths) = hub.trust_gate() {
                let folder = spec.draft.cwd.to_string_lossy().into_owned();
                // Claude for a claude-stdio launcher (cmux#66062); the refusal names the folder.
                let family = hub.session_trust_family(&spec.draft).await;
                if !hub.folder_trusted_cwd(paths, folder.clone(), family, trust_web).await {
                    return Err(RpcError::invalid_params(format!(
                        "trust.pending: answer the trust question for the folder first ({folder})"
                    ))
                    .with_data(json!({"reason": "trust.pending", "cwd": folder})));
                }
            }
            let key = spec.key.clone();
            let epoch = epochs.get(&key.harness).copied().unwrap_or(0);
            if !hub.pool_want_checked(Role::Hinted, spec, Some(epoch), false).await {
                return Ok(None);
            }
            Ok::<_, RpcError>(Some(key))
        });
        if !wait {
            return Ok(json!({"accepted": true}));
        }
        let key = task.await.map_err(internal)??;
        if let Some(key) = &key {
            self.pool_settled(key).await;
        }
        Ok(json!({"accepted": true, "superseded": key.is_none(), "pool": self.pool_view_json()}))
    }

    /// `_acpmux/prewarm` with `release`: the hint for this harness in this cwd is taken back
    /// and its entry ends unless the last-used role still wants it. Starts nothing, so it
    /// needs no Trust answer. A debounced hint still waiting is not superseded: it may be
    /// another new chat's, in another folder.
    pub(super) async fn pool_release(&self, req: PrewarmRequest) -> Value {
        let Some(cwd) = req.cwd else { return json!({"released": 0}) };
        // Resolve only the hint identity. Closing a draft must also
        // tear down a spare when its instructions are no longer readable.
        self.rediscover_head(req.harness.as_deref(), req.preset.as_deref()).await;
        let resolved = {
            let cfg = self.config.read().await;
            self.resolve_new(&cfg, req.harness, &req.preset, None, false, None)
        };
        let Ok(r) = resolved else { return json!({"released":0}) };
        let family = crate::config::derive_family(&r.agent, &r.profile);
        let Ok((cwd, _)) = crate::hub::adoption::session_cwd(Some(cwd), None, &family, &[]) else {
            return json!({"released":0});
        };
        let (released, ended) = lock(&self.pool.pool).release(&cwd, Some(&r.agent));
        self.pool_end_unused(ended);
        json!({"released": released})
    }

    /// Wait until `key` is not warming.
    async fn pool_settled(&self, key: &PoolKey) {
        loop {
            let rx = lock(&self.pool.pool).watch_warming(key);
            let Some(mut rx) = rx else { return };
            if rx.changed().await.is_err() {
                return;
            }
        }
    }

    /// Point `role` at `spec` and start it when nothing holds it.
    pub(super) async fn pool_want(self: &Arc<Self>, role: Role, spec: PoolSpec) {
        self.pool_want_checked(role, spec, None, false).await;
    }

    /// [`pool_want`] for a spare a person's own new session wants again (`spare.rs`,
    /// `Start::Used`): paced one for one by those sessions, so it spends no breaker budget
    /// (`breaker.rs` `admit_paced`).
    pub(super) async fn pool_want_paced(self: &Arc<Self>, role: Role, spec: PoolSpec) {
        self.pool_want_checked(role, spec, None, true).await;
    }

    /// [`pool_want`], aborting without inserting if `spec.key.harness` was evicted after
    /// `expected_epoch`. Returns whether the want was accepted. `paced`: a person's own new
    /// session wants it, so the breaker admits it without spending budget (`admit_paced`).
    pub(super) async fn pool_want_checked(
        self: &Arc<Self>,
        role: Role,
        spec: PoolSpec,
        expected_epoch: Option<u64>,
        paced: bool,
    ) -> bool {
        let harness_epoch =
            expected_epoch.unwrap_or_else(|| self.pool_harness_gen(&spec.key.harness));
        // MDM's off as this pooled start begins: its one read, first, before any await or pool
        // lock (reviews 76 and 124), which every check of the start takes, at completion too
        // (reviews 73, 75 and 77 of #23322).
        let off = self.off_latch();
        if !self.pool_enabled().await {
            return false;
        }
        if lock(&self.pool.oversize).contains(&spec.key) {
            return false;
        }
        let (idle, spare_idle, per_harness) = {
            let cfg = self.config.read().await;
            (
                cfg.pool.idle(),
                cfg.pool.spare_idle(),
                usize::try_from(cfg.pool.hinted_per_harness).unwrap_or(usize::MAX),
            )
        };
        let now = lock(&self.clock).now();
        let wanted = {
            let mut pool = lock(&self.pool.pool);
            if self.pool_harness_gen(&spec.key.harness) != harness_epoch {
                return false;
            }
            pool.set_idle(idle);
            pool.set_spare_idle(spare_idle);
            pool.set_hinted_per_harness(per_harness);
            pool.want(role, spec.key.clone(), now)
        };
        self.pool_end_unused(wanted.evicted);
        self.start_pool_reaper();
        let Some(generation) = wanted.start else { return true };
        // Every background start spends the breaker's budget (`breaker.rs`); over it, or while
        // it is tripped, the key stays wanted with nothing started.
        let admitted = {
            let mut breaker = lock(&self.pool.breaker);
            if paced {
                breaker.admit_paced(&spec.key.harness, now)
            } else {
                breaker.admit(&spec.key.harness, now)
            }
        };
        if !admitted {
            lock(&self.pool.pool).failed(&spec.key, generation);
            return true;
        }
        #[cfg(debug_assertions)]
        crate::hub::full_access_bound::POOL_STARTS.send_modify(|n| *n += 1);
        let hub = self.clone();
        self.scope.spawn_named("pool-start", async move {
            match hub.spawn_pooled(&spec, &off).await {
                Ok(mut p) => {
                    p.ready_at = lock(&hub.clock).now();
                    let id = p.session_id.clone();
                    let back = if hub.pool.stopping.load(Ordering::SeqCst) {
                        Some(p)
                    } else {
                        let now = lock(&hub.clock).now();
                        // MDM forces full access off (#23322): an agent that came up in it is
                        // not kept, where nothing caps it until a chat takes it. The start's off is
                        // judged under the pool lock: an off pushed meanwhile has changed its
                        // count, and the push's drain takes the pool lock after it, so no entry
                        // slips between. The start-mode state's lock is never taken under the pool
                        // lock (review 76).
                        let mut pool = lock(&hub.pool.pool);
                        if (off.off() && p.runs_full_access(&spec.spawn.argv))
                            || hub.pool_harness_gen(&spec.key.harness) != harness_epoch
                        {
                            pool.failed(&spec.key, generation);
                            Some(p)
                        } else {
                            p.harness_epoch = harness_epoch;
                            pool.complete(&spec.key, generation, p, now)
                        }
                    };
                    // In the pool now (or ended below): `stop_pool` finds it there.
                    lock(&hub.pool.starting).remove(&id);
                    match back {
                        Some(p) => end_pooled(p).await,
                        None => hub.pool_after_ready().await,
                    }
                }
                Err(e) => {
                    tracing::warn!(harness = %spec.key.harness, "pooled session failed to start: {e:#}");
                    lock(&hub.pool.pool).failed(&spec.key, generation);
                }
            }
        });
        true
    }

    /// An entry became ready: measure the pool, keep it under the RSS cap
    /// (oldest first), and park ready harnesses when `pool.park` is on.
    pub(super) async fn pool_after_ready(self: &Arc<Self>) {
        let (cap, park) = {
            let cfg = self.config.read().await;
            (cfg.pool.max_rss_mb.saturating_mul(1024 * 1024), cfg.pool.park)
        };
        // A ready entry whose host died (killed, OOM) is removed now rather than found dead at a
        // claim; a spare among them starts again (`spare.rs`).
        self.spare_replace_dead().await;
        let pids: Vec<u32> = lock(&self.pool.pool).ready_mut().map(|p| p.record.host_pid).collect();
        let probe = lock(&self.pool.rss).clone();
        let measured: HashMap<u32, u64> =
            tokio::task::spawn_blocking(move || pids.into_iter().map(|p| (p, probe(p))).collect())
                .await
                .unwrap_or_default();
        let (evicted, held) = {
            let mut pool = lock(&self.pool.pool);
            let mut guard = lock(&self.pool.spare_guard);
            for p in pool.ready_mut() {
                if let Some(rss) = measured.get(&p.record.host_pid) {
                    p.rss = *rss;
                }
                #[cfg(unix)]
                if park && !p.parked {
                    signal_harness(&p.record, libc::SIGSTOP);
                    p.parked = true;
                }
            }
            let evicted = pool.enforce_cap(cap, |p| p.rss);
            // A session over the cap on its own would only start again.
            let mut oversize = lock(&self.pool.oversize);
            let mut held = Vec::new();
            for (v, spare) in &evicted {
                if v.rss > cap {
                    oversize.insert(v.key.clone());
                }
                // Ended by the cap, a spare is held as if it idled out: nothing starts it again
                // on its own until the person uses its harness again (`spare_guard.rs`).
                if *spare && guard.evicted_by_cap(&v.key.harness) {
                    held.push(v.key.harness.clone());
                }
            }
            (evicted.into_iter().map(|(v, _)| v).collect::<Vec<_>>(), held)
        };
        if !evicted.is_empty() {
            tracing::info!(
                count = evicted.len(),
                "session pool over its RSS cap; oldest entries end"
            );
        }
        for harness in held {
            tracing::info!(
                %harness,
                "the RSS cap ended this spare; it starts again when the person uses the harness"
            );
        }
        self.pool_end_unused(evicted);
    }
}
