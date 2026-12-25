//! The public entry points for preparing a harness profile, card and MCP servers.
use super::requirements::require_launch_credential;
use super::*;
use cmux_json::JsonSet as _;

impl Hub {
    /// `session/new` or `session/load` params for acpmux session `id`'s ACP
    /// harness: its folder and cmux's MCP servers (agent_tools.rs), none for
    /// a remote origin or an isolated profile. `init` is this child's own `initialize` answer:
    /// whether it takes HTTP servers (the daemon's gateway, `mcp_gateway.rs`) comes from it,
    /// never from `meta`, a copy taken before the answer was recorded (a fresh chat's has no
    /// capabilities, so a Codex chat got five stdio `acpmux *-mcp` processes, bench 2026-11-25).
    #[allow(clippy::too_many_arguments)]
    pub(in crate::hub) async fn acp_params(
        &self,
        id: &str,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        session_id: Option<&str>,
        child: &crate::agent::ChildAgent,
        answer: &crate::agent_tools::CodexAnswer,
        init: &Value,
    ) -> Value {
        // Read from the session's manifest when one holds for its folder (`session_manifest.rs`).
        let all = crate::session_manifest::all_tools(meta.manifest.as_ref(), &meta.cwd, || {
            crate::agent_tools::lists_all_tools(&meta.harness, profile, &profile.env, &meta.cwd)
        });
        // A fork through this child asks for the same list (`fork.rs`).
        child.all_tools.store(all, std::sync::atomic::Ordering::Relaxed);
        // Codex's answer for the person's own `cmux` entry, asked once for this start (its tool
        // rows', `record_spawn_inputs`, or its pool spec's) off the runtime.
        use crate::agent_tools as tools;
        let codex = tools::is_codex(meta, Some(profile)).then_some(tools::CodexLaunch {
            cwd: &meta.cwd,
            argv: &profile.argv,
            answer: Some(answer),
        });
        let http = tools::takes_http(init.get("agentCapabilities"));
        let family = tools::harness_family(meta, Some(profile));
        let stripped = self.remote_agent_tools_stripped(meta).await;
        let servers = tools::acp_servers_for(
            stripped,
            &profile.env,
            id,
            all,
            http,
            &meta.cwd,
            codex,
            family.as_deref(),
        );
        // OpenClaw refuses per-session servers; Hermes scrubs MCP child envs.
        let servers = if tools::takes_session_mcp(&meta.harness, profile) {
            tools::with_routing_env(servers, &meta.harness, profile, &profile.env)
        } else {
            json!([])
        };
        *child.given_servers.lock().unwrap_or_else(|e| e.into_inner()) = Some(servers.clone());
        let entry_env =
            codex.and_then(|launch| tools::person_entry_env(&servers, launch, &profile.env, id));
        let mut params = json!({"cwd": meta.cwd, "mcpServers": servers});
        crate::agent_tools::send_person_entry_env(&mut params, entry_env);
        session_settings::send_cloud_mode(meta, &mut params);
        if let Some(dirs) = crate::hub::additional_dirs::acp_value(meta) {
            params.set(crate::hub::additional_dirs::FIELD, dirs);
        }
        if let Some(id) = session_id {
            params.set("sessionId", json!(id));
        } else if let Some(rules) = crate::context_inventory::new_session_rules(meta, profile) {
            crate::context_inventory::send_session_rules(&mut params, rules);
        }
        params
    }

    /// The profile as it is spawned for this session: family and profile
    /// default env underneath the profile's own, the preset's env on top,
    /// then `${cwd}`, `${home}`, `${model}` and a leading `~/` expanded in
    /// every env value and argv word. The preset's args (checked against the
    /// allowlist again) and its system prompt file (checked against its
    /// recorded sha256) are appended here, at every spawn; a remote-origin
    /// session never gets either. The approval digest of the preset contents
    /// read here goes with the profile, and only a cold start records it
    /// (`Hub::ensure_child`, `hub/start_gate/preset_bind.rs`): a request that
    /// finds the agent running spawns nothing and records nothing.
    /// `launch_digest`: the launch of the entry `profile` comes from, as the entry is written
    /// (`Resolved::launch_digest`; `profile.launch_digest()` when `profile` is the entry itself).
    pub(in crate::hub) async fn spawn_profile(
        &self,
        session: &Session,
        profile: &HarnessProfile,
        launch_digest: String,
        defaults_env: &std::collections::BTreeMap<String, String>,
    ) -> Result<Spawn, RpcError> {
        // A fork resumes its parent's conversation: it runs in the parent's folder.
        let forking = session.fork_from.lock().unwrap_or_else(|e| e.into_inner()).is_some();
        self.refresh_card(session).await;
        let meta = session.meta();
        let opencode = crate::hub::policy_mode::is_opencode(&meta, profile);
        // The owner's Cloud credential, held for this session only (`agent_credentials.rs`).
        let credential = session.credential.lock().unwrap_or_else(|e| e.into_inner()).clone();
        require_launch_credential(&meta, credential.as_ref())?;
        let (profile, preset_digest, account_home) = self
            .spawn_profile_read(&meta, forking, true, profile, defaults_env, credential.as_ref())
            .await?;
        Ok(Spawn { profile, preset_digest, account_home, opencode, launch_digest })
    }

    /// The "where you are" card ([`crate::agent_card`]) with this machine's numbers now: a
    /// resize or a move to another machine changed them since the chat was made. Before the
    /// launch reads the rules, so its arguments and the recorded context agree.
    async fn refresh_card(&self, session: &Session) {
        let Some((harness, cwd, auto)) = session.read_meta(|m| {
            let has = m
                .cmux_context
                .as_deref()
                .is_some_and(|parts| parts.iter().any(|p| p.source == crate::agent_card::SOURCE));
            (has && !m.remote_origin).then(|| (m.harness.clone(), m.cwd.clone(), false))
        }) else {
            return;
        };
        let env = {
            let cfg = self.config.read().await;
            cfg.harnesses.get(&harness).map(|p| p.env.clone()).unwrap_or_default()
        };
        let Some(mut parts) = session.read_meta(|m| m.cmux_context.clone()) else { return };
        if crate::agent_card::refresh(&mut parts, &env, std::path::Path::new(&cwd), auto) {
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).cmux_context = Some(parts);
        }
    }

    /// `spawn_profile` for a session's meta, also before the session exists
    /// (the session pool keys and starts hidden sessions with it).
    pub(in crate::hub) async fn spawn_profile_for(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
    ) -> Result<HarnessProfile, RpcError> {
        self.spawn_profile_read(meta, false, true, profile, defaults_env, None)
            .await
            .map(|(p, ..)| p)
    }

    /// Project the file locations and settings used for saved output.
    /// Never mint a fresh credential or contact an owner app for a read.
    pub(in crate::hub) async fn read_profile_for(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
    ) -> Result<HarnessProfile, RpcError> {
        self.spawn_profile_read(meta, false, false, profile, defaults_env, None)
            .await
            .map(|(p, ..)| p)
    }

    /// The env `meta`'s agent runs with, as its spawn builds it ([`Self::read_profile_for`]:
    /// the family defaults, the cmux Settings home, the preset, the chat store, the machine
    /// sign-in's `HOME`/`CLAUDE_CONFIG_DIR`, the route), and whether it runs Claude Code. A reader
    /// of the agent's own files (its transcript's usage, its subagents' transcripts) looks where
    /// the agent writes only with this env: one rebuilt apart from the spawn drifted from it (the
    /// usage pass left out the Settings home, the machine sign-in and the defaults, so such a chat
    /// read as unmeasured, NOW `no_counters`, 2026-11-28). `None` when its spawn would refuse now.
    pub(in crate::hub) async fn launch_env(
        &self,
        meta: &SessionMeta,
    ) -> Option<(bool, std::collections::BTreeMap<String, String>)> {
        let (profile, defaults) = {
            let cfg = self.config.read().await;
            let profile = crate::hub::resolve::session_profile_for_meta(&cfg, meta).ok()?;
            (profile, cfg.defaults_for(&meta.harness))
        };
        let p = self.read_profile_for(meta, &profile, &defaults.env).await.ok()?;
        Some((p.kind == crate::config::HarnessKind::ClaudeStdio, p.env))
    }

    /// `spawn_profile_for` on the owner's Cloud credential a chat launches with (the session
    /// pool's key and start for a hinted Cloud chat, `PrewarmShape`, cmux#45953).
    pub(in crate::hub) async fn spawn_profile_with(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
        credential: Option<&crate::agent_credentials::AgentCredential>,
    ) -> Result<HarnessProfile, RpcError> {
        require_launch_credential(meta, credential)?;
        self.spawn_profile_read(meta, false, true, profile, defaults_env, credential)
            .await
            .map(|(p, ..)| p)
    }
}
