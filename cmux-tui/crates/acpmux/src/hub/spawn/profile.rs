//! The public entry points for preparing a harness profile, card and MCP servers.
use super::requirements::require_launch_credential;
use super::*;
use cmux_json::JsonSet as _;
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// Maximum number of per-session read-only profile projections cached on a [`Hub`].
pub(super) const MAX_READ_PROFILE_ENTRIES: usize = 512;

/// Upper bound on how long a cached read-only profile projection stays reusable before
/// recomputing (even if no tracked epoch/stamp moved, e.g. an external in-place edit to a
/// route file). Explicit epoch/stamp/key checks invalidate immediately on any local change.
const READ_PROFILE_TTL: Duration = Duration::from_secs(30);

/// All inputs that determine the outcome of `spawn_profile_read(meta, false, false, profile,
/// defaults_env, None)`. Any change forces a cache miss immediately.
#[derive(Debug, Clone, PartialEq)]
struct ReadProfileKey {
    harness: String,
    family: Option<String>,
    cwd: PathBuf,
    remote_origin: bool,
    vm_boundary: bool,
    preset: Option<String>,
    model_request: Option<String>,
    credential_connection: Option<String>,
    credential_withdrawn: bool,
    claude_token_recovery: Option<crate::store::ClaudeTokenRecovery>,
    session_env: BTreeMap<String, String>,
    chat_store: Option<PathBuf>,
    agent_session_id_present: bool,
    stop_condition: Option<String>,
    workspace_id: Option<String>,
    cmux_rules_in_transcript: bool,
    cmux_preset_prompt: Option<String>,
    cmux_context: Option<Vec<crate::context_inventory::ContextPart>>,
    tools: crate::store::ToolInventory,
    manifest: Option<crate::session_manifest::SessionManifest>,
    permission_policy: Option<String>,
    sr2_person: bool,
    tags: BTreeMap<String, crate::store::Tag>,
    profile: HarnessProfile,
    defaults_env: BTreeMap<String, String>,
    discovered: bool,
    preset_value: Option<crate::config::Preset>,
    default_permission_policy: crate::config::PermissionPolicy,
    routes_dir: Option<PathBuf>,
    routes_state: PathBuf,
    hub_epoch: u64,
    routes_epoch: u64,
    routes_stamp: crate::routes::StateStamp,
    settings_stamp: (PathBuf, Option<crate::user_settings::Stamp>),
}

struct ReadProfileEntry {
    key: ReadProfileKey,
    profile: HarnessProfile,
    built_at: Instant,
    last_used: Instant,
}

/// Bounded per-session cache for read-only [`Hub::read_profile_for`] / [`Hub::launch_env`] calls.
#[derive(Default)]
pub(crate) struct ReadProfileCache {
    epoch: AtomicU64,
    entries: StdMutex<HashMap<String, ReadProfileEntry>>,
    #[cfg(test)]
    builds: AtomicU64,
}

impl ReadProfileCache {
    fn epoch(&self) -> u64 {
        self.epoch.load(Ordering::Acquire)
    }

    fn bump_epoch(&self) {
        self.epoch.fetch_add(1, Ordering::Release);
    }

    fn get(&self, session_id: &str, key: &ReadProfileKey, now: Instant) -> Option<HarnessProfile> {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let entry = entries.get_mut(session_id)?;
        if now.saturating_duration_since(entry.built_at) >= READ_PROFILE_TTL || entry.key != *key {
            return None;
        }
        entry.last_used = now;
        Some(entry.profile.clone())
    }

    fn insert(
        &self,
        session_id: String,
        key: ReadProfileKey,
        profile: HarnessProfile,
        now: Instant,
    ) {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        if !entries.contains_key(&session_id)
            && entries.len() >= MAX_READ_PROFILE_ENTRIES
            && let Some(oldest) =
                entries.iter().min_by_key(|(_, entry)| entry.last_used).map(|(id, _)| id.clone())
        {
            entries.remove(&oldest);
        }
        entries
            .insert(session_id, ReadProfileEntry { key, profile, built_at: now, last_used: now });
    }

    pub(in crate::hub) fn remove(&self, session_id: &str) {
        self.entries.lock().unwrap_or_else(|e| e.into_inner()).remove(session_id);
    }

    #[cfg(test)]
    pub(in crate::hub) fn note_build(&self) {
        self.builds.fetch_add(1, Ordering::SeqCst);
    }

    #[cfg(test)]
    pub(in crate::hub) fn builds(&self) -> u64 {
        self.builds.load(Ordering::SeqCst)
    }

    #[cfg(test)]
    pub(in crate::hub) fn len(&self) -> usize {
        self.entries.lock().unwrap_or_else(|e| e.into_inner()).len()
    }
}

/// Logs missing delivered credentials at INFO for actual launches and DEBUG for read-only
/// profile projections so subagent/usage polling does not flood `daemon.log`.
pub(super) fn log_no_delivered_credential(session_id: &str, preparing_launch: bool) {
    if preparing_launch {
        tracing::info!(
            session = %session_id,
            "agent launches with no delivered credential: it keeps this machine's route"
        );
    } else {
        tracing::debug!(
            session = %session_id,
            "profile read with no delivered credential: it keeps this machine's route"
        );
    }
}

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

    /// Invalidates all cached read-only profile projections on this [`Hub`].
    pub(in crate::hub) fn bump_read_profile_epoch(&self) {
        self.read_profile_cache.bump_epoch();
    }

    /// Drops any cached read-only profile projection for `session_id` (on close/eviction).
    pub(in crate::hub) fn forget_read_profile(&self, session_id: &str) {
        self.read_profile_cache.remove(session_id);
    }

    #[allow(clippy::too_many_arguments)]
    fn build_read_profile_key(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &BTreeMap<String, String>,
        discovered: bool,
        preset_value: Option<crate::config::Preset>,
        default_permission_policy: crate::config::PermissionPolicy,
        routes_dir: Option<PathBuf>,
        routes_state: PathBuf,
    ) -> ReadProfileKey {
        // Compute filesystem metadata stamps outside the `Hub::config` read lock.
        let routes_stamp = crate::routes::state_stamp(routes_dir.as_deref(), &routes_state);
        let settings_stamp = crate::user_settings::file_stamp();
        ReadProfileKey {
            harness: meta.harness.clone(),
            family: meta.family.clone(),
            cwd: meta.cwd.clone(),
            remote_origin: meta.remote_origin,
            vm_boundary: meta.vm_boundary,
            preset: meta.preset.clone(),
            model_request: meta.model_request.clone(),
            credential_connection: meta.credential_connection.clone(),
            credential_withdrawn: meta.credential_withdrawn,
            claude_token_recovery: meta.claude_token_recovery,
            session_env: meta.session_env.clone(),
            chat_store: meta.chat_store.clone(),
            agent_session_id_present: meta.agent_session_id.is_some(),
            stop_condition: meta.stop_condition.clone(),
            workspace_id: meta.workspace_id.clone(),
            cmux_rules_in_transcript: meta.cmux_rules_in_transcript,
            cmux_preset_prompt: meta.cmux_preset_prompt.clone(),
            cmux_context: meta.cmux_context.clone(),
            tools: meta.tools.clone(),
            manifest: meta.manifest.clone(),
            permission_policy: meta.permission_policy.clone(),
            sr2_person: super::super::host_level::sr2_person(meta),
            tags: meta.tags.clone(),
            profile: profile.clone(),
            defaults_env: defaults_env.clone(),
            discovered,
            preset_value,
            default_permission_policy,
            routes_dir,
            routes_state,
            hub_epoch: self.read_profile_cache.epoch(),
            routes_epoch: crate::routes::epoch(),
            routes_stamp,
            settings_stamp,
        }
    }

    async fn read_profile_with_key(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &BTreeMap<String, String>,
        key: ReadProfileKey,
    ) -> Result<HarnessProfile, RpcError> {
        // Lockdown allowlists always apply immediately, never bypassed by cached reads.
        crate::lockdown::check_start(&meta.harness, meta.model_request.as_deref())?;
        let now = Instant::now();
        if let Some(hit) = self.read_profile_cache.get(&meta.id, &key, now) {
            return Ok(hit);
        }
        let (built, ..) =
            self.spawn_profile_read(meta, false, false, profile, defaults_env, None).await?;
        #[cfg(test)]
        self.read_profile_cache.note_build();
        self.read_profile_cache.insert(meta.id.clone(), key, built.clone(), Instant::now());
        Ok(built)
    }

    /// Project the file locations and settings used for saved output.
    /// Never mint a fresh credential or contact an owner app for a read.
    pub(in crate::hub) async fn read_profile_for(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
    ) -> Result<HarnessProfile, RpcError> {
        let (discovered, preset_value, default_policy, routes_dir, routes_state) = {
            let cfg = self.config.read().await;
            let (routes_dir, routes_state) = crate::routes::places(&cfg);
            let preset_value =
                meta.preset.as_deref().and_then(|name| cfg.presets.get(name).cloned());
            (
                cfg.discovered.contains(&meta.harness),
                preset_value,
                cfg.permission_policy,
                routes_dir,
                routes_state,
            )
        };
        let key = self.build_read_profile_key(
            meta,
            profile,
            defaults_env,
            discovered,
            preset_value,
            default_policy,
            routes_dir,
            routes_state,
        );
        self.read_profile_with_key(meta, profile, defaults_env, key).await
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
        let (profile, defaults, discovered, preset_value, default_policy, routes_dir, routes_state) = {
            let cfg = self.config.read().await;
            let profile = crate::hub::resolve::session_profile_for_meta(&cfg, meta).ok()?;
            let defaults = cfg.defaults_for(&meta.harness);
            let (routes_dir, routes_state) = crate::routes::places(&cfg);
            let preset_value =
                meta.preset.as_deref().and_then(|name| cfg.presets.get(name).cloned());
            (
                profile,
                defaults,
                cfg.discovered.contains(&meta.harness),
                preset_value,
                cfg.permission_policy,
                routes_dir,
                routes_state,
            )
        };
        let key = self.build_read_profile_key(
            meta,
            &profile,
            &defaults.env,
            discovered,
            preset_value,
            default_policy,
            routes_dir,
            routes_state,
        );
        let p = self.read_profile_with_key(meta, &profile, &defaults.env, key).await.ok()?;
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

#[cfg(all(test, acpmux_tests_hub))]
#[path = "../spawn_profile_cache_tests.rs"]
mod profile_cache_tests;
