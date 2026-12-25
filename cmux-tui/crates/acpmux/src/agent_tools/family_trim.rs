//! Per-family MCP server trimming for harnesses whose native tools overlap cmux's own MCP servers.

use super::AgentTools;

/// cmux MCP servers omitted for Antigravity (`agy acp`) sessions because Antigravity provides
/// native subagent and workflow orchestration (`invoke_subagent`, `define_subagent`,
/// `manage_subagents`, `send_message`, `run_workflow`):
/// - `cmux-subsessions` (`start_session`, `send_message`, `wait_for_sessions`, …) directly
///   competes with Antigravity's native subagent tools.
/// - `cmux-sessions` (`offer_session`, `suggest_tasks`) offers parallel sub-sessions and directs
///   the model to read them via `get_session` and `wait_for_sessions`.
///
/// cmux-unique capabilities (`cmux`, `acpmux`, `cmux-computer-use`, `cmux-secrets`, `cmux-hosted`,
/// `cmux-agent-memory`, `cmux-mcp`, `cmux-github`, `cmux-forum`, `cmux-repo`, `cmux-desktop`)
/// stay: `acpmux` provides essential cmux capabilities (`settings_ask`, `bg_*`, `machine_resize`,
/// `pr_state`, `move_chat`, `artifact_*`, etc.) that Antigravity lacks natively.
pub const ANTIGRAVITY_TRIMMED_SERVERS: [&str; 2] =
    [crate::subsession_mcp::SERVER_NAME, crate::offer_mcp::SERVER_NAME];

/// The cmux MCP server names omitted for harness family `family` because that harness provides
/// native equivalents ([`ANTIGRAVITY_TRIMMED_SERVERS`]).
pub fn trimmed_servers_for_family(family: &str) -> &'static [&'static str] {
    match family {
        "antigravity" => &ANTIGRAVITY_TRIMMED_SERVERS,
        _ => &[],
    }
}

/// The harness family of `meta`: its recorded family when non-empty, else derived from
/// `meta.harness` and `profile` (`config::derive_family`).
pub fn harness_family(
    meta: &crate::store::SessionMeta,
    profile: Option<&crate::config::HarnessProfile>,
) -> Option<String> {
    meta.family
        .as_deref()
        .filter(|f| !f.is_empty())
        .map(str::to_owned)
        .or_else(|| profile.map(|p| crate::config::derive_family(&meta.harness, p)))
}

/// Whether `meta`'s harness is Codex: its family as recorded, else as `profile` derives it (a
/// session an older build recorded has none). Its MCP servers become Codex config overrides
/// ([`super::acp_servers_for`]).
pub fn is_codex(
    meta: &crate::store::SessionMeta,
    profile: Option<&crate::config::HarnessProfile>,
) -> bool {
    harness_family(meta, profile).is_some_and(|family| family.starts_with("codex"))
}

impl AgentTools {
    /// Drops cmux MCP servers that overlap with `family`'s native tools
    /// ([`trimmed_servers_for_family`]). Call before [`AgentTools::folded`] so trimmed servers
    /// stay out of `cmux`'s `CMUX_MCP_UPSTREAMS` as well as standalone `mcpServers`.
    pub fn for_family(mut self, family: Option<&str>) -> Self {
        let Some(trimmed) = family.map(trimmed_servers_for_family).filter(|s| !s.is_empty()) else {
            return self;
        };
        self.servers.retain(|s| !trimmed.contains(&s.name.as_str()));
        self
    }
}

// Shard-gated for next-acpmux-test-shards (acpmux_tests_rest must follow test).
#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "family_trim_tests.rs"]
mod tests;
