//! Part of `Hub`; see `hub/mod.rs`. The harness command line a session
//! spawns with: its profile, its preset's env, args and system prompt file.

use super::*;
use crate::claude_cloud_auth::cloud_without_route as no_route;

mod launch_env;
mod legacy_harness_state;
mod session_settings;

use crate::config::check_preset_args;
use cmux_json::JsonSet as _;

pub(super) fn require_cloud_mode_feature(meta: &SessionMeta, init: &Value) -> Result<(), RpcError> {
    session_settings::require_cloud_mode_feature(meta, init)
}

pub(super) fn launch_requires_claude_machine_login(meta: &SessionMeta) -> bool {
    !launch_requires_claude_team(meta)
        && (super::credentials::uses_claude_machine_login(meta)
            || meta.session_env.get("CMUX_CLAUDE_AUTH").is_some_and(|auth| auth == "own"))
}

pub(super) fn launch_requires_claude_team(meta: &SessionMeta) -> bool {
    meta.session_env.contains_key(crate::claude_cloud_auth::REQUIRED_TEAM)
}

/// `gate`: which check refused, so a failed start names it; every site once shared the bare
/// `route.unavailable` (production probe, 2026-11-29 00:52Z, could not say which).
pub(super) fn claude_route_unavailable(gate: &'static str) -> RpcError {
    RpcError::invalid_params("The selected Claude model route is unavailable.")
        .with_data(json!({"reason": "route.unavailable", "gate": gate}))
}

fn require_launch_credential(
    meta: &SessionMeta,
    credential: Option<&crate::agent_credentials::AgentCredential>,
) -> Result<(), RpcError> {
    if meta.credential_withdrawn || (meta.credential_connection.is_some() && credential.is_none()) {
        return Err(super::credentials::credential_needed());
    }
    Ok(())
}

impl Hub {
    /// `session/new` or `session/load` params for acpmux session `id`'s ACP
    /// harness: its folder and cmux's MCP servers (agent_tools.rs), none for
    /// a remote origin or an isolated profile. `init` is this child's own `initialize` answer:
    /// whether it takes HTTP servers (the daemon's gateway, `mcp_gateway.rs`) comes from it,
    /// never from `meta`, a copy taken before the answer was recorded (a fresh chat's has no
    /// capabilities, so a Codex chat got five stdio `acpmux *-mcp` processes, bench 2026-11-25).
    #[allow(clippy::too_many_arguments)]
    pub(super) fn acp_params(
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
        let servers = tools::acp_servers_for(
            meta.remote_origin,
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
        if let Some(dirs) = super::additional_dirs::acp_value(meta) {
            params.set(super::additional_dirs::FIELD, dirs);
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
    pub(super) async fn spawn_profile(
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
        let opencode = super::policy_mode::is_opencode(&meta, profile);
        // The owner's Cloud credential, held for this session only (`agent_credentials.rs`).
        let credential = session.credential.lock().unwrap_or_else(|e| e.into_inner()).clone();
        require_launch_credential(&meta, credential.as_ref())?;
        let (profile, preset_digest, account_home) = self
            .spawn_profile_read(&meta, forking, profile, defaults_env, credential.as_ref())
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
    pub(super) async fn spawn_profile_for(
        &self,
        meta: &SessionMeta,
        profile: &HarnessProfile,
        defaults_env: &std::collections::BTreeMap<String, String>,
    ) -> Result<HarnessProfile, RpcError> {
        self.spawn_profile_read(meta, false, profile, defaults_env, None).await.map(|(p, ..)| p)
    }

    /// `spawn` with OpenCode asked to ask as `session`'s policy stands now (`policy_mode.rs`),
    /// or `None` when it already is: `ensure_child` reads it again under the spawn lock, so a
    /// narrowing after `spawn_profile` read the policy (`ask_opencode` then finds no agent
    /// running) still holds for this start.
    pub(super) async fn opencode_ask_now(&self, session: &Session, spawn: &Spawn) -> Option<Spawn> {
        let default = self.config.read().await.permission_policy;
        let asks =
            spawn.opencode && super::policy_mode::narrow_policy(&session.meta(), default).is_some();
        if asks == spawn.env.contains_key(crate::opencode_ask::MARKER) {
            return None;
        }
        let mut profile = spawn.profile.clone();
        if asks {
            profile.env.insert(crate::opencode_ask::MARKER.to_owned(), "1".to_owned());
        } else {
            profile.env.remove(crate::opencode_ask::MARKER);
        }
        Some(Spawn {
            profile,
            preset_digest: spawn.preset_digest.clone(),
            account_home: spawn.account_home.clone(),
            opencode: spawn.opencode,
            launch_digest: spawn.launch_digest.clone(),
        })
    }
}

/// Why a joined launch gets no proxy (`vault::egress::machine_credential_env`).
const NO_PROXY: &str = "the egress proxy cannot fill the machine credential for this launch (it \
did not start, or the launch names an HTTPS proxy of its own)";

/// Whether a launch is a remote chain inside the platform sandbox: remote-origin and not
/// unsandboxed at the VM boundary its caller asked for (`vm_boundary.rs`). Only such a chain
/// reaches no loopback port, so only it is kept off the joined machine's hub route, whose egress
/// proxy listens on loopback (`joined_model_plane.rs`). One at the boundary starts as a local
/// launch does and takes the route by the same rules.
pub(super) fn sandboxed_remote_chain(remote_origin: bool, vm_boundary_unsandboxed: bool) -> bool {
    remote_origin && !vm_boundary_unsandboxed
}

/// The launch error of a launch that opted in to the joined model plane but whose `gate`
/// declined it, with `why` (joined_model_plane.rs): one WARN with a stable code, then the error
/// the caller (`acpmux run`) prints.
fn joined_declined(session: &str, agent: &str, gate: &str, why: &str) -> RpcError {
    tracing::warn!(
        session,
        agent,
        gate,
        why,
        code = "joined_model_plane.declined",
        "a launch that chose the team's model route cannot get it on this joined machine"
    );
    RpcError::invalid_params(crate::joined_model_plane::declined_text(agent, why))
}

/// A session's spawn: the profile as it is spawned, and the approval digest
/// of the preset contents that profile was built from (under one config read).
pub(super) struct Spawn {
    pub profile: HarnessProfile,
    pub preset_digest: Option<String>,
    /// The account home a new chat starts in (route_account.rs `record`).
    pub account_home: Option<std::path::PathBuf>,
    /// Whether the harness is OpenCode, from the profile as configured (`policy_mode::is_opencode`).
    pub opencode: bool,
    /// `HarnessProfile::launch_digest` of the profile as configured, before the preset, the
    /// route and the session's own env: what `profile_respawn.rs` compares a reload against.
    pub launch_digest: String,
}

impl std::ops::Deref for Spawn {
    type Target = HarnessProfile;
    fn deref(&self) -> &HarnessProfile {
        &self.profile
    }
}

pub use crate::config::expand_env_value;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "spawn_claude_cloud_tests.rs"]
mod claude_cloud_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "spawn_codex_cloud_tests.rs"]
mod codex_cloud_tests;

#[cfg(all(test, acpmux_tests_hub, unix, not(target_os = "macos")))]
#[path = "spawn_codex_signed_out_tests.rs"]
mod codex_signed_out_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "spawn_route_tests.rs"]
mod route_tests;
