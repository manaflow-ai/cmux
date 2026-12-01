//! cmux's tools for every agent session this daemon starts, decided here and applied by the
//! hub at each spawn and `session/new|load|fork`, so every surface and fork gets the same set.
//!
//! - MCP servers: in `mcpServers` for ACP harnesses; Claude Code gets one non-strict
//!   `--mcp-config`, keeping the user's servers.
//! - Skills: Claude Code's session-only `cmux` plugin (`--plugin-dir`): `cmux:cmux-browser`,
//!   `cmux:cmux-computer-use`, `cmux:cmux-customization`, `cmux:agents`, `cmux:cmux-chat`
//!   (`agent_guidance.rs`, also the person's `cmux-user` plugin). Compiled in from `skills/`,
//!   written per content hash under `<ACPMUX_HOME>/agent-tools/`; only descriptions reach the
//!   prompt. Each file is a `blob` line in scripts/cmux-next/cmux-tui-tree-inputs.txt
//!   (scripts/ci/check_cmux_tui_tree_inputs.py) so skill changes build a new tree.
//! - Computer Use (`computer_use/mcp.rs`): `acpmux computer-use-mcp` for every session, any
//!   `computerUse.mode`: tools fix at spawn, it may turn on later. The bridge lists tools
//!   itself and finds the worker per call. Left out on per-workspace displays
//!   (`agent_displays.rs`): the worker drives the one desktop. `folded` puts it in `cmux` as
//!   `cu_*` tools for `cmux_exec`; terminal agents' shims match (`agent_computer_use.rs`).
//! - Binaries sit next to this executable or in `CMUX_AGENT_TOOLS_BIN_DIR`; a missing one
//!   drops its server.
//! - `cmux` server ([`cmux_server`]): one definition for these sessions and terminal agents,
//!   so they cannot drift. On unless `agents.cmuxMcp` is `off` ([`agents_get_cmux`]) or the
//!   settings say `"mcp": {"enabled": false}`; Chief turns ([`MCP_TOOLS_ENV`]) keep it. cmux
//!   never writes an agent's own config.
//! - Left out (`left_out`): remote origins (`remote_sandbox.rs`), env `ACPMUX_AGENT_TOOLS=0`
//!   (e.g. the Chief's compactor; on the daemon, everything) and `--strict-mcp-config`.
//! - Project MCP (`project_mcp.rs`): Claude Code on a still-filling checkout runs each
//!   `.mcp.json` stdio server as `cmux repo mcp-lazy`, waiting for the whole checkout; left-out
//!   sessions too, except strict and remote ones.
//! - Agent memory (`cmux-agent-memory`, cmux#21611): `optchat-chief agent-memory mcp`, only
//!   with `agents.memory.enabled: true`; [`AGENT_SESSION_ENV`] is note provenance.
//! - Hosted MCP (`cmux-hosted`, `hosted_mcp.rs`): GitHub connectors and the person's remote
//!   servers; off via `CMUX_HOSTED_MCP=0` or `agents.hostedMcp.enabled: false`. No token ever
//!   enters a config, env or argv; a Cloud machine's agent adds the bearer.
//! - Kept servers (`ACPMUX_AGENT_TOOL_SERVERS`): only those named; Chief turns keep `cmux`
//!   (cx-4a5w2).

pub mod prompt_sources;
pub mod skill_index;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value, json};

pub mod claude_plugin_dirs;
mod cmux_mcp;
pub mod project_mcp;
#[cfg(unix)]
pub mod shared_servers;
mod upstreams;

pub use claude_plugin_dirs::{CLAUDE_PLUGIN_DIRS_ENV, without_cmux_tui_plugins};
pub use upstreams::{HTTP_FIELD, SHARED_FIELD, takes_http};

/// Directory that overrides where the cmux binaries are looked up.
pub const BIN_DIR_ENV: &str = "CMUX_AGENT_TOOLS_BIN_DIR";
/// `0` turns the agent tools off for this daemon.
pub const SWITCH_ENV: &str = "ACPMUX_AGENT_TOOLS";
/// `caller.agent_session` for the cmux CLI/MCP: tabs open beside the chat.
pub const AGENT_SESSION_ENV: &str = "CMUX_AGENT_SESSION";

/// Not inherited from the daemon, which may carry another agent's ids; a chat's own
/// (e.g. [`TOOLS_ANSWER_ENV`]) come from session env.
pub const INHERITED_CALLER_ENV: [&str; 5] = [
    "CMUX_TUI_TERMINAL_ID",
    "CMUX_SURFACE_ID",
    "CMUX_PANEL_ID",
    AGENT_SESSION_ENV,
    TOOLS_ANSWER_ENV,
];

/// ACP servers that refuse per-session `mcpServers` (OpenClaw's bridge); the Chief registers
/// cmux's servers in the brain's own config (optchat-chief `brain_home.rs`).
pub const NO_SESSION_MCP_FAMILIES: [&str; 1] = ["openclaw"];

/// False for [`NO_SESSION_MCP_FAMILIES`].
pub fn takes_session_mcp(name: &str, profile: &crate::config::HarnessProfile) -> bool {
    !NO_SESSION_MCP_FAMILIES.contains(&crate::config::derive_family(name, profile).as_str())
}

/// Families that scrub a stdio MCP server's env (Hermes `tools/mcp_tool_config.py`
/// `_SAFE_ENV_KEYS`), losing the session socket (cmux-ci step 20724a44bada);
/// [`with_routing_env`] adds the routing vars back.
pub const SCRUBBED_ENV_FAMILIES: [&str; 1] = ["hermes"];

/// Env a cmux MCP server reads to reach this session's daemons and tool list; no secrets.
pub const ROUTING_ENV: [&str; 9] = [
    "CMUX_TUI_SOCKET",
    "CMUX_SOCKET_PATH",
    "CMUX_MUX_SOCKET",
    "CMUX_TUI_STATE_DIR",
    "CMUX_TUI_CHIEF_TOOLS_SOCKET",
    "CMUX_MCP_TOOLS",
    "MUX_HOME",
    "ACPMUX_HOME",
    "XDG_RUNTIME_DIR",
];

/// For [`SCRUBBED_ENV_FAMILIES`], adds [`ROUTING_ENV`] to each stdio entry's `env` from `env`
/// (else ours); an entry's own value wins.
pub fn with_routing_env(
    mut servers: Value,
    name: &str,
    profile: &crate::config::HarnessProfile,
    env: &BTreeMap<String, String>,
) -> Value {
    if !SCRUBBED_ENV_FAMILIES.contains(&crate::config::derive_family(name, profile).as_str()) {
        return servers;
    }
    let routing: Vec<(&str, String)> = ROUTING_ENV
        .iter()
        .filter_map(|k| {
            env.get(*k)
                .cloned()
                .or_else(|| std::env::var(k).ok())
                .filter(|v| !v.is_empty())
                .map(|v| (*k, v))
        })
        .collect();
    for entry in servers.as_array_mut().into_iter().flatten() {
        let Some(list) = entry.get_mut("env").and_then(Value::as_array_mut) else { continue };
        for (k, v) in &routing {
            if !list.iter().any(|e| e.get("name").and_then(Value::as_str) == Some(*k)) {
                list.push(json!({"name": k, "value": v}));
            }
        }
    }
    servers
}

/// The agent memory server's name (`optchat-chief agent-memory mcp`).
pub const MEMORY_SERVER_NAME: &str = "cmux-agent-memory";
/// Saved MCP servers as one `mcp_servers` tool (`optchat-chief integrations serve`), scoped
/// by `cmux_mcp_connect::shared::visible`.
pub const SAVED_SERVERS_NAME: &str = "cmux-mcp";
/// Settings > MCP Servers; on when absent.
pub const SAVED_SERVERS_SETTING: &str = "agents.mcpServers.enabled";

/// Comma-separated cmux MCP tools a session may use (Chief turn presets), else code mode.
/// Presets only (`session_env`); the daemon's value never reaches an agent (`agent::command`).
pub const MCP_TOOLS_ENV: &str = "CMUX_MCP_TOOLS";

/// Path of the Chief's `engine.json`, whose `computer` is `cloud_computer`'s default machine;
/// set only by `host::turn_preset`.
pub const CHIEF_ENGINE_ENV: &str = "CMUX_CHIEF_ENGINE";

/// JSON `[{name, command, args, env}]` of servers `cmux mcp serve` runs behind code mode
/// (`AgentTools::folded`).
pub const UPSTREAMS_ENV: &str = "CMUX_MCP_UPSTREAMS";

/// Spawn env (`hub/spawn.rs`): servers turned off (`hub/tools.rs`) that `--disallowedTools`
/// can't name; removed in `agent/command.rs`.
pub const OFF_ENV: &str = "ACPMUX_AGENT_TOOLS_OFF";

/// Chief turn tools (`config::chief_builtins`); keep equal to `session_dir::CHIEF_CMUX_TOOLS`.
pub const CHIEF_TURN_TOOLS: &str = "agents_snapshot,agents_workspace_create,\
    agents_workspace_select,agents_terminal_split,agents_terminal_focus,agents_tab_select,\
    agents_dialog_list,agents_dialog_answer,agents_events,agents_wait,render,\
    agents_terminal_list,agents_terminal_send,agents_chat_send,agents_chat_read,\
    agents_chat_state,acpmux_send,acpmux_send_status,acpmux_ls,acpmux_last,acpmux_info,\
    acpmux_inbox_read,acpmux_inbox_reply,acpmux_watch_add,acpmux_watch_ls,acpmux_watch_rm,\
    cloud_machines,cloud_chat_start,cloud_chat_send,\
    cloud_chat_status,cloud_computer,cloud_computer_control,workspace_list,workspace_rename,workspace_move,\
    workspace_place,workspace_group_list,workspace_group_create,workspace_group_update";
/// Asking rule in `cmux mcp serve`'s `instructions`. Chats start in Full access
/// (`hub/policy_mode.rs`), yet an agent asked Leo "Waiting for you: allow this?" (Leo 2026-10-21:
/// decide, say why, continue). Keep under Claude Code's 2048-char cut.
pub const ASKING_RULE: &str = "Asking the person: Full access already permits harness tool calls; never ask them to allow or confirm one. Decide, say why, continue. This never widens the task: respect user-only skill steps and consent cards; never bypass refusals. Ask only unresolved product taste, not permission.";

/// Coordination block: Claude Code/Codex system or developer instructions, else hidden
/// first-turn context; canonical so the Context viewer matches new sessions. Fixes models
/// fetching implied reads one per turn; reporting is `agent_guidance.rs`'s.
pub const CONCURRENT_WORK_RULE: &str = "Before each tool step, privately list what you need next, then request every read, search and command that does not depend on another's result in that one response, starting with the first: the files and instructions the task names or implies. Run long builds, tests and waits in the background when the tool allows it, and check the result before relying on it.";

/// The cmux MCP server's name in every agent cmux starts ([`cmux_server`]).
pub const CMUX_SERVER: &str = "cmux";

/// The person's answer to "should agents you start in cmux get cmux's tools?".
pub const AGENTS_CMUX_MCP_KEY: &str = "agents.cmuxMcp";

/// `on`/`off` from the remote Mac that started this chat (`hub/cmux_tools_answer.rs`); beats
/// [`AGENTS_CMUX_MCP_KEY`] (cmux-tui `cli/mcp.rs` `refusal`).
pub const TOOLS_ANSWER_ENV: &str = "CMUX_AGENT_TOOLS_ANSWER";

/// Yes unless `agents.cmuxMcp` is `off` in settings (nested or flat JSONC; either `off` wins)
/// or by admin ([`cmux_config::managed::applied_to`], wins over the file). Default yes; cmux-tui
/// `AgentsCmuxMcp` reads the same key.
pub fn agents_get_cmux(settings: Option<&str>) -> bool {
    let off = Value::String("off".into());
    let file = settings.and_then(crate::user_settings::document).and_then(|doc| {
        let nested = doc.pointer("/agents/cmuxMcp").cloned();
        match doc.get(AGENTS_CMUX_MCP_KEY).cloned() {
            Some(flat) if flat != off && nested.as_ref() == Some(&off) => nested,
            flat => flat.or(nested),
        }
    });
    cmux_config::managed::applied_to(AGENTS_CMUX_MCP_KEY, file) != Some(off)
}

/// Per-agent [`AGENTS_CMUX_MCP_KEY`] switch (cmux#49395); `None` for others. Matches cmux-tui
/// `AgentsCmuxMcp::agent_key`.
pub fn agent_switch_key(agent: &str) -> Option<&'static str> {
    match agent {
        "claude" => Some("agents.cmuxMcpClaude"),
        "codex" => Some("agents.cmuxMcpCodex"),
        _ => None,
    }
}

/// `false` at [`agent_switch_key`]; anything else or no file: not off.
pub fn agent_switched_off(settings: Option<&str>, agent: &str) -> bool {
    let Some(key) = agent_switch_key(agent) else { return false };
    settings
        .and_then(crate::user_settings::document)
        .and_then(|doc| crate::user_settings::value(&doc, key))
        .is_some_and(|value| value == Value::Bool(false))
}

/// A switched-off chat gets [`TOOLS_ANSWER_ENV`] `off` unless set, so every reader of the
/// answer leaves cmux's server out.
pub fn agent_switch_answer(
    env: &mut BTreeMap<String, String>,
    settings: Option<&str>,
    agent: Option<&str>,
) {
    if agent.is_some_and(|agent| agent_switched_off(settings, agent)) {
        env.entry(TOOLS_ANSWER_ENV.to_owned()).or_insert_with(|| "off".to_owned());
    }
}

/// `codex…` is Codex, `claude…` is Claude Code, else `None`.
pub fn switch_agent(harness: &str) -> Option<&'static str> {
    let harness = harness.trim().to_ascii_lowercase();
    if harness.starts_with("codex") {
        Some("codex")
    } else if harness.starts_with("claude") {
        Some("claude")
    } else {
        None
    }
}

/// The `cmux` server for every agent: `cmux mcp serve` (`--all-tools` skips code mode) named
/// [`CMUX_SERVER`]. Env always names `settings_file` (`CMUX_NEXT_CONFIG_FILE`): Codex gives
/// stdio servers no env. [`crate::desktop_link::GUEST_ENV`] is empty: Codex merges these into
/// a person's `[mcp_servers.cmux]`, where a desktop link's guest mode would hide the folded
/// acpmux server's tools. Shared by acpmux and cmux-tui's shims.
pub fn cmux_server(cmux: &Path, all_tools: bool, settings_file: &Path) -> McpServer {
    let mut args = vec!["mcp".to_owned(), "serve".to_owned()];
    if all_tools {
        args.push("--all-tools".to_owned());
    }
    let mut env = vec![
        (
            crate::user_settings::CONFIG_OVERRIDE.to_owned(),
            settings_file.to_string_lossy().into_owned(),
        ),
        (crate::desktop_link::GUEST_ENV.to_owned(), String::new()),
    ];
    // macOS space-efficient malloc (malloc_space.rs): an idle server held 32 MB, ~20 freed but
    // dirty. Its `main` unsets it for children.
    env.extend(
        cmux_tui_platform::malloc_space::child_env()
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value.to_owned())),
    );
    McpServer { name: CMUX_SERVER.into(), command: cmux.to_path_buf(), args, env }
}

/// The plugin name Claude Code shows before each skill (`cmux:cmux-browser`).
pub const PLUGIN_NAME: &str = "cmux";

/// Rich-output deck template, shared with `cmux md deck` (`md_deck.rs`); `static` so the
/// binary holds one copy.
pub static RICH_OUTPUT_DECK_HTML: &str =
    include_str!("../skills/cmux-rich-output/templates/deck.html");

static SKILL_FILES: &[(&str, &str)] = &[
    ("cmux-browser/SKILL.md", include_str!("../../../../skills/cmux-browser/SKILL.md")),
    ("cmux-browser/references/repl-guide.md", include_str!("../../cmux-browser-host/js/guide.md")),
    (
        "cmux-browser/references/authentication.md",
        include_str!("../../../../skills/cmux-browser/references/authentication.md"),
    ),
    (
        "cmux-browser/references/commands.md",
        include_str!("../../../../skills/cmux-browser/references/commands.md"),
    ),
    (
        "cmux-browser/references/proxy-support.md",
        include_str!("../../../../skills/cmux-browser/references/proxy-support.md"),
    ),
    (
        "cmux-browser/references/session-management.md",
        include_str!("../../../../skills/cmux-browser/references/session-management.md"),
    ),
    (
        "cmux-browser/references/snapshot-refs.md",
        include_str!("../../../../skills/cmux-browser/references/snapshot-refs.md"),
    ),
    (
        "cmux-browser/references/surface-discovery.md",
        include_str!("../../../../skills/cmux-browser/references/surface-discovery.md"),
    ),
    (
        "cmux-browser/references/video-recording.md",
        include_str!("../../../../skills/cmux-browser/references/video-recording.md"),
    ),
    (
        "cmux-browser/templates/authenticated-session.sh",
        include_str!("../../../../skills/cmux-browser/templates/authenticated-session.sh"),
    ),
    (
        "cmux-browser/templates/capture-workflow.sh",
        include_str!("../../../../skills/cmux-browser/templates/capture-workflow.sh"),
    ),
    (
        "cmux-browser/templates/form-automation.sh",
        include_str!("../../../../skills/cmux-browser/templates/form-automation.sh"),
    ),
    ("cmux-computer-use/SKILL.md", include_str!("../../../../skills/cmux-computer-use/SKILL.md")),
    ("cmux-customization/SKILL.md", include_str!("../../../../skills/cmux-customization/SKILL.md")),
    (
        "cmux-customization/references/examples.md",
        include_str!("../../../../skills/cmux-customization/references/examples.md"),
    ),
    (
        "cmux-customization/references/local-app-views.md",
        include_str!("../../../../skills/cmux-customization/references/local-app-views.md"),
    ),
    (
        "cmux-customization/references/viewer-types.md",
        include_str!("../../../../skills/cmux-customization/references/viewer-types.md"),
    ),
    ("cmux-live/SKILL.md", include_str!("../../../../skills/cmux-live/SKILL.md")),
    // UI preview, live mode, turn shots (hq RFD 0150).
    ("cmux-ui-preview/SKILL.md", include_str!("../../../../skills/cmux-ui-preview/SKILL.md")),
    // Rich output beside the chat (hq docs/design/next-rich-output.md).
    ("cmux-rich-output/SKILL.md", include_str!("../skills/cmux-rich-output/SKILL.md")),
    ("cmux-rich-output/templates/deck.html", RICH_OUTPUT_DECK_HTML),
    ("agents/SKILL.md", include_str!("../skills/agents/SKILL.md")),
    // Chat drawing (`agent_guidance.rs`).
    ("cmux-chat/SKILL.md", include_str!("../skills/cmux-chat/SKILL.md")),
    // Sparing quota, CPU, disk: one CI waiter (`cli/pr_wait.rs`), reset-aware limits, own caches.
    ("cmux-quota/SKILL.md", include_str!("../skills/cmux-quota/SKILL.md")),
    // One root command (`hub/elevation.rs`).
    ("cmux-sudo/SKILL.md", include_str!("../skills/cmux-sudo/SKILL.md")),
];

/// Skills tied to one MCP server: a session without it gets no listing, since listings sit in
/// every prompt and send the agent to read for nothing.
static SKILL_SERVERS: &[(&str, &str)] = &[
    ("cmux-computer-use", crate::computer_use::mcp::SERVER_NAME),
    ("cmux-sudo", crate::secret_mcp::SERVER_NAME),
];

/// `cmux-browser/references/x.md` is `cmux-browser`.
fn skill_of(path: &str) -> &str {
    path.split('/').next().unwrap_or(path)
}

/// One stdio MCP server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpServer {
    pub name: String,
    pub command: PathBuf,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
}

/// What every local session gets.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AgentTools {
    pub servers: Vec<McpServer>,
    /// The Claude Code plugin folder holding the skills.
    pub plugin_dir: Option<PathBuf>,
    /// `cmux-user` plugin from `~/.config/cmux/skills` if `agents.guidance.userSkills` is on.
    pub user_plugin_dir: Option<PathBuf>,
    /// Per-workspace mode only; [`AgentTools::scoped`] then drops Computer Use.
    pub displays: Option<PathBuf>,
    /// [`agents_get_cmux`]: [`AgentTools::scoped`] keeps `cmux`.
    pub cmux_for_agents: bool,
    /// Claude Code's project servers ([`project_mcp`]); cmux's names win.
    pub project_servers: Map<String, Value>,
    /// Loopback HTTP servers by name ([`AgentTools::via_gateway`]), replacing stdio.
    pub http: BTreeMap<String, crate::mcp_gateway::Endpoint>,
    /// `optchat-chief` for followed memory ([`crate::memory_follow`]), even if settings name
    /// none; `None` if memory is off here.
    pub memory_follow: Option<PathBuf>,
}

/// Where the tools come from; `current()` reads them from this process.
#[derive(Debug, Clone)]
pub struct Inputs {
    pub enabled: bool,
    pub bin_dir: Option<PathBuf>,
    /// The text of cmux.json, if the file exists.
    pub cmux_json: Option<String>,
    /// `<ACPMUX_HOME>/agent-tools`.
    pub state_dir: PathBuf,
    /// This acpmux (`self_command.rs`): its subcommands serve Computer Use, secrets, offers,
    /// sub-sessions (prefix `acp` in cmux-tui).
    pub acpmux: Option<crate::self_command::SelfCommand>,
    /// [`SECRET_TOOLS_ENV`] is `1`: `request_secret`; without the card an ask hangs.
    pub secrets: bool,
    /// `offer_session`, `suggest_tasks` (`offer_mcp.rs`): on unless [`OFFER_TOOLS_ENV`] is `0`,
    /// so any daemon offers.
    pub offers: bool,
    /// `agents.subsessions.enabled` (default on): `start_session` etc. (`subsession_mcp.rs`).
    pub subsessions: bool,
    /// Forum tools, only in a team or forum ([`crate::forum_mcp::enabled`]).
    pub forum: bool,
    /// Per-workspace display mode only (`agent_displays.rs`).
    pub displays: Option<PathBuf>,
    /// On unless [`crate::hosted_mcp::SWITCH_ENV`] is `0` or
    /// [`crate::hosted_mcp::SETTING_ENABLED`] off.
    pub hosted: bool,
    /// Cloud machine: hosted MCP via its agent socket.
    pub hosted_cloud: bool,
    /// GitHub MCP (`github_mcp.rs`): on Cloud, or lent by a Mac (`github_session_env.rs`).
    pub github: bool,
    /// Via [`DESKTOP_LEASE_ENV`]: a leased desktop paused while the model thinks
    /// (cmuxterm-hq#8741).
    pub desktop_lease: Option<PathBuf>,
}

/// Set to `1` by an app that shows the secret card (cx-ncc.42).
pub const SECRET_TOOLS_ENV: &str = "ACPMUX_SECRET_TOOLS";
/// `0` (`sessions.promptSuggestions`, cx-807da) turns these off. Leo 2026-11-05: "I want
/// to be able to, like, recommend Claude to be able to do that as well. in our cmux-next app"
pub const OFFER_TOOLS_ENV: &str = "ACPMUX_OFFER_TOOLS";
/// Comma-separated servers a session keeps; unset keeps all. Chief presets set `cmux`
/// (`config/chief_builtins.rs`, cx-4a5w2): extra servers are uncached input every turn.
pub const SERVERS_ENV: &str = "ACPMUX_AGENT_TOOL_SERVERS";
/// Opt-in `desktop-lease` binary path; pool socket from `DESKTOP_LEASE_SOCKET`.
pub const DESKTOP_LEASE_ENV: &str = "ACPMUX_DESKTOP_LEASE";
/// The leased-desktop server's name (`desktop-lease mcp`).
pub const DESKTOP_LEASE_SERVER: &str = "cmux-desktop";
/// The session id, so slots free when it ends.
const DESKTOP_LEASE_OWNER_ENV: &str = "DESKTOP_LEASE_OWNER";
const DESKTOP_LEASE_SOCKET_ENV: &str = "DESKTOP_LEASE_SOCKET";

/// The `cmux` CLI next to this executable (the app's bundle), as sessions get it: None when
/// there is none there.
pub fn cmux_cli() -> Option<PathBuf> {
    let dir = std::env::var_os(BIN_DIR_ENV).filter(|v| !v.is_empty()).map(PathBuf::from).or_else(
        || std::env::current_exe().ok().and_then(|exe| exe.parent().map(Path::to_path_buf)),
    )?;
    Some(dir.join("cmux")).filter(|path| is_executable(path))
}

impl Inputs {
    pub fn current() -> Self {
        let var = |name: &str| std::env::var_os(name).filter(|v| !v.is_empty());
        let bin_dir = var(BIN_DIR_ENV).map(PathBuf::from).or_else(|| {
            std::env::current_exe().ok().and_then(|exe| exe.parent().map(Path::to_path_buf))
        });
        Inputs {
            enabled: var(SWITCH_ENV).is_none_or(|v| v != "0"),
            bin_dir,
            cmux_json: crate::user_settings::text(),
            state_dir: crate::config::home().join("agent-tools"),
            acpmux: crate::self_command::SelfCommand::current().ok(),
            secrets: var(SECRET_TOOLS_ENV).is_some_and(|v| v == "1"),
            offers: var(OFFER_TOOLS_ENV).is_none_or(|v| v != "0"),
            subsessions: crate::subsession_settings::enabled(),
            forum: crate::forum_mcp::enabled(),
            displays: crate::agent_displays::per_workspace()
                .then(|| crate::agent_displays::dir(&crate::config::home())),
            hosted: crate::hosted_mcp::enabled(),
            hosted_cloud: crate::hosted_mcp::cloud_socket().is_some(),
            github: crate::github_mcp::available() || crate::github_session_env::lent(),
            desktop_lease: var(DESKTOP_LEASE_ENV).map(PathBuf::from).filter(|p| is_executable(p)),
        }
    }
}

/// Read fresh, so changes apply at the next spawn.
pub fn current() -> AgentTools {
    resolve(&Inputs::current())
}

/// None for remote origins, `ACPMUX_AGENT_TOOLS=0` (e.g. a compactor) or
/// `--strict-mcp-config`.
pub fn left_out(remote_origin: bool, env: &BTreeMap<String, String>, args: &[String]) -> bool {
    remote_origin
        || env.get(SWITCH_ENV).is_some_and(|v| v == "0")
        || args.iter().any(|a| a == "--strict-mcp-config")
}

/// Claude Code's tool-search switch; it self-disables for non-Anthropic `ANTHROPIC_BASE_URL`.
pub const TOOL_SEARCH_ENV: &str = "ENABLE_TOOL_SEARCH";

/// `0` lists every tool instead of code mode (Lawrence 2026-10-23 default). Evals
/// codemode-vs-all: all tools 8/12 vs 6/12 on Claude Code; Codex tied.
pub const CODE_MODE_ENV: &str = "CMUX_MCP_CODE_MODE";

/// Only `CODE_MODE_ENV=0` lists every tool; on Claude Code 2.1.305 the 773 names cost a bare
/// request 11.4k of 36.3k prompt tokens.
pub fn all_tools_opted_in(env: &BTreeMap<String, String>) -> bool {
    env.get(CODE_MODE_ENV).is_some_and(|v| v.trim() == "0")
}

/// Whether a harness defers MCP tools behind its own tool search, so cmux can list every tool.
/// 2026-10-19, one-word turn, 641 tools: Claude Code 34k tokens with [`TOOL_SEARCH_ENV`]
/// (315k without), Codex 20k (as two tools); OpenCode 1.19 sends all. `name` gives the family
/// absent one (`config::derive_family`); `env` has the route. Fail safe: unknown harness,
/// tool search off or another provider (`own_provider`) gets code mode.
pub fn lists_all_tools(
    name: &str,
    profile: &crate::config::HarnessProfile,
    env: &BTreeMap<String, String>,
    cwd: &Path,
) -> bool {
    // Lawrence 2026-10-23: an agent sees only cmux_exec.
    if !all_tools_opted_in(env) {
        return false;
    }
    if is_claude_code(name, profile) {
        return claude_lists_all_tools(env, cwd);
    }
    own_provider(env) && crate::config::derive_family(name, profile) == "codex"
}

/// Tool search on in env and all Claude settings (`settings_turn_off`), own provider.
pub fn claude_lists_all_tools(env: &BTreeMap<String, String>, cwd: &Path) -> bool {
    tool_search_on(env) && own_provider(env) && !settings_turn_off(env, cwd)
}

/// Whether any settings env (managed, `CLAUDE_CONFIG_DIR` or `~/.claude`, the folder's
/// `.claude/settings{,.local}.json`) turns [`TOOL_SEARCH_ENV`] off; they beat the process env.
pub fn settings_turn_off(env: &BTreeMap<String, String>, cwd: &Path) -> bool {
    // Claude home: spawn env, daemon's, login env, else ~/.claude.
    let home = crate::harness_config::config_dir("CLAUDE_CONFIG_DIR", ".claude", &[env]);
    let managed = if cfg!(target_os = "macos") {
        "/Library/Application Support/ClaudeCode/managed-settings.json"
    } else {
        "/etc/claude-code/managed-settings.json"
    };
    let mut files = vec![PathBuf::from(managed)];
    files.extend(home.map(|h| h.join("settings.json")));
    files.push(cwd.join(".claude").join("settings.json"));
    files.push(cwd.join(".claude").join("settings.local.json"));
    files.iter().any(|file| {
        let Ok(bytes) = std::fs::read(file) else { return false };
        let Ok(json) = serde_json::from_slice::<Value>(&bytes) else { return false };
        match json.get("env").and_then(|env| env.get(TOOL_SEARCH_ENV)).unwrap_or(&Value::Null) {
            Value::Null => false,
            Value::String(v) => !matches!(v.trim(), "true" | "1"),
            Value::Bool(on) => !on,
            Value::Number(n) => n.as_u64() != Some(1),
            _ => true,
        }
    })
}

/// Whether env names no endpoint besides Anthropic's. A route (`routes::SCRUBBED`)
/// or profile router may drop deferred tools (`tool_reference`): code mode.
pub fn own_provider(env: &BTreeMap<String, String>) -> bool {
    let set = |key: &str| env.get(key).is_some_and(|v| !v.trim().is_empty());
    let anthropic = env.get("ANTHROPIC_BASE_URL").is_none_or(|url| {
        let host = url.split("://").nth(1).unwrap_or(url).split(['/', ':']).next().unwrap_or("");
        url.trim().is_empty() || host == "anthropic.com" || host.ends_with(".anthropic.com")
    });
    anthropic
        && !set("OPENAI_BASE_URL")
        && !set("CLAUDE_CODE_USE_BEDROCK")
        && !set("CLAUDE_CODE_USE_VERTEX")
        && !set("CLAUDE_CODE_USE_FOUNDRY")
}

/// On if unset (set in `hub/spawn.rs`), `true` or `1`. `auto` counts as off.
pub fn tool_search_on(env: &BTreeMap<String, String>) -> bool {
    env.get(TOOL_SEARCH_ENV).is_none_or(|v| matches!(v.trim(), "true" | "1"))
}

/// Claude Code (or via ACP): gets [`TOOL_SEARCH_ENV`].
pub fn is_claude_code(name: &str, profile: &crate::config::HarnessProfile) -> bool {
    profile.kind == crate::config::HarnessKind::ClaudeStdio
        || crate::config::derive_family(name, profile).starts_with("claude")
}

/// `gh` auth/host env for `pr_state` (`gh_env`).
pub(crate) const GH_ENV: [&str; 6] = [
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "GH_CONFIG_DIR",
    "GH_HOST",
    "GH_ENTERPRISE_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN",
];

/// The agent's [`GH_ENV`]: the profile's literal value, else `every_child`'s
/// (`loginEnvAllow`, vault, machine). Never the daemon's env (`login_env::allowed`
/// gates tokens) nor a `${env:...}`/keychain reference.
pub(crate) fn gh_env(
    session_env: &BTreeMap<String, String>,
    every_child: impl FnOnce() -> Vec<(String, String)>,
) -> Vec<(String, String)> {
    let child = every_child();
    GH_ENV
        .iter()
        .filter_map(|&key| {
            // Profile key wins; a reference drops it.
            let value = match session_env.get(key) {
                Some(v) => (!v.contains("${")).then(|| v.clone()),
                None => child.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.clone()),
            };
            value.filter(|v| !v.is_empty()).map(|v| (key.to_owned(), v))
        })
        .collect()
}

/// [`acp_servers_with`] over [`current`], none if [`left_out`]; [`takes_http`]
/// agents use `mcp_gateway.rs`.
pub fn acp_servers_for(
    remote_origin: bool,
    env: &BTreeMap<String, String>,
    session_id: &str,
    all_tools: bool,
    http: bool,
    cwd: &Path,
    codex: Option<CodexLaunch<'_>>,
) -> Value {
    if left_out(remote_origin, env, &[]) {
        return json!([]);
    }
    let tools = acp_tools_with(current(), env, session_id, all_tools, codex);
    let tools = if http { tools.via_gateway(session_id, cwd) } else { tools };
    let servers = tools.acp_servers();
    // Shared: run once (`mcp_pool.rs`).
    #[cfg(unix)]
    let servers = match (codex, servers) {
        (Some(_), Value::Array(mut list)) => {
            let taken = list.iter().filter_map(|s| s["name"].as_str().map(str::to_owned)).collect();
            let home = crate::config::home();
            list.extend(shared_servers::codex(env, cwd, &taken, &home, session_id));
            Value::Array(list)
        }
        (_, servers) => servers,
    };
    servers
}

/// The person's stdio `cmux` entry plus env keys, for a Codex chat whose `servers` lack
/// cmux's own `cmux` (off, HTTP rule, remote start): `{"cmux": {command, args, env:
/// {CMUX_AGENT_SESSION, CMUX_AGENT_TOOLS_ANSWER}}}`, sent via `_meta.cmux.mcpServerEntry`.
/// Command/args are Codex's own ([`persons_cmux_entry`]). Codex's stdio env allowlist would
/// make `cmux mcp serve` refuse as outside cmux (`cli/mcp.rs` `refusal`). Answer: `off` if
/// cut off, else `TOOLS_ANSWER_ENV`, else this machine's; in the pool key (`hub/pool`).
/// `None` without a stdio answer.
pub fn person_entry_env(
    servers: &Value,
    launch: CodexLaunch<'_>,
    env: &BTreeMap<String, String>,
    session_id: &str,
) -> Option<Value> {
    let gives_cmux =
        servers.as_array().is_some_and(|list| list.iter().any(|s| s["name"] == CMUX_SERVER));
    if gives_cmux {
        return None;
    }
    let crate::codex_cmux_entry::CmuxEntry::Stdio { command, args } =
        persons_cmux_entry(launch, env)
    else {
        return None;
    };
    // Cut off: the person's entry is off too.
    let answer = match env.get(TOOLS_ANSWER_ENV).map(String::as_str) {
        _ if cut_off(env) => "off",
        Some("on") => "on",
        Some(_) => "off",
        None if agents_get_cmux(crate::user_settings::text().as_deref()) => "on",
        None => "off",
    };
    // Codex's entry plus keys; never keys without a command.
    Some(json!({CMUX_SERVER: {
        "command": command,
        "args": args,
        "env": {AGENT_SESSION_ENV: session_id, TOOLS_ANSWER_ENV: answer},
    }}))
}

/// The person's `cmux` entry for a Codex `launch`, as `codex_cmux_entry::resolve` answers
/// it: program (`CODEX_PATH`, else argv's), config options, folder, child env with references
/// resolved (`login_env::effective_for`). An ACP adapter asks this machine's Codex
/// (`managed_codex::codex_binary`) with no options. Asked once per start (`CodexLaunch::answer`),
/// never across starts, so config edits count next start; timing logged. Run via
/// [`warm_codex_answer`].
///
/// With `session_manifest.rs` on, a start, wake or fork carrying `session_manifest::CODEX_ENV`
/// (never passed on) reuses it while `codex_cmux_entry::fingerprint` matches; else asks.
pub fn persons_cmux_entry(
    launch: CodexLaunch<'_>,
    env: &BTreeMap<String, String>,
) -> crate::codex_cmux_entry::CmuxEntry {
    persons_cmux_entry_under(crate::session_manifest::on(), launch, env)
}

/// [`persons_cmux_entry`] under an explicit session manifest switch.
pub(crate) fn persons_cmux_entry_under(
    on: bool,
    launch: CodexLaunch<'_>,
    env: &BTreeMap<String, String>,
) -> crate::codex_cmux_entry::CmuxEntry {
    use crate::codex_cmux_entry::CmuxEntry;
    let ask = || {
        let mut env = env.clone();
        let recorded = crate::session_manifest::take_codex(&mut env);
        let unsure = |entry| Asked { entry, record: None };
        if crate::config::profiles::has_env_refs(&env)
            && crate::config::profiles::resolve_env_refs(
                &mut env,
                &crate::login_env::reference_var,
                &crate::config::profiles::keychain_lookup,
            )
            .is_err()
        {
            return unsure(CmuxEntry::Unknown);
        }
        let effective = crate::login_env::effective_for(Some("codex"), &env);
        let app_server = crate::codex_app_server::is_profile_launch(launch.argv);
        let program = if app_server {
            effective
                .get("CODEX_PATH")
                .filter(|p| !p.is_empty())
                .cloned()
                .or_else(|| launch.argv.first().cloned())
        } else {
            // The `codex` on the adapter's PATH, else the one this machine runs.
            effective
                .get("PATH")
                .and_then(|path| {
                    std::env::split_paths(path)
                        .map(|dir| dir.join("codex"))
                        .find(|file| file.is_file())
                        .map(|file| file.to_string_lossy().into_owned())
                })
                .or_else(crate::managed_codex::codex_binary)
        };
        let Some(program) = program.filter(|p| !p.is_empty()) else {
            return unsure(CmuxEntry::Unknown);
        };
        let args: Vec<std::ffi::OsString> = if app_server {
            launch.argv.iter().skip(1).map(std::ffi::OsString::from).collect()
        } else {
            Vec::new()
        };
        let child_env: Vec<(std::ffi::OsString, std::ffi::OsString)> =
            effective.iter().map(|(k, v)| (k.into(), v.into())).collect();
        // Digest before asking: a file changing mid-read makes the next digest differ.
        let key = if on {
            crate::codex_cmux_entry::fingerprint(
                std::path::Path::new(&program),
                &args,
                launch.cwd,
                &child_env,
            )
        } else {
            None
        };
        if let Some(record) = recorded.filter(|r| key.as_deref() == Some(r.key.as_str())) {
            tracing::info!(
                target: "acpmux::codex_cmux_entry",
                entry = ?record.entry,
                "codex mcp get cmux: the session manifest's answer"
            );
            return Asked { entry: record.entry(), record: Some(record) };
        }
        crate::session_manifest::count_codex_ask();
        let (entry, took) = crate::codex_cmux_entry::resolve(
            std::path::Path::new(&program),
            &args,
            launch.cwd,
            &child_env,
        );
        tracing::info!(
            target: "acpmux::codex_cmux_entry",
            ms = took.as_millis() as u64,
            entry = ?entry,
            "codex mcp get cmux"
        );
        let record = key.and_then(|key| crate::session_manifest::CodexRecord::of(key, &entry));
        Asked { entry, record }
    };
    match launch.answer {
        Some(cell) => cell.get_or_init(ask).entry.clone(),
        None => ask().entry,
    }
}

/// One [`persons_cmux_entry`] answer, plus its `session_manifest::CodexRecord` if sure.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Asked {
    pub entry: crate::codex_cmux_entry::CmuxEntry,
    pub record: Option<crate::session_manifest::CodexRecord>,
}

/// A start's [`Asked`], shared by tool rows, pool spec (and spare),
/// `session/new` or `session/load`.
pub type CodexAnswer = std::sync::Arc<std::sync::OnceLock<Asked>>;

/// A [`CodexAnswer`] reused only for the same launch (folder, argv, env); never across starts.
#[derive(Clone, Debug)]
pub struct AskedFor {
    pub cwd: std::path::PathBuf,
    pub argv: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub answer: CodexAnswer,
}

impl AskedFor {
    /// The answer, when it was asked for exactly this launch.
    pub fn for_launch(
        &self,
        cwd: &Path,
        argv: &[String],
        env: &BTreeMap<String, String>,
    ) -> Option<CodexAnswer> {
        (self.cwd == cwd && self.argv == argv && &self.env == env).then(|| self.answer.clone())
    }
}

/// Fills `answer` ([`persons_cmux_entry`]) on a blocking thread, off the runtime;
/// no-op once answered.
pub async fn warm_codex_answer(
    cwd: &Path,
    argv: &[String],
    env: &BTreeMap<String, String>,
    answer: &CodexAnswer,
) {
    if answer.get().is_some() {
        return;
    }
    let (cwd, argv, env, answer) = (cwd.to_owned(), argv.to_vec(), env.clone(), answer.clone());
    let _ = tokio::task::spawn_blocking(move || {
        persons_cmux_entry(CodexLaunch { cwd: &cwd, argv: &argv, answer: Some(&answer) }, &env);
    })
    .await;
}

/// Cut off from cmux's tools: [`SWITCH_ENV`]`=0` or a [`SERVERS_ENV`] list without `cmux`.
/// The person's own `cmux` entry then answers `off` ([`person_entry_env`]; `hub/spawn.rs`).
pub fn cut_off(env: &BTreeMap<String, String>) -> bool {
    let kept = env.get(SERVERS_ENV).map(|v| v.trim()).filter(|v| !v.is_empty());
    env.get(SWITCH_ENV).is_some_and(|v| v == "0")
        || kept.is_some_and(|keep| !keep.split(',').any(|name| name.trim() == CMUX_SERVER))
}

/// Remote origin, no answer: `off` ([`TOOLS_ANSWER_ENV`]). Phone/Web chats get no cmux
/// servers ([`left_out`]), nor the person's `cmux`; another Mac's answer stays
/// (`hub/cmux_tools_answer.rs`).
pub fn remote_origin_answer(env: &mut BTreeMap<String, String>, remote_origin: bool) {
    if remote_origin {
        env.entry(TOOLS_ANSWER_ENV.to_owned()).or_insert_with(|| "off".to_owned());
    }
}

/// Sets `_meta.cmux.mcpServerEntry` from [`person_entry_env`].
pub fn send_person_entry_env(params: &mut Value, entry_env: Option<Value>) {
    let Some(entry_env) = entry_env else { return };
    if params.is_null() {
        *params = json!({});
    }
    // Params that are not an object carry no `_meta`; leave them as they are.
    let Some(root) = params.as_object_mut() else { return };
    let meta = root.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    let Some(meta) = meta.as_object_mut() else { return };
    let cmux = meta.entry("cmux").or_insert_with(|| json!({}));
    if !cmux.is_object() {
        *cmux = json!({});
    }
    if let Some(cmux) = cmux.as_object_mut() {
        cmux.insert("mcpServerEntry".to_owned(), entry_env);
    }
}

/// A Codex launch: folder, argv (program first, with config options), and `answer`
/// (kept per start; `None` asks each time).
#[derive(Clone, Copy, Debug)]
pub struct CodexLaunch<'a> {
    pub cwd: &'a Path,
    pub argv: &'a [String],
    pub answer: Option<&'a CodexAnswer>,
}

/// `mcpServers` from `tools`; `all_tools` from [`lists_all_tools`]. With `codex`,
/// these merge into the person's same-named entries; an HTTP `cmux` would get a command
/// and url, which Codex refuses ([`without_cmux_beside_an_http_entry`]).
pub fn acp_servers_with(
    tools: AgentTools,
    env: &BTreeMap<String, String>,
    session_id: &str,
    all_tools: bool,
    codex: Option<CodexLaunch<'_>>,
) -> Value {
    acp_tools_with(tools, env, session_id, all_tools, codex).acp_servers()
}

/// [`acp_servers_with`]'s servers before they become `mcpServers`.
fn acp_tools_with(
    tools: AgentTools,
    env: &BTreeMap<String, String>,
    session_id: &str,
    all_tools: bool,
    codex: Option<CodexLaunch<'_>>,
) -> AgentTools {
    let tools = tools.scoped(env);
    let tools = match codex {
        Some(launch) => tools.without_cmux_beside_an_http_entry(launch, env),
        None => tools,
    };
    tools.for_session(session_id).listing(all_tools).folded()
}

/// Codex by recorded family, else `profile`'s (old builds record none).
pub fn is_codex(
    meta: &crate::store::SessionMeta,
    profile: Option<&crate::config::HarnessProfile>,
) -> bool {
    meta.family
        .clone()
        .or_else(|| profile.map(|p| crate::config::derive_family(&meta.harness, p)))
        .is_some_and(|family| family.starts_with("codex"))
}

/// Extra Claude Code flags (MCP config in [`mcp_config_path`], never argv), plus acpmux
/// servers' instructions ([`AgentTools::instructions_in_prompt`]) for the caller's
/// [`append_system_prompt`].
pub fn claude_args_for(
    remote_origin: bool,
    env: &BTreeMap<String, String>,
    args: &[String],
    session_id: &str,
    cwd: &Path,
) -> (Vec<String>, Option<String>) {
    let (args, prompt, _) = claude_args_and_hooks_for(remote_origin, env, args, session_id, cwd);
    (args, prompt)
}

/// cmux's plugin also gates stream hooks.
pub(crate) fn claude_args_and_hooks_for(
    remote_origin: bool,
    env: &BTreeMap<String, String>,
    args: &[String],
    session_id: &str,
    cwd: &Path,
) -> (Vec<String>, Option<String>, bool) {
    // Strict mode or remote origin: no project servers.
    let strict = args.iter().any(|a| a == "--strict-mcp-config");
    let project_servers =
        if remote_origin || strict { Map::new() } else { project_servers_at_head(env, cwd) };
    // Shared run once (`mcp_pool.rs`); checkout-wrapped stay wrapped.
    #[cfg(unix)]
    let shared = if remote_origin || strict {
        Map::new()
    } else {
        let taken = project_servers.keys().cloned().collect();
        shared_servers::claude(env, cwd, &taken, &crate::config::home(), session_id)
    };
    #[cfg(not(unix))]
    let shared = Map::new();
    let mut prompt = None;
    let tools = if left_out(remote_origin, env, args) {
        if project_servers.is_empty() && shared.is_empty() {
            return (Vec::new(), None, false);
        }
        AgentTools::default()
    } else {
        let mut tools = current()
            .scoped(env)
            .for_session(session_id)
            // Tool search unless off, rerouted or code mode; a marked manifest answers.
            .listing(
                all_tools_opted_in(env)
                    && crate::session_manifest::claude_all_tools(env, || {
                        claude_lists_all_tools(env, cwd)
                    }),
            )
            .without_off(env)
            .fit_skills()
            .folded();
        if takes_appended_prompt(args) {
            prompt = tools.instructions_in_prompt();
        }
        tools.via_gateway(session_id, cwd)
    };
    let callbacks = tools.plugin_dir.is_some();
    let mut project_servers = project_servers;
    for (name, entry) in shared {
        // cmux's own server of a name keeps it.
        if !tools.servers.iter().any(|s| s.name == name) && !tools.http.contains_key(&name) {
            project_servers.entry(name).or_insert(entry);
        }
    }
    let args = AgentTools { project_servers, ..tools }
        .claude_args(&mcp_config_path(&crate::config::home(), session_id));
    (args, prompt, callbacks)
}

/// Claude Code's MCP instructions heading (2.1.330), kept as-is.
const INSTRUCTIONS_HEADING: &str = "# MCP Server Instructions\n\nThe following MCP servers have \
provided instructions for how to use their tools and resources:";

/// Whether `--append-system-prompt <text>` can grow: not the file or `=` form.
pub fn takes_appended_prompt(args: &[String]) -> bool {
    !args.iter().any(|a| a.starts_with("--append-system-prompt") && a != "--append-system-prompt")
}

/// Appends to the last `--append-system-prompt` (the only one used), else adds one.
pub fn append_system_prompt(args: &mut Vec<String>, text: &str) {
    let at = args.iter().rposition(|a| a == "--append-system-prompt").map(|i| i + 1);
    match at.and_then(|i| args.get_mut(i)) {
        Some(value) if !value.trim().is_empty() => *value = format!("{value}\n\n{text}"),
        Some(value) => *value = text.to_owned(),
        None => args.extend(["--append-system-prompt".to_owned(), text.to_owned()]),
    }
}

/// Project servers wrapped to wait while the checkout fills ([`project_mcp`]); none after.
fn project_servers_at_head(env: &BTreeMap<String, String>, cwd: &Path) -> Map<String, Value> {
    // A linked chat folder probes as the folder it names, as `wrapped` walks it.
    if !project_mcp::filling(&cwd.canonicalize().unwrap_or_else(|_| cwd.to_path_buf())) {
        return Map::new();
    }
    let Some(cmux) = project_mcp::cmux_program().filter(crate::peer_verbs::serves_mcp_lazy) else {
        tracing::warn!("agent tools: no cmux-tui beside acpmux; project MCP servers start at once");
        return Map::new();
    };
    project_mcp::wrapped(cwd, &project_mcp::Claude::of(env, cwd), &cmux, project_mcp::filling)
}

/// `<home>/run/mcp/<session>.json`: holds the agent token, so 0600 in 0700, never argv.
pub fn mcp_config_path(home: &Path, session_id: &str) -> PathBuf {
    let safe: String = session_id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect();
    home.join("run").join("mcp").join(format!("{safe}.json"))
}

/// Remove the session's MCP config when the session ends.
pub fn remove_mcp_config(home: &Path, session_id: &str) {
    let path = mcp_config_path(home, session_id);
    let _ = crate::home_fs::remove_file(crate::bg_hook::denied_path(&path));
    let _ = crate::home_fs::remove_file(path);
    crate::mcp_gateway::forget(home, session_id);
}

/// Nothing local decides Computer Use: control consent (`cli/cloud_join.rs`) is enforced
/// where calls run, so the tool list ignores it.
pub fn resolve(inputs: &Inputs) -> AgentTools {
    resolve_servers(inputs)
}

fn resolve_servers(inputs: &Inputs) -> AgentTools {
    if !inputs.enabled {
        return AgentTools::default();
    }
    let mut servers = Vec::new();
    let executable = |name: &str| {
        inputs.bin_dir.as_ref().map(|dir| dir.join(name)).filter(|path| is_executable(path))
    };
    if let Some(acpmux) = &inputs.acpmux {
        // Even off (worker refuses calls; tools stay once on). The bridge asks
        // cmux-tui per call.
        servers.push(McpServer {
            name: crate::computer_use::mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&[crate::computer_use::mcp::COMMAND]),
            env: vec![],
        });
    }
    if let (true, Some(acpmux)) = (inputs.secrets, &inputs.acpmux) {
        // `secret_mcp.rs`; `for_session` sets session and socket.
        servers.push(McpServer {
            name: crate::secret_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["secret-mcp"]),
            env: vec![],
        });
    }
    if let (true, Some(acpmux)) = (inputs.offers, &inputs.acpmux) {
        // offer_session (`offer_mcp.rs`): `for_session` names the session.
        servers.push(McpServer {
            name: crate::offer_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["offer-mcp"]),
            env: vec![],
        });
    }
    if let (true, Some(acpmux)) = (inputs.subsessions, &inputs.acpmux) {
        // `subsession_mcp.rs`: `for_session` adds id, token, socket.
        servers.push(McpServer {
            name: crate::subsession_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["subsession-mcp"]),
            env: vec![],
        });
    }
    if crate::cloud_repo_mcp::is_cloud_machine()
        && let Some(acpmux) = &inputs.acpmux
    {
        // Cloud-only; forwards the caller token to the bridge.
        servers.push(McpServer {
            name: crate::cloud_repo_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["repo-mcp"]),
            env: executable("cmux")
                .map(|path| ("CMUX_BIN".into(), path.to_string_lossy().into_owned()))
                .into_iter()
                .chain(
                    std::env::var("CMUX_SOCKET_PATH")
                        .ok()
                        .map(|path| ("CMUX_SOCKET_PATH".into(), path)),
                )
                .collect(),
        });
    }
    if let (true, Some(acpmux)) = (inputs.forum, &inputs.acpmux) {
        // `forum_mcp.rs` (hq#2570): acts as the session; only with [`Inputs::forum`].
        servers.push(McpServer {
            name: crate::forum_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["forum-mcp"]),
            env: vec![],
        });
    }
    if let Some(acpmux) = &inputs.acpmux {
        // `acpmux_mcp.rs`: messages sessions as this one; background tasks.
        servers.push(McpServer {
            name: crate::acpmux_mcp_names::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["acpmux-mcp"]),
            env: vec![],
        });
    }
    if let (true, Some(acpmux)) = (inputs.github, &inputs.acpmux) {
        // `github_mcp.rs`: the Cloud agent mints per-call tokens; empty env.
        servers.push(McpServer {
            name: crate::github_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["github-mcp"]),
            env: vec![],
        });
    }
    if let (true, true, Some(acpmux)) = (inputs.hosted, inputs.hosted_cloud, &inputs.acpmux) {
        // `hosted_mcp.rs` on Cloud: the machine agent adds its bearer.
        servers.push(McpServer {
            name: crate::hosted_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["hosted-mcp"]),
            env: vec![],
        });
    } else if inputs.hosted
        && let (Some(acpmux), Some(cmux)) = (&inputs.acpmux, executable("cmux"))
    {
        // `hosted_mcp.rs`: env has only the CLI path; the server fetches the token.
        servers.push(McpServer {
            name: crate::hosted_mcp::SERVER_NAME.into(),
            command: acpmux.exe.clone(),
            args: acpmux.args_lossy(&["hosted-mcp"]),
            env: vec![(
                crate::hosted_mcp::CMUX_BIN_ENV.into(),
                cmux.to_string_lossy().into_owned(),
            )],
        });
    }
    if let Some(lease) = &inputs.desktop_lease {
        // Leased desktops (`desktop-lease mcp`): `for_session` names the owner.
        servers.push(McpServer {
            name: DESKTOP_LEASE_SERVER.into(),
            command: lease.clone(),
            args: vec!["mcp".into()],
            env: std::env::var(DESKTOP_LEASE_SOCKET_ENV)
                .ok()
                .filter(|s| !s.is_empty())
                .map(|s| (DESKTOP_LEASE_SOCKET_ENV.to_owned(), s))
                .into_iter()
                .collect(),
        });
    }
    if let Some(cmux) = executable("cmux").filter(|cmux| cmux_mcp::serves_mcp(cmux))
        && !inputs.cmux_json.as_deref().is_some_and(mcp_disabled)
    {
        servers.push(cmux_server(&cmux, false, &crate::user_settings::resolved_path()));
    }
    if let Some(chief) = executable("optchat-chief")
        && inputs.cmux_json.as_deref().is_some_and(memory_enabled)
    {
        servers.push(McpServer {
            name: MEMORY_SERVER_NAME.into(),
            command: chief,
            args: vec!["agent-memory".into(), "mcp".into()],
            env: vec![],
        });
    }
    if let Some(chief) = executable("optchat-chief")
        && !inputs.cmux_json.as_deref().is_some_and(saved_servers_off)
    {
        servers.push(McpServer {
            name: SAVED_SERVERS_NAME.into(),
            command: chief,
            args: vec!["integrations".into(), "serve".into()],
            env: vec![],
        });
    }
    // Guidance off drops `cmux-chat` entirely.
    let chat_skill = crate::agent_guidance::Switches::current().claude;
    let plugin_dir =
        match materialize(&inputs.state_dir, |skill| chat_skill || skill != "cmux-chat") {
            Ok(dir) => Some(dir),
            Err(e) => {
                tracing::warn!("agent tools: the skills plugin was not written: {e:#}");
                None
            }
        };
    let user_plugin_dir = user_plugin(&inputs.state_dir);
    AgentTools {
        servers,
        plugin_dir,
        user_plugin_dir,
        displays: inputs.displays.clone(),
        cmux_for_agents: agents_get_cmux(inputs.cmux_json.as_deref()),
        project_servers: Map::new(),
        http: BTreeMap::new(),
        memory_follow: executable("optchat-chief")
            .filter(|_| crate::memory_follow::enabled(inputs.cmux_json.as_deref()) != Some(false)),
    }
}

impl AgentTools {
    /// Narrow to [`SERVERS_ENV`] servers and [`MCP_TOOLS_ENV`] tools. Per-workspace
    /// display mode gets no Computer Use (fail closed).
    pub fn scoped(mut self, session_env: &BTreeMap<String, String>) -> Self {
        // No `cmux` server once turned off ([`agents_get_cmux`]), except a Chief turn
        // (preset with its own `MCP_TOOLS_ENV`; `config/chief_builtins.rs`): the orchestrator
        // works only through those tools, so keeps it (decided 2026-11-14).
        // A remote Mac's chat uses `TOOLS_ANSWER_ENV`.
        let yes = match session_env.get(TOOLS_ANSWER_ENV).map(String::as_str) {
            Some("on") => true,
            Some(_) => false,
            None => self.cmux_for_agents,
        };
        if !yes && !session_env.contains_key(MCP_TOOLS_ENV) {
            self.servers.retain(|s| s.name != CMUX_SERVER);
        }
        // Followed memory keeps its owner (`memory_follow.rs`); before filtering.
        if let Some(followed) = crate::memory_follow::followed(session_env)
            && let Some(chief) = self.memory_follow.clone()
        {
            if !self.servers.iter().any(|s| s.name == MEMORY_SERVER_NAME) {
                self.servers.push(McpServer {
                    name: MEMORY_SERVER_NAME.into(),
                    command: chief,
                    args: vec!["agent-memory".into(), "mcp".into()],
                    env: vec![],
                });
            }
            let env = crate::memory_follow::server_env(&followed);
            for server in self.servers.iter_mut().filter(|s| s.name == MEMORY_SERVER_NAME) {
                let followed_key = |k: &str| {
                    k == crate::memory_follow::OWNER_ENV
                        || k == crate::memory_follow::OWNER_ARGS_ENV
                };
                server.env.retain(|(k, _)| !followed_key(k));
                server.env.extend(env.iter().cloned());
            }
        }
        let keep = session_env.get(SERVERS_ENV).map(|v| v.trim()).filter(|v| !v.is_empty());
        if let Some(keep) = keep {
            let keep: Vec<&str> = keep.split(',').map(str::trim).collect();
            self.servers.retain(|s| keep.contains(&s.name.as_str()));
        }
        // The chat's chosen hosted MCP servers (`hosted_mcp_select.rs`, the composer's Cloud
        // options): none chosen takes `cmux-hosted` out; else its server filters by the list.
        let hosted_env = crate::hosted_mcp_select::SESSION_SERVERS_ENV;
        if let Some(chosen) = session_env.get(hosted_env) {
            let selection = crate::hosted_mcp_select::Selection::parse(Some(chosen.as_str()));
            if selection.is_some_and(|s| !s.keeps_any()) {
                self.servers.retain(|s| s.name != crate::hosted_mcp::SERVER_NAME);
            }
            for server in
                self.servers.iter_mut().filter(|s| s.name == crate::hosted_mcp::SERVER_NAME)
            {
                server.env.retain(|(k, _)| k != hosted_env);
                server.env.push((hosted_env.to_owned(), chosen.clone()));
            }
        }
        let tools = session_env.get(MCP_TOOLS_ENV);
        let engine = session_env.get(CHIEF_ENGINE_ENV);
        let gh = if self.servers.iter().any(|s| s.name == crate::acpmux_mcp_names::SERVER_NAME) {
            gh_env(session_env, || crate::login_env::every_child_pairs(Some(session_env)))
        } else {
            Vec::new()
        };
        for server in &mut self.servers {
            server.env.retain(|(k, _)| k != MCP_TOOLS_ENV && k != CHIEF_ENGINE_ENV);
            if server.name == "cmux"
                && let Some(engine) = engine
            {
                server.env.push((CHIEF_ENGINE_ENV.to_owned(), engine.clone()));
            }
            // `pr_state` runs the agent's `gh`; Codex's env allowlist would drop its sign-in.
            if server.name == crate::acpmux_mcp_names::SERVER_NAME {
                server.env.retain(|(k, _)| !GH_ENV.contains(&k.as_str()));
                server.env.extend(gh.iter().cloned());
            }
            // `acpmux` too: folded, `cmux` filters; standalone, `acpmux_mcp::allowed`.
            if (server.name == "cmux" || server.name == crate::acpmux_mcp_names::SERVER_NAME)
                && let Some(tools) = tools
            {
                server.env.push((MCP_TOOLS_ENV.to_owned(), tools.clone()));
            }
        }
        if self.displays.is_some() {
            self.servers.retain(|s| s.name != crate::computer_use::mcp::SERVER_NAME);
        }
        self
    }

    /// Puts [`AGENT_SESSION_ENV`] in the cmux server's env: Codex allowlists stdio env.
    pub fn for_session(mut self, session_id: &str) -> Self {
        for server in &mut self.servers {
            // Kept across the reset: Cloud repo route and `acpmux`'s tool allowlist (`scoped`).
            let kept: Vec<_> = server
                .env
                .iter()
                .filter(|(k, _)| match server.name.as_str() {
                    crate::cloud_repo_mcp::SERVER_NAME => {
                        matches!(k.as_str(), "CMUX_BIN" | "CMUX_SOCKET_PATH")
                    }
                    crate::acpmux_mcp_names::SERVER_NAME => {
                        k == MCP_TOOLS_ENV || GH_ENV.contains(&k.as_str())
                    }
                    _ => false,
                })
                .cloned()
                .collect();
            server.env.retain(|(k, _)| k != AGENT_SESSION_ENV);
            if server.name == "cmux"
                || server.name == MEMORY_SERVER_NAME
                || server.name == SAVED_SERVERS_NAME
            {
                server.env.push((AGENT_SESSION_ENV.to_owned(), session_id.to_owned()));
            }
            if server.name == DESKTOP_LEASE_SERVER {
                server.env.retain(|(k, _)| k != DESKTOP_LEASE_OWNER_ENV);
                server.env.push((DESKTOP_LEASE_OWNER_ENV.to_owned(), session_id.to_owned()));
            }
            let session_env = match server.name.as_str() {
                crate::secret_mcp::SERVER_NAME => Some(crate::secret_mcp::SESSION_ENV),
                crate::offer_mcp::SERVER_NAME => Some(crate::offer_mcp::SESSION_ENV),
                crate::cloud_repo_mcp::SERVER_NAME => Some(crate::cloud_repo_mcp::SESSION_ENV),
                _ => None,
            };
            if session_env.is_some() {
                let socket = crate::config::socket_path().to_string_lossy().into_owned();
                server.env = vec![
                    (
                        session_env.unwrap_or(crate::subsession_mcp::SESSION_ENV).to_owned(),
                        session_id.to_owned(),
                    ),
                    ("ACPMUX_SOCKET".to_owned(), socket),
                    ("ACPMUX_HOME".to_owned(), home_env()),
                ];
            }
            // Acts as the session: caller token and socket (`hub/person.rs` (a)); a Claude
            // config with it is 0600 (`claude_args`).
            if server.name == crate::subsession_mcp::SERVER_NAME
                || server.name == crate::forum_mcp::SERVER_NAME
                || server.name == crate::acpmux_mcp_names::SERVER_NAME
                || server.name == crate::cloud_repo_mcp::SERVER_NAME
            {
                let socket = crate::config::socket_path().to_string_lossy().into_owned();
                server.env = vec![
                    (
                        session_env.unwrap_or(crate::subsession_mcp::SESSION_ENV).to_owned(),
                        session_id.to_owned(),
                    ),
                    ("ACPMUX_SOCKET".to_owned(), socket),
                    ("ACPMUX_HOME".to_owned(), home_env()),
                ];
                server.env.extend(
                    crate::person_tokens::caller_env(session_id)
                        .into_iter()
                        .map(|(k, v)| (k.to_owned(), v)),
                );
            }
            if server.name == crate::cloud_repo_mcp::SERVER_NAME {
                server.env.push(("ACPMUX_SESSION_ID".to_owned(), session_id.to_owned()));
            }
            if server.name == crate::computer_use::mcp::SERVER_NAME {
                // Session key, this daemon (peer links), cmux-tui daemon.
                server.env = vec![
                    (crate::computer_use::mcp::SESSION_ENV.to_owned(), session_id.to_owned()),
                    (
                        "ACPMUX_SOCKET".to_owned(),
                        crate::config::socket_path().to_string_lossy().into_owned(),
                    ),
                    ("ACPMUX_HOME".to_owned(), home_env()),
                ];
                let socket = std::env::var_os(crate::computer_use::client::DAEMON_SOCKET_ENV)
                    .filter(|s| !s.is_empty())
                    .map(std::path::PathBuf::from)
                    .or_else(app_daemon_socket);
                if let Some(socket) = socket {
                    server.env.push((
                        crate::computer_use::client::DAEMON_SOCKET_ENV.to_owned(),
                        socket.to_string_lossy().into_owned(),
                    ));
                }
            }
            server.env.extend(kept);
        }
        self
    }

    /// Tool rows (`hub/tools.rs`): MCP servers (`toggles`: toggleable) and, for `claude`,
    /// skills.
    pub fn tool_rows(&self, claude: bool, toggles: bool) -> Vec<crate::store::ToolRow> {
        let row = |id: String, name: &str, can_toggle: bool| crate::store::ToolRow {
            id,
            name: name.to_owned(),
            kind: "cmux".into(),
            source: "cmux".into(),
            enabled: true,
            can_toggle,
            status: None,
        };
        let mut rows: Vec<_> =
            self.servers.iter().map(|s| row(format!("mcp:{}", s.name), &s.name, toggles)).collect();
        if claude && self.plugin_dir.is_some() {
            let skills = SKILL_FILES
                .iter()
                .filter_map(|(p, _)| p.strip_suffix("/SKILL.md"))
                .filter(|n| self.lists_skill(n));
            rows.extend(skills.map(|n| row(format!("skill:{PLUGIN_NAME}:{n}"), n, false)));
        }
        rows
    }

    /// Uses skill `name`: [`SKILL_SERVERS`].
    pub fn lists_skill(&self, name: &str) -> bool {
        SKILL_SERVERS
            .iter()
            .find(|(skill, _)| *skill == name)
            .is_none_or(|(_, server)| self.servers.iter().any(|s| s.name == *server))
    }

    /// Plugin with only needed skills; call after `scoped`/`without_off`, before `folded`.
    /// Content-hashed beside the full one; chat skill as-is; unwritable keeps full.
    pub fn fit_skills(mut self) -> Self {
        let Some(dir) = &self.plugin_dir else { return self };
        if SKILL_FILES.iter().all(|(p, _)| self.lists_skill(skill_of(p))) {
            return self;
        }
        let Some(state_dir) = dir.parent() else { return self };
        let chat = dir.join("skills/cmux-chat").exists();
        let fit = materialize(state_dir, |skill| {
            (chat || skill != "cmux-chat") && self.lists_skill(skill)
        });
        match fit {
            Ok(fit) => self.plugin_dir = Some(fit),
            Err(e) => {
                tracing::warn!("agent tools: the fitted skills plugin was not written: {e:#}")
            }
        }
        self
    }

    /// `mcpServers` for an ACP `session/new`, `session/load` or `session/fork`.
    pub fn acp_servers(&self) -> Value {
        Value::Array(
            self.servers
                .iter()
                .map(|s| {
                    if let Some(at) = self.http.get(&s.name) {
                        let headers = [json!({"name": "Authorization", "value": at.authorization})];
                        return json!({"type": "http", "name": s.name, "url": at.url, "headers": headers});
                    }
                    let env: Vec<Value> =
                        s.env.iter().map(|(k, v)| json!({"name": k, "value": v})).collect();
                    json!({"name": s.name, "command": s.command, "args": s.args, "env": env})
                })
                .collect(),
        )
    }

    /// The cmux server lists every tool (`all`) or speaks code mode.
    pub fn listing(mut self, all: bool) -> Self {
        for server in self.servers.iter_mut().filter(|s| s.name == "cmux") {
            server.args.retain(|a| a != "--all-tools");
            if all {
                server.args.push("--all-tools".into());
            }
        }
        self
    }

    /// Drops `cmux` for a Codex chat whose person's `cmux` is HTTP ([`persons_cmux_entry`], as the
    /// `codex` shim does): Codex would refuse the merged entry. Also on doubt (no answer, or
    /// `CmuxEntry::skips`), with no env keys ([`person_entry_env`]). Silent; the person's server
    /// keeps the name, other servers stay standalone.
    pub fn without_cmux_beside_an_http_entry(
        mut self,
        launch: CodexLaunch<'_>,
        env: &BTreeMap<String, String>,
    ) -> Self {
        if persons_cmux_entry(launch, env).skips() {
            self.servers.retain(|s| s.name != CMUX_SERVER);
        }
        self
    }

    /// acpmux's unfolded servers' instructions as one prompt section, headed as Claude Code does;
    /// the servers then omit them ([`crate::tools_mcp::INSTRUCTIONS_IN_PROMPT_ENV`]). Claude
    /// Code 2.1.330 puts them past its last cached block (~1.7k tokens recached per chat);
    /// appended, they share the prefix. Text comes from server env only: byte-identical prompts.
    pub fn instructions_in_prompt(&mut self) -> Option<String> {
        let mut parts: Vec<(String, String)> = Vec::new();
        for server in &mut self.servers {
            if !crate::tools_mcp::owns(&server.name, &server.args) {
                continue;
            }
            let env = server.env.iter().cloned().collect();
            let Some(text) = crate::tool_env::sync_scope(env, || {
                crate::tools_mcp::instructions_of(&server.name)
            }) else {
                continue;
            };
            server.env.retain(|(k, _)| k != crate::tools_mcp::INSTRUCTIONS_IN_PROMPT_ENV);
            server.env.push((crate::tools_mcp::INSTRUCTIONS_IN_PROMPT_ENV.to_owned(), "1".into()));
            parts.push((server.name.clone(), text));
        }
        if parts.is_empty() {
            return None;
        }
        parts.sort();
        let sections: Vec<String> =
            parts.iter().map(|(name, text)| format!("## {name}\n{text}")).collect();
        Some(format!("{INSTRUCTIONS_HEADING}\n\n{}", sections.join("\n\n")))
    }

    /// Without the servers [`OFF_ENV`] names (the chat turned them off).
    pub fn without_off(mut self, env: &BTreeMap<String, String>) -> Self {
        if let Some(off) = env.get(OFF_ENV) {
            let off: Vec<&str> = off.split(',').map(str::trim).collect();
            self.servers.retain(|s| !off.contains(&s.name.as_str()));
        }
        self
    }

    /// The servers as one Claude Code MCP config, or `None` without servers.
    pub fn mcp_config(&self) -> Option<Value> {
        if self.servers.is_empty() && self.project_servers.is_empty() {
            return None;
        }
        let mut servers = Map::new();
        for s in &self.servers {
            if let Some(at) = self.http.get(&s.name) {
                let headers = json!({"Authorization": at.authorization});
                servers.insert(
                    s.name.clone(),
                    json!({"type": "http", "url": at.url, "headers": headers}),
                );
                continue;
            }
            let env: Map<String, Value> =
                s.env.iter().map(|(k, v)| (k.clone(), json!(v))).collect();
            servers.insert(
                s.name.clone(),
                json!({"type": "stdio", "command": s.command, "args": s.args, "env": env}),
            );
        }
        for (name, server) in &self.project_servers {
            servers.entry(name.clone()).or_insert_with(|| server.clone());
        }
        Some(json!({"mcpServers": servers}))
    }

    /// Flags: `--mcp-config <config_file>` (written here), a session plugin. Without
    /// servers the old file goes: `bg_hook.rs` reads it.
    pub fn claude_args(&self, config_file: &Path) -> Vec<String> {
        let mut args = Vec::new();
        // Each launch resets the hook's denied calls.
        let _ = crate::home_fs::remove_file(crate::bg_hook::denied_path(config_file));
        if self.servers.is_empty() && self.project_servers.is_empty() {
            let _ = crate::home_fs::remove_file(config_file);
        }
        if let Some(config) = self.mcp_config() {
            match write_private(config_file, config.to_string().as_bytes()) {
                Ok(()) => {
                    args.push("--mcp-config".into());
                    args.push(config_file.to_string_lossy().into_owned());
                }
                // No inline JSON (token in argv); drop the stale file for the hook.
                Err(e) => {
                    let _ = crate::home_fs::remove_file(config_file);
                    tracing::warn!(
                        "agent tools: MCP config {} not written, session gets no MCP servers: {e:#}",
                        config_file.display()
                    )
                }
            }
        }
        for dir in self.plugin_dir.iter().chain(&self.user_plugin_dir) {
            args.push("--plugin-dir".into());
            args.push(dir.to_string_lossy().into_owned());
        }
        args
    }
}

/// 0600 file, 0700 folder; temp then rename: claude never reads half.
#[cfg(unix)]
pub(crate) fn write_private(path: &Path, bytes: &[u8]) -> anyhow::Result<()> {
    // Never remakes a lost home (`config::mark_home_lost`); writes via the held folder (`home_fs`).
    crate::config::refuse_lost_home(path)?;
    let dir = path.parent().ok_or_else(|| anyhow::anyhow!("no parent folder"))?;
    crate::home_fs::create_dir_all(dir, 0o700)?;
    crate::home_fs::set_mode(dir, 0o700)?;
    // The copy of a writer stopped before its rename is removed by the next write.
    crate::config::write_atomic_checked(path, bytes)
}
/// Windows: the folder and the file owner-only (`owner_only.rs`).
#[cfg(windows)]
pub(crate) fn write_private(path: &Path, bytes: &[u8]) -> anyhow::Result<()> {
    crate::config::refuse_lost_home(path)?;
    let dir = path.parent().ok_or_else(|| anyhow::anyhow!("no parent folder"))?;
    crate::owner_only::create_dir_all(dir)?;
    crate::owner_only::restrict(dir)?;
    crate::config::write_atomic(path, bytes)
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
/// Windows has no execute bit: any file counts.
#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|m| m.is_file())
}

/// As `cmux mcp serve` (`cli/mcp/config.rs`): off only if `mcp.enabled` is set non-`true`;
/// missing/unreadable is on (`serve` reports it).
fn mcp_disabled(text: &str) -> bool {
    crate::user_settings::document(text)
        .and_then(|doc| doc.pointer("/mcp/enabled").cloned())
        .is_some_and(|v| !v.is_null() && v != Value::Bool(true))
}

/// Memory reads the user's files: on only if `agents.memory.enabled` is `true`.
fn saved_servers_off(text: &str) -> bool {
    crate::user_settings::document(text)
        .and_then(|doc| crate::user_settings::value(&doc, SAVED_SERVERS_SETTING))
        == Some(Value::Bool(false))
}

fn memory_enabled(text: &str) -> bool {
    crate::user_settings::document(text)
        .and_then(|doc| crate::user_settings::value(&doc, "agents.memory.enabled"))
        == Some(Value::Bool(true))
}

/// Skills as the `cmux-user` plugin; `None` if off, none, or copy failed (logged).
fn user_plugin(state_dir: &Path) -> Option<PathBuf> {
    use crate::agent_guidance as guidance;
    if !guidance::Switches::current().user_skills {
        return None;
    }
    let skills = guidance::user_skills(&guidance::user_skills_dir()?);
    guidance::materialize_user_plugin(state_dir, &skills)
        .inspect_err(|e| {
            tracing::warn!("agent tools: the user skills plugin was not written: {e:#}")
        })
        .ok()
        .flatten()
}

/// Built-in skills' plugin, once per hash (temp+rename). `keep`: `agents.guidance.claude`
/// drops `cmux-chat`; [`AgentTools::fit_skills`] missing servers'.
fn materialize(state_dir: &Path, keep: impl Fn(&str) -> bool) -> anyhow::Result<PathBuf> {
    let skill_files: Vec<&(&str, &str)> =
        SKILL_FILES.iter().filter(|(p, _)| keep(skill_of(p))).collect();
    let mut all = Vec::new();
    for (path, text) in &skill_files {
        all.extend_from_slice(path.as_bytes());
        all.push(0);
        all.extend_from_slice(text.as_bytes());
        all.push(0);
    }
    let hash = crate::sha256::sha256_hex(&all);
    let dir = state_dir.join(&hash[..16]);
    if dir.join(".claude-plugin/plugin.json").is_file() {
        return Ok(dir);
    }
    // Via the held folder (`home_fs`), not by path.
    crate::config::refuse_lost_home(state_dir)?;
    crate::home_fs::create_dir_all(state_dir, 0o777)?;
    let tmp = state_dir.join(format!(".tmp-{}", uuid::Uuid::now_v7()));
    let manifest = json!({
        "name": PLUGIN_NAME,
        "description": "cmux browser and computer use skills for agents cmux starts",
        "version": env!("CARGO_PKG_VERSION"),
    });
    let mut files = vec![(".claude-plugin/plugin.json".to_owned(), manifest.to_string())];
    files.extend(skill_files.iter().map(|(p, t)| (format!("skills/{p}"), (*t).to_owned())));
    for (path, text) in files {
        let file = tmp.join(path);
        if let Some(parent) = file.parent() {
            crate::home_fs::create_dir_all(parent, 0o777)?;
        }
        crate::home_fs::write_synced(&file, text.as_bytes())?;
    }
    match crate::home_fs::rename(&tmp, &dir) {
        Ok(()) => Ok(dir),
        // Another spawn wrote the same content first.
        Err(_) if dir.join(".claude-plugin/plugin.json").is_file() => {
            let _ = crate::home_fs::remove_dir_all(&tmp);
            Ok(dir)
        }
        Err(e) => {
            let _ = crate::home_fs::remove_dir_all(&tmp);
            Err(e.into())
        }
    }
}

/// `words` as single-quoted shell words.
pub(crate) fn quoted(words: &[String]) -> String {
    let quoted: Vec<String> =
        words.iter().map(|w| format!("'{}'", w.replace('\'', "'\\''"))).collect();
    quoted.join(" ")
}

fn home_env() -> String {
    crate::config::home().to_string_lossy().into_owned()
}

#[cfg(all(test, unix))]
#[path = "agent_tools_tests.rs"]
mod tests;

/// The fake Codex resolver other unit tests use (`agent_tools_tests.rs`).
#[cfg(all(test, unix))]
pub(crate) mod tests_support {
    pub(crate) use super::tests::{codex_answers, fake_codex};
}

/// Socket of the app's cmux-tui daemon (`CMUX_BUNDLE_ID`, `CMUX_TAG`),
/// for Computer Use without `CMUX_TUI_SOCKET`: [`BuildIdentity::app_session`]
/// or legacy `cmux-app` if adopted. Else the bridge asked `main`, which no app
/// runs. `None` outside an app.
fn app_daemon_socket() -> Option<std::path::PathBuf> {
    let var = |key: &str| std::env::var(key).ok().filter(|v| !v.trim().is_empty());
    let build = cmux_agent_pane_policy::build_identity::BuildIdentity::new(
        var("CMUX_BUNDLE_ID").as_deref(),
        var("CMUX_TAG").as_deref(),
    );
    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
    app_daemon_socket_for(&build, home.as_deref())
}

fn app_daemon_socket_for(
    build: &cmux_agent_pane_policy::build_identity::BuildIdentity,
    home: Option<&std::path::Path>,
) -> Option<std::path::PathBuf> {
    let session = crate::computer_use::daemon_socket::app_session(build, home)?;
    Some(cmux::raw::default_socket_path(&session))
}

#[cfg(test)]
#[path = "agent_tools_app_daemon_socket_tests.rs"]
mod app_daemon_socket_tests;
