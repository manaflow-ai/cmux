//! Part of `Hub`; see `hub/mod.rs`. What a new session resolves to before it
//! exists: its profile and defaults (`resolve_new`) and its draft meta.
//! Shared by `session/new` and the session pool, which keys and starts
//! hidden sessions from the same resolution.

use super::*;

use crate::config::check_preset_args;
use crate::config::folder_profiles;

impl Hub {
    /// A daemon may start before its owning app begins accepting
    /// auth.status. A restored chat can wake without a catalog query.
    pub(super) async fn waking_profile(
        &self,
        meta: &SessionMeta,
    ) -> Result<(HarnessProfile, crate::config::SessionDefaults), RpcError> {
        self.refresh_waking_model(meta).await;
        let cfg = self.config.read().await;
        let profile = session_profile_for_meta(&cfg, meta).map_err(RpcError::invalid_params)?;
        Ok((profile, cfg.defaults_for(&meta.harness)))
    }

    pub(super) async fn refresh_waking_model(&self, meta: &SessionMeta) {
        #[cfg(unix)]
        if meta.harness == crate::config::CMUX_MODELS_PROFILE {
            self.retry_chief_model().await;
        }
        #[cfg(not(unix))]
        let _ = meta;
    }

    /// What a new session for `harness`/`preset` resolves to: the profile,
    /// its defaults chain with the preset on top, the head and preset name.
    pub(super) fn resolve_new(
        &self,
        cfg: &crate::config::Config,
        harness: Option<String>,
        preset: &Option<String>,
        model: Option<&str>,
        remote: bool,
        cwd: Option<&Path>,
    ) -> Result<Resolved, RpcError> {
        self.resolve_new_with_boundary(cfg, harness, preset, model, remote, false, cwd)
    }

    /// Compact two-flag form of [`Self::resolve_new_with_boundary`] (`(remote, vm_boundary)`).
    pub(super) fn resolve_at(
        &self,
        cfg: &crate::config::Config,
        harness: Option<String>,
        preset: &Option<String>,
        model: Option<&str>,
        flags: (bool, bool),
        cwd: Option<&Path>,
    ) -> Result<Resolved, RpcError> {
        self.resolve_new_with_boundary(cfg, harness, preset, model, flags.0, flags.1, cwd)
    }

    /// Resolves a retargeted fork (`hub/fork.rs`), preserving `parent.vm_boundary` only when
    /// the retarget itself is not forced remote.
    pub(super) fn resolve_retarget(
        &self,
        cfg: &crate::config::Config,
        parent: &SessionMeta,
        retarget: &super::fork::Retarget,
        cwd: &Path,
    ) -> Result<Resolved, RpcError> {
        let remote = parent.remote_origin || retarget.remote;
        let vm = parent.vm_boundary && !retarget.remote;
        self.resolve_new_with_boundary(
            cfg,
            Some(retarget.harness.clone()),
            &None,
            retarget.model.as_deref(),
            remote,
            vm,
            Some(cwd),
        )
    }

    /// [`Self::resolve_new`], carrying whether the caller asked for a dedicated VM boundary
    /// (`vm_boundary.rs`). Executable hygiene and launch-shape checks still run for every remote
    /// start; only the Web asking-mode table check is bypassed on a Linux VM taking the boundary.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn resolve_new_with_boundary(
        &self,
        cfg: &crate::config::Config,
        harness: Option<String>,
        preset: &Option<String>,
        model: Option<&str>,
        remote: bool,
        vm_boundary: bool,
        cwd: Option<&Path>,
    ) -> Result<Resolved, RpcError> {
        let preset_cfg = match preset {
            Some(n) => Some(cfg.presets.get(n).cloned().ok_or_else(|| {
                bad_request(format!(
                    "unknown preset {n:?}; presets: {}",
                    if cfg.presets.is_empty() {
                        "none".to_owned()
                    } else {
                        cfg.presets.keys().cloned().collect::<Vec<_>>().join(", ")
                    }
                ))
            })?),
            None => None,
        };
        let head = harness
            .clone()
            .or_else(|| preset_cfg.as_ref().map(|p| p.harness.clone()))
            .or_else(|| cfg.default_harness.clone())
            .ok_or_else(|| {
                RpcError::invalid_params("no harnesses configured; add one to config.json")
            })?;
        // A folder profile (H4) answers only a name the catalog does not know.
        let folder =
            cwd.and_then(|cwd| folder_profiles::resolve_for_session(cfg, &head, cwd, remote));
        let (resolved, mut profile, mut d, folder_root) = match folder {
            Some(found) => {
                let (profile, root) = found.map_err(folder_refusal)?;
                let d = crate::config::SessionDefaults {
                    model: profile.model.clone(),
                    effort: profile.effort.clone(),
                    policy: profile.policy,
                    ..Default::default()
                };
                (head.clone(), profile, d, Some(root))
            }
            None => {
                let resolved = cfg.resolve_harness(&head).map_err(|e| {
                    let mut text = self.with_model_hint(cfg, &head, model, e);
                    // A harness discovery adds from PATH was looked for again at this start
                    // (`rediscover_head`): say when the login PATH, where a profile puts its
                    // CLI, was never read, not only how to configure it.
                    if crate::config::discoverable(&head)
                        && let Some(note) = self.login_path_note()
                    {
                        text.push_str(&format!(". Also, {note}"));
                    }
                    bad_request(text)
                })?;
                if let Some(reason) = cfg.unavailable.get(&resolved) {
                    return Err(RpcError::invalid_params(format!(
                        "harness {resolved} is unavailable: {reason}"
                    )));
                }
                let profile = cfg.harnesses[&resolved].clone();
                let d = cfg.defaults_for(&resolved);
                (resolved, profile, d, None)
            }
        };
        if let Some(p) = &preset_cfg {
            if remote && p.shapes_command() {
                return Err(bad_request(format!(
                    "preset {:?} carries harness args or a system prompt, which a remote-origin session never starts with (remote chains build their settings from scratch)",
                    preset.as_deref().unwrap_or_default()
                )));
            }
            check_preset_args(profile.kind, &p.args).map_err(bad_request)?;
            d.overlay(&crate::config::SessionDefaults {
                model: p.model.clone(),
                effort: p.effort.clone(),
                policy: p.policy,
                env: p.env.clone(),
                ..Default::default()
            });
        }
        // The entry's launch as it is written, before a remote start resolves its program
        // (`admit_remote_profile`): what the session's start records (`Resolved::launch_digest`).
        let launch_digest = profile.launch_digest();
        if remote {
            let require_asking =
                super::vm_boundary::remote_profile_requires_asking_mode(true, vm_boundary, cfg);
            admit_remote_profile_with(cfg, &resolved, &mut profile, &d.env, cwd, require_asking)?;
        }
        Ok(Resolved {
            agent: resolved,
            launch_digest,
            profile,
            defaults: d,
            head,
            preset_name: preset.clone(),
            folder_root,
            preset_digest: preset_cfg.as_ref().and_then(|p| p.approval_digest()),
        })
    }

    /// Resolve exactly what `new_session` will run while the remote request
    /// is still in admission, before a session or child process exists, and
    /// judge it by the one remote start rule (`web_modes::remote_start_for_config`,
    /// which `session_profile_checked` also applies): the modes a Web start runs
    /// in, or why it may not start (a refused family by its derived family; a
    /// launcher profile of Claude Code by Claude's row).
    pub(crate) async fn preflight_remote_new(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        model: Option<String>,
        cwd: Option<PathBuf>,
    ) -> Result<Result<Vec<String>, String>, RpcError> {
        // As `session/new`: the catalog and launcher checks, not every chat's adoption.
        self.wait_spawn_ready().await;
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        let cfg = self.config.read().await;
        let resolved =
            self.resolve_new(&cfg, harness, &preset, model.as_deref(), true, cwd.as_deref())?;
        Ok(crate::web_modes::remote_start_for_config(&cfg, &resolved.agent, &resolved.profile))
    }
}

/// A remote request never chooses argv[0] with cwd/model expansion or the
/// child working directory. Freeze a bare PATH program or configured
/// absolute path to its canonical absolute executable before any spawn.
pub(super) fn fix_remote_executable(profile: &mut HarnessProfile) -> Result<(), RpcError> {
    let Some(program) = profile.argv.first() else { return Err(remote_executable_refused("")) };
    profile.argv[0] = remote_executable(program)?;
    Ok(())
}

/// Canonicalize one final remote program. This runs both on profile argv0
/// and after any launcher (CODEX_PATH/subrouter) substitutes another binary.
pub(super) fn remote_executable(program: &str) -> Result<String, RpcError> {
    let path = Path::new(program);
    if program.contains("${")
        || program.starts_with("~/")
        || (!path.is_absolute() && (program.contains('/') || program.contains('\\')))
    {
        return Err(remote_executable_refused(program));
    }
    let selected = if path.is_absolute() {
        path.to_path_buf()
    } else {
        crate::config::which(program)
            .map(PathBuf::from)
            .ok_or_else(|| remote_executable_refused(program))?
    };
    let selected =
        std::fs::canonicalize(selected).map_err(|_| remote_executable_refused(program))?;
    if !selected.is_file() || !selected.is_absolute() {
        return Err(remote_executable_refused(program));
    }
    Ok(selected.to_string_lossy().into_owned())
}

pub(super) fn refuse_remote_cwd_executable(program: &str, cwd: &Path) -> Result<(), RpcError> {
    let program = Path::new(program);
    let cwd = std::fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_path_buf());
    if program.starts_with(&cwd) {
        return Err(remote_cwd_executable_refused(&program.to_string_lossy(), &cwd));
    }
    Ok(())
}

/// A remote start whose program lies in the chat's folder: the same refusal and reason as
/// [`remote_executable_refused`], naming the folder and the way out. 2026-12-09: a lane in a home
/// folder whose Codex wrapper lives under it was admitted, then refused at every start, and read
/// as an agent that "died" twice after its restart.
fn remote_cwd_executable_refused(program: &str, cwd: &Path) -> RpcError {
    RpcError::invalid_params(format!(
        "this harness's program {program:?} cannot start for a remote connection: it lies in the chat's folder {cwd:?}; start the chat in a project folder that does not hold its program (not the home folder)"
    ))
    .with_data(json!({
        "reason": "remote.executable_refused",
        "program": program,
        "cwd": cwd.to_string_lossy(),
    }))
}

/// A remote start whose program cannot be fixed to one canonical executable outside the chat's
/// folder. Its own words, not the asking-mode refusal's: the two read the same until the Door A
/// timing run (2026-11-16), where a refused Claude start on a joined VM could not be told apart.
fn remote_executable_refused(program: &str) -> RpcError {
    let program = if program.is_empty() { "(none)" } else { program };
    RpcError::invalid_params(format!(
        "this harness's program {program:?} cannot start for a remote connection: it is not on this machine's PATH, is not one fixed executable, or lies in the chat's folder"
    ))
    .with_data(json!({"reason": "remote.executable_refused", "program": program}))
}

/// A remote start whose launch would put the request's folder or model into its command.
fn remote_launch_shape_refused() -> RpcError {
    RpcError::invalid_params(
        "this harness's launch puts the chat's folder or model into its command, which a remote connection never starts",
    )
    .with_data(json!({"reason": "remote.executable_refused"}))
}

#[cfg(all(test, acpmux_tests_hub))]
mod remote_refusal_tests {
    /// Door A timing run: the VM refused a remote Claude start with the asking-mode text while
    /// the reason was its program. A program refusal names the program in its own words.
    #[test]
    fn a_program_refusal_names_the_program_and_is_not_the_asking_mode_refusal() {
        let error = super::remote_executable("cmux-no-such-program-door-a").unwrap_err();
        assert!(!error.message.contains("no reviewed asking mode"), "{}", error.message);
        assert!(error.message.contains("cmux-no-such-program-door-a"), "{}", error.message);
        let data = error.data.unwrap_or_default();
        assert_eq!(data["reason"], "remote.executable_refused");
        let shape = super::refuse_remote_launch_shape([&"run ${cwd}".to_owned()]).unwrap_err();
        assert!(!shape.message.contains("no reviewed asking mode"), "{}", shape.message);
    }
}

/// The request's cwd and model are data passed to a reviewed agent, never
/// pieces of its process command or environment. Local sessions retain the
/// legacy expansion behavior.
fn refuse_remote_launch_shape<'a>(
    values: impl IntoIterator<Item = &'a String>,
) -> Result<(), RpcError> {
    if values.into_iter().any(|value| value.contains("${cwd}") || value.contains("${model}")) {
        return Err(remote_launch_shape_refused());
    }
    Ok(())
}

#[cfg(test)]
pub(super) fn admit_remote_profile(
    cfg: &crate::config::Config,
    name: &str,
    profile: &mut HarnessProfile,
    defaults_env: &std::collections::BTreeMap<String, String>,
    cwd: Option<&Path>,
) -> Result<(), RpcError> {
    admit_remote_profile_with(cfg, name, profile, defaults_env, cwd, true)
}

pub(super) fn admit_remote_profile_for_meta(
    cfg: &crate::config::Config,
    meta: &SessionMeta,
    profile: &mut HarnessProfile,
    defaults_env: &std::collections::BTreeMap<String, String>,
) -> Result<(), RpcError> {
    let require_asking =
        super::vm_boundary::remote_profile_requires_asking_mode(true, meta.vm_boundary, cfg);
    admit_remote_profile_with(
        cfg,
        &meta.harness,
        profile,
        defaults_env,
        Some(meta.cwd.as_path()),
        require_asking,
    )
}

pub(super) fn admit_remote_profile_with(
    cfg: &crate::config::Config,
    name: &str,
    profile: &mut HarnessProfile,
    defaults_env: &std::collections::BTreeMap<String, String>,
    cwd: Option<&Path>,
    require_asking_mode: bool,
) -> Result<(), RpcError> {
    refuse_remote_launch_shape(
        profile.argv.iter().chain(profile.env.values()).chain(defaults_env.values()),
    )?;
    // A gateway launcher (`sr2 codex app-server`) runs as itself: its `CODEX_PATH` is unused.
    let effective_codex = (crate::codex_app_server::is_profile_launch(&profile.argv)
        && !crate::codex_app_server::is_profile_launcher(&profile.argv))
    .then(|| profile.env.get("CODEX_PATH").or_else(|| defaults_env.get("CODEX_PATH")))
    .flatten()
    .filter(|program| !program.is_empty());
    // The spawn's own check (`spawn.rs`, `refuse_remote_cwd_executable`) runs here too, with the
    // chat's folder, so a start the spawn would refuse every time is refused when the chat is
    // asked for, not admitted and then failing at each start.
    let program = if let Some(program) = effective_codex {
        remote_executable(program)?
    } else {
        fix_remote_executable(profile)?;
        profile.argv.first().cloned().ok_or_else(|| remote_executable_refused(""))?
    };
    if let Some(cwd) = cwd {
        refuse_remote_cwd_executable(&program, cwd)?;
    }
    if require_asking_mode {
        crate::web_modes::remote_start_for_config(cfg, name, profile).map(|_| ()).map_err(
            |_| {
                RpcError::invalid_params(
                    "this harness has no reviewed asking mode for a remote WebSocket connection",
                )
                .with_data(json!({"reason": "remote.mode_not_asking"}))
            },
        )?;
    }
    Ok(())
}

/// The profile a session's harness name runs at a spawn: the catalog's, else
/// an enabled folder profile for the session's folder (checked again at every
/// spawn: trust, the confirmed bytes, the folder, the origin).
pub(super) fn session_profile(
    cfg: &crate::config::Config,
    harness: &str,
    cwd: &Path,
    remote: bool,
) -> Result<HarnessProfile, String> {
    session_profile_checked(cfg, harness, cwd, remote).map_err(|e| e.message)
}

/// `session_profile` with the refusal's reason (`data.reason`) kept, for a
/// caller that records or answers it: a held prompt whose agent may not start
/// ends with the reason (`queue.rs` `resume_queues`).
pub(super) fn session_profile_for_meta(
    cfg: &crate::config::Config,
    meta: &SessionMeta,
) -> Result<HarnessProfile, String> {
    session_profile_for_meta_checked(cfg, meta).map_err(|e| e.message)
}

pub(super) fn session_profile_for_meta_checked(
    cfg: &crate::config::Config,
    meta: &SessionMeta,
) -> Result<HarnessProfile, RpcError> {
    session_profile_checked_with(
        cfg,
        &meta.harness,
        &meta.cwd,
        meta.remote_origin,
        meta.vm_boundary,
    )
}

pub(super) fn session_profile_checked(
    cfg: &crate::config::Config,
    harness: &str,
    cwd: &Path,
    remote: bool,
) -> Result<HarnessProfile, RpcError> {
    session_profile_checked_with(cfg, harness, cwd, remote, false)
}

fn session_profile_checked_with(
    cfg: &crate::config::Config,
    harness: &str,
    cwd: &Path,
    remote: bool,
    vm_boundary: bool,
) -> Result<HarnessProfile, RpcError> {
    let profile = if let Some(p) = cfg.profile(harness) {
        p.clone()
    } else {
        match folder_profiles::resolve_for_session(cfg, harness, cwd, remote) {
            Some(found) => found.map(|(profile, _)| profile).map_err(folder_refusal),
            None => Err(RpcError::invalid_params(format!("unknown harness {harness:?}"))),
        }?
    };
    if super::vm_boundary::remote_profile_requires_asking_mode(remote, vm_boundary, cfg) {
        crate::web_modes::remote_start_for_config(cfg, harness, &profile).map_err(|_| {
            RpcError::invalid_params(
                "this harness has no reviewed asking mode for a remote WebSocket connection",
            )
            .with_data(json!({"reason": "remote.mode_not_asking", "harness": harness}))
        })?;
    }
    Ok(profile)
}

/// A refusal of what the request asked for (a harness or preset no one by that name, a preset a
/// start cannot use): the caller's mistake on any host, so placement keeps the host
/// (`placement::reach::refused_start`).
fn bad_request(message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message.into())
        .with_data(json!({"reason": crate::placement::reach::BAD_REQUEST}))
}

/// A folder profile refusal as session/new answers it: invalid params with
/// data {reason, harness, folder} when the app can act on it (its Trust
/// question or Enable harness sheet).
fn folder_refusal(refusal: folder_profiles::FolderRefusal) -> RpcError {
    let error = RpcError::invalid_params(refusal.message);
    match refusal.reason {
        Some(reason) => error
            .with_data(json!({"reason": reason, "harness": refusal.id, "folder": refusal.folder})),
        None => error,
    }
}

/// `Hub::resolve_new`: what a new session resolves to before it exists.
pub(super) struct Resolved {
    pub(super) agent: String,
    pub(super) profile: HarnessProfile,
    /// `HarnessProfile::launch_digest` of the entry as the catalog or folder holds it, before a
    /// remote start's admission resolves its program to a canonical path: the launch the
    /// session's agent is recorded as starting from (`Spawn::launch_digest`), which a later
    /// start, a profile reload (`profile_respawn.rs`) and an `asksBeforeTools` claim
    /// (`policy_mode.rs` `claim_distrust`) compare with the entry.
    pub(super) launch_digest: String,
    pub(super) defaults: crate::config::SessionDefaults,
    pub(super) head: String,
    pub(super) preset_name: Option<String>,
    /// The folder of a folder profile (H4): the session's cwd must be inside it.
    pub(super) folder_root: Option<PathBuf>,
    /// The approval digest of the preset contents read here (`hub/start_gate/preset_bind.rs`).
    pub(super) preset_digest: Option<String>,
}

/// The inputs of a new session's meta (`draft_meta`).
pub(super) struct Draft<'a> {
    pub(super) id: String,
    pub(super) agent: &'a str,
    pub(super) profile: &'a HarnessProfile,
    pub(super) family: &'a str,
    pub(super) preset: Option<String>,
    pub(super) model_request: Option<String>,
    pub(super) cwd: PathBuf,
    pub(super) agent_session_id: Option<String>,
    pub(super) policy: Option<PermissionPolicy>,
    pub(super) remote: bool,
}

/// A new session's meta, before it has a name.
pub(super) fn draft_meta(d: Draft<'_>) -> SessionMeta {
    let now = now_ms();
    SessionMeta {
        schema: META_SCHEMA.into(),
        id: d.id,
        name: String::new(),
        handle: None,
        icon: None,
        name_given: false,
        former_names: Vec::new(),
        succeeds: Vec::new(),
        roles: Vec::new(),
        harness: d.agent.into(),
        harness_argv: d.profile.argv.clone(),
        spawn_argv: None,
        credential_connection: None,
        credential_withdrawn: false,
        credential_model: None,
        claude_token_recovery: None,
        claude_login_restart_pending: None,
        launch_digest: None,
        family: Some(d.family.to_owned()),
        preset: d.preset,
        model_request: d.model_request,
        effort_request: None,
        capacity_fallback: None,
        cwd: d.cwd,
        additional_directories: Vec::new(),
        stop_condition: None,
        stop_condition_sent: false,
        restricted: false,
        opened_for_person: false,
        agent_session_id: d.agent_session_id,
        previous_agent_session_ids: Vec::new(),
        retired_agent_session_ids: std::collections::VecDeque::new(),
        agent_session_family: Some(d.family.to_owned()),
        status: SessionStatus::Idle,
        created_at: now,
        updated_at: now,
        last_seq: 0,
        transcript_seq: 0,
        recovered_after: None,
        parent_id: None,
        fork_seq: None,
        fork_before: None,
        history_from: None,
        history_kept_through: None,
        fork_requests: Default::default(),
        fork_start: None,
        fork_parent_verified: None,
        agent_info: None,
        agent_capabilities: None,
        steering: false,
        html_previews: false,
        modes: None,
        mode_set_by_cmux: None,
        mode_held: None,
        config_options: None,
        models: None,
        permission_policy: d.policy.map(|p| p.to_string()),
        policy_source: d.policy.map(|_| super::policy_source::SET.to_owned()),
        title: None,
        title_source: None,
        title_prompt: None,
        title_asking: false,
        title_failures: 0,
        title_thin: false,
        start_pool: None,
        start_pool_why: None,
        start_phases_ms: Vec::new(),
        last_prompt: None,
        preview: None,
        event_count: 0,
        turn_count: 0,
        usage: None,
        cold_batch_due: None,
        context_breakdown: None,
        cmux_context: None,
        cmux_preset_prompt: None,
        cmux_context_delivered: false,
        cmux_rules_in_transcript: false,
        cmux_rules_seq: None,
        cmux_rules_session: None,
        usage_limits: None,
        available_commands: None,
        goal: None,
        permission_rules: None,
        tags: Default::default(),
        unread: false,
        seen_seq: None,
        unread_turns: 0,
        last_return: None,
        away_recap: None,
        approved_plan: None,
        read_through: Default::default(),
        claude_unstored: false,
        claude_unstored_work: false,
        // Never the parent's: only its creator asks (`SessionMeta::wait_start`).
        wait_start: false,
        throwaway: false,
        create_key: None,
        placed_by: None,
        agent_behind_seq: None,
        hibernated_ms: 0,
        idle_gaps_ms: Vec::new(),
        close: None,
        idle_launch: None,
        start_level: None,
        moved_to: None,
        claude_profile: None,
        last_turn: None,
        auth_change: None,
        harness_failures: Default::default(),
        harness_sandbox: Default::default(),
        remote_origin: d.remote,
        owner_credential: false,
        vm_boundary: false,
        session_env: Default::default(),
        workspace_id: None,
        chat_store: None,
        adopted_cwd: None,
        harness_roots: vec![],
        watching: None,
        composer_draft: None,
        pinned: false,
        preset_mode_approval: None,
        bookmarks: Default::default(),
        tools: Default::default(),
        // Read off the async runtime by `session/new` (`adoption::start_folder`).
        totals: None,
        harness_cost_usd: None,
        task_cost_usd: None,
        cache_rebuild: Default::default(),
        pull_requests: vec![],
        pull_request_times: Default::default(),
        closed_pull_requests: std::collections::VecDeque::new(),
        touched_files: vec![],
        taint: Default::default(),
        git_branch: None,
        git_head: None,
        worktree: None,
        subsession: None,
        subsession_limits: Default::default(),
        races: Default::default(),
        plan_builds: Default::default(),
        lineage: None,
        created_by: None,
        subagent_retry_open: false,
        turn_cap_ms: None,
        turn_cap_noticed: None,
        delegator: None,
        cold: None,
        fork_of_subagent: None,
        // A new chat starts on Auto; a pick is the chat's own and never a default.
        place_mode: None,
        manifest: None,
    }
}

impl Hub {
    /// `acpmux session restart --cwd PATH`: moves chat `id` to the folder `cwd` before its restart.
    /// The folder must exist here. A remote-origin chat's folder passes the remote-start checks
    /// first (`admit_remote_profile` with the new folder, the spawn's own `remote.executable_refused`
    /// refusal): a folder that holds its program is refused and the chat keeps its folder. Every
    /// later spawn checks again (`spawn.rs`), so this check adds a refusal and never replaces one.
    /// 2026-12-09: a lane started in its home folder was refused at every start, and a restart
    /// could not move it out.
    pub(crate) async fn set_restart_cwd(&self, id: &str, cwd: &str) -> Result<PathBuf, RpcError> {
        let session = self.session_by_id(id).ok_or_else(|| {
            RpcError::invalid_params(format!("no session {id:?} on this machine"))
        })?;
        let folder = std::fs::canonicalize(cwd).ok().filter(|p| p.is_dir()).ok_or_else(|| {
            RpcError::invalid_params(format!("--cwd {cwd:?} is not a folder on this machine"))
                .with_data(json!({"reason": "restart.cwd_missing", "cwd": cwd}))
        })?;
        let (harness, remote, vm_boundary) =
            session.read_meta(|m| (m.harness.clone(), m.remote_origin, m.vm_boundary));
        if remote {
            let cfg = self.config.read().await;
            let mut profile = session_profile_checked(&cfg, &harness, &folder, false)?;
            let defaults_env = cfg.defaults_for(&harness).env;
            let require_asking =
                super::vm_boundary::remote_profile_requires_asking_mode(true, vm_boundary, &cfg);
            admit_remote_profile_with(
                &cfg,
                &harness,
                &mut profile,
                &defaults_env,
                Some(&folder),
                require_asking,
            )?;
        }
        // The folder the caller named stays the chat's folder (lexically absolute): a name that is a
        // symlink (`~/Projects/app` -> a versioned folder elsewhere) must not become its target. The
        // checks above ran on the resolved folder. A restart that named the link used to store the
        // target, which could be a folder holding the agent's program, and every prompt bounced.
        let kept = std::path::absolute(cwd)
            .ok()
            .filter(|p| p.is_absolute())
            .unwrap_or_else(|| folder.clone());
        session.meta.lock_or_recover().cwd = kept.clone();
        self.save_meta_answered(&session)?;
        Ok(kept)
    }
}

#[cfg(all(test, acpmux_tests_hub, unix))]
#[path = "vm_boundary_resolve_tests.rs"]
mod vm_boundary_resolve_tests;

#[cfg(all(test, acpmux_tests_hub, unix))]
mod tests {
    use super::*;
    use crate::config::HarnessKind;
    use crate::cpu_class::{CpuClass, DEFAULT, default_for};

    /// A remote chain's `argv[0]` is the resolved file (`fix_remote_executable`), and the native
    /// installer's `claude` resolves to `versions/<version>`: still Claude Code, not a launcher.
    #[test]
    fn cpu_class_of_a_resolved_remote_program() {
        let dir = tempfile::tempdir().unwrap();
        let installed = dir.path().join(".local/share/claude/versions/2.1.34");
        std::fs::create_dir_all(installed.parent().unwrap()).unwrap();
        std::fs::write(&installed, "").unwrap();
        let claude = dir.path().join("claude");
        std::os::unix::fs::symlink(&installed, &claude).unwrap();
        let launcher = dir.path().join("sr2");
        std::fs::write(&launcher, "").unwrap();
        let class = |program: &Path| {
            let resolved = remote_executable(program.to_str().unwrap()).map_err(|_| "refused");
            default_for(HarnessKind::ClaudeStdio, &[resolved.unwrap()])
        };
        assert_eq!(class(&claude), DEFAULT);
        assert_eq!(class(&launcher), CpuClass::Normal);
    }

    /// A remote start of a gateway launcher's Codex (`sr2 codex app-server`) checks the launcher it
    /// runs, never a `CODEX_PATH` it does not.
    #[test]
    fn a_remote_gateway_launcher_is_checked_not_its_codex_path() {
        let dir = tempfile::tempdir().unwrap();
        // A launcher is known by its program name (`codex_app_server::is_launcher`): a file named
        // anything else is no launcher, so its start would be refused `remote.mode_not_asking`.
        // The fixture takes the first name `is_launcher` matches from its own source, so the test
        // names none itself and follows the list when it changes.
        let source = include_str!("../codex_app_server.rs");
        let launcher = source
            .split("pub fn is_launcher(")
            .nth(1)
            .and_then(|body| body.split("matches!(name, \"").nth(1))
            .and_then(|names| names.split('"').next())
            .expect(
                "codex_app_server::is_launcher matches a program name: `matches!(name, \"..\"`",
            );
        let gateway = dir.path().join(launcher);
        std::fs::write(&gateway, "").unwrap();
        let mut profile = HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![gateway.to_string_lossy().into_owned(), "codex".into(), "app-server".into()],
            env: [("CODEX_PATH".to_owned(), "/no/such/codex".to_owned())].into(),
            description: None,
            fallback: None,
            family: Some("codex".into()),
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        };
        let cfg = crate::config::Config::default();
        admit_remote_profile(&cfg, "remote-profile", &mut profile, &Default::default(), None)
            .unwrap();
        assert_eq!(profile.argv[0], std::fs::canonicalize(&gateway).unwrap().to_string_lossy());
    }

    fn acp_profile(program: &Path) -> HarnessProfile {
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![program.to_string_lossy().into_owned(), "app-server".into()],
            env: Default::default(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        }
    }

    /// Admission and spawn agree: a program in the chat's folder (2026-12-09: a lane in the home
    /// folder whose wrapper lives under it) is refused when the chat is asked for, with
    /// the spawn's reason and the way out, and one outside the folder passes both.
    #[test]
    fn admission_refuses_what_the_spawn_refuses() {
        let home = tempfile::tempdir().unwrap();
        let program = home.path().join(".local/bin/agent-wrapper");
        std::fs::create_dir_all(program.parent().unwrap()).unwrap();
        std::fs::write(&program, "").unwrap();
        let cfg = crate::config::Config::default();
        let at_spawn = |program: &str, cwd: &Path| {
            let program = remote_executable(program)?;
            refuse_remote_cwd_executable(&program, cwd)
        };
        let spawn = at_spawn(program.to_str().unwrap(), home.path()).unwrap_err();
        let mut profile = acp_profile(&program);
        let admit = admit_remote_profile(
            &cfg,
            "codex",
            &mut profile,
            &Default::default(),
            Some(home.path()),
        )
        .unwrap_err();
        assert_eq!(admit.message, spawn.message);
        assert_eq!(admit.data.as_ref().unwrap()["reason"], "remote.executable_refused");
        let message = &admit.message;
        assert!(message.contains("cannot start for a remote connection"), "{message}");
        assert!(message.contains("project folder"), "{message}");

        // The same refusal through CODEX_PATH, which a Codex app-server launch runs instead.
        let mut codex = acp_profile(&program);
        codex.env.insert("CODEX_PATH".into(), program.to_string_lossy().into_owned());
        let refused =
            admit_remote_profile(&cfg, "codex", &mut codex, &Default::default(), Some(home.path()));
        if crate::codex_app_server::is_profile_launch(&codex.argv) {
            assert_eq!(refused.unwrap_err().message, spawn.message);
        }

        // A project folder that does not hold the program: neither point refuses.
        let project = home.path().join("Projects/repo");
        std::fs::create_dir_all(&project).unwrap();
        at_spawn(program.to_str().unwrap(), &project).unwrap();
        let mut ok = acp_profile(&program);
        let _ = admit_remote_profile(&cfg, "codex", &mut ok, &Default::default(), Some(&project))
            .map_err(|e| assert!(!e.message.contains("chat's folder"), "{}", e.message));
    }

    /// `session restart --cwd`: a remote chat is never moved into a folder that holds its program
    /// (the spawn's refusal, word for word, and its folder unchanged), and is moved to a project
    /// folder that does not.
    #[tokio::test]
    async fn restart_cwd_refuses_what_the_spawn_refuses() {
        let home = tempfile::tempdir().unwrap();
        let program = home.path().join(".local/bin/agent-wrapper");
        std::fs::create_dir_all(program.parent().unwrap()).unwrap();
        std::fs::write(&program, "").unwrap();
        let project = home.path().join("Projects/repo");
        std::fs::create_dir_all(&project).unwrap();
        let first = home.path().join("Projects/first");
        std::fs::create_dir_all(&first).unwrap();
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        cfg.harnesses.insert("codex".into(), acp_profile(&program));
        let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
        let hub = Hub::new(cfg, store);
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "lane", "name": "lane", "harness": "codex",
            "cwd": first, "status": "closed", "createdAt": 1, "updatedAt": 2,
            "remoteOrigin": true,
        }))
        .unwrap();
        hub.store.save(&meta).unwrap();
        let session = hub.insert_test_session(meta);
        let canonical = |p: &Path| std::fs::canonicalize(p).unwrap();

        let spawn = refuse_remote_cwd_executable(
            &remote_executable(program.to_str().unwrap()).unwrap(),
            home.path(),
        )
        .unwrap_err();
        let refused = hub.set_restart_cwd("lane", home.path().to_str().unwrap()).await.unwrap_err();
        assert_eq!(refused.message, spawn.message);
        assert_eq!(refused.data.as_ref().unwrap()["reason"], "remote.executable_refused");
        assert_eq!(session.read_meta(|m| m.cwd.clone()), first, "a refused folder is never kept");

        let missing = hub.set_restart_cwd("lane", "/no/such/folder").await.unwrap_err();
        assert_eq!(missing.data.as_ref().unwrap()["reason"], "restart.cwd_missing");

        // A project folder that does not hold the program: moved there, unless this machine's
        // config has no reviewed asking mode for the harness (a refusal that names no folder).
        match hub.set_restart_cwd("lane", project.to_str().unwrap()).await {
            Ok(moved) => {
                assert_eq!(moved, canonical(&project));
                assert_eq!(session.read_meta(|m| m.cwd.clone()), canonical(&project));
            }
            Err(e) => assert!(!e.message.contains("chat's folder"), "{}", e.message),
        }
    }

    /// `session restart --cwd LINK`: the chat keeps LINK, not the folder it points at.
    #[tokio::test]
    async fn restart_cwd_keeps_the_folder_a_symlink_was_named_by() {
        let home = tempfile::tempdir().unwrap();
        let release = home.path().join("versions/abc");
        std::fs::create_dir_all(&release).unwrap();
        let link = home.path().join("Projects/app");
        std::fs::create_dir_all(link.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink(&release, &link).unwrap();
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
        let hub = Hub::new(cfg, store);
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "lane", "name": "lane", "harness": "codex",
            "cwd": home.path(), "status": "closed", "createdAt": 1, "updatedAt": 2,
        }))
        .unwrap();
        hub.store.save(&meta).unwrap();
        let session = hub.insert_test_session(meta);
        let kept = hub.set_restart_cwd("lane", link.to_str().unwrap()).await.unwrap();
        assert_eq!(kept, link);
        assert_eq!(session.read_meta(|m| m.cwd.clone()), link);
    }
}
