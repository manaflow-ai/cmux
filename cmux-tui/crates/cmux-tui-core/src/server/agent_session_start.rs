//! Remote agent session start (`agent-session-start-v1`): a trusted client
//! (another Mac's app, via SSH/Cloud carrier) starts a chat for a tab of this
//! store in local acpmux, bound to the tab, shown via `agent-session-attach-v1`.
//! No acpmux port opens. Answers `{surface, session, conversation}` once bound
//! (`bind-conversation-tab-session`, expected null).
//!
//! Scope: a session-less `agent_session` tab hosted here
//! (`registry:<identify.session_id>`). Params: `harness?`, `model?`, absolute
//! `cwd?`, `mode` (owner Cloud only); others dropped. `_meta.acpmux.workspaceId`
//! (the display) goes only for a UUID workspace; no session env
//! (`CMUX_WORKSPACE_ID` would change agent-message hold, pooled starts, routes).
//!
//! Permissions: policy `ask` in a mode `_acpmux/web_modes` says asks; Codex,
//! opencode refused; a non-asking start moves to an asking default or ends.
//! Mirrors acpmux's remote guard (plans/cmux-next/acp-remote-guard.md), which
//! its unix socket skips.
//!
//! The caller's own Cloud VM ([`AgentStartHost::OwnerCloud`] or
//! [`AgentStartHost::UnknownCloud`], `vm_kind: "owner"`) is a disposable
//! sandbox: any agent, in `permission_mode` ([`start_policy`]); full access
//! moves a no-pick Claude chat to Auto, else Bypass ([`cloud_default_mode`];
//! [`AGENT_SESSION_START_OWNER_CLOUD_CAPABILITY`]). The `mode` pick applies
//! ([`AGENT_SESSION_START_MODE_CAPABILITY`]; Leo, 2026-11-10: "but shouldnt the user be allowed to just go through with stuff?")
//! as `_meta.acpmux.mode` (`hub/start_gate.rs`); a non-asking pick sets no
//! policy, since `ask` holds every call (W5-L) and `refuse_wider_mode`. Elsewhere
//! `mode` is ignored.
//!
//! No acpmux listening: `cmux acp daemon start` once, reconnect; else
//! `agent_session.acpmux_unavailable`.
//!
//! `timings_ms` ([`StartTimings`]): local durations per phase (gate, connect,
//! checks, `session/new`, warm, mode, bind) for app logs (cmuxterm-hq probe
//! rows); no folder, harness or session values.

use crate::panic_free::JsonFields;

#[path = "agent_session_start_auto.rs"]
mod auto_mode;
use auto_mode::{
    begin_cloud_default_mode, cloud_default_mode, named_auto_mode, settle_cloud_default_mode,
    without_named_mode,
};

#[path = "agent_session_prewarm.rs"]
mod prewarm;
pub(crate) use prewarm::chat_folder_prewarm_on;
pub(super) use prewarm::prewarm;
pub use prewarm::{
    AGENT_SESSION_PREWARM_CAPABILITY, AGENT_SESSION_PREWARM_CHAT_FOLDER_CAPABILITY,
    AGENT_SESSION_PREWARM_CLAUDE_AUTH_CAPABILITY,
};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{Value, json};

use super::agent_session_home_pull::{AgentHomePuller, HomePull, then_spawn};
use super::agent_session_link::{AcpmuxLink, LinkError, Patience};
use super::{MessageWriter, Refusal, SurfaceId, ok, refuse};
use crate::mux::Mux;
use crate::state::conversation_tabs_store::{ConversationTabRecord, validate_harness};

pub const AGENT_SESSION_START_CAPABILITY: &str = "agent-session-start-v1";
/// A start may omit `cwd`; the daemon creates a fresh Cloud chat folder.
pub const AGENT_SESSION_START_NO_CWD_CAPABILITY: &str = "agent-session-start-no-cwd-v1";
/// `require_person_key`, `person_instance`, typed refusal (cx-0w0jj).
pub const AGENT_SESSION_START_KEYED_REASON_CAPABILITY: &str = "agent-session-start-keyed-reason-v1";
/// `vm_kind`: the Cloud API answered `vmKind: "owner"` ([`AgentStartHost::OwnerCloud`]).
/// Other values refuse anywhere (guest root can hide a Cloud VM).
pub const AGENT_SESSION_START_VM_KIND_CAPABILITY: &str = "agent-session-start-vm-kind-v1";
/// `model` on `agent-session-start` is relayed to acpmux's first `session/new`.
pub const AGENT_SESSION_START_MODEL_CAPABILITY: &str = "agent-session-start-model-v1";
/// `mode`: the picked permission mode; owner's Cloud VM only (module docs).
pub const AGENT_SESSION_START_MODE_CAPABILITY: &str = "agent-session-start-mode-v1";
/// On a Cloud VM with the caller's `vm_kind: "owner"`, `agent-session-start`
/// starts any agent (Codex and opencode too) without the asking-mode rule.
/// Advertised only where this machine reads as a Cloud VM with no team
/// evidence (never a Mac, an SSH host or a team VM):
/// the person's own disposable VM is the boundary (Leo, 2026-10-30, on
/// ChatGPT's "Where should this chat run?": "we should just have it").
pub const AGENT_SESSION_START_OWNER_CLOUD_CAPABILITY: &str = "agent-session-start-owner-cloud-v1";
/// `permission_mode` (`fullAccess`/`standard`/`ask`), the app's
/// `agents.defaultPermissionMode`: only the owner's Cloud VM uses it ([`start_policy`]).
pub const AGENT_SESSION_START_PERMISSION_MODE_CAPABILITY: &str =
    "agent-session-start-permission-mode-v1";

/// Owner's model key via `credentials` or `agent-session-credentials`, owner Cloud
/// only ([`credentials_admitted`]); acpmux (`_meta.acpmux.credentials`,
/// `agent/credentials.update`) holds it in memory per agent.
pub const AGENT_SESSION_START_CREDENTIALS_CAPABILITY: &str = "agent-session-start-credentials-v1";
/// Codex credentials reach Codex: acpmux puts the override after `app-server` (an
/// older one put it before; codex dropped it). Advertised with
/// [`AGENT_SESSION_START_CREDENTIALS_CAPABILITY`]; cmux#45774.
pub const AGENT_SESSION_START_CODEX_CREDENTIALS_CAPABILITY: &str =
    "agent-session-start-codex-credentials-v1";

/// Historical capability for the Revision 3 endpoint launch credential.
pub const AGENT_SESSION_START_ENDPOINT_CREDENTIALS_CAPABILITY: &str =
    "agent-session-start-endpoint-credentials-v1";

/// The subscription credential capability used by earlier clients.
pub const AGENT_SESSION_START_SUBSCRIPTION_CREDENTIALS_CAPABILITY: &str =
    "agent-session-start-subscription-credentials-v1";

/// The owner's start can select Claude's machine login for the new chat.
pub(in crate::server) const CLAUDE_MACHINE_LOGIN_CAPABILITY: &str =
    "agent-session-start-claude-machine-login-v1";

/// Creator picks Claude team gateway.
pub(in crate::server) const CLAUDE_TEAM_ROUTE_CAPABILITY: &str =
    "agent-session-start-claude-team-route-v1";

pub(in crate::server) const CREDENTIAL_REATTACH_CAPABILITY: &str =
    "agent-session-credential-reattach-v1";

/// Writes need the durable id; scoped launches ok.
pub(in crate::server) const BOUND_CREDENTIALS_CAPABILITY: &str =
    "agent-session-bound-credentials-v1";

/// The names a credential may set (acpmux `agent_credentials::NAMES`).
const CREDENTIAL_NAMES: &[&str] = &[
    "CLAUDE_CODE_OAUTH_TOKEN",
    "ANTHROPIC_API_KEY",
    "OPENAI_API_KEY",
    "CMUX_CHATGPT_ACCESS_TOKEN",
];
const MAX_CREDENTIAL_BYTES: usize = 16 * 1024;

/// A launch credential as the caller sends it. Never printed: no `Debug`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::server) struct StartCredentials {
    pub(in crate::server) env: std::collections::BTreeMap<String, String>,
    pub(in crate::server) endpoint: Option<StartEndpoint>,
    pub(in crate::server) connection: Option<String>,
}

/// Endpoint metadata, bounded here and checked by acpmux before launch.
#[derive(Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::server) struct StartEndpoint {
    kind: EndpointKind,
    base_url: String,
    models: Vec<String>,
}

#[derive(Deserialize, serde::Serialize)]
#[serde(rename_all = "lowercase")]
enum EndpointKind {
    Anthropic,
    OpenAi,
}

impl StartCredentials {
    /// Known name, token value, optional metadata.
    pub(in crate::server) fn valid(&self) -> bool {
        self.connection.as_deref().is_none_or(|connection| {
            let (id, digest) = connection
                .split_once(':')
                .map_or((connection, None), |(id, digest)| (id, Some(digest)));
            (1..=64).contains(&id.len())
                && !id.starts_with('-')
                && id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
                && digest.is_none_or(|digest| {
                    digest.len() == 64
                        && digest.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                })
                && !self.env.values().any(|value| {
                    connection == value.as_str()
                        || (value.len() >= 6 && connection.contains(value.as_str()))
                })
        }) && self.env.len() == 1
            && self.env.iter().all(|(name, value)| {
                let known = match &self.endpoint {
                    None => {
                        CREDENTIAL_NAMES.contains(&name.as_str())
                            || (name == "ANTHROPIC_AUTH_TOKEN" && value.starts_with("sk-ant-oat"))
                            || matches!(
                                name.as_str(),
                                "GEMINI_API_KEY" | "GOOGLE_API_KEY" | "XAI_API_KEY"
                            )
                    }
                    Some(endpoint) => {
                        let expected = match endpoint.kind {
                            EndpointKind::Anthropic => "ANTHROPIC_AUTH_TOKEN",
                            EndpointKind::OpenAi => "CMUX_BYO_API_KEY",
                        };
                        name == expected
                            && endpoint.base_url.starts_with("https://")
                            && endpoint.base_url.len() <= 2048
                            && (1..=100).contains(&endpoint.models.len())
                            && endpoint.models.iter().all(|model| (1..=200).contains(&model.len()))
                    }
                };
                known
                    && (1..=MAX_CREDENTIAL_BYTES).contains(&value.len())
                    && value.bytes().all(|b| b.is_ascii_alphanumeric() || b"-._~+/=:".contains(&b))
            })
    }

    pub(in crate::server) fn wire(&self) -> Value {
        let mut wire = json!({"env": self.env});
        if let Some(endpoint) = &self.endpoint {
            wire["endpoint"] = json!(endpoint);
        }
        if let Some(connection) = &self.connection {
            wire["connection"] = json!(connection);
        }
        wire
    }
}

/// Only on the caller's own non-team Cloud VM (`vm_kind: "owner"`; team members
/// share one Unix user), never from a phone channel or proxied link (`author`).
pub(in crate::server) fn credentials_admitted(
    mux: &Mux,
    client: u64,
    vm_kind: &Option<Option<String>>,
) -> bool {
    mux.agent_host_gate(client, vm_word(vm_kind)).is_ok()
        && mux
            .control_clients()
            .agent_sessions
            .starts
            .owner_cloud(vm_word(vm_kind) == Some("owner"))
        && !mux.control_clients().supports_capability(client, super::CLOUD_MOBILE_CHAT_CAPABILITY)
}

/// Starts the binary's acpmux daemon (blocking; acpmux bounds its own start).
pub type AcpmuxStarter = Arc<dyn Fn() -> Result<(), String> + Send + Sync>;

/// Machine kind, reread at each start. Served on [`AgentStartHost::Allowed`]; on
/// any Cloud VM only with `vm_kind: "owner"`; unset fails closed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum AgentStartHost {
    /// A Mac or an SSH host (not a Cloud VM).
    Allowed,
    /// Record says `owner`, guest root-writable; start, move-in and folder trust
    /// need `vm_kind: "owner"`.
    OwnerCloud,
    /// A Cloud VM whose kind the daemon cannot tell: as [`Self::OwnerCloud`].
    UnknownCloud,
    /// Team VM: only the creator's `vm_kind: "owner"` starts; others refused
    /// (hq-84, until team chat grants).
    TeamVm,
}

/// Starts that may run at once on one daemon.
const MAX_STARTS: usize = 8;
const MAX_CWD_BYTES: usize = 4096;
/// Each start acpmux call waits on liveness ([`AcpmuxLink::call_while_alive_until`]):
/// a harness in a big folder under load takes as long as it takes. Fixed 60 s/5 s
/// failed 1.9 GB and 20,000-file folders with `agent_session.timeout` (cmux#40385). A
/// silent acpmux fails within `quiet + probe` (30 s probe: status reads host load);
/// one ceiling for the whole start, the login finish's. Covers `_acpmux/harnesses`
/// too: a starting acpmux holds it until shell read and catalog reload end
/// (`Hub::harnesses_reply`), right after the app's person-key restart
/// (cmuxterm-hq run 42837396397).
pub(super) const START_PATIENCE: Patience = Patience {
    quiet: Duration::from_secs(10),
    probe: Duration::from_secs(30),
    ceiling: Duration::from_secs(15 * 60),
};
const CALL_TIMEOUT: Duration = Duration::from_secs(5);
/// Wait for a restarting acpmux ([`ready_catalog`]), pause between connects.
const RECONNECT_WAIT: Duration = Duration::from_secs(20);
const RECONNECT_PAUSE: Duration = Duration::from_millis(200);
/// Keep awaiting a timed-out `session/new` to end its orphan session (Codex
/// review of cmux#40640 at 00411eb5).
const LATE_SESSION_GRACE: Duration = Duration::from_secs(300);

/// One acpmux call, [`START_PATIENCE`] until `until`.
fn ask(link: &AcpmuxLink, until: Instant, method: &str, params: Value) -> Result<Value, LinkError> {
    link.call_while_alive_until(method, params, START_PATIENCE, until)
}
const THREAD_STACK_BYTES: usize = 256 * 1024;

/// Reads this machine's [`AgentStartHost`] (a few file checks), at each start.
pub type AgentStartHostSource = Arc<dyn Fn() -> AgentStartHost + Send + Sync>;

/// The starter and the tabs being started.
#[derive(Default)]
pub(crate) struct AgentSessionStarts {
    starter: Mutex<Option<AcpmuxStarter>>,
    host: Mutex<Option<AgentStartHostSource>>,
    endpoint_harnesses: std::sync::OnceLock<Vec<&'static str>>,
    /// One acpmux start at a time; the others connect after it.
    start_lock: Mutex<()>,
    starting: Mutex<HashSet<SurfaceId>>,
    /// Pre-spawn home pull; None: machine socket.
    agent_home: Mutex<Option<AgentHomePuller>>,
}

/// Endpoint harnesses, capability advertised once on PATH; must pass
/// `validate_session_capabilities` (`put-session`).
pub(crate) const ENDPOINT_HARNESS_CAPABILITIES: [(&str, &str); 2] = [
    ("gemini", "agent-session-start-endpoint-harness:gemini"),
    ("grok", "agent-session-start-endpoint-harness:grok"),
];

fn installed_endpoint_harnesses() -> Vec<&'static str> {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::var_os("PATH").unwrap_or_default();
    ENDPOINT_HARNESS_CAPABILITIES
        .into_iter()
        .filter_map(|(harness, capability)| {
            std::env::split_paths(&path)
                .any(|dir| {
                    std::fs::metadata(dir.join(harness)).is_ok_and(|metadata| {
                        metadata.is_file() && metadata.permissions().mode() & 0o111 != 0
                    })
                })
                .then_some(capability)
        })
        .collect()
}

impl AgentSessionStarts {
    pub(crate) fn set_starter(&self, starter: Option<AcpmuxStarter>) {
        *self.starter.lock().unwrap_or_else(|e| e.into_inner()) = starter;
    }

    #[cfg(test)]
    pub(crate) fn set_agent_home(&self, pull: AgentHomePuller) {
        *self.agent_home.lock().unwrap_or_else(|e| e.into_inner()) = Some(pull);
    }

    /// Only the caller's own solo Cloud VM; others carry no one person's home.
    pub(super) fn pulls_agent_home(&self, caller_owns_vm: bool) -> bool {
        self.owner_cloud(caller_owns_vm)
    }

    fn agent_home_puller(&self) -> AgentHomePuller {
        self.agent_home
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .unwrap_or_else(super::agent_session_home_pull::socket_puller)
    }

    pub(crate) fn set_host(&self, host: AgentStartHostSource) {
        if matches!(host(), AgentStartHost::OwnerCloud | AgentStartHost::UnknownCloud) {
            self.endpoint_harnesses.get_or_init(installed_endpoint_harnesses);
        }
        *self.host.lock().unwrap_or_else(|e| e.into_inner()) = Some(host);
    }

    pub(super) fn endpoint_harnesses(&self) -> &[&'static str] {
        self.endpoint_harnesses.get().map_or(&[], Vec::as_slice)
    }

    /// The refusal on a disallowed or unset host, reread each call (a later bind or
    /// enroll counts). Cloud VMs need `caller_owns_vm` (`vm_kind` == `owner`), never
    /// their record; on a team VM only the creator gets it (#28788), else
    /// [`Refusal::TeamVmBlocked`] (Leo, 2026-10-31: "we can't simply block always").
    fn host_gate(&self, caller_owns_vm: bool) -> Result<(), Refusal> {
        let source = self.host.lock().unwrap_or_else(|e| e.into_inner()).clone();
        match source.map(|read| read()) {
            Some(AgentStartHost::Allowed) => Ok(()),
            Some(
                AgentStartHost::OwnerCloud | AgentStartHost::UnknownCloud | AgentStartHost::TeamVm,
            ) if caller_owns_vm => Ok(()),
            Some(AgentStartHost::TeamVm) => Err(Refusal::TeamVmBlocked),
            _ => Err(Refusal::HostUnverified),
        }
    }

    /// A Cloud VM with no team evidence and `vm_kind` exactly `owner`; never a
    /// Mac, SSH host or team VM. Read at each start.
    pub(super) fn owner_cloud(&self, caller_owns_vm: bool) -> bool {
        let source = self.host.lock().unwrap_or_else(|e| e.into_inner()).clone();
        caller_owns_vm
            && matches!(
                source.map(|read| read()),
                Some(AgentStartHost::OwnerCloud | AgentStartHost::UnknownCloud)
            )
    }

    fn is_team_vm(&self) -> bool {
        let source = self.host.lock().unwrap_or_else(|e| e.into_inner()).clone();
        matches!(source.map(|read| read()), Some(AgentStartHost::TeamVm))
    }

    /// Any Cloud VM, team VM included; read at each call.
    pub(super) fn on_cloud_vm(&self) -> bool {
        let source = self.host.lock().unwrap_or_else(|e| e.into_inner()).clone();
        matches!(
            source.map(|read| read()),
            Some(
                AgentStartHost::OwnerCloud | AgentStartHost::UnknownCloud | AgentStartHost::TeamVm
            )
        )
    }

    fn starter(&self) -> Option<AcpmuxStarter> {
        self.starter.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// None while starting or at cap; guard drop (panic too) frees it.
    fn reserve(mux: &Arc<Mux>, surface: SurfaceId) -> Option<StartSlot> {
        let starts = &mux.control_clients().agent_sessions.starts;
        let mut starting = starts.starting.lock().unwrap_or_else(|e| e.into_inner());
        (starting.len() < MAX_STARTS && starting.insert(surface))
            .then(|| StartSlot { mux: mux.clone(), surface })
    }
}

/// Per-phase ms, local clock (module docs); unreached: None.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct StartTimings {
    keyed_gate: Option<u64>,
    acpmux_connect: Option<u64>,
    /// The connect found nothing listening and started acpmux first.
    acpmux_started: bool,
    checks: Option<u64>,
    session_new: Option<u64>,
    settle: Option<u64>,
    bind: Option<u64>,
    total: Option<u64>,
    /// Agent home pull time (owner Cloud VM only).
    agent_home: Option<u64>,
    /// acpmux `startPool`: true warm, false pooled but none ready (paid boot),
    /// None if unsaid or never pooled.
    session_new_warm: Option<bool>,
    /// acpmux `startPoolWhy` for `unshaped`: first failed pool rule (`not_person`,
    /// `session_env`, ...).
    session_new_unshaped: Option<String>,
    /// Last phase ([`StartTimings::at`]), in `refused`'s `data.step`
    /// (2026-11-27T20:12Z: "acpmux refused the request").
    step: Option<&'static str>,
}

/// Parses `startPool`.
fn session_new_warm(created: &Value) -> Option<bool> {
    match created.pointer("/_meta/acpmux/startPool").and_then(Value::as_str)? {
        "warm" => Some(true),
        "cold" => Some(false),
        _ => None,
    }
}

/// `startPoolWhy` rule names, comma-joined; `unknown` from an older acpmux.
fn session_new_unshaped(created: &Value) -> Option<String> {
    let pool = created.pointer("/_meta/acpmux")?;
    if pool.get("startPool").and_then(Value::as_str)? != "unshaped" {
        return None;
    }
    let why = pool.get("startPoolWhy").and_then(Value::as_str).filter(|w| {
        (1..=200).contains(&w.len())
            && w.bytes().all(|b| b.is_ascii_lowercase() || b == b'_' || b == b',')
    });
    Some(why.unwrap_or("unknown").to_owned())
}

/// Milliseconds since `since`, saturating.
fn ms_since(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
}

impl StartTimings {
    /// The start entered phase `step`.
    fn at(&mut self, step: &'static str) {
        self.step = Some(step);
    }

    /// Adds `step` to a refusal's `data` (never over one) for causeless ends: bare
    /// `refused`, `unavailable` (link closed or not back in [`RECONNECT_WAIT`]), `timeout`.
    /// The last two also get `reason` `acpmux_closed.STEP`/`acpmux_timeout.STEP`, which the
    /// app prints (the 2026-11-28T11:45Z chat row named no phase).
    fn refusal_data(&self, refusal: Refusal, data: Option<Value>) -> Option<Value> {
        let Some(step) = self.step else { return data };
        let lost = match refusal {
            Refusal::Refused => None,
            Refusal::Unavailable => Some("acpmux_closed"),
            Refusal::Timeout => Some("acpmux_timeout"),
            _ => return data,
        };
        let mut data = match data {
            Some(Value::Object(map)) => map,
            Some(other) => return Some(other),
            None => serde_json::Map::new(),
        };
        data.entry("step").or_insert_with(|| json!(step));
        if let Some(lost) = lost {
            data.entry("reason").or_insert_with(|| json!(format!("{lost}.{step}")));
        }
        Some(Value::Object(data))
    }

    /// The answer's `timings_ms`: each phase reached, and `acpmux_started`.
    pub(crate) fn wire(&self) -> Value {
        let mut out = serde_json::Map::new();
        for (name, value) in [
            ("keyed_gate", self.keyed_gate),
            ("acpmux_connect", self.acpmux_connect),
            ("checks", self.checks),
            ("session_new", self.session_new),
            ("settle", self.settle),
            ("bind", self.bind),
            ("total", self.total),
            ("agent_home", self.agent_home),
        ] {
            if let Some(value) = value {
                out.insert(name.to_owned(), json!(value));
            }
        }
        out.insert("acpmux_started".to_owned(), json!(self.acpmux_started));
        if let Some(warm) = self.session_new_warm {
            out.insert("session_new_warm".to_owned(), json!(warm));
        }
        if let Some(why) = &self.session_new_unshaped {
            out.insert("session_new_unshaped".to_owned(), json!(why));
        }
        Value::Object(out)
    }
}

/// A taken start slot.
struct StartSlot {
    mux: Arc<Mux>,
    surface: SurfaceId,
}

impl Drop for StartSlot {
    fn drop(&mut self) {
        let starts = &self.mux.control_clients().agent_sessions.starts;
        starts.starting.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.surface);
    }
}

#[derive(Deserialize)]
pub(super) struct StartParams {
    surface: SurfaceId,
    #[serde(default)]
    harness: Option<String>,
    #[serde(default)]
    model: Option<String>,
    /// Mode pick (module docs); owner Cloud VM only.
    #[serde(default)]
    mode: Option<String>,
    /// Folder; missing only on owner Cloud VM (creates `~/chats/<id>`).
    #[serde(default)]
    cwd: Option<String>,
    /// Home chosen (`agent-session-trust`).
    #[serde(default)]
    home_confirmed: bool,
    /// cx-0w0jj: needs acpmux's key for `person_instance`, else
    /// `needs_keyed_start` says if a keyed restart is lossless.
    #[serde(default)]
    require_person_key: bool,
    /// The acpmux run (`personInstance`) the caller holds a key for.
    #[serde(default)]
    person_instance: Option<String>,
    /// Caller's `vmKind`; only `owner` runs on a Cloud VM (`null` refuses).
    /// Outer `None`: absent field (older caller).
    #[serde(default, deserialize_with = "crate::server::command_args::present_nullable")]
    vm_kind: Option<Option<String>>,
    /// `agents.defaultPermissionMode`; owner Cloud VM only ([`start_policy`]).
    #[serde(default)]
    permission_mode: Option<String>,
    /// See [`AGENT_SESSION_START_CREDENTIALS_CAPABILITY`].
    #[serde(default)]
    credentials: Option<StartCredentials>,
    #[serde(default)]
    claude_machine_login: bool,
    #[serde(default)]
    claude_team_route: bool,
}

impl StartParams {
    #[cfg(test)]
    fn valid(&self) -> bool {
        self.invalid_field().is_none()
    }

    /// First bad param's name (`data.field`).
    pub(super) fn invalid_field(&self) -> Option<&'static str> {
        let harness_ok = self.harness.as_deref().is_none_or(|harness| {
            (1..=64).contains(&harness.len())
                && harness.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        });
        let cwd_ok = self.cwd.as_deref().is_none_or(|cwd| {
            (1..=MAX_CWD_BYTES).contains(&cwd.len())
                && cwd.starts_with('/')
                && !cwd.chars().any(char::is_control)
        });
        let instance_ok = self.person_instance.as_deref().is_none_or(|instance| {
            (1..=128).contains(&instance.len())
                && instance.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.:-".contains(&b))
        });
        let model_ok = self.model.as_deref().is_none_or(|model| {
            let id =
                match self.credentials.as_ref().and_then(|credential| credential.endpoint.as_ref())
                {
                    Some(endpoint) if matches!(endpoint.kind, EndpointKind::OpenAi) => {
                        model.strip_prefix("byo/").unwrap_or(model)
                    }
                    _ => model,
                };
            (1..=200).contains(&id.len())
                && !model.starts_with('-')
                && !model.chars().any(|c| c.is_whitespace() || c.is_control())
                && !model.contains(['{', '}', '$', '"', '\\', '\''])
        });
        let permission_mode_ok =
            self.permission_mode.as_deref().is_none_or(|mode| PERMISSION_MODES.contains(&mode));
        let mode_ok = permission_mode_ok
            && self.mode.as_deref().is_none_or(|mode| {
                (1..=64).contains(&mode.len())
                    && mode.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            });
        let credentials_ok = self.credentials.as_ref().is_none_or(StartCredentials::valid);
        [
            ("harness", harness_ok),
            ("cwd", cwd_ok),
            ("person_instance", instance_ok),
            ("model", model_ok),
            ("permission_mode", permission_mode_ok),
            ("mode", mode_ok),
            ("credentials", credentials_ok),
        ]
        .into_iter()
        .find_map(|(field, ok)| (!ok).then_some(field))
    }
}

/// This store's host value in an agent tab record.
pub(crate) fn store_host(mux: &Mux) -> String {
    format!("registry:{}", mux.registry_identity().0)
}

/// Parent checked trust and the acpmux socket.
pub(super) fn start(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    socket: PathBuf,
    mut params: StartParams,
    writer: &MessageWriter,
) -> bool {
    if let Some(field) = params.invalid_field() {
        return super::bad_field::refuse_field(writer, id, Some(field));
    }
    let chooses_credential = params.credentials.is_some() || params.claude_machine_login;
    if chooses_credential && mux.control_clients().agent_sessions.starts.is_team_vm() {
        return refuse(writer, id, Refusal::PersonalConnectionOnTeamVm);
    }
    if let Err(refusal) = mux.agent_host_gate(client, vm_word(&params.vm_kind)) {
        return refuse(writer, id, refusal);
    }
    if let Err(refusal) = startable(mux, params.surface) {
        return refuse(writer, id, refusal);
    }
    // A credential only from the owner's own app on the owner's own Cloud VM.
    if chooses_credential && !credentials_admitted(mux, client, &params.vm_kind) {
        return refuse(writer, id, Refusal::OwnerOnly);
    }
    // Team route: no personal credential; creator may use it on shared VMs.
    if params.claude_team_route
        && (!mux.control_clients().agent_sessions.starts.on_cloud_vm()
            || vm_word(&params.vm_kind) != Some("owner")
            || mux
                .control_clients()
                .supports_capability(client, super::CLOUD_MOBILE_CHAT_CAPABILITY))
    {
        return refuse(writer, id, Refusal::OwnerOnly);
    }
    // Owner Cloud VM: no folder gets a fresh per-chat one.
    let own = super::agent_session_trust::callers_own_cloud_vm(mux, &params.vm_kind);
    if let Some(work) = super::agent_session_trust::owner_cloud_cwd(
        own,
        params.cwd.as_deref(),
        params.home_confirmed,
        params.surface,
    ) {
        params.cwd = Some(work);
    }
    // Pre-capability Cloud callers send no owner word: keep their work folder.
    if params.cwd.is_none() && mux.control_clients().agent_sessions.starts.on_cloud_vm() {
        params.cwd = super::agent_session_folders::own_work_folder(true)
            .map(|path| path.to_string_lossy().into_owned());
    }
    if params.cwd.is_none() {
        return super::bad_field::refuse_field(writer, id, Some("cwd"));
    }
    // Never `/`, above home, or home unless chosen (cx-1bhjj).
    let Some(cwd) = params.cwd.as_deref() else {
        return super::bad_field::refuse_field(writer, id, Some("cwd"));
    };
    if let Err(refusal) = super::agent_session_trust::home_rule(cwd, params.home_confirmed) {
        return refuse(writer, id, refusal);
    }
    // Phone floor (`cloud-mobile-chat-v1`), read pre-worker so leaving can't lift it.
    let phone =
        mux.control_clients().supports_capability(client, super::CLOUD_MOBILE_CHAT_CAPABILITY);
    let Some(slot) = AgentSessionStarts::reserve(mux, params.surface) else {
        return refuse(writer, id, Refusal::Limit);
    };
    let surface = params.surface;
    let worker_mux = mux.clone();
    let worker_writer = writer.clone();
    let worker_id = id.clone();
    let spawned = std::thread::Builder::new()
        .name("mux-agent-start".into())
        .stack_size(THREAD_STACK_BYTES)
        .spawn(move || {
            let began = Instant::now();
            let mut timings = StartTimings::default();
            let gated = keyed_gate(&socket, &params);
            timings.keyed_gate = Some(ms_since(began));
            let result = match gated {
                Ok(()) => run(&worker_mux, client, socket, params, phone, &mut timings),
                Err(refused) => Err(refused),
            };
            drop(slot);
            timings.total = Some(ms_since(began));
            match result {
                Ok(mut data) => {
                    data.insert("timings_ms", timings.wire());
                    // Tab closes on reply (phone_carrier.rs).
                    worker_mux.control_clients().remember_started_tab(client, surface);
                    ok(&worker_writer, worker_id, data)
                }
                Err((refusal, data)) => match timings.refusal_data(refusal, data) {
                    None => refuse(&worker_writer, worker_id, refusal),
                    Some(data) => super::refuse_with_data(&worker_writer, worker_id, refusal, data),
                },
            };
        });
    // A failed spawn drops the closure and with it the slot.
    if spawned.is_err() {
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// `_meta.acpmux.tags` for a person's start on any Cloud VM or a phone:
/// `interactive`, kept until first spawn (acpmux `asked_tag`). Else None
/// (the app proves the person on a Mac).
pub(super) fn person_priority_tags(cloud: bool, phone: bool) -> Option<Value> {
    (cloud || phone).then(|| json!({"priority": "interactive"}))
}

/// cx-0w0jj: needs a person key for `person_instance`, else `needs_keyed_start`
/// with [`keyed_restart_reason`] (no run id or key). Never starts acpmux.
fn keyed_gate(
    socket: &std::path::Path,
    params: &StartParams,
) -> Result<(), (Refusal, Option<Value>)> {
    if !params.require_person_key {
        return Ok(());
    }
    // Only no listener means not running; other errors are unknown: unsafe.
    let unknown = || (Refusal::NeedsKeyedStart, Some(keyed_restart_reason(Some(&json!({})))));
    let status = match AcpmuxLink::connect(socket, |_| {}) {
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
            ) =>
        {
            None
        }
        Err(_) => return Err(unknown()),
        Ok(link) => {
            let status = link.call("_acpmux/status", json!({}), CALL_TIMEOUT);
            link.close();
            Some(status.map_err(|_| unknown())?)
        }
    };
    keyed_by(status.as_ref(), params)
}

/// [`keyed_gate`] on `link`: a restart since ([`ready_catalog`]) may bring a
/// run the caller has no key for.
fn still_keyed(link: &AcpmuxLink, params: &StartParams) -> Result<(), (Refusal, Option<Value>)> {
    if !params.require_person_key {
        return Ok(());
    }
    let status = link
        .call("_acpmux/status", json!({}), CALL_TIMEOUT)
        .map_err(|_| (Refusal::NeedsKeyedStart, Some(keyed_restart_reason(Some(&json!({}))))))?;
    keyed_by(Some(&status), params)
}

/// `needs_keyed_start` unless `status` (None: not running) has the key.
fn keyed_by(status: Option<&Value>, params: &StartParams) -> Result<(), (Refusal, Option<Value>)> {
    let keyed = status.is_some_and(|status| {
        status.get("personKey").and_then(Value::as_bool) == Some(true)
            && params.person_instance.is_some()
            && status.get("personInstance").and_then(Value::as_str)
                == params.person_instance.as_deref()
    });
    if keyed {
        return Ok(());
    }
    Err((Refusal::NeedsKeyedStart, Some(keyed_restart_reason(status))))
}

/// The ONE safe-keyed-restart rule: ready, keeps agent hosts, no live agent
/// or proxied peer. Unknown is unsafe.
pub(crate) fn keyed_restart_reason(status: Option<&Value>) -> Value {
    let count = |key: &str| status.and_then(|status| status.get(key)).and_then(Value::as_u64);
    let flag = |key: &str| status.and_then(|status| status.get(key)).and_then(Value::as_bool);
    let (live_agents, remote_sessions) = match status {
        None => (Some(0), Some(0)),
        Some(_) => (count("liveAgents"), count("remoteSessions")),
    };
    let safe_to_restart = status.is_none()
        || (flag("ready") == Some(true)
            && flag("agentHosts") == Some(true)
            && live_agents == Some(0)
            && remote_sessions == Some(0));
    json!({
        "reason": "needs_keyed_start",
        "safe_to_restart": safe_to_restart,
        "live_agents": live_agents,
        "remote_sessions": remote_sessions,
    })
}

/// Ok when `surface` is an unbound agent tab whose record names this store.
pub(super) fn startable(mux: &Mux, surface: SurfaceId) -> Result<(), Refusal> {
    let runtime = mux.surface(surface).ok_or(Refusal::UnknownTab)?;
    match mux.conversation_tab_of(&runtime) {
        Some(ConversationTabRecord::AgentSession { host, session, .. })
            if host == store_host(mux) =>
        {
            if session.is_some() {
                Err(Refusal::Bound)
            } else {
                Ok(())
            }
        }
        _ => Err(Refusal::UnknownTab),
    }
}

fn run(
    mux: &Arc<Mux>,
    client: u64,
    socket: PathBuf,
    params: StartParams,
    phone: bool,
    timings: &mut StartTimings,
) -> Result<Value, (Refusal, Option<Value>)> {
    let began = Instant::now();
    // Agent home lands before spawn (agent_session_home_pull.rs).
    let starts = &mux.control_clients().agent_sessions.starts;
    let home = starts
        .pulls_agent_home(super::agent_session_trust::callers_own_cloud_vm(mux, &params.vm_kind))
        .then(|| HomePull::begin(starts.agent_home_puller()))
        .flatten();
    timings.at("acpmux_connect");
    let (link, started) = connect_noting(mux, &socket).map_err(|r| (r, None))?;
    (timings.acpmux_connect, timings.acpmux_started) = (Some(ms_since(began)), started);
    let checks = Instant::now();
    let until = checks + START_PATIENCE.ceiling;
    let cwd = params.cwd.as_deref().ok_or((Refusal::BadRequest, None))?;
    timings.at("catalog");
    let (mut link, catalog) = ready_catalog(&socket, link, cwd, params.harness.as_deref(), until)
        .map_err(|r| (r, None))?;
    timings.at("keyed");
    let mut pulled = None;
    let result = still_keyed(&link, &params).and_then(|()| {
        then_spawn(home, &mut pulled, || {
            let link = &mut link;
            start_and_bind(
                mux, client, &socket, link, &catalog, &params, phone, checks, until, timings,
            )
            .map_err(|StartRefused(refusal, data)| (refusal, data))
        })
    });
    link.close();
    let Some(pulled) = pulled else { return result };
    timings.agent_home = Some(pulled.ms);
    result.map(|mut data| {
        data.insert("agent_home", pulled.note);
        data
    })
}

/// acpmux's catalog for `cwd` by `until` ([`START_PATIENCE`]: held till `catalog_ready`).
/// A gone or unlistening acpmux is restarting (keyed restart 0.3 s before, cmuxterm-hq
/// run 42837396397): reconnect, ask again; never rerun the starter (it would race).
/// Read-only, so safe twice.
fn ready_catalog(
    socket: &std::path::Path,
    mut link: Arc<AcpmuxLink>,
    cwd: &str,
    harness: Option<&str>,
    until: Instant,
) -> Result<(Arc<AcpmuxLink>, Value), Refusal> {
    // `forStart`: acpmux resolves harness as `session/new` (`hub/rediscover.rs`),
    // so a PATH miss isn't `harness_missing`.
    let params = json!({"cwd": cwd, "forStart": true, "harness": harness});
    let catalog = ask_again(socket, &mut link, until, "_acpmux/harnesses", params)?;
    Ok((link, catalog))
}

/// A read-only start call, asked again on a new link if acpmux restarted under it
/// (self-update, handoff, crash); refusing on that close wrongly said "no acpmux"
/// (cmux run 46175571694, 16.7 s in). Down past [`RECONNECT_WAIT`] is gone.
fn ask_again(
    socket: &std::path::Path,
    link: &mut Arc<AcpmuxLink>,
    until: Instant,
    method: &str,
    params: Value,
) -> Result<Value, Refusal> {
    loop {
        match ask(link, until, method, params.clone()) {
            Ok(answer) => return Ok(answer),
            Err(error) if gone_under(&error) && Instant::now() < until => link.close(),
            Err(error) => {
                link.close();
                return Err(Refusal::of(error));
            }
        }
        *link = reconnect(socket, until).ok_or(Refusal::Unavailable)?;
    }
}

/// acpmux restarting: closed the link, or answered `daemon.restarting`
/// (`shutdown_drain.rs`; cmux run 46167191461 refused on it).
fn gone_under(error: &LinkError) -> bool {
    match error {
        LinkError::Closed => true,
        LinkError::Rpc(_, data) => {
            data.get("errorKind").and_then(Value::as_str) == Some("daemon.restarting")
                && data.get("retryable").and_then(Value::as_bool) == Some(true)
        }
        _ => false,
    }
}

/// Reconnect to a restarting acpmux by [`RECONNECT_WAIT`] or `until`; never
/// reruns the starter (it would race the restart's).
fn reconnect(socket: &std::path::Path, until: Instant) -> Option<Arc<AcpmuxLink>> {
    let back_by = until.min(Instant::now() + RECONNECT_WAIT);
    loop {
        std::thread::sleep(RECONNECT_PAUSE);
        match AcpmuxLink::connect(socket, |_| {}) {
            Ok(link) => return Some(link),
            Err(_) if Instant::now() < back_by => {}
            Err(_) => return None,
        }
    }
}

/// `session/new` resends after a close.
const CREATE_RESENDS: usize = 3;

/// acpmux keeps create keys (`createKey` feature, `hub/create_key.rs`), probed
/// on its own link; anything else is no.
fn keeps_create_keys(socket: &std::path::Path) -> bool {
    let Ok(probe) = AcpmuxLink::connect(socket, |_| {}) else { return false };
    let hello = json!({"protocolVersion": 1,
        "clientInfo": {"name": "cmux-agent-session", "version": "1"}, "clientCapabilities": {}});
    let reply = probe.call("initialize", hello, CALL_TIMEOUT);
    probe.close();
    reply.ok().is_some_and(|reply| {
        reply
            .pointer("/_meta/acpmux/features")
            .and_then(Value::as_array)
            .is_some_and(|features| features.iter().any(|f| f.as_str() == Some(CREATE_KEY)))
    })
}
const CREATE_KEY: &str = "createKey";

/// `session/new`, resent with its create key after a close so it runs once
/// (`hub/create_key.rs`). Keyless, a close refuses: a resend could make two agents.
fn create_session(
    socket: &std::path::Path,
    link: &mut Arc<AcpmuxLink>,
    mut new: Value,
    until: Instant,
) -> Result<Value, LinkError> {
    let key = keeps_create_keys(socket).then(|| uuid::Uuid::new_v4().to_string());
    if let (Some(key), Some(meta)) = (&key, new.pointer_mut("/_meta/acpmux")) {
        meta.insert(CREATE_KEY, json!(key));
    }
    let mut resends = 0;
    loop {
        // A late session has no tab, so it ends on its answer.
        let sent = link.call_while_alive_or_late(
            "session/new",
            new.clone(),
            START_PATIENCE,
            until,
            LATE_SESSION_GRACE,
            |link, late| {
                if let Some(session) = late.get("sessionId").and_then(Value::as_str) {
                    let kill = json!({"sessionId": session, "purge": true});
                    let _ = link.call("_acpmux/kill", kill, CALL_TIMEOUT);
                }
            },
        );
        match sent {
            Err(error)
                if gone_under(&error)
                    && key.is_some()
                    && resends < CREATE_RESENDS
                    && Instant::now() < until =>
            {
                link.close();
                *link = reconnect(socket, until).ok_or(LinkError::Closed)?;
                // The acpmux it came back as keeps keys too, or the resend could make a second.
                if !keeps_create_keys(socket) {
                    return Err(LinkError::Closed);
                }
                resends += 1;
            }
            other => return other,
        }
    }
}

/// Starts acpmux once if needed (`agent_update.rs`).
pub(in crate::server) fn connect(
    mux: &Mux,
    socket: &std::path::Path,
) -> Result<Arc<AcpmuxLink>, Refusal> {
    connect_noting(mux, socket).map(|(link, _)| link)
}

/// [`connect`], and whether this call ran the starter (nothing listened).
fn connect_noting(mux: &Mux, socket: &std::path::Path) -> Result<(Arc<AcpmuxLink>, bool), Refusal> {
    let open = || AcpmuxLink::connect(socket, |_| {});
    if let Ok(link) = open() {
        return Ok((link, false));
    }
    let starts = &mux.control_clients().agent_sessions.starts;
    let starter = starts.starter().ok_or(Refusal::AcpmuxUnavailable)?;
    let _one_start = starts.start_lock.lock().unwrap_or_else(|e| e.into_inner());
    // Another start may have brought acpmux up while this one waited.
    if let Ok(link) = open() {
        return Ok((link, false));
    }
    starter().map_err(|_| Refusal::AcpmuxUnavailable)?;
    open().map(|link| (link, true)).map_err(|_| Refusal::AcpmuxUnavailable)
}

/// `restart` (`agent_update.rs` handoff) under the start lock, then connect;
/// a failed one still connects once and logs.
pub(in crate::server) fn restart_with(
    mux: &Mux,
    socket: &std::path::Path,
    restart: impl FnOnce() -> Result<(), String>,
) -> Option<Arc<AcpmuxLink>> {
    let starts = &mux.control_clients().agent_sessions.starts;
    let _one_start = starts.start_lock.lock().unwrap_or_else(|e| e.into_inner());
    if let Err(error) = restart() {
        eprintln!("cmux-tui: acpmux handoff for an agent update failed: {error}");
    }
    AcpmuxLink::connect(socket, |_| {}).ok()
}

/// A start's refusal with its typed facts for `data`, when it has any.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct StartRefused(Refusal, Option<Value>);

/// Route reasons (`routes::RouteError::reason`).
const ROUTE_REASONS: [&str; 3] = ["route.unavailable", "route.not_found", "route.invalid"];

/// `data.reason` if a short code (`._-` alnum, ≤64): all a refusal passes on.
fn acpmux_reason(data: &Value) -> Option<String> {
    data.get("reason")
        .and_then(Value::as_str)
        .filter(|code| {
            (1..=64).contains(&code.len())
                && code.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
        .map(str::to_owned)
}

impl From<Refusal> for StartRefused {
    fn from(refusal: Refusal) -> Self {
        Self(refusal, None)
    }
}

impl StartRefused {
    /// `agent.sign_in_required` is `sign_in_required` with harness and kind (hq#11225),
    /// never agent text; else [`Refusal::of`].
    pub(super) fn of_session_new(error: LinkError) -> Self {
        if let LinkError::Rpc(_, data) = &error
            && data.get("reason").and_then(Value::as_str) == Some("agent.sign_in_required")
        {
            // Profile's last part as brand mark.
            let harness = data
                .pointer("/details/harness")
                .and_then(Value::as_str)
                .and_then(|harness| harness.rsplit('/').next())
                .filter(|harness| validate_harness(harness).is_ok());
            let kind = data
                .get("errorKind")
                .and_then(Value::as_str)
                .filter(|kind| matches!(*kind, "auth.signed_out" | "auth.expired"));
            let mut facts = json!({"reason": "agent.sign_in_required"});
            if let Some(harness) = harness {
                facts.insert("harness", json!(harness));
            }
            if let Some(kind) = kind {
                facts.insert("errorKind", json!(kind));
            }
            return Self(Refusal::SignInRequired, Some(facts));
        }
        if let LinkError::Rpc(_, data) = &error
            && data.get("reason").and_then(Value::as_str) == Some("credentials.key_refused")
            && let Some(provider) = data.get("provider").and_then(Value::as_str).filter(|name| {
                matches!(
                    *name,
                    "Anthropic" | "OpenAI" | "Gemini" | "Vertex AI" | "xAI" | "OpenAI-compatible"
                )
            })
        {
            return Self(
                Refusal::ConnectionKeyRefused,
                Some(json!({"reason": "credentials.key_refused", "provider": provider})),
            );
        }
        // Unservable profile route (`route.*`, `apply_route`), e.g. the router harness on
        // Cloud; reason only (hq#11225).
        if let LinkError::Rpc(_, data) = &error
            && let Some(reason) = data
                .get("reason")
                .and_then(Value::as_str)
                .filter(|reason| ROUTE_REASONS.contains(reason))
        {
            let mut facts = json!({"reason": reason});
            // Refusing route gate: a code only.
            if let Some(gate) = data.get("gate").and_then(Value::as_str).filter(|gate| {
                gate.len() <= 64
                    && gate.bytes().all(|b| b.is_ascii_lowercase() || b == b'.' || b == b'_')
            }) {
                facts.insert("gate", json!(gate));
            }
            return Self(Refusal::RouteUnavailable, Some(facts));
        }
        // `policy_unenforceable` (remote `ask`, agent can't hold it) is `not_asking`
        // with harness.
        if let LinkError::Rpc(_, data) = &error
            && data.get("reason").and_then(Value::as_str) == Some("policy_unenforceable")
        {
            let mut facts = json!({"reason": "policy_unenforceable"});
            if let Some(harness) = data
                .get("harness")
                .and_then(Value::as_str)
                .filter(|harness| validate_harness(harness).is_ok())
            {
                facts.insert("harness", json!(harness));
            }
            return Self(Refusal::NotAsking, Some(facts));
        }
        // Else keep `data.reason`, no text (bare refusal: cmuxterm-hq run 43973035740).
        let reason = match &error {
            LinkError::Rpc(_, data) => acpmux_reason(data),
            _ => None,
        };
        Self(Refusal::of(error), reason.map(|reason| json!({"reason": reason})))
    }

    /// Names the valid `harness` in a route refusal, whose error omits it.
    pub(super) fn naming(mut self, harness: Option<&str>) -> Self {
        if let (Refusal::RouteUnavailable, Some(facts), Some(harness)) =
            (self.0, self.1.as_mut(), harness.filter(|h| validate_harness(h).is_ok()))
            && facts.get("harness").is_none()
        {
            facts.insert("harness", json!(harness));
        }
        self
    }
}

/// `phone`: `cloud-mobile-chat-v1`, read pre-worker. `catalog`: [`ready_catalog`].
/// `checks`: checks' start incl. wait. `until`: one ceiling.
#[allow(clippy::too_many_arguments)]
fn start_and_bind(
    mux: &Arc<Mux>,
    client: u64,
    socket: &std::path::Path,
    link: &mut Arc<AcpmuxLink>,
    catalog: &Value,
    params: &StartParams,
    phone: bool,
    checks: Instant,
    until: Instant,
    timings: &mut StartTimings,
) -> Result<Value, StartRefused> {
    let cwd = params.cwd.as_deref().ok_or(Refusal::BadRequest)?;
    let owner_cloud = mux
        .control_clients()
        .agent_sessions
        .starts
        .owner_cloud(vm_word(&params.vm_kind) == Some("owner"));
    // Phone floor even on owner VM: acpmux holds mobile prompts, a floor family and mode.
    timings.at("web_modes");
    let table = ask_again(socket, link, until, "_acpmux/web_modes", json!({}))?;
    if phone && table.get("cloudMobileStrictFloor").and_then(Value::as_u64) != Some(1) {
        return Err(Refusal::NotAsking.into());
    }
    // Family from the catalog pre-spawn; refused ones start only on owner VM.
    timings.at("family");
    let family = start_family(catalog, params.harness.as_deref())?;
    if (params.claude_machine_login || params.claude_team_route)
        && (family != "claude"
            || params.credentials.is_some()
            || (params.claude_machine_login && params.claude_team_route))
    {
        return Err(Refusal::BadRequest.into());
    }
    // A phone uses its floor: a Codex bridge holds `ask`, known only by
    // `cloudMobileAsks` (`settle_phone_mode`).
    if !owner_cloud && !phone && refused_family(&table, &family) {
        return Err(Refusal::NotAsking.into());
    }
    if phone && phone_modes(&family).is_empty() {
        return Err(Refusal::NotAsking.into());
    }
    // Trust first (agents run folder hooks); our socket skips acpmux's gate, so
    // the person answers (`agent-session-trust`).
    timings.at("trust");
    let trust = ask_again(socket, link, until, "acp.trust.get", json!({"cwd": cwd}))?;
    // The caller's own Cloud VM's work folder reads trusted (no question).
    let trust = super::agent_session_trust::owner_cloud_trust(
        super::agent_session_trust::callers_own_cloud_vm(mux, &params.vm_kind),
        trust,
    );
    if !folder_trusted(&trust, params.harness.as_deref()) {
        return Err(Refusal::UntrustedFolder.into());
    }
    // Pick only on owner VM, never phone; else `permission_mode` ([`start_policy`]).
    let permission_mode = params.permission_mode.as_deref();
    let picked = params.mode.as_deref().filter(|_| owner_cloud && !phone);
    let mut meta = match picked {
        Some(mode) if !mode_asks(&table, &family, mode) => json!({"mode": mode}),
        Some(mode) => json!({"policy": "ask", "mode": mode}),
        None => match start_policy(owner_cloud, phone, permission_mode) {
            Some(policy) => json!({"policy": policy}),
            None => json!({}),
        },
    };
    if let Some(harness) = &params.harness {
        meta.insert("harness", json!(harness));
    }
    if let Some(model) = &params.model {
        meta.insert("model", json!(model));
    }
    // From `start`; acpmux keeps it in memory.
    if let Some(credentials) = &params.credentials {
        meta.insert("credentials", credentials.wire());
    }
    if params.claude_machine_login {
        meta.insert("claudeMachineLogin", json!(true));
    }
    if params.claude_team_route {
        meta.insert("claudeTeamRoute", json!(true));
    }
    // Start in Auto when the settle would move there ([`cloud_default_mode`]); acpmux grants
    // it (`start_gate.rs` `names_start_level`, `plain_own_start_is`), skipping a 5 s pre-bind
    // `session/set_mode` (cmux#66059).
    let named_auto = owner_cloud && !phone && picked.is_none();
    if let Some(mode) = cloud_default_mode(picked, permission_mode, &family).filter(|_| named_auto)
    {
        meta.insert("mode", json!(mode));
    }
    // Person Cloud chats run `interactive`: the unix socket proves no person, so
    // untagged chats ran `background` and got 429s (2026-11-28).
    let cloud = mux.control_clients().agent_sessions.starts.on_cloud_vm();
    if let Some(tags) = person_priority_tags(cloud, phone) {
        meta.insert("tags", tags);
    }
    // Workspace from the mux, not the client: sets the display.
    if let Some(workspace) = mux.surface_workspace_key(params.surface) {
        meta.insert("workspaceId", json!(workspace));
    }
    // Canonical cwd: a symlink swap can't move the agent.
    let cwd = trust.get("cwd").and_then(Value::as_str).ok_or(Refusal::UntrustedFolder)?;
    let new = json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": meta}});
    timings.checks = Some(ms_since(checks));
    let spawn = Instant::now();
    timings.at("session_new");
    let created = match create_session(socket, link, new.clone(), until) {
        // Named Auto is a default: if refused, start again with no mode.
        Err(LinkError::Rpc(..)) if named_auto_mode(&new) && Instant::now() < until => {
            create_session(socket, link, without_named_mode(new), until)
        }
        sent => sent,
    }
    .map_err(|error| StartRefused::of_session_new(error).naming(params.harness.as_deref()));
    timings.session_new = Some(ms_since(spawn));
    let created = created?;
    timings.session_new_warm = session_new_warm(&created);
    timings.session_new_unshaped = session_new_unshaped(&created);
    let settle = Instant::now();
    timings.at("settle");
    let session = created
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|session| !session.is_empty())
        .ok_or(Refusal::Refused)?
        .to_string();
    let end = |refusal: Refusal| {
        let _ =
            link.call("_acpmux/kill", json!({"sessionId": session, "purge": true}), CALL_TIMEOUT);
        refusal
    };
    let family = if phone {
        settle_phone_mode(link, until, &session).map_err(end)?
    } else if owner_cloud {
        // The table names the family too.
        let standard = (picked.is_none() && permission_mode == Some("standard"))
            .then(|| settle_standard_mode(link, &session))
            .flatten();
        // Auto move overlaps the family read (`start_family`), done before bind; a
        // differing family moves after the read.
        let before = cloud_default_mode(picked, permission_mode, &family);
        // Started in it already (named at `session/new` above): nothing to move.
        let current = created.pointer("/modes/currentModeId").and_then(Value::as_str);
        let before = before.filter(|mode| current != Some(*mode));
        let early = before.and_then(|mode| begin_cloud_default_mode(link, &session, mode));
        let read = match standard {
            Some(family) => Ok(family),
            None => session_family(link, until, &session),
        };
        if let Some(pending) = early {
            let _ = pending.wait(CALL_TIMEOUT);
        }
        let family = read.map_err(end)?;
        let own = cloud_default_mode(picked, permission_mode, &family);
        if let Some(mode) = own.filter(|mode| before != Some(*mode) && current != Some(*mode)) {
            settle_cloud_default_mode(link, &session, mode);
        }
        family
    } else {
        settle_asking_mode(link, until, &session).map_err(end)?
    };
    // The trust answer for the family the session actually runs.
    if !folder_trusted(&trust, Some(&family)) {
        return Err(end(Refusal::UntrustedFolder).into());
    }
    // acpmux's `_meta.acpmux.harness` (last profile part), else family: brand mark (cx-w4bbw).
    let harness =
        [created.pointer("/_meta/acpmux/harness").and_then(Value::as_str), Some(family.as_str())]
            .into_iter()
            .flatten()
            .filter_map(|harness| harness.rsplit('/').next())
            .find(|harness| validate_harness(harness).is_ok());
    timings.settle = Some(ms_since(settle));
    let bind = Instant::now();
    timings.at("bind");
    // The tab may have closed, or another start bound it, meanwhile.
    let actor = super::super::origin_gate::connection_actor(mux, client);
    let _rebinding = mux.control_clients().agent_sessions.rebinding();
    let bound = mux
        .bind_conversation_tab_session_as(&actor, params.surface, &session, None, harness)
        .map_err(|_| end(startable(mux, params.surface).err().unwrap_or(Refusal::Refused)));
    timings.bind = Some(ms_since(bind));
    let (record, _) = bound?;
    Ok(json!({"surface": params.surface, "session": session, "conversation": record.wire()}))
}

/// The values `permission_mode` takes (acpmux `start_mode.rs` `DefaultMode`).
const PERMISSION_MODES: [&str; 3] = ["fullAccess", "standard", "ask"];

/// `ask` except on the caller's own Cloud VM (not for a phone). There (disposable,
/// has a terminal) `permission_mode` decides: `ask` keeps it; `fullAccess`/`standard`
/// give none, so acpmux's start level applies (`hub/start_mode.rs`) and later picks
/// need not ask (`hub/policy_mode.rs`). Absent (older app): `ask`.
fn start_policy(
    owner_cloud: bool,
    phone: bool,
    permission_mode: Option<&str>,
) -> Option<&'static str> {
    match (owner_cloud && !phone, permission_mode) {
        (true, Some("fullAccess" | "standard")) => None,
        _ => Some("ask"),
    }
}

/// `standard` on owner VM: a non-asking start moves to its family's asking default.
/// Soft. Returns the table's family, if any ([`session_family`]).
fn settle_standard_mode(link: &AcpmuxLink, session: &str) -> Option<String> {
    let table = link.call("_acpmux/web_modes", json!({"sessionId": session}), CALL_TIMEOUT).ok()?;
    let family = table.pointer("/session/family").and_then(Value::as_str).unwrap_or_default();
    let modes: Vec<&str> = table
        .pointer(&format!("/families/{}", family.replace('~', "~0").replace('/', "~1")))
        .and_then(Value::as_array)
        .map(|modes| modes.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let current = table.pointer("/session/mode").and_then(Value::as_str);
    if let (Some(current), Some(default)) = (current, modes.first())
        && !modes.contains(&current)
    {
        let params = json!({"sessionId": session, "modeId": default});
        let _ = link.call("session/set_mode", params, CALL_TIMEOUT);
    }
    (!family.is_empty()).then(|| family.to_owned())
}

/// acpmux `trust::session_level` is `trusted`: folder decision, else
/// claude/codex agent level, else folder level.
fn folder_trusted(trust: &Value, family: Option<&str>) -> bool {
    let level = |pointer: &str| trust.pointer(pointer).and_then(Value::as_str);
    let level = if trust.get("decided").and_then(Value::as_bool) == Some(true) {
        level("/level")
    } else {
        match family {
            Some(family @ ("claude" | "codex")) => level(&format!("/harnesses/{family}")),
            _ => level("/level"),
        }
    };
    level == Some("trusted")
}

/// `harness`'s (else default's) family in `_acpmux/harnesses`; None if
/// unknown (folder profile, unused by remote starts, or typo).
fn catalog_family(catalog: &Value, harness: Option<&str>) -> Option<String> {
    let head = match harness {
        Some(harness) => harness.to_owned(),
        None => catalog.get("defaultHarness").and_then(Value::as_str)?.to_owned(),
    };
    if catalog.get("families").and_then(Value::as_object).is_some_and(|f| f.contains_key(&head)) {
        return Some(head);
    }
    catalog
        .get("harnesses")
        .and_then(|harnesses| harnesses.get(&head))
        .and_then(|profile| profile.get("family"))
        .and_then(Value::as_str)
        .filter(|family| !family.is_empty())
        .map(str::to_owned)
}

/// [`catalog_family`] of a start. Not in the catalog = not installed:
/// `harness_missing` (valid ids only), not `not_asking` (hq#11225: Cloud
/// pi without `pi-acp`).
fn start_family(catalog: &Value, harness: Option<&str>) -> Result<String, StartRefused> {
    catalog_family(catalog, harness).ok_or_else(|| {
        let mut facts = json!({"reason": "agent.not_installed"});
        if let Some(harness) = harness.filter(|harness| validate_harness(harness).is_ok()) {
            facts.insert("harness", json!(harness));
        }
        StartRefused(Refusal::HarnessMissing, Some(facts))
    })
}

fn refused_family(table: &Value, family: &str) -> bool {
    table
        .get("refusedFamilies")
        .and_then(Value::as_array)
        .is_some_and(|refused| refused.iter().any(|name| name.as_str() == Some(family)))
}

/// `mode` asks first: `_acpmux/web_modes` lists it, or it is Codex `ask`/
/// `read-only` (omitted: `start_mode::NARROW_MODES`).
fn mode_asks(table: &Value, family: &str, mode: &str) -> bool {
    let listed = table
        .pointer(&format!("/families/{}", family.replace('~', "~0").replace('/', "~1")))
        .and_then(Value::as_array)
        .is_some_and(|modes| modes.iter().any(|listed| listed.as_str() == Some(mode)));
    listed || (family == "codex" && matches!(mode, "ask" | "read-only"))
}

/// acpmux's family for `session`, no mode rule (own Cloud VM).
fn session_family(link: &AcpmuxLink, until: Instant, session: &str) -> Result<String, Refusal> {
    let table = ask(link, until, "_acpmux/web_modes", json!({"sessionId": session}))
        .map_err(Refusal::of)?;
    table
        .pointer("/session/family")
        .and_then(Value::as_str)
        .filter(|family| !family.is_empty())
        .map(str::to_owned)
        .ok_or(Refusal::Refused)
}

/// Family allowed; mode asks (none does) or moves to asking default,
/// else refused. Returns family.
fn settle_asking_mode(link: &AcpmuxLink, until: Instant, session: &str) -> Result<String, Refusal> {
    let read = || {
        ask(link, until, "_acpmux/web_modes", json!({"sessionId": session})).map_err(Refusal::of)
    };
    let asks = |table: &Value| -> (bool, Option<String>) {
        let family = table.pointer("/session/family").and_then(Value::as_str).unwrap_or_default();
        let modes: Vec<&str> = table
            .pointer(&format!("/families/{}", family.replace('~', "~0").replace('/', "~1")))
            .and_then(Value::as_array)
            .map(|modes| modes.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default();
        let default = modes.first().map(|mode| mode.to_string());
        if family.is_empty() || refused_family(table, family) {
            return (false, None);
        }
        let asks = match table.pointer("/session/mode").and_then(Value::as_str) {
            None => true,
            Some(mode) => modes.contains(&mode),
        };
        (asks, default)
    };
    let table = read()?;
    let family =
        table.pointer("/session/family").and_then(Value::as_str).unwrap_or_default().to_string();
    match asks(&table) {
        (true, _) => Ok(family),
        (false, None) => Err(Refusal::NotAsking),
        (false, Some(default)) => {
            ask(link, until, "session/set_mode", json!({"sessionId": session, "modeId": default}))
                .map_err(|_| Refusal::NotAsking)?;
            if asks(&read()?).0 { Ok(family) } else { Err(Refusal::NotAsking) }
        }
    }
}

/// Phone chat modes by family, in try order (`Hub::cloud_mobile_mode_asks` decides).
fn phone_modes(family: &str) -> &'static [&'static str] {
    match family {
        "claude" => &["default", "plan"],
        "codex" => &["ask"],
        _ => &[],
    }
}

/// Keeps the mode if `cloudMobileAsks` (real profile) holds, else tries
/// [`phone_modes`]; else refused, caller ends it. Returns family.
fn settle_phone_mode(link: &AcpmuxLink, until: Instant, session: &str) -> Result<String, Refusal> {
    let read = || -> Result<(String, bool), Refusal> {
        let table = ask(link, until, "_acpmux/web_modes", json!({"sessionId": session}))
            .map_err(Refusal::of)?;
        let family =
            table.pointer("/session/family").and_then(Value::as_str).unwrap_or_default().to_owned();
        let asks = table.pointer("/session/cloudMobileAsks").and_then(Value::as_bool) == Some(true);
        Ok((family, asks))
    };
    let (family, asks) = read()?;
    if family.is_empty() {
        return Err(Refusal::NotAsking);
    }
    if asks {
        return Ok(family);
    }
    for mode in phone_modes(&family) {
        let set =
            ask(link, until, "session/set_mode", json!({"sessionId": session, "modeId": mode}));
        if set.is_ok() && read()? == (family.clone(), true) {
            return Ok(family);
        }
    }
    Err(Refusal::NotAsking)
}

/// Gate's `vm_kind`: absent is no word; `null` is a non-`owner` word.
pub(crate) fn vm_word(vm_kind: &Option<Option<String>>) -> Option<&str> {
    vm_kind.as_ref().map(|kind| kind.as_deref().unwrap_or_default())
}

impl Mux {
    /// Machine-kind gate (starts, `agent_transfer.rs` moves, folder trust), per
    /// call. Native token: signed role only. Else exact `owner`; any other word
    /// (unowned Cloud VM) is refused: a guest's root can erase Cloud signs.
    pub(crate) fn agent_host_gate(
        &self,
        client: u64,
        vm_kind: Option<&str>,
    ) -> Result<(), Refusal> {
        let signed = {
            let state = self.control_clients().state.lock().map_err(|_| Refusal::HostUnverified)?;
            state.clients.get(&client).ok_or(Refusal::HostUnverified)?.native_vm_kind
        };
        let vm_kind = match signed {
            Some(Some(cmux_link::token::VmKind::Team)) => return Err(Refusal::TeamVmBlocked),
            Some(None) => return Err(Refusal::HostUnverified),
            Some(Some(cmux_link::token::VmKind::Owner)) => {
                if vm_kind.is_some_and(|kind| kind != "owner") {
                    return Err(Refusal::HostUnverified);
                }
                Some("owner")
            }
            None => vm_kind,
        };
        self.control_clients().agent_sessions.starts.host_gate(vm_kind == Some("owner"))?;
        match vm_kind {
            Some(kind) if kind != "owner" => Err(Refusal::HostUnverified),
            _ => Ok(()),
        }
    }
}

#[cfg(test)]
#[path = "agent_session_start_tests.rs"]
mod tests;
