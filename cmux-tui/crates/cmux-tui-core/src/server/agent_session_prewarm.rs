//! `agent-session-prewarm` (`agent-session-prewarm-v1`, cmux#45953): the owner's app, on the
//! owner's own Cloud VM, says which agent a new chat's coming `agent-session-start` will run, so
//! this machine's acpmux warms that agent before the start asks for it.
//!
//! A composer Cloud send copies its folder, opens the chat's tab and loads its page before the
//! page's first send starts the agent; the harness's own start (`session/new`, 3.4 to 4.3 s on a
//! fresh machine, cmux#45842's measurements) then ran after all of that, one step after another.
//! The app sends this as soon as the chat's tab and folder exist, and the start that follows
//! takes the warmed agent (acpmux `hub/pool`, `_acpmux/prewarm`).
//!
//! The params are the start's own ([`StartParams`]): the same tab, folder, agent, model and the
//! owner's model credential the start will send. acpmux keys the warmed agent by exactly what
//! the start's `session/new` carries (its folder as acpmux checked it, agent, model, workspace,
//! and the credential's spawn env), so a start that differs in any of them starts cold, as
//! before; the credential is never written anywhere and only the same credential takes the agent.
//! Saved API keys and Claude tokens are warmed only when they carry the owner's connection binding,
//! which a withdrawal reaches in acpmux's pool as it reaches bound chats; endpoint credentials never are.
//!
//! Gated as the start is, and narrower: only on the caller's own Cloud VM (never a Mac, an SSH
//! host, a team VM or a phone's channel), only for an unbound agent tab of this store — or, for
//! an early prewarm (`agent-session-prewarm-early-v1`), before the tab exists when given a
//! canonical `workspace_key` and an explicit folder — only in the start's own folder (an explicit
//! one the home rule allows, or with none the chat's own `~/chats/<id>`,
//! `agent-session-prewarm-chat-folder-v1`), and only in a folder whose trust answer lets the agent
//! start. It changes no tab and binds nothing; acpmux's hidden session ends by itself when no
//! start takes it (`pool.idleMinutes`).

use super::super::agent_session_trust::{Asked, ask_here};
use super::*;

pub const AGENT_SESSION_PREWARM_CAPABILITY: &str = "agent-session-prewarm-v1";

/// A prewarm with no folder warms the chat's own `~/chats/<id>`, the folder a no-folder start of
/// the same tab runs in (`cloud start-session` with no `--cwd`, a composer chat with no project).
/// An older daemon refuses a prewarm without a folder, so the app sends one only where this is
/// served.
pub const AGENT_SESSION_PREWARM_CHAT_FOLDER_CAPABILITY: &str =
    "agent-session-prewarm-chat-folder-v1";

/// A prewarm may carry the start's explicit Claude auth choice (`claude_machine_login`,
/// `claude_team_route`), which acpmux keys the warmed agent by: a Claude Cloud start names one
/// every time, so a prewarm without it warmed an agent that start never took. An older daemon
/// would warm the plain agent instead, so the app sends a prewarm with one only where this is served.
pub const AGENT_SESSION_PREWARM_CLAUDE_AUTH_CAPABILITY: &str =
    "agent-session-prewarm-claude-auth-v1";

/// A prewarm may carry `trust_copied` for a folder the app copied from a folder its Mac trusts: the
/// daemon records that trust in acpmux (`acp.trust.set {cwd, level: "trusted"}`, what
/// `agent-session-trust` sends for it) and warms behind it, answering `{accepted, trusted: true}`.
/// The app's Cloud start then makes one owned call where it made two (the trust, awaited before the
/// chat's page shows, then the prewarm on a connection of its own), so the agent starts warming
/// one connection and owner answer sooner. An older daemon would ignore the field and refuse the
/// untrusted folder, so the app sends it only where this is served, and records the trust itself
/// whenever an answer lacks `trusted`.
pub const AGENT_SESSION_PREWARM_TRUST_CAPABILITY: &str = "agent-session-prewarm-trust-v1";

/// A prewarm for an explicit folder may run before the chat's workspace and tab exist, naming
/// `workspace_key` instead of `surface` so the agent starts booting while the app opens the tab.
pub const AGENT_SESSION_PREWARM_EARLY_CAPABILITY: &str = "agent-session-prewarm-early-v1";

/// The kill switch of the no-folder prewarm: on by default (Leo, 2026-11-25: "it doesnt work if
/// it's not \"on by default\""), off with `CMUX_PREWARM_CHAT_FOLDER=0` (or `false`, `off`) in the
/// daemon's environment. Off, `identify` leaves out its capability, so the app sends no prewarm
/// without a folder and the start runs cold, as before; a prewarm without a folder is refused.
pub const PREWARM_CHAT_FOLDER_SWITCH: &str = "CMUX_PREWARM_CHAT_FOLDER";

/// Whether the switch's `value` leaves the no-folder prewarm on: anything but `0`, `false` or
/// `off` (any case, trimmed), and on when unset.
pub(crate) fn chat_folder_switch_on(value: Option<&str>) -> bool {
    !value.is_some_and(|value| {
        matches!(value.trim().to_ascii_lowercase().as_str(), "0" | "false" | "off")
    })
}

/// The switch as this daemon's environment sets it, read once.
pub(crate) fn chat_folder_prewarm_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        chat_folder_switch_on(std::env::var(PREWARM_CHAT_FOLDER_SWITCH).ok().as_deref())
    })
}

/// How long the prewarm's acpmux calls wait: acpmux accepts a hint at once and warms behind it.
const PREWARM_PATIENCE: Duration = Duration::from_secs(20);

/// What a prewarm sends acpmux (`_acpmux/prewarm`) for a start of `params` in `cwd`, the folder
/// acpmux's trust answer checked: the start's harness, model, workspace and credential, as the
/// start's own `session/new` names them (`start_and_bind`).
fn prewarm_body(params: &StartParams, cwd: &str, workspace: Option<String>) -> Value {
    // Committed Cloud start: skip acpmux's picker debounce so `agent-session-start` sees the
    // warming entry instead of missing the pool and spawning a duplicate cold agent.
    let mut body = json!({"cwd": cwd, "immediate": true});
    if let Some(harness) = &params.harness {
        body.insert("harness", json!(harness));
    }
    if let Some(model) = &params.model {
        body.insert("model", json!(model));
    }
    if let Some(workspace) = workspace {
        body.insert("workspaceId", json!(workspace));
    }
    if let Some(credentials) = &params.credentials {
        body.insert("credentials", credentials.wire());
    }
    // The start's Claude auth choice, as `start_and_bind` puts it in `session/new`'s meta.
    if params.claude_machine_login {
        body.insert("claudeMachineLogin", json!(true));
    }
    if params.claude_team_route {
        body.insert("claudeTeamRoute", json!(true));
    }
    body
}

/// Parameters of `agent-session-prewarm`: either an existing tab (`surface`) or an early prewarm
/// before the tab is created (`workspace_key` with an explicit `cwd`,
/// [`AGENT_SESSION_PREWARM_EARLY_CAPABILITY`]).
#[derive(Deserialize)]
pub(in crate::server::agent_session_attach) struct PrewarmParams {
    #[serde(default)]
    surface: Option<SurfaceId>,
    #[serde(default)]
    workspace_key: Option<String>,
    #[serde(default)]
    harness: Option<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    mode: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    home_confirmed: bool,
    #[serde(default, deserialize_with = "crate::server::command_args::present_nullable")]
    vm_kind: Option<Option<String>>,
    #[serde(default)]
    permission_mode: Option<String>,
    #[serde(default)]
    credentials: Option<StartCredentials>,
    #[serde(default)]
    claude_machine_login: bool,
    #[serde(default)]
    claude_team_route: bool,
    #[serde(default)]
    trust_copied: bool,
    #[serde(default)]
    hosted_mcp_servers: Option<Vec<String>>,
}

impl PrewarmParams {
    fn into_parts(self) -> (Option<SurfaceId>, Option<String>, StartParams) {
        let surface = self.surface;
        let workspace_key = self.workspace_key;
        let start = StartParams {
            surface: surface.unwrap_or(0),
            harness: self.harness,
            model: self.model,
            mode: self.mode,
            cwd: self.cwd,
            home_confirmed: self.home_confirmed,
            require_person_key: false,
            person_instance: None,
            vm_kind: self.vm_kind,
            permission_mode: self.permission_mode,
            credentials: self.credentials,
            claude_machine_login: self.claude_machine_login,
            claude_team_route: self.claude_team_route,
            trust_copied: self.trust_copied,
            hosted_mcp_servers: self.hosted_mcp_servers,
            app_host: None,
        };
        (surface, workspace_key, start)
    }
}

/// `agent-session-prewarm` of a trusted local connection (the parent checked the carrier).
pub(in crate::server::agent_session_attach) fn prewarm(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    socket: PathBuf,
    raw: PrewarmParams,
    writer: &MessageWriter,
) -> bool {
    let (surface, workspace_key, params) = raw.into_parts();
    let workspace_key_ok =
        workspace_key.as_deref().is_none_or(crate::workspace_registry::is_canonical_workspace_key);
    if !workspace_key_ok || (surface.is_some() && workspace_key.is_some()) {
        return super::super::bad_field::refuse_field(writer, id, Some("workspace_key"));
    }
    if surface.is_none() && workspace_key.is_none() {
        return super::super::bad_field::refuse_field(writer, id, Some("surface"));
    }
    if let Some(field) = params.invalid_field() {
        return super::super::bad_field::refuse_field(writer, id, Some(field));
    }
    if let Err(refusal) = mux.agent_host_gate(client, vm_word(&params.vm_kind)) {
        return refuse(writer, id, refusal);
    }
    // Only the caller's own Cloud VM, never a phone's channel: the start this serves is the
    // owner's own Cloud start (`credentials_admitted` holds both, also with no credential).
    let own = super::super::agent_session_trust::callers_own_cloud_vm(mux, &params.vm_kind);
    if !own || !credentials_admitted(mux, client, &params.vm_kind) {
        return refuse(writer, id, Refusal::OwnerOnly);
    }
    if let Some(surface) = surface
        && let Err(refusal) = startable(mux, surface)
    {
        return refuse(writer, id, refusal);
    }
    // The start's own refusals of a Claude auth choice (`agent_session_start.rs`): one choice, no
    // credential beside it, and a machine login never on a team VM.
    if (params.claude_machine_login || params.claude_team_route)
        && (params.credentials.is_some()
            || (params.claude_machine_login && params.claude_team_route))
    {
        return super::super::bad_field::refuse_field(writer, id, Some("claude_team_route"));
    }
    if params.claude_machine_login && mux.control_clients().agent_sessions.starts.is_team_vm() {
        return refuse(writer, id, Refusal::PersonalConnectionOnTeamVm);
    }
    // Cloud opt-out and Disconnect withdraw by connection binding, and acpmux ends the pooled
    // agents warmed with one (`pool_withdraw_bindings`): a key or token with no binding has
    // nothing a withdrawal reaches, and an endpoint credential is checked at launch.
    let skip_warm = params.credentials.as_ref().is_some_and(|credential| {
        credential.endpoint.is_some()
            || (credential.connection.is_none()
                && credential.env.keys().any(|name| {
                    matches!(
                        name.as_str(),
                        "ANTHROPIC_API_KEY"
                            | "ANTHROPIC_AUTH_TOKEN"
                            | "CLAUDE_CODE_OAUTH_TOKEN"
                            | "OPENAI_API_KEY"
                            | "GEMINI_API_KEY"
                            | "GOOGLE_API_KEY"
                            | "XAI_API_KEY"
                    )
                }))
    });
    if skip_warm && !params.trust_copied {
        return ok(writer, id, json!({"accepted": false}));
    }
    let chat_folder = params.cwd.is_none();
    if surface.is_none() && chat_folder {
        return super::super::bad_field::refuse_field(writer, id, Some("cwd"));
    }
    // Trust is recorded for the folder the app copied, never for a chat's own folder.
    if chat_folder && params.trust_copied {
        return super::super::bad_field::refuse_field(writer, id, Some("trust_copied"));
    }
    if chat_folder && !chat_folder_prewarm_on() {
        return super::super::bad_field::refuse_field(writer, id, Some("cwd"));
    }
    // The start's own folder, resolved as the start resolves it (`agent_session_start::start`):
    // an explicit folder, or with none picked the chat's own `~/chats/<id>`, made now as the
    // start would make it, so the start that follows runs in the folder its agent warmed in.
    let Some(cwd) = (match surface {
        Some(surface) => super::super::agent_session_trust::owner_cloud_cwd(
            own,
            params.cwd.as_deref(),
            params.home_confirmed,
            surface,
        )
        .or_else(|| params.cwd.clone()),
        None => params.cwd.clone(),
    }) else {
        return super::super::bad_field::refuse_field(writer, id, Some("cwd"));
    };
    if let Err(refusal) = super::super::agent_session_trust::home_rule(&cwd, params.home_confirmed)
    {
        return refuse(writer, id, refusal);
    }
    // A copied folder's trust is recorded for that very folder, never one the prewarm resolved
    // in its place (the chat's own folder for a home folder sent without a confirmation).
    if params.trust_copied && params.cwd.as_deref() != Some(cwd.as_str()) {
        return super::super::bad_field::refuse_field(writer, id, Some("trust_copied"));
    }
    if chat_folder {
        // The live probe: one line per no-folder prewarm, no path, agent or credential.
        eprintln!(
            "cmux-tui: agent prewarm in the chat's own folder ({AGENT_SESSION_PREWARM_CHAT_FOLDER_CAPABILITY})"
        );
    }
    let workspace = match surface {
        Some(surface) => mux.surface_workspace_key(surface),
        None => workspace_key,
    };
    let elsewhere =
        super::super::agent_session_trust::answered_elsewhere(mux, client, &params.vm_kind);
    let worker_mux = mux.clone();
    let worker_writer = writer.clone();
    let worker_id = id.clone();
    let spawned = std::thread::Builder::new()
        .name("mux-agent-prewarm".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            // Never starts acpmux: one started here would run without the person's key, which
            // the start then refuses (`keyed_gate`); with nothing listening, nothing is warmed.
            let answer = match AcpmuxLink::connect(&socket, |_| {}) {
                Ok(link) => {
                    let answer =
                        hint(&worker_mux, &link, &params, &cwd, workspace, skip_warm, elsewhere);
                    link.close();
                    answer
                }
                Err(_) => Err(Refusal::AcpmuxUnavailable),
            };
            match answer {
                Ok(data) => ok(&worker_writer, worker_id, data),
                Err(refusal) => refuse(&worker_writer, worker_id, refusal),
            };
        });
    if spawned.is_err() {
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// The trust check the start makes, then the hint; answers `{accepted}` (acpmux's word, never the
/// folder, agent or credential).
fn hint(
    mux: &Mux,
    link: &AcpmuxLink,
    params: &StartParams,
    cwd: &str,
    workspace: Option<String>,
    skip_warm: bool,
    elsewhere: bool,
) -> Result<Value, Refusal> {
    // The copied folder's trust first, as `agent-session-trust` records it (its home rule held in
    // `prewarm`, on this same folder): the check below then reads it, and endpoint/unbound starts
    // still save the trust RPC even though they do not warm.
    if params.trust_copied {
        // On a Mac its person answers first: no `trusted`, so the app sends
        // `agent-session-trust`, which says the same and lets the chat wait.
        let asked = match elsewhere {
            true => ask_here(link, cwd, false).map_err(Refusal::of)?,
            false => Asked::NoCard,
        };
        match asked {
            Asked::Waits => return Ok(json!({"accepted": false})),
            // Nothing to record: the check below reads it.
            Asked::Trusted => {}
            Asked::NoCard => {
                let trusted = json!({"cwd": cwd, "level": "trusted"});
                link.call("acp.trust.set", trusted, PREWARM_PATIENCE).map_err(Refusal::of)?;
            }
        }
        if skip_warm {
            return Ok(json!({"accepted": false, "trusted": true}));
        }
    }
    let trust =
        link.call("acp.trust.get", json!({"cwd": cwd}), PREWARM_PATIENCE).map_err(Refusal::of)?;
    let trust = super::super::agent_session_trust::owner_cloud_trust(
        super::super::agent_session_trust::callers_own_cloud_vm(mux, &params.vm_kind),
        trust,
    );
    if !folder_trusted(&trust, params.harness.as_deref()) {
        return Err(Refusal::UntrustedFolder);
    }
    // The folder acpmux checked, as the start's `session/new` sends it.
    let cwd = trust.get("cwd").and_then(Value::as_str).ok_or(Refusal::UntrustedFolder)?;
    let answer = link
        .call("_acpmux/prewarm", prewarm_body(params, cwd, workspace), PREWARM_PATIENCE)
        .map_err(Refusal::of)?;
    let mut answer =
        json!({"accepted": answer.get("accepted").and_then(Value::as_bool) == Some(true)});
    if params.trust_copied {
        answer["trusted"] = json!(true);
    }
    Ok(answer)
}

#[cfg(test)]
#[path = "agent_session_prewarm_switch_tests.rs"]
mod switch_tests;
