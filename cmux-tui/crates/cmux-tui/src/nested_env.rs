//! Environment rules the old agent daemon owned and cmux-tui still applies (moved out of
//! acpmux `config/nested_env.rs` and `config.rs`): which keys a child must not inherit from
//! the process that started it, and the legacy node home folder.

use std::path::PathBuf;

/// A Chief host's credential and participant (optchat-chief: the token file that binds as that
/// Chief, `agent_mux` for the default Chief). No child carries the starter's credential.
pub(crate) const CHIEF_CREDENTIAL_ENV: [&str; 2] =
    ["MUX_AGENT_TOKEN_FILE", "OPTCHAT_CHIEF_PARTICIPANT"];

/// Whether `key` is one a Claude Code session plants for its children.
pub(crate) fn is_nested_claude_key(key: &str) -> bool {
    key.starts_with("CLAUDE")
        || key.starts_with("ANTHROPIC_")
        || key.starts_with("CMUX_CLAUDE_")
        || key.starts_with("SUBROUTER_CLAUDE_")
        || key == "NODE_OPTIONS"
        || is_prompt_cache_key(key)
}

/// Claude Code's prompt-cache switches. A session's settings env puts them in its process env,
/// so its Bash children inherit them; only a profile, preset or session that sets one passes
/// it on.
fn is_prompt_cache_key(key: &str) -> bool {
    key.starts_with("DISABLE_PROMPT_CACHING")
        || key.starts_with("ENABLE_PROMPT_CACHING_1H")
        || key == "FORCE_PROMPT_CACHING_5M"
}

/// Values that name one turn or one session of the process that started a daemon: they have
/// no per-agent value, so a daemon and its children never inherit them.
const TURN_SCOPED_ENV: [&str; 13] = [
    "SUBROUTER_SESSION_KEY",
    "SUBROUTER_SESSION_HEADER",
    "CODEX_PROMPT_CACHE_KEY",
    "OPTCHAT_TURN_SEAL",
    "OPTCHAT_SUBAGENT",
    "CMUX_CHIEF_PARTICIPANT",
    "AI_AGENT",
    "CMUX_AGENT_TOOLS_ANSWER",
    "CMUX_DEADLINE",
    "CMUX_DEADLINE_OWNER",
    "GLAEDA_WAIT_CACHE_WARM_S",
    "TASK_WAIT_MAX_S",
    "TASK_WAIT_DEADLINE",
];

/// Whether `key` belongs to the starter's turn or session alone: the prompt-cache switches and
/// [`TURN_SCOPED_ENV`].
pub(crate) fn is_caller_scoped_key(key: &str) -> bool {
    is_prompt_cache_key(key) || TURN_SCOPED_ENV.contains(&key)
}

/// The legacy node home with no app identity: `ACPMUX_HOME`, else `~/.acpmux`. Prefer
/// `crate::node_home::path` where the app build is known.
pub(crate) fn legacy_home() -> PathBuf {
    if let Some(home) = std::env::var_os("ACPMUX_HOME").filter(|home| !home.is_empty()) {
        return PathBuf::from(home);
    }
    std::env::var_os("HOME").map_or_else(|| PathBuf::from("."), PathBuf::from).join(".acpmux")
}
