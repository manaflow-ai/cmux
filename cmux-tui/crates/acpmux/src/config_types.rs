//! Serializable acpmux configuration types.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

fn is_default_kind(k: &HarnessKind) -> bool {
    *k == HarnessKind::Acp
}

/// How acpmux talks to the agent process.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum HarnessKind {
    /// Agent Client Protocol over stdio (default).
    #[default]
    Acp,
    /// Claude Code's own `-p --input-format stream-json` protocol.
    ClaudeStdio,
    /// A CLI or TUI without ACP (`protocol = "terminal"` in a profile file): listed, but run in a
    /// terminal tab (`cmux harness run`), never as an acpmux session.
    Terminal,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HarnessProfile {
    #[serde(default, skip_serializing_if = "is_default_kind")]
    pub kind: HarnessKind,
    pub argv: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Profile to move a session onto when this one's account reports a
    /// usage or rate limit mid-turn. Discovery never sets one; the user names it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback: Option<String>,
    /// Model family this profile belongs to (`claude`, `codex`, `opencode`,
    /// `pi`, `gemini`). Derived from the kind and argv when absent. Family
    /// names are what `defaults` and `-u FAMILY` resolve against.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    /// Models this harness can run, declared here when the harness reports
    /// none over ACP (or reports too many): shown in pickers and `daemon
    /// models` ahead of the reported catalog. A string or `{id, name}`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<DeclaredModel>,
    /// Defaults for this profile, the same as a `defaults` entry named
    /// after it; kept inline so one block describes a harness completely.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<PermissionPolicy>,
}

/// A model in a profile's `models` list: `"id"` or `{"id": …, "name": …}`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum DeclaredModel {
    Id(String),
    Full {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
}

impl DeclaredModel {
    pub fn id(&self) -> &str {
        match self {
            DeclaredModel::Id(s) => s,
            DeclaredModel::Full { id, .. } => id,
        }
    }
    pub fn name(&self) -> &str {
        match self {
            DeclaredModel::Id(s) => s,
            DeclaredModel::Full { id, name } => name.as_deref().unwrap_or(id),
        }
    }
}

impl HarnessProfile {
    /// The hex SHA-256 of what starts the harness: its argv and env, never its name, models,
    /// defaults or kind (how acpmux speaks to it, which an adopted agent's host answers for
    /// itself). A session keeps the digest its agent started from (`SessionMeta::launch_digest`),
    /// and a profile reload that changes it respawns the agent at its turn end
    /// (`hub/profile_respawn.rs`). A hash, so the env's values are not kept.
    pub fn launch_digest(&self) -> String {
        // A list and a BTreeMap of strings: the JSON is stable.
        let launch = serde_json::json!({"argv": self.argv, "env": self.env});
        crate::sha256::sha256_hex(launch.to_string().as_bytes())
    }
}

/// Session defaults for a family or a single profile (`defaults` in
/// config.json). Precedence at `session/new`: explicit request, then the
/// profile's own entry, then its family's entry, then the daemon defaults.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SessionDefaults {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<PermissionPolicy>,
    /// Profiles to use, in order, when a session asks for this family:
    /// `["claude-cr", "claude"]` sends `-m claude` to the CodeRouter route
    /// first. Absent: the family's only profile, else the profile named
    /// like the family, else the request is refused.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub prefer: Vec<String>,
    /// Extra environment for every process in the family (an API base URL,
    /// a router key variable). The profile's own `env` wins on conflicts.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// `permissionMode`: the permission mode a new chat of this family or
    /// profile starts in, over the daemon-wide `defaultPermissionMode`
    /// (`hub/start_mode.rs`): `fullAccess` (alias `yolo`), `standard` or `ask`.
    #[serde(default, alias = "permission_mode", skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
}

impl SessionDefaults {
    pub fn overlay(&mut self, top: &SessionDefaults) {
        if top.model.is_some() {
            self.model = top.model.clone();
        }
        if top.effort.is_some() {
            self.effort = top.effort.clone();
        }
        if top.policy.is_some() {
            self.policy = top.policy;
        }
        if !top.prefer.is_empty() {
            self.prefer = top.prefer.clone();
        }
        for (k, v) in &top.env {
            self.env.insert(k.clone(), v.clone());
        }
        if top.permission_mode.is_some() {
            self.permission_mode = top.permission_mode.clone();
        }
    }
    pub fn is_empty(&self) -> bool {
        *self == SessionDefaults::default()
    }
}

/// The family a profile belongs to: its explicit `family`, else derived
/// from the harness kind and the argv basenames, else the first word of
/// the profile name (`claude-sr` → `claude`, `fake-pool` → `fake`).
pub fn derive_family(name: &str, profile: &HarnessProfile) -> String {
    if let Some(f) = &profile.family {
        return f.clone();
    }
    // A registry profile without an explicit family would otherwise be
    // grouped with GitHub CLI accounts by its first word.
    if name == "github-copilot-cli"
        && crate::registry::copilot_login_argv(name, &profile.argv).is_some()
    {
        return name.to_owned();
    }
    program_agent(profile).map(str::to_owned).unwrap_or_else(|| name_agent(name))
}

/// The agent a profile's harness kind or argv basenames name, if any.
fn program_agent(profile: &HarnessProfile) -> Option<&'static str> {
    if profile.kind == HarnessKind::ClaudeStdio {
        return Some("claude");
    }
    let words: Vec<String> = profile
        .argv
        .iter()
        .map(|a| {
            Path::new(a).file_name().map(|f| f.to_string_lossy().to_lowercase()).unwrap_or_default()
        })
        .collect();
    // A fork is its own family (omp, prime): `-m pi` never lands on one.
    for (needle, family) in [
        ("codex", "codex"),
        ("opencode", "opencode"),
        ("gemini", "gemini"),
        ("pi-acp", "pi"),
        ("omp", "omp"),
        ("prime-agent", "prime"),
        ("claude", "claude"),
    ] {
        if words.iter().any(|w| w.contains(needle)) {
            return Some(family);
        }
    }
    None
}

/// The agent program a profile runs, whatever `family` it declares for itself (`claude-router`
/// declares `claude-router` and runs Claude Code): its kind, else its argv basenames, else its
/// family. Where a moved chat lands on another machine (`hub/transfer_in.rs`): that machine's
/// profile for the same agent, under the owner's login there.
pub fn base_agent(name: &str, profile: &HarnessProfile) -> String {
    program_agent(profile).map(str::to_owned).unwrap_or_else(|| derive_family(name, profile))
}

/// The agent a harness name says by its first word (`claude-router` -> `claude`), for a machine
/// that knows only the name.
pub fn name_agent(name: &str) -> String {
    name.split(['-', '_', '.']).next().unwrap_or(name).to_lowercase()
}

/// The harness store a profile's conversations live in, which adopt reads (`adopt::find`):
/// its family when that names one, else `claude` for any Claude Code profile (`claude-sr2`,
/// a router's), whatever family it declares. All of those run Claude Code on one store layout.
pub fn store_family(name: &str, profile: &HarnessProfile) -> String {
    let family = derive_family(name, profile);
    if !crate::adopt::has_store(&family) && profile.kind == HarnessKind::ClaudeStdio {
        return "claude".into();
    }
    family
}

/// Which agent store a fork through an earlier turn copies (`hub/fork_at.rs`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnCut {
    /// Claude Code's transcript (`claude -p`, Claude Code's own protocol).
    Claude,
    /// Codex's rollout (codex-acp, which forks a thread only at its end).
    Codex,
}

/// How profile `name` forks through an earlier turn; None when its agent
/// forks only at a chat's end.
pub fn turn_cut(name: &str, profile: &HarnessProfile) -> Option<TurnCut> {
    match profile.kind {
        HarnessKind::ClaudeStdio => Some(TurnCut::Claude),
        HarnessKind::Acp if derive_family(name, profile) == "codex" => Some(TurnCut::Codex),
        _ => None,
    }
}

/// Permission policy applied when no attached client answers. Read from config.json through
/// `FromStr`: a value this build does not know (one a newer build added and saved, read after a
/// rollback) reads as `ask` rather than failing the whole config, which stopped the daemon.
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum PermissionPolicy {
    /// Ask attached clients; wait without limit when none is attached.
    #[default]
    Ask,
    ApproveAll,
    ApproveReads,
    /// Reads plus edits auto-approved; shell, delete and move still ask.
    /// Claude Code's "accept edits" without needing Claude's own mode.
    ApproveEdits,
    DenyAll,
    /// A reviewer's read-only shell: what approve-reads approves runs unasked (reads, searches
    /// and read-only shell commands such as `git log`, `git diff`, `grep`, `rg`, `ls`, `cat`,
    /// `sed -n`, `hub/shell_readonly.rs`), and every other tool call is denied at once, so a
    /// session with no person to ask never waits.
    Review,
}

impl std::str::FromStr for PermissionPolicy {
    type Err = String;
    fn from_str(s: &str) -> std::result::Result<Self, Self::Err> {
        match s {
            "ask" => Ok(Self::Ask),
            "approve-all" | "yolo" => Ok(Self::ApproveAll),
            "approve-reads" => Ok(Self::ApproveReads),
            "approve-edits" | "accept-edits" => Ok(Self::ApproveEdits),
            "deny-all" => Ok(Self::DenyAll),
            "review" => Ok(Self::Review),
            other => Err(format!("unknown permission policy: {other}")),
        }
    }
}

impl<'de> Deserialize<'de> for PermissionPolicy {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let text = String::deserialize(d)?;
        Ok(text.parse().unwrap_or_else(|_| {
            tracing::warn!("permission policy {text:?} is not one this build knows; using ask");
            Self::Ask
        }))
    }
}

impl std::fmt::Display for PermissionPolicy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let s = match self {
            Self::Ask => "ask",
            Self::ApproveAll => "approve-all",
            Self::ApproveReads => "approve-reads",
            Self::ApproveEdits => "approve-edits",
            Self::DenyAll => "deny-all",
            Self::Review => "review",
        };
        f.write_str(s)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct WebSocketConfig {
    pub listen: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    /// Browser origins allowed besides the listener's own and the agent
    /// pane's (for example a page dev server). `null` is never allowed.
    #[serde(default, alias = "allowed_origins", skip_serializing_if = "Vec::is_empty")]
    pub allowed_origins: Vec<String>,
    /// `Host` names allowed besides loopback (a proxy that keeps a public
    /// name, or the name peers dial on a non-loopback `listen`, where every
    /// other name is refused). Both lists apply from the next connection after
    /// `_acpmux/reload_config` (`acpmux config --set` and `acpmux web --tailnet` send it).
    #[serde(default, alias = "allowed_hosts", skip_serializing_if = "Vec::is_empty")]
    pub allowed_hosts: Vec<String>,
    /// `tokenRotated`: the saved token was replaced at the first start of a
    /// build that never sends it to a remote-origin connection (earlier
    /// builds did, in `_acpmux/status`). Set, it never rotates again.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub token_rotated: u32,
    /// `allowInsecureNetwork`: bind a network (non-loopback) `listen`
    /// address. The listener speaks plain ws://, so the token crosses that
    /// network in clear; without it such an address stops the daemon
    /// (`server/ws_auth.rs`). `--insecure-network-listen` is the same for
    /// one run.
    #[serde(default, alias = "allow_insecure_network", skip_serializing_if = "is_false")]
    pub allow_insecure_network: bool,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

fn is_false(b: &bool) -> bool {
    !*b
}

fn default_palette_prefix() -> String {
    "/".into()
}
fn default_skill_prefix() -> String {
    "$".into()
}
fn default_leader() -> String {
    "ctrl+x".into()
}
fn default_leader_timeout_ms() -> u64 {
    2000
}

/// TUI interaction settings. These deliberately live in acpmux's config so
/// the same preferences apply to the native TUI and future clients.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TuiConfig {
    /// Prefix that opens the command palette/command line (`/` by default).
    #[serde(default = "default_palette_prefix")]
    pub palette_prefix: String,
    /// Additional accepted command prefixes, for example `[":"]`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub palette_aliases: Vec<String>,
    /// Prefix for inline skills (`$` by default).
    #[serde(default = "default_skill_prefix")]
    pub skill_prefix: String,
    /// Sequential leader key, such as `ctrl+x`, `ctrl+space`, or `none`.
    #[serde(default = "default_leader")]
    pub leader: String,
    #[serde(default = "default_leader_timeout_ms")]
    pub leader_timeout_ms: u64,
    /// App action -> key or key sequence; arrays and comma-separated alternatives are accepted.
    #[serde(default)]
    pub keybinds: BTreeMap<String, serde_json::Value>,
    /// Extra skill roots, relative to the selected project or absolute.
    #[serde(default)]
    pub skill_paths: Vec<String>,
}

impl Default for TuiConfig {
    fn default() -> Self {
        Self {
            palette_prefix: default_palette_prefix(),
            palette_aliases: vec![],
            skill_prefix: default_skill_prefix(),
            leader: default_leader(),
            leader_timeout_ms: default_leader_timeout_ms(),
            keybinds: BTreeMap::new(),
            skill_paths: vec![],
        }
    }
}

/// The `artifacts` and `meshRelay` keys of config.json, read on their own (the server loads no
/// profiles to answer `tools/list`).
pub fn artifacts_settings_from(
    text: &str,
) -> (ArtifactsConfig, Option<crate::mesh_http::MeshRelayConfig>) {
    let value: serde_json::Value = serde_json::from_str(text).unwrap_or(serde_json::Value::Null);
    let artifacts = value
        .get("artifacts")
        .and_then(|v| serde_json::from_value(v.clone()).ok())
        .unwrap_or_default();
    let relay = value.get("meshRelay").and_then(|v| serde_json::from_value(v.clone()).ok());
    (artifacts, relay)
}

/// `artifacts` in the config: the agent artifact tools (`acpmux_mcp_artifacts.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactsConfig {
    /// `enabled`: `false` keeps the artifact tools from every agent. Unset or `true`: they are
    /// offered whenever this daemon has a cmux sign-in (`meshRelay.tokenCommand`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    /// `baseUrl`: the cmux-platform origin to use. Taken only when it is a platform Worker
    /// (https `*.debussy.workers.dev`) or loopback http, so the sign-in goes nowhere else.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
}

impl ArtifactsConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// `titles` in the config: how a chat its harness never titles gets one.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct TitlesConfig {
    /// `generate`: title such a chat after its first user message. Default on; a thin first
    /// message may get one refresh after its first turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub generate: Option<bool>,
    /// `command`: an argv that reads the request on stdin and prints the
    /// title. Env `ACPMUX_TITLE_COMMAND` (one program) wins. Unset: the
    /// chat's own Claude Code profile, with `model`; another harness's chat
    /// then keeps its first-prompt title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
    /// `model`: the Claude model of the default command. Unset: the cmux setting
    /// `agents.titles.model` (`model_settings.rs`), else `haiku`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

/// Host-wide limits applied to every Linux session scope, and the CPU class
/// of every macOS session's harness. These are daemon settings, rather than
/// spawn environment, so a CLI can set them without crossing the app-only
/// spawn-env gate.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SessionResourceConfig {
    /// Per-session memory ceiling in MiB. Unset uses half of host memory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory_mb: Option<u64>,
    /// Per-session swap ceiling in MiB. Unset uses one quarter of host swap.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swap_mb: Option<u64>,
    /// `tasksMax`: each session scope's cap on processes and threads
    /// together; 0 is no cap. Wins over `ACPMUX_SESSION_TASKS_MAX`. Unset:
    /// that env, else 4096.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tasks_max: Option<u64>,
    /// `sessionsTasksMax`: the cap on processes and threads of all sessions
    /// together (`acpmuxsessions.slice`); 0 is no cap. Wins over
    /// `ACPMUX_SESSIONS_TASKS_MAX`. Unset: that env, else a quarter of the
    /// kernel's `threads-max`, between 16384 and 262144.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sessions_tasks_max: Option<u64>,
    /// `lanes`: the host's lane cap each session's default memory ceiling is sized from
    /// (RAM / lanes x 2, `session_budget.rs`). Unset: `ACPMUX_HOST_LANES`, else this host's
    /// fleet-registry.json `lanes.max_lanes`, else none (half the RAM). 0 is unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lanes: Option<u64>,
    /// `diskMb`: each session's disk budget in MiB, which the daemon's watcher measures
    /// (`hub/session_budget_watch.rs`); 0 is off. Unset: `ACPMUX_SESSION_DISK_MB`, else the
    /// registry's `lanes.disk_per_lane_gb`, else a tenth of the home filesystem (2 to 64 GiB).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk_mb: Option<u64>,
    /// `cpuClass`: the CPU class a macOS session's harness runs at once its
    /// start is over (it starts at normal), `dynamic`, `background` or `normal` (`cpu_class.rs`). Env `ACPMUX_SESSION_CPU_CLASS`
    /// overrides it, a profile's env overrides both. Unset: `normal`, a terminal shell's
    /// priority and disk tier (`cpu_class::default_for`). `dynamic` is opt-in and yields only
    /// during measured contention.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu_class: Option<crate::cpu_class::CpuClass>,
}

impl SessionResourceConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// `remotePipe`: loopback services beside `remoteDaemon` that this person's other machines may
/// reach over the hub carrier (`_acpmux/remote.pipe`, `cmux_tui_service.rs`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RemotePipeConfig {
    /// `remotePipe.ssh`: a circuit may also reach this machine's sshd on loopback port 22, so
    /// ssh rides the carrier as a ProxyCommand (leo-workspace `tools/carrier-pipe`) with no
    /// inbound port. `remoteDaemon` keeps its own port. Off by default; sshd still checks every
    /// login, and a joined machine still needs its "control" consent. Set with
    /// `acpmux config --set remote_pipe.ssh=true`.
    #[serde(default)]
    pub ssh: bool,
}

impl RemotePipeConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Experimental transports. Labs switches are deliberately opt-in and keep
/// the normal peer route unchanged until a caller explicitly enables them.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TransportConfig {
    /// Enable the userspace WireGuard transport. Disabled by default: when
    /// false no UDP socket is bound by acpmux.
    #[serde(default)]
    pub wireguard: bool,
    /// Static Labs mesh interface; ignored while wireguard is disabled.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wireguard_static: Option<crate::wireguard_config::StaticConfig>,
}

impl TitlesConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Opt-in synchronization of local agent memories and artifacts with cmux-platform.
/// The feature is disabled unless `enabled` is explicitly set to true.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactsSyncConfig {
    #[serde(default)]
    pub enabled: bool,
    /// cmux-platform origin. Defaults to the development Worker.
    #[serde(default = "default_artifacts_base_url")]
    pub base_url: String,
    /// Poll period for callers that run the sync loop. A loop must still have
    /// an explicit stop condition; this value only controls its cadence.
    #[serde(default = "default_artifacts_poll_interval_ms")]
    pub poll_interval_ms: u64,
}

fn default_artifacts_base_url() -> String {
    "https://cmux-platform-development.debussy.workers.dev".into()
}

fn default_artifacts_poll_interval_ms() -> u64 {
    30_000
}

impl Default for ArtifactsSyncConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            base_url: default_artifacts_base_url(),
            poll_interval_ms: default_artifacts_poll_interval_ms(),
        }
    }
}

impl ArtifactsSyncConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// The fleet memory mount (`memory_mount.rs`): `~/.cmux/memory/{private,team}` kept in sync with
/// the memory store on cmux-platform. On by default on a machine joined to cmux Cloud ("autocloud
/// default on"); `"memory": {"sync": false}` turns it off.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct MemorySyncConfig {
    /// Unset: on. `false`: the daemon never syncs (`acpmux memory sync` still does, by hand).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sync: Option<bool>,
    /// The mount's root, `~/.cmux/memory` when unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dir: Option<PathBuf>,
}

impl MemorySyncConfig {
    pub fn is_default(&self) -> bool {
        self == &Self::default()
    }
}

/// Persisted cmux-added prompt overrides. The `user` value applies to every new
/// session on this daemon; project entries are keyed by a canonical working directory.
/// Harness-owned prompts never live here: this store contains only text the user explicitly
/// added through the Context viewer.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContextOverrides {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub projects: BTreeMap<String, String>,
    /// Overrides of a verified preset prompt, kept separate for each preset name.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub preset_prompts: BTreeMap<String, ContextPromptOverrides>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContextPromptOverrides {
    pub user: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub projects: BTreeMap<String, String>,
}

impl ContextPromptOverrides {
    pub fn for_project(&self, cwd: &Path) -> Option<&str> {
        self.projects
            .get(&ContextOverrides::project_key(cwd))
            .map(String::as_str)
            .or(self.user.as_deref())
    }
}

impl ContextOverrides {
    pub fn is_empty(&self) -> bool {
        self.user.is_none() && self.projects.is_empty() && self.preset_prompts.is_empty()
    }

    pub fn project_key(cwd: &Path) -> String {
        std::fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_owned()).to_string_lossy().into_owned()
    }

    pub fn for_project(&self, cwd: &Path) -> Option<(&str, &str)> {
        let key = Self::project_key(cwd);
        self.projects
            .get(&key)
            .map(|text| ("project", text.as_str()))
            .or_else(|| self.user.as_deref().map(|text| ("user", text)))
    }

    pub fn set(
        &mut self,
        scope: &str,
        cwd: Option<&Path>,
        text: Option<String>,
    ) -> Result<(), String> {
        match scope {
            "user" => self.user = text,
            "project" => {
                let cwd = cwd.ok_or("cwd is required for a project override")?;
                let key = Self::project_key(cwd);
                if let Some(text) = text {
                    self.projects.insert(key, text);
                } else {
                    self.projects.remove(&key);
                }
            }
            _ => return Err("scope must be user or project".into()),
        }
        Ok(())
    }

    pub fn set_preset(
        &mut self,
        preset: &str,
        scope: &str,
        cwd: Option<&Path>,
        text: Option<String>,
    ) -> Result<(), String> {
        if scope != "user" && scope != "project" {
            return Err("scope must be user or project".into());
        }
        if scope == "project" && cwd.is_none() {
            return Err("cwd is required for a project override".into());
        }
        let values = self.preset_prompts.entry(preset.into()).or_default();
        match scope {
            "user" => values.user = text,
            "project" => {
                let key = Self::project_key(cwd.ok_or("cwd is required for a project override")?);
                if let Some(text) = text {
                    values.projects.insert(key, text);
                } else {
                    values.projects.remove(&key);
                }
            }
            _ => return Err("scope must be user or project".into()),
        }
        if values.user.is_none() && values.projects.is_empty() {
            self.preset_prompts.remove(preset);
        }
        Ok(())
    }
}

/// `personHold` (`hub/person_hold.rs`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PersonHoldConfig {
    /// The chats, by name, whose person's prompts wait.
    #[serde(default)]
    pub sessions: Vec<String>,
    /// How long, in ms, from the first prompt's arrival. Default 30000; 0 turns it off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ms: Option<u64>,
}

/// `pageRule` (`hub/inbox_page_rule.rs`): the coordinator list. Another agent's message to one of
/// these chats starts a turn only when it is a page (a block or question from a session, a
/// first-seen FIRE or program block, a message from or tagged for the person); the rest waits
/// for the next notice, at most `inbox.rs` `FLUSH_MS`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PageRuleConfig {
    /// The chats, by name (`NAME`, or `HOST/NAME` as fleet-registry.json `coordinators` writes
    /// them), that only a page wakes.
    #[serde(default)]
    pub sessions: Vec<String>,
}
