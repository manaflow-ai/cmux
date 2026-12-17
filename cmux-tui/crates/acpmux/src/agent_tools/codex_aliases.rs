/// The agent session the cmux CLI and `cmux mcp serve` name as their caller
/// (`caller.agent_session`), so the app opens their tabs beside its chat.
pub const AGENT_SESSION_ENV: &str = "CMUX_AGENT_SESSION";
/// Stable identity aliases exported to tools such as `agent-identity`.
pub const AGENT_SESSION_ID_ENV: &str = "CMUX_AGENT_SESSION_ID";
pub const AGENT_HARNESS_ENV: &str = "CMUX_AGENT_HARNESS";

/// Caller ids an agent must not inherit from the daemon's own environment
/// (a daemon an agent started carries that agent's session too, and a
/// terminal Claude's answer to cmux's tools, [`super::TOOLS_ANSWER_ENV`]; a chat's own
/// answer comes from its session env, applied after).
pub const INHERITED_CALLER_ENV: [&str; 8] = [
    "CMUX_TUI_TERMINAL_ID",
    "CMUX_SURFACE_ID",
    "CMUX_TAB_ID",
    "CMUX_PANEL_ID",
    AGENT_SESSION_ENV,
    AGENT_SESSION_ID_ENV,
    AGENT_HARNESS_ENV,
    super::TOOLS_ANSWER_ENV,
];
