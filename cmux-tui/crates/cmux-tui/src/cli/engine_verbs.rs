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
    "briefs",
    "preset",
    "presets",
    "bead",
    "channel",
    "trigger",
    // Every other engine command a person or agent types, so no acpmux word is "unknown resource
    // scope" in plain cmux (Leo, 2026-12-01: "for all of these acpmux things, do we have the
    // proper (when reasonable) cmux aliases for them/instructions for them? we ought to").
    "account",
    "audit-export",
    "bridge",
    "ci",
    "cli-agent",
    "compare",
    "defaults",
    "deliver",
    "desktop",
    "exec-router",
    "fetch",
    "gh-read",
    "gh-write",
    "group",
    "hand",
    "icon",
    "machine-auth",
    "machine-logout",
    "open-tab",
    "process",
    "restore",
    "role",
    "run-ask",
    "scorecard",
    "share-host",
    "succeed",
    "uniichat-agent",
    "worktree",
    "wt",
    "kill-session",
    "rename-session",
    "kill-server",
];

/// Engine commands that stay `cmux acp WORD` only: plumbing an agent never types (the gh shim's
/// `gh-content`, `gh-merged`), words too generic for cmux's root (`web`, `stdio`), and words cmux
/// already answers itself (`attach`, `ls`, `search`, `history`, `open`, `session`, `machine`,
/// `daemon`, `gc`, `skill`, `help`, `chats`, `board`, `care`, `harness`, `capabilities`) or whose
/// meaning differs there (`grep` is cmux `search`, `peer` is cmux `machine`). A new engine
/// command lands in [`TOP_LEVEL_ENGINE_VERBS`] or here; `engine_verbs_tests` checks every one.
pub(crate) const ENGINE_ONLY_WORDS: &[&str] = &[
    "gh-content",
    "gh-merged",
    "web",
    "stdio",
    "attach",
    "ls",
    "search",
    "history",
    "open",
    "session",
    "machine",
    "daemon",
    "gc",
    "skill",
    "help",
    "chats",
    "board",
    "care",
    "harness",
    "capabilities",
];

#[cfg(test)]
#[path = "engine_verbs_tests.rs"]
mod tests;
