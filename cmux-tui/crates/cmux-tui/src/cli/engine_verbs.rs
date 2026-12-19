//! The session-engine verbs plain `cmux` answers (see [`TOP_LEVEL_ENGINE_VERBS`]).

/// Session-engine verbs that also answer as a plain top-level `cmux` word: `cmux send` is
/// `cmux agent send` and `cmux inbox` is the engine's team inbox, one command grammar under
/// both names (Leo, 2026-11-25: "start renaming more things out of acpmu and into just plain
/// cmux"; 2026-11-29: "cmux and acpmux need to be able to talk to each other there should plenty
/// of aliases and stuff"), so an agent's `cmux last NAME` or `cmux who-else` is never "unknown
/// resource scope". A word here must not be a cmux scope or app verb; `cli_tests` checks it.
/// Generic words (`list`, `start`, `stop`, `kill`, `rename`, `exec`) stay cmux's, and words cmux
/// already answers (`ls`, `search`, `history`, `open`, `attach`, `move`, `run`, `status`, `log`,
/// `events`, `config`, `skill`, `session`, `machine`, `daemon`, `gc`) stay as they are.
pub(crate) const TOP_LEVEL_ENGINE_VERBS: &[&str] = &[
    "send",
    "prompt",
    "inbox",
    "review",
    "team-inbox",
    "new",
    "new-session",
    "ensure",
    "dispatch",
    "wait",
    "wait-for",
    "last",
    "reply",
    "info",
    "tail",
    "logs",
    "fork",
    "fork-run",
    "cancel",
    "answer",
    "allow",
    "deny",
    "pending",
    "notices",
    "resolve",
    "find",
    "who-else",
    "whoelse",
    "overlap",
    "watch",
    "bg",
    "race",
    "retry",
    "continue",
    "resume-here",
    "register",
    "listen",
    "archive",
    "unarchive",
    "ledger",
    "cost",
    "spend",
    "memory",
    "forum",
    "task",
    "pr-wait",
    "worktree",
    "briefs",
    "preset",
    "presets",
    "bead",
    "channel",
    "trigger",
    // `cmux mac grants` / `cmux mac revoke ID`: the folders this Mac lets the person's other
    // machines read (acpmux `cli/mac_read_grants.rs`).
    "mac",
];

#[cfg(test)]
#[path = "engine_verbs_tests.rs"]
mod tests;
