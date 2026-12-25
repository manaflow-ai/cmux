//! Part of `Hub`; see `hub/mod.rs`.

use super::full_access_bound::FullAccessEnd;
use super::policy_mode::refusal_record;
use super::*;

use super::adoption::{Adoption, adopted_in, start_folder};
use super::new_request::{
    claude_resume_refusal, suffixed_name_with_evicted, unique_name_with_evicted,
};
// `turns.rs` names it here.
pub(super) use super::new_request::profile_takes_model_at_spawn;
use super::resolve::{Draft, Resolved, draft_meta};
use super::start_watch::{StartWatch, start_deadline_exceeded, start_hung};
#[path = "lifecycle_child.rs"]
mod child;
#[path = "lifecycle_cold_start.rs"]
mod cold_start;
#[path = "start_config_fast_path.rs"]
mod start_config_fast_path;

/// How often the person's agent start that is still under way says so (`person_start`).
const START_PROGRESS: std::time::Duration = std::time::Duration::from_secs(10);

/// Owns a session while a creation future is still configuring it. If that future is cancelled
/// after publication, the guard purges the exact session rather than guessing from its name.
pub(super) struct CreationGuard {
    hub: Arc<Hub>,
    session: Arc<Session>,
    created_stops: u64,
    /// The inline `/btw` request's transcript owner, read when the guard is made: the request
    /// may end (and drop its mark) before the spawned purge runs.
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

    /// Create a session, optionally using a caller-selected id.
    ///
    /// The fixed-id path is private to the authenticated trigger bridge. It never
    /// takes an id from the warm pool, and publishes under the sessions lock so a
    /// concurrent creator cannot replace an existing chat.
    pub(crate) async fn new_session_with_id(
        self: &Arc<Self>,
        req: NewRequest,
        fixed_id: Option<String>,
    ) -> Result<Arc<Session>, RpcError> {
        let mut phases = crate::create_phases::CreatePhases::start();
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
        // Harness discovery and launcher checks finish in the background; a new chat waits for
        // them only, never for another chat's adoption or log (`startup.rs`). Bounded: a
        // preparation that never ends answers with its phase, not silence.
        self.wait_spawn_ready_within(super::startup::NEW_SESSION_STARTUP_WAIT).await?;
        // Mutations wait for the complete index. A later durable check also refuses
        // malformed or partially written chats that the startup loader could not install.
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
            service_tier,
            adopt,
            adopt_shown,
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
            opened_for_person,
            person,
            wait_start,
            throwaway,
            require_asking,
            credential,
            create_key,
            start_mode_ask,
            placed_by,
            priority,
        } = req;
        // A create sent again after a restart cut its reply: the session the first one made
        // answers it, on this daemon or the one before (`create_key.rs`).
        if let Some(key) = create_key.as_deref()
            && let Some(made) = self.created_with_key(key).await
        {
            return Ok(made);
        }
        // The proven agent session that asked for this one, as it is now; never for a remote
        // chat, and never one a remote connection started (`remote_origin`).
        let starter = starter
            .filter(|_| !remote)
            .and_then(|id| self.resolve(&id).ok().filter(|s| s.id == id))
            .filter(|s| !s.read_meta(|m| m.remote_origin))
            .map(|s| s.id.clone());
        // An adopted session's harness names the head unless one was given.
        let harness = harness.or_else(|| adopt.as_ref().and_then(|a| a.harness.clone()));
        // A harness installed since the catalog loaded serves this start (`rediscover.rs`).
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        // Resolution is a lookup, never a guess: preset → head (family or
        // profile) → defaults chain → explicit values on top.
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
            let b = (remote, vm_boundary);
            let r = self.resolve_at(&cfg, harness, &preset, model.as_deref(), b, cwd.as_deref())?;
            // Held to asking: checked on this profile, under this read (`require_asking.rs`).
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
        // The starter whose limits this chat takes (`start_mode.rs`, "Inherit"): a sub-session's
        // parent, a starter in full access, or any starter under `holdAgentStartsToStarter`. Else
        // the chat starts at the person's configured default, as a start with no starter does
        // (user 2026-11-03: an agent in Manual left the chats it opened in Manual).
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
        // No policy asked: the defaults' when it is no wider than a starter's, else the starter's
        // own (`start_mode.rs`, "Inherit").
        let inherits_policy = policy.is_none() && limits_from.is_some();
        let policy = match (policy, limits_from.as_deref()) {
            (Some(asked), _) => Some(asked),
            (None, Some(id)) => {
                let daemon = self.config.read().await.permission_policy;
                super::start_mode::inherited_policy(defaults.policy, self.own_policy(id), daemon)
            }
            (None, None) => defaults.policy,
        };
        // `${model}` in argv or env: the model is a spawn parameter, not a set_model call.
        let spawn_model = profile_takes_model_at_spawn(&profile)
            || defaults.env.values().any(|v| v.contains("${model}"));
        // What a new chat starts on when nothing pins it (start_defaults.rs):
        // the saved default (acpmux defaults or the person's pick), else the catalog default.
        // A request value, a preset, a folder profile, a profile's own
        // model/effort (or a model in its argv or env) and an adopted
        // conversation keep today's chain (request, then `defaults`).
        let eligible = adopt.is_none() && preset_name.is_none() && folder_root.is_none();
        // The start mode also skips a remote-origin session (the remote
        // guard settles its mode) and a profile that pins its mode; a built-in Chief subagent
        // preset's chat takes it as a plain chat does (`start_mode.rs`, cmux#27847).
        let mode_plain = adopt.is_none() && preset_plain && folder_root.is_none();
        let mode_eligible =
            super::start_mode::mode_eligible(mode_plain, remote, keep_harness_mode, &profile);
        let settings = eligible.then(|| crate::model_settings::ChatDefaults::current(&family));
        let super::start_defaults::SessionStart {
            model,
            model_from_catalog,
            model_soft,
            effort,
            effort_soft,
            service_tier: default_tier,
            retry_effort,
            unfit_effort,
        } = self.resolve_session_start(agent, &profile, &defaults, settings, model, effort);
        if service_tier.is_some() && adopt.is_some() {
            return Err(RpcError::invalid_params("serviceTier requires a new chat"));
        }
        // Every model a chat starts on, from any entry point (`new -m`, `exec -m`, ACP and MCP
        // starts, a preset, the defaults, a saved pick), as the catalog names it: `fable-5.2`
        // runs as `claude-fable-5-2` (`model_alias.rs`).
        let model_rewrite = match &model {
            Some(m) => Some(self.canonical_model_for(agent, &profile, m)?).filter(|c| c.changed()),
            None => None,
        };
        let model = match model_rewrite.as_ref() {
            Some(c) => Some(c.model.clone()),
            None => model,
        };
        // Adopting checks the id against the harness's own store before
        // anything is created, and takes the conversation's recorded cwd.
        let env = [&defaults.env, &profile.env];
        let (recorded, fork, adopted_file, chat_store) =
            match self.adoption(adopt.as_ref(), agent, &store_family, &env, remote).await? {
                Adoption::Existing(existing) => return Ok(existing),
                Adoption::Found { cwd, fork, file, store } => (cwd, fork, file, store),
            };
        // A fork resumes nothing as itself: it forks the adopted id into a new conversation.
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
        // A remote chain's Claude Code stubs empty package.json, lockfiles and .env* into its
        // folder (scrub mode, `remote_sandbox.rs`): only a checkout or a scratch folder takes it
        // (`remote_cwd.rs`). Creation only: an existing session's respawn is never re-checked, and
        // the trigger bridge's fixed-id chats (`server/trigger_chat.rs`) keep their own folder rule.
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
        // Claude Code takes a plain start effort on its command line (`--effort`), as it takes
        // the model: set after `initialize` it cost one `apply_flag_settings` round trip
        // (213-271 ms on a Linux lane VM) before the chat could take its first prompt. Anything
        // else (another harness, "default", Ultracode) is still set live below.
        meta.effort_request = effort.clone().filter(|e| {
            (profile.kind == crate::config::HarnessKind::ClaudeStdio
                && crate::claude_stdio::takes_effort_at_spawn(e))
                || super::muse_effort::start(&profile.argv, model.as_deref(), e)
        });
        meta.credential_connection =
            credential.as_ref().and_then(|c| c.connection().map(str::to_owned));
        if meta.credential_connection.is_some() {
            meta.credential_model = model.clone();
        }
        meta.workspace_id = workspace_id;
        // Its Sources, then the folders every new chat gets (`agents.additionalDirectories`).
        let additional_directories =
            super::additional_dirs::with_settings(additional_directories, remote);
        meta.additional_directories =
            super::additional_dirs::without_cwd(additional_directories, &meta.cwd);
        // Claude Code (stdio) takes it as a Stop hook, Codex (codex-acp) as its goal
        // (`stop_condition.rs`); the session/new answer says whether it was kept.
        meta.stop_condition =
            stop_condition.filter(|_| super::stop_condition::kept_by(&profile, &family));
        // Read-only in a folder not trusted (`restricted.rs`): only a harness that can keep it.
        if restricted && !super::restricted::kept_by(&profile) {
            return Err(super::restricted::unsupported(&meta.harness));
        }
        (meta.restricted, meta.opened_for_person) = (restricted, opened_for_person);
        meta.vm_boundary = remote && vm_boundary;
        meta.subsession = subsession;
        meta.lineage = lineage;
        meta.created_by = created_by;
        self.stamp_chief_owner(&mut meta);
        meta.tools
            .off
            .extend(disallowed_tools.iter().map(|t| format!("{}{t}", super::tools::BUILT_IN)));
        // A pooled session of exactly this shape (`pool/`) gives the session its id; `ensure_child`
        // then takes it instead of starting cold. Never with this session's own env, route or
        // disallowed tools, nor in a folder a sub-session start checked: a pooled harness started
        // wherever the path led. Only the person's chat, or one an agent opened for them
        // (`host_level.rs`): Claude Code and the Codex bridge take the person's suggestion setting
        // at start. Each unmet rule is named (`startPoolWhy`: what kept a Cloud start off it).
        let failed: Vec<&str> = [
            (fixed_id.is_some(), "fixed_id"),
            (
                meta.effort_request.is_some() && super::muse_effort::native(&profile.argv),
                "muse_effort",
            ),
            (adopt.is_some(), "adopt"),
            (starter.is_some() && !opened_for_person, "agent_starter"),
            (
                super::pool::uses_prompt_suggestions(&profile)
                    && !opened_for_person
                    && !super::host_level::pool_serves_person(
                        meta.created_by.as_ref(),
                        person,
                        priority.as_deref(),
                    ),
                "not_person",
            ),
            // A Cloud chat's Claude auth choice keys its entry (`PrewarmShape::claude_auth`).
            (!crate::session_env::pool_shape_ok(&meta.session_env), "session_env"),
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
        // A Cloud chat's owner credential (`agent_credentials.rs`) takes only an entry warmed with
        // that same credential (`_acpmux/prewarm` `credentials`, cmux#45953): the key's auth
        // fingerprint hashes the credentialed spawn env, so another credential, or none, misses.
        let mut asked = None;
        let mut missed = None;
        let pooled = if shaped {
            self.pool_claim(
                &mut meta,
                &profile,
                &defaults.env,
                credential.as_ref(),
                &mut asked,
                &mut missed,
            )
            .await
        } else {
            None
        };
        // Only a shape with no credential of its own is remembered for a spare or the last-used
        // role: those start with no credential, so they never hold one.
        let claimable =
            shaped && credential.is_none() && crate::session_env::bare(&meta.session_env);
        // Every way out of here (an error, or this future dropped) before
        // `ensure_child` took the entry puts it back or ends it.
        let _claim = pooled.as_ref().map(|id| self.pool_claim_guard(id.clone()));
        let warm = pooled.is_some();
        phases.mark("claim");
        meta.start_pool = Some(match (shaped, warm) {
            (_, true) => "warm",
            (true, false) => "cold",
            (false, false) => "unshaped",
        });
        // An unshaped start names the rules it failed; a cold one, which way its claim missed.
        meta.start_pool_why =
            if failed.is_empty() { missed.filter(|_| !warm) } else { Some(failed.join(",")) };
        let id =
            fixed_id.unwrap_or_else(|| pooled.unwrap_or_else(|| uuid::Uuid::now_v7().to_string()));
        meta.id = id.clone();
        // A named route is checked before anything is created: it exists and
        // serves this chat's harness family.
        if let Some(route_id) = &route {
            self.check_new_route(route_id, &family, &profile).await?;
        }
        let stores = super::adoption::store_families(&*self.config.read().await);
        // An evicted chat this create may meet (its id, key, name, or adopted agent session) is
        // back in memory first, so the checks below see it as they did (`evict.rs`).
        self.rehydrate_for_create(
            &id,
            create_key.as_deref(),
            name.as_deref(),
            adopt.as_ref().map(|a| a.agent_session_id.as_str()),
        );
        // Pick or check the name and insert under one lock, so concurrent
        // creations can never publish the same name twice.
        let session = {
            let mut sessions = self.sessions.lock().unwrap();
            // The shutdown reads the sessions after it starts: a session
            // inserted after that is never ended, so none is (shutdown.rs).
            // Nothing is made yet: the CLI sends the create to the next daemon.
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
            // Checked again under the insert lock: two concurrent adopts of
            // one id get one session.
            if let Some(a) = adopt.as_ref().filter(|_| fork_from.is_none())
                && let Some(existing) =
                    adopted_in(&sessions, &stores, &store_family, &a.agent_session_id)
            {
                return Ok(existing);
            }
            meta.name = match name {
                Some(n) => {
                    let taken = sessions.values().any(|s| s.read_meta(|m| m.name == n));
                    // A placed or forwarded start keeps its name, suffixed (`NAME-2`), never the
                    // agent's; any other start is refused, so `new --reuse` finds the one running.
                    let n = if taken && suffix_taken_name {
                        suffixed_name_with_evicted(&sessions, &self.evicted, &n)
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
                    .filter(|n| !self.evicted.has_name(n))
                {
                    Some(n) => n,
                    None => unique_name_with_evicted(&sessions, &self.evicted, agent),
                },
            };
            meta.wait_start = wait_start;
            meta.throwaway = throwaway;
            // A flag only: after a restart its agent waits for the owner's Mac (`credentials.rs`).
            meta.owner_credential = credential.is_some();
            meta.create_key = create_key;
            meta.placed_by = placed_by;
            // Before the session is published, so its first spawn already runs at the class its
            // creator asked for (`NewRequest::priority`).
            if let Some(value) = priority {
                let tag = crate::store::Tag { value, expires_at: None };
                // fleet-only-ok: every user's Cloud chat hits the gateway's class split.
                meta.tags.insert(crate::subrouter_priority::TAG.to_owned(), tag);
            }
            let session = self.make_session(meta);
            if adopt.is_none()
                && let Some(effort) = effort.as_ref()
            {
                let _ = session.pending_start_effort.set(effort.clone());
            }
            *session.codex_answer_asked.lock().unwrap_or_else(|e| e.into_inner()) = asked;
            session.person.store(person, Ordering::SeqCst);
            // A chat that records no creator (an adopt, a move's target) is the person's only
            // when the person asked for it: its first start says so (`host_level.rs`).
            if session.read_meta(|m| m.created_by.is_none()) {
                let start_for = super::host_level::start_for_creator(person);
                session.start_for.store(start_for, Ordering::SeqCst);
            }
            // Before the session is published, so its first spawn already has it; memory only.
            *session.credential.lock().unwrap_or_else(|e| e.into_inner()) = credential;
            // Kept from now on (`kept_credential.rs`): a daemon that ends before the first start
            // carries it (cmux#57418).
            self.keep_held_credential(&session);
            *session.fork_from.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                fork_from.clone();
            // In its meta too, written below: a restart before its first start forks it still.
            session.keep_fork_start(true);
            // Read before the session is published: a stop from then on ends its first start.
            let stops = session.stops.load(Ordering::SeqCst);
            sessions.insert(id.clone(), session.clone());
            // A purge this run fenced the id (a trigger's fixed id, recreated): the new chat's
            // answers and spend are recorded again. Sent under the insert lock, so before any of
            // its records.
            self.audit.reopen(&id);
            self.ledger.reopen(&id);
            super::admission::claim(&id);
            (session, stops)
        };
        let (session, created_stops) = session;
        self.update_live_session_index(&session);
        // A session that came may be another row's parent: every closed row is built again. Its
        // `created` record, below, notes the rows that read it (`Hub::note_rows_reading`).
        self.events.all_rows_stale();
        let creation_guard = CreationGuard::new(self.clone(), session.clone(), created_stops);
        if let Err(e) = self.write_meta(&session) {
            // Leave the instance registered until CreationGuard finishes its purge;
            // a retry must not publish the same id ahead of that cleanup.
            return Err(RpcError::internal(e.to_string()));
        }
        // The chat's route is bound once the session exists and before its
        // harness starts, so its first spawn already runs on it (route_switch.rs).
        if let Some(route_id) = &route {
            let (_, state) = crate::routes::places(&*self.config.read().await);
            if let Err(e) =
                crate::routes::set_binding(&state, &format!("chat:{id}"), Some(route_id))
            {
                // CreationGuard owns cleanup, including unregistering this instance.
                return Err(RpcError::invalid_params(e.message().to_owned()));
            }
        }
        // No `git` record exists yet; retain that baseline even if the chat grows before attach.
        self.restore_git_branch(&session, session.read_meta(|m| m.git_branch.clone()));
        self.append(&session, "mux", "created", json!({"harness": agent, "preset": preset_name}));
        if let Some(c) = &model_rewrite {
            self.record_model_rewrite(&session, c, "new");
        }
        // One more chat on this harness: opt-in usage patterns, and New Agent Chat's logos (new_chat_trio.rs).
        self.count_new_chat(agent);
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
        // Claude Code's past shows before its harness starts (`adoption.rs` `show_adopted_early`).
        let early = adopt.as_ref().filter(|_| fork_from.is_none()).zip(adopted_file.as_ref());
        let shown = (adopt_shown.as_ref(), profile.kind);
        let early = self.show_adopted_early(&session, &store_family, early, shown).await;
        // A fresh Claude Code chat the person started spawns in its start mode (`--permission-mode`,
        // `claude_spawn_start_mode`), so `start_mode_for` below finds it there and sends no
        // `set_mode`, which Claude Code would answer only once booted. The chat's modes are the
        // agent's own once it started (`cold_start`); a process that cannot take the mode (bypass
        // not allowed) runs Claude Code's own, and the `set_mode` below moves it as before.
        // A start that names its mode (`_meta.acpmux.mode`, every Cloud chat's) spawns in it too
        // when it passes the checks `start_in_mode` runs after the start
        // (`claude_spawn_asked_mode`): that `set_mode` then sends Claude Code nothing.
        let claude_cold = !warm
            && limits_from.is_none()
            && profile.kind == crate::config::HarnessKind::ClaudeStdio;
        let asked = start_mode_ask.as_ref().filter(|_| {
            adopt.is_none() && !remote && !super::start_mode::profile_sets_mode(&profile)
        });
        let spawn_start_mode = match (claude_cold, mode_eligible, asked) {
            (true, true, _) => self.claude_spawn_start_mode(&session).await,
            (true, false, Some(ask)) => self.claude_spawn_asked_mode(&session, ask).await,
            _ => None,
        };
        if let Some(mode) = &spawn_start_mode {
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).modes =
                Some(json!({ "currentModeId": mode }).into());
        }
        let spawned = self
            .ensure_checked_child(
                &session,
                (&profile, launch_digest, &defaults.env),
                checked_cwd.as_ref(),
                created_stops,
            )
            .await;
        phases.mark("spawn");
        if let Err(e) = spawned {
            // A session whose agent never started is not left behind, and
            // neither is a child that spawned but failed to initialize.
            self.discard_failed_creation(&session, created_stops).await;
            creation_guard.disarm();
            return Err(e);
        }
        // A start mode the agent spawned in and runs is cmux's own, as `set_mode` records it
        // (`trust_wait.rs` `full_access_by_cmux`).
        if let Some(mode) = spawn_start_mode {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if crate::web_modes::mode_of(&m).as_deref() == Some(mode.as_str()) {
                m.mode_set_by_cmux = Some(mode);
            }
        }
        // An agent that started fresh instead of resuming fails creation.
        if let Some(a) = adopt.as_ref().filter(|_| fork_from.is_none()) {
            self.check_resumed(&session, a, agent).await?;
            // The adopted chat shows its past at once (`adoption.rs` `replay_adopted_own`).
            self.replay_adopted_own(&session, &store_family, adopted_file.clone(), early).await;
        }
        // Defaults and explicit values, applied once the harness is up. A bad
        // value fails creation loudly rather than starting a session that
        // silently runs another model.
        // Each step reaches the agent through `child_for`, under the creation's stop count: a
        // stop meanwhile fails the step and starts nothing again (`REQUEST_STOPS`).
        let request = (session.id.clone(), created_stops);
        let applied: Result<(), RpcError> = REQUEST_STOPS.scope(request, async {
            let restored = self.apply_start_model_and_effort(
                &session,
                start_config_fast_path::StartConfig {
                    agent,
                    head: &head,
                    profile: &profile,
                    model: model.as_deref(),
                    spawn_model,
                    model_from_catalog,
                    model_soft,
                    effort: effort.as_deref(),
                    effort_soft,
                    retry_effort: retry_effort.as_deref(),
                },
            )
            .await?;
            // A model change can reset speed. Apply it last on both warm and cold starts.
            // An unavailable config default is soft, an explicit pick must succeed.
            if let Some(tier) = service_tier.as_ref().or(default_tier.as_ref())
                && let Err(error) = Box::pin(self.set_config(&session, "service_tier", json!(tier))).await
            {
                if service_tier.is_some() {
                    return Err(error);
                }
                self.append(&session, "mux", "start_default_skipped", json!({"serviceTier": tier, "error": error.message}));
            }
            // The person's level the model lacks: the chat names it where it starts, so the
            // level it runs on instead is never a silent change (start_defaults.rs UnfitEffort).
            if let Some(u) = &unfit_effort && !restored {
                self.append(
                    &session,
                    "mux",
                    "start_default_skipped",
                    json!({"effort": u.effort, "modelId": u.model, "reason": "unsupported_by_model"}),
                );
            }
            // The permission mode a new chat starts in (start_mode.rs): full
            // access unless the person picked or set otherwise. Soft.
            // A proven agent starter's instead, never wider (`start_mode.rs`, "Inherit").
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
            // Never asking less than the starter as it is now (it may have narrowed or left full
            // access meanwhile, or the child's family has no mode that asks): an inherited policy
            // is narrowed to the starter's, and the harness moved, else refused.
            let starter = limits_from.as_deref();
            Box::pin(self.hold_to_starter(&session, starter, inherits_policy, mode_eligible))
                .await?;
            // Every chat, eligible or not: a preset's or a pinned profile's policy holds too.
            let cfg = self.config.read().await;
            // Any policy narrower than approve-all, however the chat got it, holds or the chat is
            // not created (`policy_mode.rs` `require_enforced`).
            super::policy_mode::require_enforced_as(&session.meta(), &cfg, true)?;
            self.note_unenforced_policy(&session, &cfg);
            Ok(())
        })
        .await;
        phases.mark("defaults");
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).start_phases_ms =
            phases.into_marks();
        if let Err(e) = applied {
            // Never leave a half-configured session behind.
            self.discard_failed_creation(&session, created_stops).await;
            creation_guard.disarm();
            return Err(e);
        }
        // An agent's create warms nothing but one opened for the person: the pool is theirs.
        if adopt.is_none() && (starter.is_none() || opened_for_person) {
            self.pool_note_used(&session, claimable);
        }
        creation_guard.disarm();
        Ok(session)
    }

    /// A chat `starter` started, held to it as it is now (`start_mode.rs`, "Inherit"): an
    /// inherited policy (`inherits_policy`) laxer than the starter's is narrowed to it, and a
    /// harness whose mode the inheritance chose (`mode_eligible`) moved, else refused. The
    /// starter is read again after each round: one that changed meanwhile is held to again, and
    /// one that keeps changing refuses the start.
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
        // The resident names first, then the tier's index with the map unlocked: one lock is
        // never held while waiting on the other (`Hub::session_count`).
        let resident: std::collections::HashSet<String> = self
            .sessions
            .lock()
            .unwrap()
            .values()
            .map(|s| s.read_meta(|m| m.name.clone()))
            .collect();
        self.evicted.first_free_agent_name(&resident, agent)
    }
}

tokio::task_local! {
    /// The session a request is for and its stop count ([`Session::stops`]) when the request
    /// came, for the request's later steps (`new_session` sets the defaults a new chat starts
    /// with through `set_model`, `set_config`, `set_mode`): `child_for` fences them with it.
    pub(super) static REQUEST_STOPS: (String, u64);
}

/// An agent start that a stop (`acpmux session stop`) came after the request for.
pub(super) fn stopped_while_starting() -> RpcError {
    RpcError::invalid_params("the session was stopped while its agent started")
}

/// Under the publication lock, refuse every existing durable path, including a
/// partial creation, corrupt metadata or a symlink. Never turn a read error into
/// permission to overwrite a chat. Memory stores use their metadata instead.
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

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fixed_id_tests.rs"]
mod fixed_id_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stop_fence_tests.rs"]
mod stop_fence_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "probe_off_tests.rs"]
mod probe_off_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "taken_name_tests.rs"]
mod taken_name_tests;

/// The agent messages of a `session/load` (or a Claude fork's prime) never reach the session's
/// preview, so its `lastMessage` stays the chat's own newest reply, as `wait --print` reads it
/// from the log. ACP answers a load once its history is sent, and every reader (direct, Codex
/// bridge, agent host, a pooled agent's hold) queues an agent's notifications in order before
/// it resolves the answer, so the `ReplayDone` that `end` queues lands behind the whole replay,
/// and before the next prompt is even written. The hold names the agent's generation: another
/// agent's updates and markers never touch it. A start abandoned mid-load never ends it, so
/// what that agent still had queued stays out of the preview as well, beside the next agent's
/// own hold (`Session::replaying` keeps both).
pub(super) struct ReplayHold<'a> {
    session: &'a Session,
    agent: &'a crate::agent::ChildAgent,
}

impl<'a> ReplayHold<'a> {
    pub(super) fn start(session: &'a Session, agent: &'a crate::agent::ChildAgent) -> Self {
        session.replaying.lock().unwrap_or_else(|e| e.into_inner()).push(agent.generation);
        Self { session, agent }
    }

    /// Lifts the hold once the inbound loop reaches what the agent sent so far; at once when
    /// its queue is closed (nothing more can arrive).
    pub(super) async fn end(self) {
        if !self.agent.queue_replay_done().await {
            self.session.end_replay(self.agent.generation);
        }
    }
}

/// Whether `session`'s start waits on its harness instead of a deadline: the person's
/// (`Session::person`), or one that asked to (`Session::wait_start`). Either ends when its harness
/// does no work for `START_HUNG` (`StartWatch`).
fn waits_on_harness(session: &Session) -> bool {
    session.person.load(Ordering::SeqCst) || session.wait_start.load(Ordering::SeqCst)
}
