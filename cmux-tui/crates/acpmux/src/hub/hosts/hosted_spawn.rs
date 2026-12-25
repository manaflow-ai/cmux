//! Starting an agent host for a chat and attaching to it (part of `hub/hosts.rs`).

use super::*;

impl Hub {
    pub(in crate::hub) async fn spawn_hosted_child(
        self: &Arc<Self>,
        session: &Arc<Session>,
        profile: &HarnessProfile,
        meta: &SessionMeta,
        command_line: Option<(String, Vec<String>)>,
        translator: Option<crate::agent_host::TranslatorSpec>,
        tap: crate::agent::Tap,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        let internal = |e: anyhow::Error| {
            crate::launch_policy::spawn_error(e, |e| RpcError::internal(format!("{e:#}")))
        };
        // From the profile, before its CODEX_PATH picks the binary.
        let codex_bridge = command_line.is_none()
            && translator.is_none()
            && crate::codex_app_server::is_profile_launch(&profile.argv);
        // Host launches receive a complete environment snapshot. It must be
        // current when that snapshot is made, including on credential revocation.
        if !crate::login_env::machine_env_fresh_before_spawn().await {
            return Err(RpcError::internal(
                "machine environment changed; login env refresh failed",
            ));
        }
        let (cmd, mut scratch) = crate::agent::harness_command_ready(
            &meta.harness,
            profile,
            &meta.cwd,
            command_line.clone(),
            Some((&session.id, &meta.name)),
        )
        .await
        .map_err(|error| {
            #[cfg(unix)]
            if error.is::<crate::agent::CopilotKeychainLocked>() {
                return RpcError::invalid_params(error.to_string())
                    .with_data(serde_json::json!({"reason": "subscription.keychain_locked"}));
            }
            if error.is::<crate::agent::CopilotReconnect>() {
                crate::server::connections::announce_later(self);
                return RpcError::invalid_params(error.to_string())
                    .with_data(serde_json::json!({"reason": "subscription.reauth_required"}));
            }
            internal(error)
        })?;
        self.record_preview_format(session, crate::agent::pinned_preview_format(&cmd));
        let std_cmd = cmd.as_std();
        let hosts = crate::agent_host::hosts_dir();
        let mut env = if meta.remote_origin {
            crate::agent::command_env_cleared(&cmd)
        } else {
            crate::agent::command_env(&cmd)
        };
        let codex_broker_cache = if codex_bridge {
            use crate::codex_app_server::broker_cache;

            let relay = broker_cache::session_relay(
                meta.remote_origin,
                meta.vm_boundary,
                &session.id,
                std::path::Path::new(&meta.cwd),
            );
            env.retain(|(key, _)| key != broker_cache::SESSION_RELAY_ENV);
            if let Some(path) = &relay {
                env.push((broker_cache::SESSION_RELAY_ENV.into(), path.clone()));
            }
            relay.or_else(|| broker_cache::local_root(meta.remote_origin))
        } else {
            None
        };
        // The class it runs at once its start is over, from the harness's own env: its profile's
        // value as resolved (`cpu_class.rs`). It starts at normal class.
        let run_class = crate::cpu_class::CpuClass::for_session(
            profile.kind,
            &profile.argv,
            env.iter().map(|(k, v)| (k.as_str(), v.as_str())),
        );
        let mut spec = crate::agent_host::SpawnSpec {
            session_id: session.id.clone(),
            program: std_cmd.get_program().to_string_lossy().into_owned(),
            args: std_cmd.get_args().map(|a| a.to_string_lossy().into_owned()).collect(),
            env,
            cwd: meta.cwd.clone(),
            codex_bridge,
            codex_prompt_suggestions: codex_bridge && self.codex_suggests(session),
            codex_broker_cache,
            translator,
            socket: crate::agent_host::socket_path(&hosts, &session.id),
            hosts_dir: hosts,
            buffer_cap: crate::agent_host::DEFAULT_BUFFER_CAP,
            cwd_pin: crate::cwd_pin::CwdPin::current(),
            orphan_exit: None,
            interrupt_servers: Vec::new(),
            prompt_suggestions_managed: crate::claude_stdio::prompt_suggestions::managed(),
            holder: None,
            copilot_scratch: scratch
                .as_ref()
                .zip(profile.env.get(crate::agent_credentials::COPILOT_TOKEN))
                .map(|(dir, token)| crate::agent_host::CopilotScratch {
                    path: dir.path().to_owned(),
                    redaction: token.clone(),
                }),
            local_kimi_expiry: profile
                .env
                .get(crate::subscriptions::LOCAL_KIMI_EXPIRY)
                .and_then(|v| v.parse().ok()),
            local_chatgpt_expiry: profile
                .env
                .get(crate::chatgpt::LOCAL_EXPIRY_ENV)
                .and_then(|v| v.parse().ok()),
        };
        // The agent holder (`agent_host/custody.rs`): a harness that speaks ACP itself keeps its
        // turn through a host crash. A translated one still has its translator in the host.
        #[cfg(unix)]
        if crate::agent_host::custody::holder_on()
            && spec.translator.is_none()
            && !spec.codex_bridge
        {
            spec.holder = Some(crate::agent_host::HolderSpec::default());
        }
        let launcher = crate::agent_host::link::HostLauncher::current().map_err(internal)?;
        // Its MCP configs are read before it starts, never after (`hub/idle_census.rs`).
        let launch = crate::agent::Launch::new(&spec.program, &spec.args, &spec.env, &spec.cwd);
        let servers =
            LaunchServers::read(&launch, meta.family.clone().unwrap_or_default(), profile.kind)
                .await;
        servers.configure_host(&mut spec, self.orphan_exit());
        let launched = |child: Arc<ChildAgent>| {
            child.record_launch(servers.clone());
            child.set_run_class(run_class);
            child
        };
        let first = match self.start_hosted(session, meta, &launcher, &spec, tap.clone()).await {
            Ok(child) => {
                if let Some(dir) = scratch {
                    let _ = dir.keep();
                }
                return Ok(launched(child));
            }
            Err(e) => e,
        };
        // A host that started but did not answer (a wedged or dead host: its hello missed the
        // `link::connect` budget) is ended and one fresh host takes its place, once; never for a
        // remote-origin chain, whose sandbox canary proves only the start it preceded.
        let Some(failed) = first.started else { return Err(internal(first.error)) };
        let ended = self.end_unanswered_host(session, &failed, &first.error).await;
        if !ended || meta.remote_origin {
            return Err(internal(first.error));
        }
        tracing::warn!(session = %session.id, "agent host did not answer ({:#}); starting a fresh host", first.error);
        if scratch.is_some() {
            let (_, next) = crate::agent::harness_command_ready(
                &meta.harness,
                profile,
                &meta.cwd,
                command_line,
                Some((&session.id, &meta.name)),
            )
            .await
            .map_err(internal)?;
            let dir = next
                .as_ref()
                .ok_or_else(|| RpcError::internal("missing GitHub Copilot launch folder"))?;
            if let Some(launch) = spec.copilot_scratch.as_mut() {
                launch.path = dir.path().to_owned();
            }
            if let Some((_, data_home)) =
                spec.env.iter_mut().find(|(name, _)| name == "XDG_DATA_HOME")
            {
                *data_home = dir.path().to_string_lossy().into_owned();
            }
            scratch = next;
        }
        match self.start_hosted(session, meta, &launcher, &spec, tap).await {
            Ok(child) => {
                if let Some(dir) = scratch {
                    let _ = dir.keep();
                }
                Ok(launched(child))
            }
            Err(second) => {
                if let Some(failed) = &second.started {
                    let _ = self.end_unanswered_host(session, failed, &second.error).await;
                }
                Err(RpcError::internal(format!(
                    "{:#} (a fresh agent host also failed: {:#})",
                    first.error, second.error
                )))
            }
        }
    }

    /// Start one host for `spec` and attach to it. A failure after the host
    /// started carries its record, so the caller can end it.
    pub(super) async fn start_hosted(
        self: &Arc<Self>,
        session: &Arc<Session>,
        meta: &SessionMeta,
        launcher: &crate::agent_host::link::HostLauncher,
        spec: &crate::agent_host::SpawnSpec,
        tap: crate::agent::Tap,
    ) -> Result<Arc<ChildAgent>, HostStartFailed> {
        // A start runs only once the session's old host is gone (`ensure_child`), so a host this
        // build could not speak to no longer counts: cleared before the new host's record is
        // live, so no off push in between ends the new one for it (#26337).
        session.floor.new_host_here();
        let record = crate::agent_host::program_wait::spawn(launcher, spec)
            .await
            .map_err(|error| HostStartFailed { error, started: None })?;
        // Its record is written: the rows' view of the hosts reads it (`host_view.rs`).
        self.hosts_changed(None);
        // Not at a background class another process set (`cpu_class.rs`, item 1). Its host reaps
        // it: a harness that already ended leaves the pid to a process of this user at most.
        if let Some(pid) = record.harness_pid {
            crate::cpu_class::clear_running(pid);
        }
        self.forget_adopted_caller(&session.id, &record.incarnation);
        // Logged before the first entry, so a later controller counts every
        // entry of this incarnation.
        let mut started = json!({
            "incarnation": record.incarnation.clone(),
            "hostPid": record.host_pid,
            "hostBuild": record.host_build.clone()
        });
        if meta.remote_origin {
            started.set("remoteEnvPolicy", crate::agent::REMOTE_ENV_POLICY_ID.into());
        }
        self.append_host_started(session, started);
        // Its first adoption resumes from a checkpoint, not the whole log (`checkpoint.rs`).
        self.prime_adoption_checkpoint(session, &record.incarnation);
        // A new host: its log is read back again under MDM's off, no end is pending for it, and
        // none of its reports waits (`full_access_bound.rs`).
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        session.floor.full_access_end_pending.store(false, Ordering::SeqCst);
        session.floor.unapplied_full_access.store(0, Ordering::SeqCst);
        let attached = ChildAgent::attach_hosted(
            &meta.harness,
            record.clone(),
            0,
            Vec::new(),
            session.inbound_tx().clone(),
            tap,
        )
        .await;
        match attached {
            Ok(crate::agent::Attached::Ready(child, _, _)) => Ok(child),
            Ok(crate::agent::Attached::Incompatible { .. }) => Err(HostStartFailed {
                error: anyhow::anyhow!("a host of this build refused its controller"),
                started: None,
            }),
            Err(error) => Err(HostStartFailed { error, started: Some(record) }),
        }
    }
}
