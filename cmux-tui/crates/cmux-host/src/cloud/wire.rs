//! The Cloud agent's file contracts and wire shapes (pure). They are the
//! ones the interim Bun agent (`images/cmux-vm/guest/vm-agent.ts`) used, so
//! the driver, the bake and the backend see no change.

use crate::json::JsonField;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

/// The driver writes the one-time bind token here (create, retry, restore).
pub const BIND_FILE: &str = "/var/lib/cmux/bind.json";
/// Written by a successful bind, before `bind.json` is removed (0600).
pub const BOUND_FILE: &str = "/var/lib/cmux/bound.json";
/// A bind POST whose answer was lost (a transport error, 429 or 5xx): the
/// token's digest and when (0600). A refusal of that same token later may be
/// the platform answering a replay of a bind it already committed.
pub const BIND_UNANSWERED_FILE: &str = "/var/lib/cmux/bind-unanswered.json";
/// This VM's kind for processes that cannot read /var/lib/cmux (0700 root):
/// `owner` or `team`, root-owned, 0644. Informational: it records the kind
/// cmux assigned, and acpmux does not trust it for any decision (#26227).
/// The Cloud backend writes it at create, the devbox's cmux-vm-kind-sync
/// writes the kind it fetched, and a team enroll records `team`. The owner
/// write here (`super::client::record_owner_kind`) never replaces an
/// existing record.
pub const VM_KIND_FILE: &str = "/etc/cmux/vm-kind";
pub const STATE_DIR: &str = "/var/lib/cmux";
pub const INSTALL_KEY_FILE: &str = "/var/lib/cmux/install/key.json";
pub const WG_KEY_FILE: &str = "/var/lib/cmux/wg/key.json";
/// JSON lines `{"activity": {...}}`, `{"acp_activity": {...}}`, `{"event": {...}}`
/// or `{"resume": true}` (root and group cmux).
pub const AGENT_SOCKET: &str = "/run/cmux-vm-agent/agent.sock";
/// Diagnostic: the last report's outcome (never a secret).
pub const AGENT_STATE_FILE: &str = "/run/cmux-vm-agent/state.json";
/// The bake-recorded identify answer, used when the daemon does not answer.
pub const DAEMON_INFO_FILE: &str = "/etc/cmux/daemon.json";
/// The daemon's control socket path (the bake records it).
pub const DAEMON_SOCKET_FILE: &str = "/etc/cmux/daemon-socket";

/// Daemon capabilities a Cloud client gates on; bind accepts at most 32, so
/// only these travel, plus the agent's own.
pub const CLOUD_GATED_DAEMON_CAPABILITIES: [&str; 2] = ["fs-v1", "loopback-forward-v1"];
pub const AGENT_CAPABILITY: &str = "vm-agent-v1";
/// Advertised when the image serves link service `desktop`: its
/// [`DESKTOP_SOCKET_UNIT`] is installed, and this receiver build knows the
/// service. The platform grants `desktop` (to the machine's creator only)
/// only to a machine whose daemon block carries it.
pub const DESKTOP_CAPABILITY: &str = "link-desktop-v1";
/// The image's socket unit of the agent display's `cmux.rd/1` host
/// (`/run/cmux-rd/desktop.sock`, root 0600).
pub const DESKTOP_SOCKET_UNIT: &str = "/etc/systemd/system/cmux-agent-rd.socket";
/// Advertised only while the activity stream to the daemon is live.
pub const ACTIVITY_CAPABILITY: &str = "activity";
/// Advertised with `activity` while acpmux's `acp_activity` lines arrive (each within
/// [`ACP_ACTIVITY_TTL_MS`] of the last): the report's `active_sessions` also counts acpmux's
/// sessions at work (a turn running, queued or waiting on a permission or question, a
/// background task or subagent), and their agents' actions move `last_agent_action_at`. The
/// Cloud short-idle-pauses a machine only when its report advertises this, so a chat mid-turn
/// with no app attached is never paused, also not right after the agent restarted.
pub const ACTIVITY_TURNS_CAPABILITY: &str = "activity-turns";
/// Advertised with `activity-turns` while every acpmux daemon whose count holds also says what
/// each of its sessions at work waits on: the report's `activity.phases`
/// (`{"relayed": bool, "turns": [{"phase", "since", ...}]}`, one entry per acpmux session at
/// work; acpmux `daemon/cloud_activity.rs` names the phases). The Cloud sleeps a machine inside
/// its turns only from a report that advertises this (cmux#34298).
pub const ACTIVITY_PHASES_CAPABILITY: &str = "activity-phases";
/// Advertised with `activity-turns` while every acpmux daemon whose count holds promises, with
/// `"turn_end": 1` on its `acp_activity` line, that a count of 0 means nothing pending: no turn
/// running or queued, no permission or question waiting, no continuation, no background task,
/// process, subagent or sub-session at work (acpmux `daemon/cloud_activity.rs`). The Cloud
/// pauses a machine whose pause policy asks for it (cmux-platform `turn_end`) right at turn end
/// only from a report that advertises this; an older acpmux sends no `turn_end`, so its machine
/// keeps the usual window.
pub const ACTIVITY_TURN_END_CAPABILITY: &str = "activity-turn-end";
/// Advertised with `activity` while the agent's workload probe reads (`workload.rs`): the
/// report's `activity.workload` counts the processes using CPU, the listening sockets and the
/// timers that are not the system's. The Cloud reads a machine as idle only from a report that
/// advertises this and counts none of them, so a dev server, a build or a cron job an agent left
/// running is never paused.
pub const ACTIVITY_WORKLOAD_CAPABILITY: &str = "activity-workload";
/// Advertised while some acpmux daemon on the machine has reported to the agent socket and its
/// count still holds ([`ACP_ACTIVITY_TTL_MS`]): acpmux runs and answers, so a keyed start is the
/// one-exec enroll into that daemon (cmux-platform `acpmuxEnrollCommand`), not a restart. The
/// machine pushes this in its status report when it turns on or off (M3, cmuxterm-hq
/// plans/cloud/ARCHITECTURE-2026-11.md): the Cloud and the client read acpmux's readiness from the
/// machine, never by polling it. acpmux reports at its start and renews every 20 s.
pub const ACPMUX_READY_CAPABILITY: &str = "acpmux-ready";
/// How long acpmux's count of sessions at work holds without a new `acp_activity` line
/// (acpmux renews it every 20 s, `daemon/cloud_activity.rs`): a
/// daemon that died mid-turn does not keep the machine awake for good.
pub const ACP_ACTIVITY_TTL_MS: u64 = 90_000;
/// The daemon capability that serves `subscribe-activity`.
pub const DAEMON_ACTIVITY_CAPABILITY: &str = "vm-activity-v1";

pub const STATUS_REPORT_OP: &str = "cloud.vm.status.report";
pub const EVENT_EMIT_OP: &str = "cloud.vm.event.emit";
pub const ATTENTION_EMIT_OP: &str = "cloud.vm.attention.emit";

pub const VM_EVENT_KINDS: [&str; 9] = [
    "agent.started",
    "agent.finished",
    "agent.needs_input",
    "notification",
    "browser.lease.changed",
    "cua.session.started",
    "cua.session.ended",
    "service.port.opened",
    "service.port.closed",
];
pub const VM_EVENT_DATA_MAX_BYTES: usize = 4096;

pub const DEFAULT_HEARTBEAT_MS: u64 = 3_600_000;
/// The latest-wins window between two reports.
pub const REPORT_MIN_INTERVAL_MS: u64 = 10_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Env {
    Dev,
    Stg,
    Prod,
}

impl Env {
    /// Each environment's default API origin (the one its images were baked against).
    /// `bind.json` may name another of the environment's own ([`Env::allows_api_origin`]).
    pub fn api_origin(self) -> &'static str {
        match self {
            Env::Dev => cmux_cloud_environment::DEVELOPMENT_API,
            Env::Stg => cmux_cloud_environment::STAGING_API,
            Env::Prod => cmux_cloud_environment::PRODUCTION_API,
        }
    }

    /// Whether `origin` may be this environment's API base as the platform writes it in
    /// `bind.json` (C11, plans/cloud/ARCHITECTURE-2026-11.md): the environment's API origin, its
    /// own platform Worker ([`Env::platform_origin`]), and in dev only a numbered API preview
    /// (`https://cmux-api-preview-N.debussy.workers.dev`, N from 1, no leading zero). Exact
    /// strings only: https, no path, port, credentials, query or trailing slash. The machine's
    /// bearer and install-key signatures go to this origin, so it never names another
    /// environment's deployment or a host outside these.
    pub fn allows_api_origin(self, origin: &str) -> bool {
        if origin == self.api_origin() || origin == self.platform_origin() {
            return true;
        }
        self == Env::Dev
            && origin
                .strip_prefix("https://cmux-api-preview-")
                .and_then(|rest| rest.strip_suffix(".debussy.workers.dev"))
                .is_some_and(|n| {
                    (1..=9).contains(&n.len())
                        && !n.starts_with('0')
                        && n.bytes().all(|b| b.is_ascii_digit())
                })
    }

    /// The connector owner for this environment. Socket callers cannot
    /// choose an origin and redirect the machine's bearer elsewhere.
    pub fn platform_origin(self) -> &'static str {
        match self {
            Env::Dev => cmux_cloud_environment::DEVELOPMENT_PLATFORM,
            Env::Stg => cmux_cloud_environment::STAGING_PLATFORM,
            Env::Prod => cmux_cloud_environment::PRODUCTION_PLATFORM,
        }
    }

    /// The Worker's ENVIRONMENT, named in the auth challenge prefix.
    pub fn auth_environment(self) -> &'static str {
        match self {
            Env::Dev => "development",
            Env::Stg => "staging",
            Env::Prod => "production",
        }
    }

    /// The `iss` of a carrier grant for a machine bound here: the Worker
    /// signs grants as `cmux:cloud:<ENVIRONMENT>`, never the short tag.
    pub fn grant_issuer(self) -> String {
        match self {
            Env::Dev => "cmux:cloud:development",
            Env::Stg => "cmux:cloud:staging",
            Env::Prod => "cmux:cloud:production",
        }
        .to_owned()
    }

    fn parse(raw: &str) -> Option<Env> {
        match raw {
            "dev" => Some(Env::Dev),
            "stg" => Some(Env::Stg),
            "prod" => Some(Env::Prod),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BindFile {
    pub team: String,
    pub machine: String,
    pub bind_token: String,
    pub api_origin: String,
    pub env: Env,
    /// The relay carrier route (`carrier_entry.rs`), when the platform sent one.
    pub carrier: Option<crate::carrier_entry::CarrierRoute>,
    /// The compiler cache's settings (`sccache_env.rs`). Never fails the bind: a refused section
    /// only leaves the cache off.
    pub sccache: SccacheSection,
}

/// `bind.json`'s `sccache` section (`sccache_env.rs`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SccacheSection {
    /// No section: the cache is off.
    Absent,
    /// The variables, in name order.
    Env(Vec<(String, String)>),
    /// Refused, and why (names only, never a value): the cache is off.
    Refused(String),
}

fn prefixed_id(raw: &str, prefix: &str) -> bool {
    raw.strip_prefix(prefix).is_some_and(|rest| {
        rest.len() == 20 && rest.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    })
}

fn bind_token_ok(raw: &str) -> bool {
    (16..=256).contains(&raw.len())
        && raw.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// `bind.json`, refused unless every field has its shape and the origin is
/// one the environment allows ([`Env::allows_api_origin`]).
pub fn parse_bind_file(text: &str) -> Result<BindFile, String> {
    let raw: Value = serde_json::from_str(text).map_err(|_| "bind.json is not JSON".to_owned())?;
    let field = |key: &str| raw.get(key).and_then(Value::as_str).unwrap_or("");
    let team = field("team");
    if !prefixed_id(team, "team_") {
        return Err("bind.json: bad team".to_owned());
    }
    let machine = field("machine");
    if !prefixed_id(machine, "vm_") {
        return Err("bind.json: bad machine".to_owned());
    }
    let bind_token = field("bind_token");
    if !bind_token_ok(bind_token) {
        return Err("bind.json: bad bind_token".to_owned());
    }
    let env_raw = field("env");
    let Some(env) = Env::parse(env_raw) else {
        return Err("bind.json: unknown env".to_owned());
    };
    let api_origin = field("api_origin");
    if !env.allows_api_origin(api_origin) {
        return Err(format!("bind.json: api_origin is not a {env_raw} origin"));
    }
    let carrier = match raw.get("carrier") {
        None => None,
        Some(section) => {
            let route = crate::carrier_entry::parse_section(section)
                .map_err(|why| format!("bind.json: {why}"))?;
            if route.machine != machine {
                return Err("bind.json: `carrier.machine` is not this machine".to_owned());
            }
            Some(route)
        }
    };
    let sccache = match raw.get("sccache") {
        None => SccacheSection::Absent,
        Some(section) => match crate::sccache_env::parse_section(section) {
            Ok(vars) => SccacheSection::Env(vars),
            Err(why) => SccacheSection::Refused(why),
        },
    };
    Ok(BindFile {
        team: team.to_owned(),
        machine: machine.to_owned(),
        bind_token: bind_token.to_owned(),
        api_origin: api_origin.to_owned(),
        env,
        carrier,
        sccache,
    })
}

/// `bound.json`: what the machine needs to report after a restart.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Bound {
    pub machine: String,
    pub team: String,
    pub host: String,
    pub epoch: u64,
    pub install: String,
    pub user: String,
    pub grant: String,
    pub env: Env,
    pub api_origin: String,
    pub keyset: Value,
    pub bound_at: u64,
}

/// The daemon block of bind and of every status report.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DaemonInfo {
    pub version: String,
    pub capabilities: Vec<String>,
}

impl DaemonInfo {
    /// The same block with `activity` on (the stream is live) or off, `activity-turns` with it
    /// while acpmux's count is known (`turns`), and `activity-phases` with that while acpmux's
    /// phases are known too (`phases`).
    pub fn with_activity(&self, on: bool, turns: bool, phases: bool) -> DaemonInfo {
        let extra = usize::from(on)
            .saturating_add(usize::from(on && turns))
            .saturating_add(usize::from(on && turns && phases));
        let mut capabilities = Vec::with_capacity(self.capabilities.len().saturating_add(extra));
        for c in &self.capabilities {
            if !is_activity_capability(c) {
                capabilities.push(c.clone());
            }
        }
        if on {
            capabilities.push(ACTIVITY_CAPABILITY.to_owned());
            if turns {
                capabilities.push(ACTIVITY_TURNS_CAPABILITY.to_owned());
                if phases {
                    capabilities.push(ACTIVITY_PHASES_CAPABILITY.to_owned());
                }
            }
        }
        DaemonInfo { version: self.version.clone(), capabilities }
    }

    /// The same block with `activity-turn-end` on (every acpmux daemon promised it and
    /// `activity-turns` is on) or off. [`Self::with_activity`] drops it: apply this after.
    pub fn with_turn_end(&self, on: bool) -> DaemonInfo {
        let mut capabilities =
            Vec::with_capacity(self.capabilities.len().saturating_add(usize::from(on)));
        let mut has_turns = false;
        for c in &self.capabilities {
            if c != ACTIVITY_TURN_END_CAPABILITY {
                if c == ACTIVITY_TURNS_CAPABILITY {
                    has_turns = true;
                }
                capabilities.push(c.clone());
            }
        }
        if on && has_turns {
            capabilities.push(ACTIVITY_TURN_END_CAPABILITY.to_owned());
        }
        DaemonInfo { version: self.version.clone(), capabilities }
    }

    /// The same block with `activity-workload` on (the workload is known and `activity` is on)
    /// or off. [`Self::with_activity`] drops it: apply this after.
    pub fn with_workload(&self, on: bool) -> DaemonInfo {
        let mut capabilities =
            Vec::with_capacity(self.capabilities.len().saturating_add(usize::from(on)));
        let mut has_activity = false;
        for c in &self.capabilities {
            if c != ACTIVITY_WORKLOAD_CAPABILITY {
                if c == ACTIVITY_CAPABILITY {
                    has_activity = true;
                }
                capabilities.push(c.clone());
            }
        }
        if on && has_activity {
            capabilities.push(ACTIVITY_WORKLOAD_CAPABILITY.to_owned());
        }
        DaemonInfo { version: self.version.clone(), capabilities }
    }

    /// The same block with `acpmux-ready` on (an acpmux daemon's report holds) or off. Apply it
    /// after [`Self::with_activity`]: it does not depend on the activity stream.
    pub fn with_acpmux_ready(&self, on: bool) -> DaemonInfo {
        let mut capabilities =
            Vec::with_capacity(self.capabilities.len().saturating_add(usize::from(on)));
        for c in &self.capabilities {
            if c != ACPMUX_READY_CAPABILITY {
                capabilities.push(c.clone());
            }
        }
        if on {
            capabilities.push(ACPMUX_READY_CAPABILITY.to_owned());
        }
        DaemonInfo { version: self.version.clone(), capabilities }
    }

    pub fn to_json(&self) -> Value {
        json!({ "version": self.version, "capabilities": self.capabilities })
    }
}

fn is_activity_capability(c: &str) -> bool {
    c == ACTIVITY_CAPABILITY
        || c == ACTIVITY_TURNS_CAPABILITY
        || c == ACTIVITY_PHASES_CAPABILITY
        || c == ACTIVITY_TURN_END_CAPABILITY
        || c == ACTIVITY_WORKLOAD_CAPABILITY
}

/// The daemon block from one `identify` answer's `data`: version plus the
/// first 12 characters of the build commit, the Cloud-gated capabilities the
/// daemon advertises, then the agent's own.
pub fn daemon_info_from_identify(identify: &Value, activity_sender: bool) -> DaemonInfo {
    let cap_max = CLOUD_GATED_DAEMON_CAPABILITIES
        .len()
        .saturating_add(1)
        .saturating_add(usize::from(activity_sender));
    let mut capabilities = Vec::with_capacity(cap_max);
    if let Some(caps) = identify.field("capabilities").as_array() {
        for &gated in &CLOUD_GATED_DAEMON_CAPABILITIES {
            if caps.iter().any(|v| v.as_str() == Some(gated)) {
                capabilities.push(gated.to_owned());
            }
        }
    }
    capabilities.push(AGENT_CAPABILITY.to_owned());
    if activity_sender {
        capabilities.push(ACTIVITY_CAPABILITY.to_owned());
    }
    let ver_str = identify.field("version").as_str().filter(|v| !v.is_empty()).unwrap_or("unknown");
    let commit = identify.field("build_commit").as_str().filter(|b| !b.is_empty());
    let cap_hint = ver_str
        .len()
        .saturating_add(commit.map_or(0, |b| b.len().min(48).saturating_add(1)))
        .min(256);
    let mut version = String::with_capacity(cap_hint);
    let mut chars_left = 64usize;
    for ch in ver_str.chars() {
        if chars_left == 0 {
            break;
        }
        version.push(ch);
        chars_left = chars_left.saturating_sub(1);
    }
    if let Some(b) = commit
        && chars_left > 0
    {
        version.push('+');
        chars_left = chars_left.saturating_sub(1);
        for ch in b.chars().take(chars_left.min(12)) {
            version.push(ch);
        }
    }
    DaemonInfo { version, capabilities }
}

/// Times and counts only; absent times stay absent.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Activity {
    pub active_sessions: u64,
    /// How many of `active_sessions` are a person's attached clients (the daemon's
    /// `attached_clients`), with no agent and no turn behind them. The Cloud's input-only idle
    /// policy (cmux-platform `IdlePolicy.ts`, `CLOUD_IDLE_ATTACHED=input`) does not count these as
    /// in use: an attached client keeps the machine running only through its input
    /// (`last_user_input_at`), so an app left attached and idle no longer keeps it awake forever.
    /// Every other policy reads `active_sessions` as before.
    pub attached_clients: u64,
    pub last_user_input_at: Option<u64>,
    pub last_agent_action_at: Option<u64>,
    /// acpmux's `phases` block, while every daemon whose count holds sent one
    /// ([`ACTIVITY_PHASES_CAPABILITY`]).
    pub phases: Option<Value>,
    /// When a person last prompted one of acpmux's chats (Unix ms), the newest any daemon sent:
    /// the Cloud keeps the machine running for a while after it (cmux-platform `IdlePolicy.ts`,
    /// the post-chat warm window).
    pub last_person_prompt_at: Option<u64>,
    /// The agent's workload probe (`workload.rs`), while it reads
    /// ([`ACTIVITY_WORKLOAD_CAPABILITY`]).
    pub workload: Option<Value>,
    /// The machine's idle window from its applied `.cmux/machine.toml` (cmux-cloud-start-core
    /// `machine_config::idle`; a lane: 300 s): the Cloud pauses it this long after its last
    /// activity (cmux-platform `domain/Pause.ts`). None: the file declares none.
    pub idle_window_seconds: Option<u64>,
    /// What the machine is short of (`pressure.rs`): the Cloud's sizer samples it at once
    /// (cmux-platform `readReportedPressure`). None: nothing is short.
    pub pressure: Option<Value>,
}

impl Activity {
    pub fn to_json(&self) -> Value {
        let mut out = Map::new();
        out.insert("active_sessions".to_owned(), json!(self.active_sessions));
        out.insert(
            "attached_clients".to_owned(),
            json!(self.attached_clients.min(self.active_sessions)),
        );
        if let Some(at) = self.last_user_input_at {
            out.insert("last_user_input_at".to_owned(), json!(at));
        }
        if let Some(at) = self.last_agent_action_at {
            out.insert("last_agent_action_at".to_owned(), json!(at));
        }
        if let Some(phases) = &self.phases {
            out.insert("phases".to_owned(), phases.clone());
        }
        if let Some(at) = self.last_person_prompt_at {
            out.insert("last_person_prompt_at".to_owned(), json!(at));
        }
        if let Some(workload) = &self.workload {
            out.insert("workload".to_owned(), workload.clone());
        }
        if let Some(seconds) = self.idle_window_seconds {
            out.insert("idle_window_seconds".to_owned(), json!(seconds));
        }
        if let Some(pressure) = &self.pressure {
            out.insert("pressure".to_owned(), pressure.clone());
        }
        Value::Object(out)
    }
}

impl Activity {
    /// The report's activity from the daemon's (or the socket's `activity` lines) and acpmux's
    /// sessions at work: the counts add up, the newest agent action wins, and acpmux's person's
    /// prompt time rides along.
    pub fn with_acp(
        &self,
        acp_sessions: u64,
        acp_action_at: Option<u64>,
        acp_phases: Option<Value>,
        acp_prompt_at: Option<u64>,
    ) -> Activity {
        Activity {
            active_sessions: self.active_sessions.saturating_add(acp_sessions),
            attached_clients: self.attached_clients,
            last_user_input_at: self.last_user_input_at,
            last_agent_action_at: self.last_agent_action_at.max(acp_action_at),
            phases: acp_phases,
            last_person_prompt_at: acp_prompt_at,
            workload: self.workload.clone(),
            idle_window_seconds: self.idle_window_seconds,
            pressure: self.pressure.clone(),
        }
    }
}

/// A partial activity update: a field that is `None` keeps its last value.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ActivityChange {
    pub active_sessions: Option<u64>,
    /// The daemon's attached person clients ([`Activity::attached_clients`]).
    pub attached_clients: Option<u64>,
    pub last_user_input_at: Option<u64>,
    pub last_agent_action_at: Option<u64>,
}

impl ActivityChange {
    pub fn apply(&self, to: &mut Activity) {
        if let Some(n) = self.active_sessions {
            to.active_sessions = n;
            // A count that names no attached clients (a socket `activity` line) says nothing
            // about them: all of it counts as in use, as it always did.
            to.attached_clients = self.attached_clients.unwrap_or(0).min(n);
        }
        if self.last_user_input_at.is_some() {
            to.last_user_input_at = self.last_user_input_at;
        }
        if self.last_agent_action_at.is_some() {
            to.last_agent_action_at = self.last_agent_action_at;
        }
    }

    /// `{"active_sessions": n, "last_user_input_at": ms, ...}` from the
    /// agent socket; unknown keys are ignored.
    pub fn from_json(v: &Value) -> ActivityChange {
        ActivityChange {
            active_sessions: v.field("active_sessions").as_u64(),
            attached_clients: None,
            last_user_input_at: v.field("last_user_input_at").as_u64(),
            last_agent_action_at: v.field("last_agent_action_at").as_u64(),
        }
    }
}

/// The daemon's activity (`subscribe-activity`) as a report change:
/// sessions = attached clients + live agents, with the attached clients also counted on their
/// own ([`Activity::attached_clients`]); only positive times count.
pub fn activity_from_daemon(a: &Value) -> ActivityChange {
    let attached = a.get("attached_clients").and_then(Value::as_u64).unwrap_or(0);
    let live = a.get("live_agents").and_then(Value::as_u64).unwrap_or(0);
    let time = |key: &str| a.get(key).and_then(Value::as_u64).filter(|ms| *ms > 0);
    ActivityChange {
        active_sessions: Some(attached.saturating_add(live)),
        attached_clients: Some(attached),
        last_user_input_at: time("last_user_input_at_ms"),
        last_agent_action_at: time("last_agent_action_at_ms"),
    }
}

/// The heartbeat deadline: `CMUX_VM_AGENT_HEARTBEAT_MS` (1 s to 1 h) is a
/// test override honored only on a dev-bound machine.
pub fn heartbeat_ms_for(env: Env, raw: Option<&str>) -> u64 {
    match (env, raw.and_then(|r| r.parse::<u64>().ok())) {
        (Env::Dev, Some(ms)) if (1_000..=DEFAULT_HEARTBEAT_MS).contains(&ms) => ms,
        _ => DEFAULT_HEARTBEAT_MS,
    }
}

struct LimitCounter {
    count: usize,
    limit: usize,
}

impl std::io::Write for LimitCounter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.count = self.count.saturating_add(buf.len());
        if self.count > self.limit {
            return Err(std::io::Error::other("limit exceeded"));
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// A v1 event kind with at most 4 KB of data.
pub fn check_event(kind: &str, data: &Value) -> Result<(), String> {
    if !VM_EVENT_KINDS.contains(&kind) {
        return Err(format!("unknown event kind {kind}"));
    }
    let mut counter = LimitCounter { count: 0, limit: VM_EVENT_DATA_MAX_BYTES };
    if serde_json::to_writer(&mut counter, data).is_err() {
        return Err("event data over 4 KB".to_owned());
    }
    Ok(())
}

/// `retry_after_ms` from an op answer's error details (0 when absent).
pub fn retry_after_ms(body: &Value) -> u64 {
    body.field("error").field("details").field("retry_after_ms").as_u64().unwrap_or(0)
}
