//! Part of `Hub`; see `hub/mod.rs`.

use super::full_access_bound::FullAccessEnd;
use super::policy_mode::refusal_record;
use super::*;

use super::adoption::{Adoption, adopted_in, start_folder};
use super::new_request::{claude_resume_refusal, suffixed_name_among, unique_name_among};
// `turns.rs` names it here.
pub(super) use super::new_request::profile_takes_model_at_spawn;
use super::resolve::{Draft, Resolved, draft_meta};
use super::start_watch::{StartWatch, start_deadline_exceeded, start_hung};
#[path = "lifecycle_cold_start.rs"]
mod cold_start;

/// `person_start` progress note interval.
const START_PROGRESS: std::time::Duration = std::time::Duration::from_secs(10);

/// Purges the exact session if its creation future is cancelled after publication.
pub(super) struct CreationGuard {
    hub: Arc<Hub>,
    session: Arc<Session>,
    created_stops: u64,
    /// Read now: the `/btw` request may drop its mark before the purge.
    inline: Option<super::InlineBtwOwner>,
    armed: bool,
}

impl CreationGuard {
    pub(super) fn new(hub: Arc<Hub>, session: Arc<Session>, created_stops: u64) -> Self {
        let inline = hub.inline_btw_owner(&session);
        Self { hub, session, created_stops, inline, armed: true }
    }

    pub(super) fn disarm(mut self) {
        self.armed = false;
    }
}

impl Drop for CreationGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let hub = self.hub.clone();
        let session = self.session.clone();
        let created_stops = self.created_stops;
        let inline = self.inline.take();
        tokio::spawn(async move {
            hub.discard_failed_creation_owned(&session, created_stops, inline).await;
        });
    }
}

impl Hub {
    // --------------------------------------------------------- lifecycle

    pub async fn new_session(self: &Arc<Self>, req: NewRequest) -> Result<Arc<Session>, RpcError> {
        self.new_session_with_id(req, None).await
    }

    /// Fixed ids (trigger bridge only) skip the pool and publish under the lock, never
    /// replacing a chat.
    pub(crate) async fn new_session_with_id(
        self: &Arc<Self>,
        req: NewRequest,
        fixed_id: Option<String>,
    ) -> Result<Arc<Session>, RpcError> {
        if let Some(id) = fixed_id.as_deref()
            && !crate::adopt::is_bare_id(id)
        {
            return Err(RpcError::invalid_params(
                "fixed session id must contain only letters, digits, '-' or '_'",
            ));
        }
        if fixed_id.is_some() && req.adopt.is_some() {
            return Err(RpcError::invalid_params("fixed session ids cannot adopt another chat"));
        }
        let caller_selected_id = fixed_id.is_some();
        // Waits for harness/launcher checks only (`startup.rs`); bounded, a stuck one names its phase.
        self.wait_spawn_ready_within(super::startup::NEW_SESSION_STARTUP_WAIT).await?;
        // Mutations need the full index; a later check refuses malformed chats.
        if caller_selected_id {
            self.wait_store().await;
        }
        let NewRequest {
            harness,
            preset,
            name,
            suffix_taken_name,
            cwd,
            policy,
            model,
            effort,
            adopt,
            remote,
            vm_boundary,
            env: session_env,
            workspace_id,
            keep_harness_mode,
            starter,
            route,
            subsession,
            lineage,
            created_by,
            disallowed_tools,
            checked_cwd,
            additional_directories,
            stop_condition,
            restricted,
            person,
            wait_start,
            throwaway,
            require_asking,
            credential,
            create_key,
            placed_by,
            priority,
        } = req;
        // A create resent past a restart gets its first session (`create_key.rs`).
        if let Some(key) = create_key.as_deref()
            && let Some(made) = self.created_with_key(key).await
        {
            return Ok(made);
        }
        // The live proven starter; none for remote chats (`remote_origin`).
        let starter = starter
            .filter(|_| !remote)
            .and_then(|id| self.resolve(&id).ok().filter(|s| s.id == id))
            .filter(|s| !s.read_meta(|m| m.remote_origin))
            .map(|s| s.id.clone());
        // An adopted session's harness names the head unless one was given.
        let harness = harness.or_else(|| adopt.as_ref().and_then(|a| a.harness.clone()));
        // New installs count (`rediscover.rs`).
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        // Lookup: preset → head → defaults → explicit values.
        let (
            Resolved {
                agent,
                profile,
                launch_digest,
                defaults,
                head,
                preset_name,
                folder_root,
                preset_digest,
            },
            preset_plain,
        ) = {
            let cfg = self.config.read().await;
            let r =
                self.resolve_new(&cfg, harness, &preset, model.as_deref(), remote, cwd.as_deref())?;
            // Profile-checked (`require_asking.rs`).
            if require_asking {
                let adopting = adopt.is_some();
                super::require_asking::holds_at_start(
                    &cfg, &r.agent, &r.profile, policy, adopting,
                )?;
            }
            let plain = super::start_mode::plain_for_mode(r.preset_name.as_deref(), &cfg);
            (r, plain)
        };
        let agent = agent.as_str();
        if profile.kind == crate::config::HarnessKind::Terminal {
            return Err(terminal_harness_refusal(agent));
        }
        let family = crate::config::derive_family(agent, &profile);
        // The store an adopt reads: every Claude Code profile's is Claude's, whatever its family
        // (`claude-sr2`); the chat keeps `family` and the profile it was asked on.
        let store_family = crate::config::store_family(agent, &profile);
        // Inherit (`start_mode.rs`) from a sub-session's parent, a full-access starter, or any
        // starter under `holdAgentStartsToStarter`; else the default (user 2026-11-03).
        let held = self.config.read().await.hold_agent_starts_to_starter;
        let limits_from = match starter.as_deref() {
            Some(id) if !held && subsession.is_none() => {
                let full = self.resolve(id).ok().is_some_and(|s| {
                    self.caller_access(&s.meta()) == super::subsession_guard::Access::Full
                });
                full.then(|| id.to_owned())
            }
            _ => starter.clone(),
        };
        // Unasked: defaults' capped at the starter's (`start_mode.rs`).
        let inherits_policy = policy.is_none() && limits_from.is_some();
        let policy = match (policy, limits_from.as_deref()) {
            (Some(asked), _) => Some(asked),
            (None, Some(id)) => {
                let daemon = self.config.read().await.permission_policy;
                super::start_mode::inherited_policy(defaults.policy, self.own_policy(id), daemon)
            }
            (None, None) => defaults.policy,
        };
        // `${model}`: model goes in at spawn.
        let spawn_model = profile_takes_model_at_spawn(&profile)
            || defaults.env.values().any(|v| v.contains("${model}"));
        // Start default (start_defaults.rs): saved pick, else catalog. Requests, presets, folder
        // profiles, profile pins and adopts keep request-then-`defaults`.
        let eligible = adopt.is_none() && preset_name.is_none() && folder_root.is_none();
        // Skips remote-origin and mode-pinned profiles; Chief presets are plain (`start_mode.rs`,
        // cmux#27847).
        let mode_plain = adopt.is_none() && preset_plain && folder_root.is_none();
        let mode_eligible =
            super::start_mode::mode_eligible(mode_plain, remote, keep_harness_mode, &profile);
        // Spawn-model harnesses take it in `model_request`.
        let model_pinned = model.is_some()
            || !eligible
            || profile.model.is_some()
            || super::start_defaults::profile_sets_model(&profile, &defaults.env);
        let effort_pinned = effort.is_some() || !eligible || profile.effort.is_some();
        let pinned_model =
            if model_pinned { model.or_else(|| defaults.model.clone()) } else { None };
        let (start_model, start_effort, unfit_effort) = if eligible {
            self.start_defaults(agent, &profile, &defaults, pinned_model.as_deref())
        } else {
            (None, None, None)
        };
        // Only a start whose effort acpmux chose passed the person's level over.
        let unfit_effort = unfit_effort.filter(|_| !effort_pinned);
        // Catalog defaults only if offered.
        let model_from_catalog = !model_pinned
            && start_model
                .as_ref()
                .is_some_and(|s| s.source == super::start_defaults::StartSource::Catalog);
        let (model, model_soft) = match (model_pinned, start_model) {
            (true, _) | (false, None) => (pinned_model, false),
            (false, Some(start)) => (Some(start.value), true),
        };
        // Any start model takes its catalog name: `fable-5.2` → `claude-fable-5-2` (`model_alias.rs`).
        let model_rewrite = match &model {
            Some(m) => Some(self.canonical_model_for(agent, &profile, m)?).filter(|c| c.changed()),
            None => None,
        };
        let model = match model_rewrite.as_ref() {
            Some(c) => Some(c.model.clone()),
            None => model,
        };
        let (effort, effort_soft) = match (effort_pinned, start_effort) {
            (true, _) | (false, None) => (effort.or_else(|| defaults.effort.clone()), false),
            (false, Some(start)) => (Some(start.value), true),
        };
        // Adopt: id checked in the harness store first; its cwd taken.
        let env = [&defaults.env, &profile.env];
        let (recorded, fork, adopted_file, chat_store) =
            match self.adoption(adopt.as_ref(), agent, &store_family, &env, remote).await? {
                Adoption::Existing(existing) => return Ok(existing),
                Adoption::Found { cwd, fork, file, store } => (cwd, fork, file, store),
            };
        // A fork forks the adopted id anew.
        let fork_from = adopt.as_ref().filter(|_| fork).map(|a| a.agent_session_id.clone());
        // A gone recorded folder may be remapped: git runs to compare repositories.
        let cwd_map = adopt.as_ref().map(|a| a.cwd_map.clone()).unwrap_or_default();
        let fam = store_family.clone();
        let (cwd, adopted_cwd, git) =
            tokio::task::spawn_blocking(move || start_folder(cwd, recorded, &fam, &cwd_map))
                .await
                .map_err(|e| RpcError::internal(e.to_string()))??;
        // A folder profile runs only in chats whose folder is inside its folder (H4).
        if let Some(root) = &folder_root
            && !std::fs::canonicalize(&cwd).unwrap_or_else(|_| cwd.clone()).starts_with(root)
        {
            return Err(RpcError::invalid_params(format!(
                "harness {agent} is a folder profile of {}; the chat folder must be inside it",
                root.display()
            )));
        }
        // Remote Claude Code stubs package.json, lockfiles, .env* (`remote_sandbox.rs`): only a
        // checkout or scratch folder (`remote_cwd.rs`). Not respawns or `server/trigger_chat.rs`.
        super::remote_cwd::admit_new(
            super::remote_cwd::NewSession {
                remote,
                trigger: fixed_id.is_some(),
                kind: profile.kind,
            },
            &cwd,
            &std::env::temp_dir(),
            dirs::home_dir().as_deref(),
        )?;
        let mut meta = draft_meta(Draft {
            id: String::new(),
            agent,
            profile: &profile,
            family: &family,
            preset: preset_name.clone(),
            model_request: if spawn_model { model.clone() } else { None },
            cwd,
            // Set before the first spawn, so the harness resumes it.
            agent_session_id: adopt
                .as_ref()
                .filter(|_| fork_from.is_none())
                .map(|a| a.agent_session_id.clone()),
            policy,
            remote,
        });
        (meta.session_env, meta.chat_store, meta.adopted_cwd, meta.git_branch, meta.git_head) =
            (session_env, chat_store, adopted_cwd, git.branch, git.head);
        if !remote && adopt.is_none() {
            let cfg = self.config.read().await;
            meta.cmux_preset_prompt = crate::context_inventory::preset_override(&meta, &cfg);
            meta.cmux_context = Some(crate::context_inventory::snapshot_session(&meta, &cfg));
        }
        // Claude Code takes plain effort as `--effort`; set live it cost 213-271 ms (Linux lane
        // VM) before the first prompt. Others are set live below.
        meta.effort_request = effort
            .clone()
            .filter(|_| profile.kind == crate::config::HarnessKind::ClaudeStdio)
            .filter(|e| crate::claude_stdio::takes_effort_at_spawn(e));
        meta.credential_connection =
            credential.as_ref().and_then(|c| c.connection().map(str::to_owned));
        if meta.credential_connection.is_some() {
            meta.credential_model = model.clone();
        }
        meta.workspace_id = workspace_id;
        // Sources + `agents.additionalDirectories`.
        let additional_directories =
            super::additional_dirs::with_settings(additional_directories, remote);
        meta.additional_directories =
            super::additional_dirs::without_cwd(additional_directories, &meta.cwd);
        // Claude: Stop hook; codex-acp: goal (`stop_condition.rs`).
        meta.stop_condition =
            stop_condition.filter(|_| super::stop_condition::kept_by(&profile, &family));
        // Untrusted read-only needs support.
        if restricted && !super::restricted::kept_by(&profile) {
            return Err(super::restricted::unsupported(&meta.harness));
        }
        meta.restricted = restricted;
        meta.vm_boundary = remote && vm_boundary;
        meta.subsession = subsession;
        meta.lineage = lineage;
        meta.created_by = created_by;
        self.stamp_chief_owner(&mut meta);
        meta.tools
            .off
            .extend(disallowed_tools.iter().map(|t| format!("{}{t}", super::tools::BUILT_IN)));
        // A pooled session of this shape (`pool/`) gives the id; `ensure_child` takes it. Not with
        // own env, route or disallowed tools, a checked sub-session folder, or an agent's create
        // (`starter`): warm agents serve the person's next chat, also since Claude Code and Codex
        // fix prompt suggestions at spawn. Failures are named (`startPoolWhy`, `cloud-instant-start`).
        let failed: Vec<&str> = [
            (fixed_id.is_some(), "fixed_id"),
            (adopt.is_some(), "adopt"),
            (starter.is_some(), "agent_starter"),
            (
                super::pool::uses_prompt_suggestions(&profile)
                    && !super::host_level::pool_serves_person(
                        meta.created_by.as_ref(),
                        person,
                        priority.as_deref(),
                    ),
                "not_person",
            ),
            // Keyed by `PrewarmShape::claude_auth`.
            (!crate::claude_cloud_auth::only_auth_choice(&meta.session_env), "session_env"),
            (route.is_some(), "route"),
            (!meta.tools.off.is_empty(), "tools_off"),
            (!meta.additional_directories.is_empty(), "additional_directories"),
            (meta.stop_condition.is_some(), "stop_condition"),
            (meta.restricted, "restricted"),
            (checked_cwd.is_some(), "checked_cwd"),
        ]
        .into_iter()
        .filter_map(|(fails, why)| fails.then_some(why))
        .collect();
        let shaped = failed.is_empty();
        // An owner credential (`agent_credentials.rs`) needs an entry warmed with it (cmux#45953):
        // the key hashes the spawn env.
        let mut asked = None;
        let pooled = if shaped {
            self.pool_claim(&meta, &profile, &defaults.env, credential.as_ref(), &mut asked).await
        } else {
            None
        };
        // Spares start credential-less: only such shapes are kept.
        let claimable = shaped && credential.is_none() && meta.session_env.is_empty();
        // Exits before `ensure_child` return or end the entry.
        let _claim = pooled.as_ref().map(|id| self.pool_claim_guard(id.clone()));
        let warm = pooled.is_some();
        meta.start_pool = Some(match (shaped, warm) {
            (_, true) => "warm",
            (true, false) => "cold",
            (false, false) => "unshaped",
        });
        meta.start_pool_why = (!failed.is_empty()).then(|| failed.join(","));
        let id =
            fixed_id.unwrap_or_else(|| pooled.unwrap_or_else(|| uuid::Uuid::now_v7().to_string()));
        meta.id = id.clone();
        // Route must exist and serve this family.
        if let Some(route_id) = &route {
            self.check_new_route(route_id, &family, &profile).await?;
        }
        let stores = super::adoption::store_families(&*self.config.read().await);
        // Rehydrate evicted chats matching id, key, name or adopt first (`evict.rs`).
        self.rehydrate_where(|m| {
            m.id == id
                || (create_key.is_some() && m.create_key == create_key)
                || name.as_deref().is_some_and(|n| m.name == n)
                || adopt.as_ref().is_some_and(|a| {
                    m.agent_session_id.as_deref() == Some(a.agent_session_id.as_str())
                })
        });
        // One lock: names can't be published twice.
        let session = {
            let mut sessions = self.sessions.lock().unwrap();
            // Shutdown misses later inserts (shutdown.rs); the CLI resends to the next daemon.
            if self.shutting_down() {
                return Err(super::shutting_down_before_create());
            }
            if sessions.contains_key(&id) || self.importing.lock().unwrap().contains(&id) {
                return Err(RpcError::invalid_params(format!(
                    "session id {id:?} is already in use"
                )));
            }
            if caller_selected_id {
                refuse_stored_fixed_id(self.store.as_ref(), &id)?;
            }
            // Two creates with one key at once get one session.
            if let Some(made) =
                create_key.as_deref().and_then(|key| super::create_key::made_in(&sessions, key))
            {
                return Ok(made);
            }
            // Rechecked under lock: one session per id.
            if let Some(a) = adopt.as_ref().filter(|_| fork_from.is_none())
                && let Some(existing) =
                    adopted_in(&sessions, &stores, &store_family, &a.agent_session_id)
            {
                return Ok(existing);
            }
            meta.name = match name {
                Some(n) => {
                    let taken = sessions.values().any(|s| s.read_meta(|m| m.name == n));
                    // Placed/forwarded starts get `NAME-2`; others refused, for `new --reuse`.
                    let n = if taken && suffix_taken_name {
                        suffixed_name_among(&sessions, &self.evicted.names(), &n)
                    } else if taken {
                        return Err(RpcError::invalid_params(format!(
                            "session name {n:?} is taken"
                        )));
                    } else {
                        n
                    };
                    // The name is a handle (a lane's): the chat is still titled (`titles.rs`).
                    meta.title_source = Some(super::titles::LAUNCHED.to_owned());
                    meta.name_given = true;
                    n
                }
                // A pooled harness was started under its name: keep it.
                None => match self
                    .pool_claimed_name(&id)
                    .filter(|n| !sessions.values().any(|s| s.read_meta(|m| m.name == *n)))
                    .filter(|n| !self.evicted.any_keys(|m| m.name == *n))
                {
                    Some(n) => n,
                    None => unique_name_among(&sessions, &self.evicted.names(), agent),
                },
            };
            meta.wait_start = wait_start;
            meta.throwaway = throwaway;
            // Restart awaits Mac (`credentials.rs`).
            meta.owner_credential = credential.is_some();
            meta.create_key = create_key;
            meta.placed_by = placed_by;
            // Pre-publish, so the first spawn runs at its class.
            if let Some(value) = priority {
                let tag = crate::store::Tag { value, expires_at: None };
                // fleet-only-ok: every user's Cloud chat hits the gateway's class split.
                meta.tags.insert(crate::subrouter_priority::TAG.to_owned(), tag);
            }
            let session = self.make_session(meta);
            *session.codex_answer_asked.lock().unwrap_or_else(|e| e.into_inner()) = asked;
            session.person.store(person, Ordering::SeqCst);
            // No creator recorded: the person's only if asked by them (`host_level.rs`).
            if session.read_meta(|m| m.created_by.is_none()) {
                let start_for = super::host_level::start_for_creator(person);
                session.start_for.store(start_for, Ordering::SeqCst);
            }
            // Pre-publish for first spawn; in memory.
            *session.credential.lock().unwrap_or_else(|e| e.into_inner()) = credential;
            *session.fork_from.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                fork_from.clone();
            // Also in meta: restarts still fork it.
            session.keep_fork_start(true);
            // Later stops end its first start.
            let stops = session.stops.load(Ordering::SeqCst);
            sessions.insert(id.clone(), session.clone());
            // Reopen an id a purge fenced (recreated trigger id), under the lock so before any record.
            self.audit.reopen(&id);
            self.ledger.reopen(&id);
            super::admission::claim(&id);
            (session, stops)
        };
        let (session, created_stops) = session;
        self.update_live_session_index(&session);
        // A new session may parent any row: rebuild closed rows (`Hub::note_rows_reading`).
        self.events.all_rows_stale();
        let creation_guard = CreationGuard::new(self.clone(), session.clone(), created_stops);
        if let Err(e) = self.write_meta(&session) {
            // Registered until CreationGuard purges; retries wait.
            return Err(RpcError::internal(e.to_string()));
        }
        // Bound pre-start so the first spawn uses it (route_switch.rs).
        if let Some(route_id) = &route {
            let (_, state) = crate::routes::places(&*self.config.read().await);
            if let Err(e) =
                crate::routes::set_binding(&state, &format!("chat:{id}"), Some(route_id))
            {
                // CreationGuard owns cleanup, including unregistering this instance.
                return Err(RpcError::invalid_params(e.message().to_owned()));
            }
        }
        // No `git` record yet; keep this baseline.
        self.restore_git_branch(&session, session.read_meta(|m| m.git_branch.clone()));
        self.append(&session, "mux", "created", json!({"harness": agent, "preset": preset_name}));
        if let Some(c) = &model_rewrite {
            self.record_model_rewrite(&session, c, "new");
        }
        // Opt-in usage: count harness kind.
        cmux_usage_patterns::count("agent-chat", agent);
        if let Some(a) = &adopt {
            let adopted = if fork_from.is_some() {
                json!({"agentSessionId": a.agent_session_id, "fork": true})
            } else {
                json!({"agentSessionId": a.agent_session_id})
            };
            self.append(&session, "mux", "adopted", adopted);
        }
        self.note_preset_resolved(&session, preset_digest);
        // A watch starts no harness: it shows and follows the transcript (`watch.rs`).
        if let (Some(file), true) = (&adopted_file, adopt.as_ref().is_some_and(|a| a.watch)) {
            creation_guard.disarm();
            return Ok(self.begin_watch(&session, &store_family, file.clone()));
        }
        // A fresh person-started Claude Code chat spawns in its mode (`claude_spawn_start_mode`),
        // sparing a post-boot `set_mode`; if bypass isn't allowed, `set_mode` below moves it.
        let spawn_start_mode = if !warm
            && mode_eligible
            && limits_from.is_none()
            && profile.kind == crate::config::HarnessKind::ClaudeStdio
        {
            self.claude_spawn_start_mode(&session).await
        } else {
            None
        };
        if let Some(mode) = &spawn_start_mode {
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).modes =
                Some(json!({ "currentModeId": mode }));
        }
        let spawned = self
            .ensure_checked_child(
                &session,
                (&profile, launch_digest, &defaults.env),
                checked_cwd.as_ref(),
                created_stops,
            )
            .await;
        if let Err(e) = spawned {
            // Leave no unstarted or uninitialized session.
            self.discard_failed_creation(&session, created_stops).await;
            creation_guard.disarm();
            return Err(e);
        }
        // cmux's mode (`trust_wait.rs` `full_access_by_cmux`).
        if let Some(mode) = spawn_start_mode {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if crate::web_modes::mode_of(&m).as_deref() == Some(mode.as_str()) {
                m.mode_set_by_cmux = Some(mode);
            }
        }
        // An agent that started fresh instead of resuming fails creation.
        if let Some(a) = adopt.as_ref().filter(|_| fork_from.is_none()) {
            self.check_resumed(&session, a, agent).await?;
            // Replay the adopted transcript: Claude resume shows nothing, Codex logs hidden `.replay`
            // (OpenCode: a database).
            if matches!(store_family.as_str(), "claude" | "codex")
                && let Some(file) = adopted_file.clone()
            {
                self.replay_adopted(&session, &store_family, file).await;
            }
        }
        // Applied once up; a bad value fails creation (no silent other model). A stop fails each
        // `child_for` step (`REQUEST_STOPS`).
        let request = (session.id.clone(), created_stops);
        let applied: Result<(), RpcError> = REQUEST_STOPS.scope(request, async {
            if let Some(m) = &model
                && !spawn_model {
                    // `-m opencode/big-pickle`: catalog lists the full id.
                    let catalog = self.catalog_ids(agent).await;
                    let full = format!("{head}/{m}");
                    let m = if !catalog.is_empty() && !catalog.iter().any(|id| id == m) && catalog.contains(&full) { full } else { m.clone() };
                    // Unlisted model: set_model works but prompts fail.
                    if model_from_catalog && !self.harness_offers(agent, &profile, &m) {
                        tracing::warn!(harness = agent, model = %m, "start model skipped: not offered by the harness");
                        self.append(&session, "mux", "start_default_skipped", json!({"modelId": m, "error": "the harness does not offer this model"}));
                    } else if let Err(e) = self.set_model(&session, &m).await {
                        // Refused: harness default (start_defaults.rs).
                        if model_soft {
                            tracing::warn!(harness = agent, model = %m, "start model skipped: {}", e.message);
                            self.append(&session, "mux", "start_default_skipped", json!({"modelId": m, "error": e.message}));
                        } else if e.message.contains("Method not found") {
                            return Err(RpcError::invalid_params(format!(
                                "harness {agent} takes no model over ACP (no session/set_model); choose it in the harness's own settings, or give its profile a `${{model}}` argv or env entry in config.json"
                            )));
                        } else {
                            let hint = if catalog.is_empty() { String::new() } else { format!("; models: {}", catalog.join(", ")) };
                            return Err(RpcError::invalid_params(format!("model {m:?} for {agent}: {}{hint}", e.message)));
                        }
                    }
                }
            // Spawned on this effort: not reasked; else (a pooled agent) switched live.
            let spawned_on = |e: &str| {
                let m = session.meta();
                m.effort_request.as_deref() == Some(e) && current_effort(&m).as_deref() == Some(e)
            };
            if let Some(e) = effort.as_deref().filter(|e| spawned_on(e)) {
                session.applied.lock().unwrap_or_else(std::sync::PoisonError::into_inner).effort =
                    Some(e.to_owned());
            } else if let Some(e) = &effort {
                match self.set_config(&session, "effort", json!(e)).await {
                    Ok(_) => {}
                    Err(err) if effort_soft => {
                        tracing::warn!(harness = agent, effort = %e, "start effort skipped: {}", err.message);
                        self.append(&session, "mux", "start_default_skipped", json!({"effort": e, "error": err.message}));
                    }
                    Err(err) => return Err(RpcError::invalid_params(format!("effort {e:?} for {agent}: {}", err.message))),
                }
            }
            // Unfit level named at start, never silent (start_defaults.rs UnfitEffort).
            if let Some(u) = &unfit_effort {
                self.append(
                    &session,
                    "mux",
                    "start_default_skipped",
                    json!({"effort": u.effort, "modelId": u.model, "reason": "unsupported_by_model"}),
                );
            }
            // Start mode (start_mode.rs): full access unless set, soft, capped at a proven starter's.
            let start_mode = if mode_eligible {
                // Boxed, as the hold below: inline they outgrow a debug build's 2 MiB stack.
                Box::pin(self.start_mode_for(&session, limits_from.as_deref())).await
            } else {
                None
            };
            if let Some(mode) = start_mode {
                match self.set_mode(&session, &mode).await {
                    Ok(_) => {
                        let starter = limits_from.as_deref();
                        self.inherited_full_access_is_cmux_only_if_theirs(&session, starter);
                    }
                    Err(err) => {
                        tracing::warn!(harness = agent, mode = %mode, "start mode skipped: {}", err.message);
                        self.append(&session, "mux", "start_default_skipped", json!({"modeId": mode, "error": err.message}));
                    }
                }
            }
            // Never laxer than the starter now: an inherited policy narrows to it, the harness moves,
            // else refused.
            let starter = limits_from.as_deref();
            Box::pin(self.hold_to_starter(&session, starter, inherits_policy, mode_eligible))
                .await?;
            // Every chat, presets and pins too.
            let cfg = self.config.read().await;
            // Below approve-all holds or no chat (`policy_mode.rs` `require_enforced`).
            super::policy_mode::require_enforced_as(&session.meta(), &cfg, true)?;
            self.note_unenforced_policy(&session, &cfg);
            Ok(())
        })
        .await;
        if let Err(e) = applied {
            // Never leave a half-configured session behind.
            self.discard_failed_creation(&session, created_stops).await;
            creation_guard.disarm();
            return Err(e);
        }
        // An agent's create warms nothing: the pool is the person's (`pool/`).
        if adopt.is_none() && starter.is_none() {
            self.pool_note_used(&session, claimable);
        }
        creation_guard.disarm();
        Ok(session)
    }

    /// Holds a chat to its `starter` now (`start_mode.rs`, "Inherit"): laxer `inherits_policy`
    /// narrows, a `mode_eligible` harness moves or is refused; a starter that keeps changing refuses.
    async fn hold_to_starter(
        self: &Arc<Self>,
        session: &Arc<Session>,
        starter: Option<&str>,
        inherits_policy: bool,
        mode_eligible: bool,
    ) -> Result<(), RpcError> {
        const ROUNDS: usize = 4;
        let live = || {
            let theirs = starter.and_then(|id| self.resolve(id).ok().filter(|s| s.id == id));
            theirs.map(|s| s.meta())
        };
        let level = |m: &SessionMeta| (m.permission_policy.clone(), crate::web_modes::mode_of(m));
        for _ in 0..ROUNDS {
            let Some(theirs) = live() else { return Ok(()) };
            if inherits_policy && self.policy_set_laxer(&session.meta(), &theirs).await {
                let narrowed = self.set_policy_of(&theirs).await;
                self.set_policy(session, narrowed).await;
            }
            if mode_eligible {
                self.hold_mode(&theirs, session).await?;
            }
            if live().is_none_or(|now| level(&now) == level(&theirs)) {
                return Ok(());
            }
        }
        Err(super::subsession_guard::refusal(
            "start.starter_changing",
            "session/new refused: the session that started this one kept changing its permissions while it started, so this one did not start".into(),
            json!({"starter": starter}),
        ))
    }

    pub(super) fn unique_name(&self, agent: &str) -> String {
        unique_name_among(&self.sessions.lock().unwrap(), &self.evicted.names(), agent)
    }

    /// The agent for a request made at `stops` ([`Session::stops`]): reopens a stopped session;
    /// a later stop ends it (ergo-walk2).
    pub(super) async fn ensure_child(
        self: &Arc<Self>,
        session: &Arc<Session>,
        launch: (
            &crate::config::HarnessProfile,
            String,
            &std::collections::BTreeMap<String, String>,
        ),
        stops: u64,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        // MDM off, read once before any wait (review 123): a brief off holds (reviews 73, 75 and
        // 77 of #23322).
        let off = self.off_latch();
        #[cfg(test)]
        super::full_access_bound::operation_entry(self);
        // One spawn per session; waiters find its child. Idle pass won't end it.
        self.touch(session);
        let _using = session.harness_use.read().await;
        let _spawning = self.spawn_lease(session).await;
        if session.read_meta(super::credentials::claude_login_needs_restart) {
            let child = session.child.lock().await.clone();
            if let Some(child) = child
                && child.is_alive().await
            {
                return Err(super::credentials::claude_login_busy());
            }
            if !Self::host_record_gone(&session.id) {
                return Err(super::credentials::claude_login_busy());
            }
        }
        let (profile, digest, defaults) = launch;
        let spawn = self.spawn_profile(session, profile, digest, defaults).await?;
        let profile = &spawn;
        // Startup runs repo hooks; tool-gating harnesses start at head (repo_sync.rs).
        let head_ok = super::repo_sync::gates_its_tools(profile);
        let cwd = session.read_meta(|m| m.cwd.clone());
        let _repo_ready = super::repo_sync::wait_for_start(session, cwd, head_ok, || {
            session.stops.load(Ordering::SeqCst) != stops
        })
        .await?;
        // Stopped since the request, or purging (`Session::purging`): start nothing. A later
        // request's start after the stop is its own.
        if session.stops.load(Ordering::SeqCst) != stops || session.purging.load(Ordering::SeqCst) {
            return Err(stopped_while_starting());
        }
        // Same refusal repeats, nothing started (`policy_mode.rs` `RefusalLatch`).
        let refusal_key = super::policy_mode::refusal_key(
            &session.meta(),
            self.config.read().await.permission_policy,
            &profile.launch_digest,
        );
        // Only with nothing running: a failed stop's leftover is handled below (review F1). A
        // harness failing alike waits out its window (`launch_backoff.rs`).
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
        // Restores offloaded transcripts (`transcript_offload.rs`): one `stat`.
        self.restore_transcripts(session).await;
        // Capped/held: log `wake-place` (`wake_place.rs`, RFD 0181 B6); start here.
        if self.waking(session) {
            let _ = Box::pin(self.wake_place(session)).await;
        }
        // Boxed: a start is a deep future, and the stack a caller polls it on is not.
        let wake = self.wake_began(session);
        let child = match Box::pin(self.reach_or_start(session, profile, stops, &off)).await {
            Ok(child) => child,
            Err(e) if super::policy_mode::is_unenforceable(&e) => {
                // Keyed by the chat as the refused start left it (its agent reports its mode).
                let key = super::policy_mode::refusal_key(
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
                if super::launch_backoff::is_launch_failure(&e)
                    && let Some((fails, hold)) =
                        session.launch_backoff.failed(&e, std::time::Instant::now())
                {
                    tracing::warn!(session = %session.id, fails, hold_secs = hold.as_secs(), "the same launch failure again: not started for {}s unless the person writes to it: {}", hold.as_secs(), e.message);
                }
                return Err(e);
            }
        };
        // Stopped mid-start (spawn lock held): the stop missed it, so end it; stays closed.
        if session.stops.load(Ordering::SeqCst) != stops
            || session.status() == SessionStatus::Closed
            || session.purging.load(Ordering::SeqCst)
        {
            if let Some(started) = session.child.lock().await.take() {
                started.terminate(super::shutdown::SHUTDOWN_GRACE).await;
            }
            if Self::host_record_live(&session.id) {
                self.end_unadopted_host(session).await;
            }
            child.kill().await;
            // Deleted mid-start: remove its leftovers (temp folder, caller token, MCP config).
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
        // Run CPU class now (`cpu_class.rs`); AutoCloud-placed: background class.
        child.enter_run_class(session.read_meta(|m| m.placed_by.is_some())).await;
        // Codex started sans hook waits for the checkout (repo_sync.rs).
        if super::repo_sync::start_waits_for_all(head_ok, profile, &child) {
            let _repo_ready =
                super::repo_sync::wait(session, session.read_meta(|m| m.cwd.clone()), || {
                    session.stops.load(Ordering::SeqCst) != stops
                })
                .await?;
        }
        Ok(child)
    }

    /// A start ended by a chat delete (`ensure_child`): the delete may have run before these
    /// were written.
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

    /// A failed `new_session` leaves no session unless a request after a stop reopened it.
    /// Holds `spawn_lock` (as every reopen does) from read to purge.
    pub(super) async fn discard_failed_creation(&self, session: &Arc<Session>, created_stops: u64) {
        let inline = self.inline_btw_owner(session);
        self.discard_failed_creation_owned(session, created_stops, inline).await;
    }

    /// `btw.rs` `InlineOwned` mark, if any.
    pub(super) fn inline_btw_owner(&self, session: &Session) -> Option<super::InlineBtwOwner> {
        self.inline_btw
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&session.read_meta(|m| m.name.clone()))
            .cloned()
    }

    /// Inline /btw sessions also drop their harness transcript.
    pub(super) async fn discard_failed_creation_owned(
        &self,
        session: &Arc<Session>,
        created_stops: u64,
        inline: Option<super::InlineBtwOwner>,
    ) {
        if session.purged.load(Ordering::SeqCst) {
            return;
        }
        let _spawning = session.spawn_lock.lock().await;
        // A late cleanup may follow a reuse of the id; touch only this Arc.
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
                    let _ = self.kill(session, true).await;
                }
            }
        }
    }

    /// Reopens for a request after the last stop, else refuses.
    pub(super) fn reopen_to_start(&self, session: &Session, stops: u64) -> Result<(), RpcError> {
        if let Some(to) = session.read_meta(|m| m.moved_to.clone()) {
            return Err(super::transfer_out::moved_error(&to));
        }
        if session.status() == SessionStatus::Closed && !self.reopen(session, stops) {
            return Err(stopped_while_starting());
        }
        Ok(())
    }

    /// Clears `closing` unless a stop came since request (`ensure_child`).
    fn starting(session: &Session, stops: u64) {
        if session.stops.load(Ordering::SeqCst) == stops {
            session.closing.store(false, Ordering::SeqCst);
        }
    }

    /// Live agent, re-reached host, pooled or cold start.
    async fn reach_or_start(
        self: &Arc<Self>,
        session: &Arc<Session>,
        profile: &super::spawn::Spawn,
        stops: u64,
        off: &super::full_access_bound::OffLatch,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        if self.shutting_down() {
            return Err(super::shutdown::shutting_down_error());
        }
        self.refuse_cleared_host(session).await?;
        // MDM off (#23322): a full-access agent ends here; a host whose end failed refuses the
        // chat until it ends (review 51).
        if self.end_if_runs_full_access(session, off.off()).await == FullAccessEnd::StillRunning {
            return Err(super::start_mode::full_access_off());
        }
        let live = session.child.lock().await.clone();
        if let Some(child) = live
            && child.is_alive().await
        {
            // Closed but live: an adopted host outlived the stop.
            if session.status() == SessionStatus::Closed {
                self.reopen_to_start(session, stops)?;
                self.set_status(session, NotWaiting::Ready);
            }
            return Ok(child);
        }
        // Reached again, never restarted.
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
                // Unreachable: end it (nonce proof), start fresh.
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

        // Every start below runs this profile.
        if let Err(e) = self.refuse_pinned_full_access(off, profile) {
            self.append(session, "mux", "full_access_refused", json!({}));
            return Err(e);
        }
        let current = self.opencode_ask_now(session, profile).await;
        let profile = current.as_ref().unwrap_or(profile);
        self.record_spawn_inputs(session, profile).await;
        // The agent runs this argv (`FullAccessView::of_session`), saved before start: a daemon
        // dying mid-start leaves a host judged by it (review 44 of #23322). So is the profile
        // digest (`profile_respawn.rs`), settling a waiting respawn.
        let argv_changed = {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            let changed = m.spawn_argv.as_ref() != Some(&profile.argv)
                || m.launch_digest.as_ref() != Some(&profile.launch_digest);
            // Another launch's `initialize` claims aren't this agent's (`policy_mode.rs` `claim_distrust`).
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
        // Env missing since the first start: logged by name, never value.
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
        // A recorded port held by something else here: logged, never freed. The process table
        // (which may scan the log) is read only when there is a port.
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
        let moves = super::processes::backgrounds_work(profile.kind);
        session.backgrounds_work.store(moves, Ordering::SeqCst);
        // A fresh agent: what acpmux set on the last one is replayed, not assumed.
        self.fresh_agent(session, profile);
        Self::starting(session, stops);
        // A claimed pooled session (`pool/`) is up and initialized; read its `--name` first.
        let pooled_name = self.pool_claimed_name(&session.id);
        if let Some(pooled) = self.pool_take_claimed_for(&session.id, profile, &session.meta(), off)
        {
            #[cfg(debug_assertions)]
            self.take_off_seam();
            // Reopen first so Ready lands open.
            if let Err(e) = self.reopen_to_start(session, stops) {
                super::pool::end_pooled(pooled).await;
                return Err(e);
            }
            let reported_off = pooled.reported_off();
            // Judge under every off the entry lived through (review 122 of #23322), though unset.
            let off = off.merge(&pooled.lived_off());
            match self.adopt_pooled(session, pooled).await {
                // MDM off (#23322, reviews 71, 77): a late report, or one made under a since-unset off, caps.
                Ok((_, reported))
                    if reported_off.load(Ordering::SeqCst) || (reported && off.off()) =>
                {
                    self.stop_full_access_agent(session, true).await;
                    return Err(super::start_mode::full_access_off());
                }
                // Self-set full access: capped like a cold start, else `session/set_mode` may hang
                // holding `spawn_lock`.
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
                            result.map(|()| self.keep_account_home(session, profile, child))
                        }
                        Err(_) => {
                            let harness = Self::starting_harness(session).await;
                            self.abandon_cold_start(session, budget).await;
                            Err(start_deadline_exceeded(budget, &harness))
                        }
                    };
                }
                // Not promotable: it was ended; start cold below.
                Err(e) => tracing::warn!(session = %session.id, "pooled session not taken: {e:#}"),
            }
        }

        // Bounded (cx-m5up): a mute agent would hold `spawn_lock` forever. Re-adoption and pool
        // adoption keep their own bounds (agents may be mid-turn).
        let budget = self.config.read().await.agent_start_timeout();
        let mut retried = false;
        loop {
            // Boxed: a deep future, kept beside retry state.
            let started = Box::pin(self.cold_start(session, profile, stops, off));
            // Agent/lane starts get a deadline; others end on idleness (`StartWatch`).
            let hung_after = *self.start_hung.lock().unwrap_or_else(|e| e.into_inner());
            let waited = async {
                if waits_on_harness(session) {
                    let watch = StartWatch::after(hung_after);
                    self.waiting_start(session, budget, started, Some(watch)).await
                } else {
                    tokio::time::timeout(budget, started).await.ok()
                }
            };
            // A retry's start ends at its turn's Stop (`start_retry.rs`), as any start ends at a stop.
            let raced = tokio::select! {
                started = waited => Some(started),
                () = super::start_retry::stopped_during_retry(session) => None,
            };
            let Some(started) = raced else {
                self.end_cold_start(session).await;
                self.append(session, "mux", "agent_start_stopped", json!({}));
                return Err(super::turns::stopped_before_prompt());
            };
            let failed = match started {
                Some(Ok(child)) => return Ok(self.keep_account_home(session, profile, child)),
                Some(Err(e)) => Some(e),
                None => None,
            };
            // What its harness was doing, read before it is ended (`cpu_class.rs`).
            let harness = Self::starting_harness(session).await;
            // Failed at background class: one retry (`cpu_class.rs`, item 3),
            // each with the full budget (`SESSION_NEW_DEADLINE`). None means hung (`START_HUNG`), not a
            // missed deadline: Chief starts fresh (`turn::is_hung_start`).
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
                Some(e) => e,
                None => {
                    self.abandon_cold_start(session, budget).await;
                    if hung {
                        start_hung(&harness, hung_after)
                    } else {
                        start_deadline_exceeded(budget, &harness)
                    }
                }
            });
        }
    }

    pub(super) fn absorb_session_response(&self, session: &Session, v: &Value) {
        let present = |k: &str| v.get(k).filter(|x| !x.is_null()).cloned();
        let mut writes = Vec::new();
        writes.extend(present("modes").map(ModeWrite::Modes));
        writes.extend(present("configOptions").map(ModeWrite::ConfigOptions));
        self.write_mode_state(session, writes);
        if let Some(models) = present("models") {
            session.meta.lock().unwrap().models = Some(models);
        }
    }

    /// Pending agent requests; None with no agent.
    pub async fn agent_pending_requests(&self, key: &str) -> Option<usize> {
        let session = self.resolve(key).ok()?;
        let child = session.child.lock().await.clone()?;
        Some(child.pending_requests().await)
    }

    /// In-flight client requests (`server/in_flight.rs`); cancels leave at once.
    pub fn requests_in_flight(&self) -> usize {
        self.requests_in_flight.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub(super) async fn child_for(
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

    /// `child_for` fenced by [`Session::stops`] at request time.
    pub(super) async fn child_for_since(
        self: &Arc<Self>,
        session: &Arc<Session>,
        stops: u64,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        // A live full-access harness may skip permission RPCs: wait before a new prompt
        // (`repo_sync.rs`). Judged by what the running agent speaks; one started below waits
        // in `ensure_child`.
        let live = session.child.lock().await.clone();
        let head_ok = match live {
            Some(child) => super::repo_sync::child_gates_its_tools(&child),
            None => {
                let meta = session.meta();
                let cfg = self.config.read().await;
                super::resolve::session_profile(&cfg, &meta.harness, &meta.cwd, meta.remote_origin)
                    .is_ok_and(|p| super::repo_sync::gates_its_tools(&p))
            }
        };
        let cwd = session.read_meta(|m| m.cwd.clone());
        let _repo_ready = super::repo_sync::wait_for_start(session, cwd, head_ok, || {
            session.stops.load(Ordering::SeqCst) != stops
        })
        .await?;
        // Watched: no agent until Take Over.
        if session.read_meta(|m| m.watching.clone()).is_some() {
            return Err(super::watch::read_only());
        }
        // `ensure_child` publishes the child before `initialize`/`session/load` answer, so it is
        // ready only with the spawn lock free. Closed, stopped-since and MDM-off partial-replay
        // hosts go via `ensure_child` (review 3 of #26057).
        let off = self.off_latch();
        if session.status() != SessionStatus::Closed
            && session.stops.load(Ordering::SeqCst) == stops
            && let Ok(_idle) = session.spawn_lock.try_lock()
            && !self.managed_off_runs_full_access(&off, session)
            && let Some(child) = session.child.lock().await.as_ref()
            && child.is_alive().await
            && !(off.off() && child.replay_pending())
            // MDM off: unheard agents end (review 68 of #23322).
            && !(child.is_stopped() && self.full_access_managed_off())
        {
            // Credentials read under the spawn lock.
            if session.read_meta(|meta| meta.credential_withdrawn) {
                return Err(super::credentials::credential_needed());
            }
            if session.read_meta(super::credentials::claude_login_needs_restart) {
                return Err(super::credentials::claude_login_busy());
            }
            return Ok(child.clone());
        }
        // Its own adopted host first, then spawn readiness (`startup.rs`).
        self.wait_adopted(session).await;
        self.wait_spawn_ready().await;
        // Lost owner Cloud credential: wait for the Mac, never the machine route.
        self.owner_credential_ready(session).await?;
        let meta = session.meta();
        let agent = meta.harness.clone();
        let (profile, defaults) = {
            let cfg = self.config.read().await;
            let profile =
                super::resolve::session_profile(&cfg, &agent, &meta.cwd, meta.remote_origin)
                    .map_err(RpcError::invalid_params)?;
            (profile, cfg.defaults_for(&agent))
        };
        let digest = profile.launch_digest();
        self.ensure_child(session, (&profile, digest, &defaults.env), stops).await
    }
}

tokio::task_local! {
    /// A request's session and [`Session::stops`] at arrival; `child_for` fences its later steps.
    pub(super) static REQUEST_STOPS: (String, u64);
}

/// Stopped after the start's request.
pub(super) fn stopped_while_starting() -> RpcError {
    RpcError::invalid_params("the session was stopped while its agent started")
}

/// Refuse any durable path (partial, corrupt, symlink); a read error never permits overwrite.
fn refuse_stored_fixed_id(store: &dyn crate::store::Store, id: &str) -> Result<(), RpcError> {
    let taken = if let Some(path) = store.session_path(id) {
        match std::fs::symlink_metadata(path) {
            Ok(_) => true,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
            Err(error) => {
                return Err(RpcError::internal(format!("read fixed session id: {error}")));
            }
        }
    } else {
        store.load(id).map_err(|error| RpcError::internal(error.to_string()))?.is_some()
    };
    if taken {
        return Err(RpcError::invalid_params(format!(
            "session id {id:?} already exists in the store"
        )));
    }
    Ok(())
}

#[cfg(test)]
#[path = "fixed_id_tests.rs"]
mod fixed_id_tests;

#[cfg(test)]
#[path = "stop_fence_tests.rs"]
mod stop_fence_tests;

#[cfg(test)]
#[path = "probe_off_tests.rs"]
mod probe_off_tests;

#[cfg(test)]
#[path = "taken_name_tests.rs"]
mod taken_name_tests;

/// Keeps `session/load` (or Claude fork prime) output out of the preview, so `lastMessage`
/// stays the chat's newest reply, as `wait --print` reads it. Readers queue an agent's
/// notifications before resolving the load, so `end`'s `ReplayDone` lands after the replay,
/// before the next prompt. Holds are per generation; an abandoned load never ends its
/// (`Session::replaying` keeps both).
pub(super) struct ReplayHold<'a> {
    session: &'a Session,
    agent: &'a crate::agent::ChildAgent,
}

impl<'a> ReplayHold<'a> {
    pub(super) fn start(session: &'a Session, agent: &'a crate::agent::ChildAgent) -> Self {
        session.replaying.lock().unwrap_or_else(|e| e.into_inner()).push(agent.generation);
        Self { session, agent }
    }

    /// Lifts when the inbound loop catches up, or if closed.
    pub(super) async fn end(self) {
        if !self.agent.queue_replay_done().await {
            self.session.end_replay(self.agent.generation);
        }
    }
}

/// The person's or `wait_start` starts wait on the harness until idle `START_HUNG` (`StartWatch`).
fn waits_on_harness(session: &Session) -> bool {
    session.person.load(Ordering::SeqCst) || session.wait_start.load(Ordering::SeqCst)
}
