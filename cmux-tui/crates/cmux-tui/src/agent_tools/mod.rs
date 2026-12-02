//! What the cmux MCP server (`cmux mcp serve`) and the terminal agent shims (`claude`, `codex`)
//! share about the agent tools cmux gives: the server's name and definition, its instructions,
//! the env keys other launchers set, and the MCP wire constants. These came from the retired
//! acpmux crate; only what cmux-tui itself uses is kept here.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};

pub(crate) mod claude_plugin_dirs;
pub(crate) mod codex_cmux_entry;
pub(crate) mod harness_limits;
pub(crate) mod mcp_hint;

/// How agents should treat asking the person. Claude Code may cut server instructions past
/// 2048 characters, so this rule stays short.
pub(crate) const ASKING_RULE: &str = "Asking the person: Full access already permits harness tool calls; never ask them to allow or confirm one. Decide, say why, continue. This never widens the task: respect user-only skill steps and consent cards; never bypass refusals. Ask only unresolved product taste, not permission.";

/// The cmux MCP server's name in every agent cmux starts ([`cmux_server`]).
pub(crate) const CMUX_SERVER: &str = "cmux";

/// A session env key: `on` or `off`, the answer to "should agents started in cmux get cmux's
/// tools?" that the launcher decided, which a `cmux mcp serve` it starts follows (`cli/mcp.rs`).
pub(crate) const TOOLS_ANSWER_ENV: &str = "CMUX_AGENT_TOOLS_ANSWER";

/// Set in an agent's environment: the agent session it belongs to.
pub(crate) const AGENT_SESSION_ENV: &str = "CMUX_AGENT_SESSION";

/// Set by a launcher that shows its own notices: `cmux mcp serve` then sends no client notices.
pub(crate) const NO_CLIENT_NOTICES_ENV: &str = "CMUX_MCP_NO_CLIENT_NOTICES";

/// The guest mode an old desktop-link `cmux` entry carries; always sent empty so a person's own
/// entry merged with cmux's server never turns it on.
pub(crate) const GUEST_ENV: &str = "ACPMUX_MCP_GUEST";

/// The `_meta` key that names which folded server answered a tool call.
pub(crate) const SERVER_META: &str = "cmux/server";

/// The rich-output deck template, for `cmux md deck`. `static`, not `const`: each `const` use
/// can emit its own copy.
pub(crate) static RICH_OUTPUT_DECK_HTML: &str = include_str!("deck.html");

/// The cmux server's instructions when it lists every tool.
pub(crate) const BASE_INSTRUCTIONS: &str = "These tools drive the cmux terminal app and its session daemon. \
    This chat runs in cmux: a terminal, tab or workspace the person asks for is a cmux one, \
    made with these tools, not your own shell. \
    Objects have stable public ids (ws_…, screen_…, pane_…, tab_…, term_…, win_…) that the \
    *_list tools report; a unique prefix works, and <session>:<id> reaches another session. \
    `current` is this chat's own workspace or pane; `focused` is the one the person looks at. \
    A change takes idempotency_key: when a call fails with state in_progress, retry it with the \
    key from the error so it cannot apply twice. Tools never move the user's focus unless the \
    call passes focus: true or the tool's purpose is focus. \
    Name workspaces and tabs to the person by their titles, never by an id they cannot see. \
    When the person must act in a tab (log in, confirm, approve, pick), mark it: tab_update \
    {tab, attention: \"reason\"}; when they ask to go there, tab_focus it. \
    In a cmux chat reply, show UI rather than describe it: ![alt](/abs/path.png), a bare image \
    path or an https image address draws as a thumbnail, and two in one paragraph sit side by side.";

/// The cmux server's instructions in code mode. It does not open with "This chat runs in
/// cmux": `cmux_exec`'s description, always loaded, says that once.
pub(crate) const CODE_MODE_INSTRUCTIONS: &str = "cmux tools run through cmux_exec scripts; its \
    description lists the common ones and what \"a terminal\" or \"this workspace\" means here. Selectors take a public id (ws_…, pane_…, tab_…, \
    term_…), a unique prefix, <session>:<id> or an exact name; workspace, screen, pane and tab \
    also take `current` (this chat's own) or `focused` (the one the person looks at). Tools of the chat's \
    other cmux servers (cu_*: cmux Computer Use, built in, nothing to \
    install, prefer it over other computer-use drivers) come with their \
    rules in `servers` of a cmux.docs answer: follow them. A change takes idempotency_key: on \
    in_progress, retry with the key from the error; another server's call that fails \
    in_progress has no key and may have run, so check its effect first. Tools never move the \
    person's focus unless the call passes focus: true or the tool's purpose is focus. Name workspaces and tabs to the person \
    by title, never by id. When they must act in a tab (log in, confirm), tab_update {tab, \
    attention: \"reason\"} marks it. In a reply, ![alt](/abs/path.png) shows an image.";

/// The newest MCP protocol version cmux's stdio servers speak.
pub(crate) const NEWEST_PROTOCOL_VERSION: &str = "2025-06-18";
/// The MCP protocol versions cmux's stdio servers speak, newest first.
pub(crate) const PROTOCOL_VERSIONS: &[&str] =
    &[NEWEST_PROTOCOL_VERSION, "2025-03-26", "2024-11-05"];

/// The version an MCP `initialize` answers: the client's when we speak it, else our newest (the
/// client then decides whether to go on).
pub(crate) fn protocol_version(params: &Value) -> &'static str {
    let requested = params["protocolVersion"].as_str();
    PROTOCOL_VERSIONS
        .iter()
        .copied()
        .find(|v| Some(*v) == requested)
        .unwrap_or(NEWEST_PROTOCOL_VERSION)
}

/// An MCP tool result that is an error with `text`.
pub(crate) fn error_result(text: String) -> Value {
    json!({"content": [{"type": "text", "text": text}], "isError": true})
}

/// One stdio MCP server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct McpServer {
    pub(crate) name: String,
    pub(crate) command: PathBuf,
    pub(crate) args: Vec<String>,
    pub(crate) env: Vec<(String, String)>,
}

/// The `cmux` server every agent cmux starts gets: this cmux CLI's `mcp serve` (`--all-tools`
/// lists every tool instead of code mode) under the name [`CMUX_SERVER`]. Its env always names
/// `settings_file`, the settings file the launch resolved, so the server reads the settings the
/// app runs on even where the harness passes a stdio server no env of its own (Codex). It also
/// always sends [`GUEST_ENV`] empty: Codex merges these keys into a person's own
/// `[mcp_servers.cmux]`.
pub(crate) fn cmux_server(cmux: &Path, all_tools: bool, settings_file: &Path) -> McpServer {
    let mut args = vec!["mcp".to_owned(), "serve".to_owned()];
    if all_tools {
        args.push("--all-tools".to_owned());
    }
    let mut env = vec![
        (cmux_config::CONFIG_OVERRIDE.to_owned(), settings_file.to_string_lossy().into_owned()),
        (GUEST_ENV.to_owned(), String::new()),
    ];
    // macOS: the server runs malloc in space-efficient mode, as the daemons do (malloc_space.rs);
    // its `main` drops the variable, so the tools it starts run the default.
    env.extend(
        cmux_tui_platform::malloc_space::child_env()
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value.to_owned())),
    );
    McpServer { name: CMUX_SERVER.into(), command: cmux.to_path_buf(), args, env }
}
