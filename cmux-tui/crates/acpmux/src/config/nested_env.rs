//! The environment a daemon or agent started from inside a Claude Code session must not
//! inherit (moved out of `config.rs`).

/// Variables a Claude Code session plants for its own children: a
/// per-session API proxy and auth, hooks, and wrapper shims. A daemon or
/// agent launched from inside such a session must not inherit them, or its
/// Claude processes dial a proxy that dies with that session ("API Error:
/// Connection refused"). Applied only when `CLAUDECODE` is set, so a user's
/// own `ANTHROPIC_*` settings in a plain shell still pass through. The
/// person's own values for those keys, from the login shell (which runs
/// without them, `login_env.rs`), are put back: the child signs in the way
/// the person's terminal does.
pub fn scrub_nested_claude_env(cmd: &mut std::process::Command) {
    scrub_nested_claude_env_for(cmd, None);
}

/// Same, for a harness of `family` (its allow-list's login values go back).
pub fn scrub_nested_claude_env_for(cmd: &mut std::process::Command, family: Option<&str>) {
    for k in nested_claude_keys() {
        cmd.env_remove(k);
    }
    cmd.envs(crate::login_env::nested_overrides(family));
    cmd.env_remove(LAUNCH_CREDENTIAL_ENV);
    for key in CHIEF_CREDENTIAL_ENV {
        cmd.env_remove(key);
    }
}

/// The cmux terminal launch credential (plans/cmux-next/identity.md
/// section 2). It names the one terminal that started a process; acpmux, its
/// daemon, agents and hooks serve many terminals, so none of them carries it.
/// Both scrubs remove it from every child they prepare; an agent gets one
/// minted for its own session instead (`launch_credential.rs`).
pub const LAUNCH_CREDENTIAL_ENV: &str = "CMUX_LAUNCH_CREDENTIAL";

/// A Chief host's credential and participant (optchat-chief: the token file
/// that binds as that Chief, `agent_mux` for the default Chief). The host
/// that starts a Chief home's acpmux is one Chief of many; the daemon serves
/// every Chief of the home and the person, so no child it starts carries
/// the starter's credential, not even through a preset (hq-6d 2026-10-14).
/// Both scrubs remove them from every child they prepare.
pub const CHIEF_CREDENTIAL_ENV: [&str; 2] = ["MUX_AGENT_TOKEN_FILE", "OPTCHAT_CHIEF_PARTICIPANT"];

/// Whether `key` is one a Claude Code session plants for its children.
pub fn is_nested_claude_key(key: &str) -> bool {
    key.starts_with("CLAUDE")
        || key.starts_with("ANTHROPIC_")
        || key.starts_with("CMUX_CLAUDE_")
        || key.starts_with("SUBROUTER_CLAUDE_")
        || key == "NODE_OPTIONS"
        || is_prompt_cache_key(key)
}

/// Claude Code's prompt-cache switches. A session's settings env puts them
/// in its process env, so its Bash children inherit them: an OptChat turn
/// that places its own cache marks runs with `DISABLE_PROMPT_CACHING=1`,
/// and an acpmux client run from that turn started the daemon with it
/// (2026-10-19). Every agent that daemon spawned then sent no cache marks
/// at all and paid its whole context uncached on every request. Only a
/// profile, preset or session that sets one of them passes it on.
pub(crate) fn is_prompt_cache_key(key: &str) -> bool {
    key.starts_with("DISABLE_PROMPT_CACHING")
        || key.starts_with("ENABLE_PROMPT_CACHING_1H")
        || key == "FORCE_PROMPT_CACHING_5M"
}

/// Values that name one turn or one session of the process that started
/// the daemon. A Chief turn's shell carries its turn's subrouter session key
/// and seal; an acpmux client run from that shell started the NIGHTLY
/// Chief's daemon with them (2026-10-19), and every agent it spawned
/// inherited what its preset did not set again: its subagents and
/// compactors held that turn's seal, meant for that turn's session alone
/// (`session_env.rs`). Per-session acpmux values
/// (`ACPMUX_*`, `CMUX_AGENT_SESSION`) are set again for each agent in
/// `agent/command.rs`; these have no per-agent value, so they are removed.
pub(crate) const TURN_SCOPED_ENV: [&str; 19] = [
    // `sr claude proxy` sends it as X-Subrouter-Session: one sticky account.
    "SUBROUTER_SESSION_KEY",
    // Its opt-in for acpmux to send that header itself (subrouter_session.rs).
    "SUBROUTER_SESSION_HEADER",
    // Codex's prompt-cache key, the same per-role key for Codex harnesses.
    "CODEX_PROMPT_CACHE_KEY",
    // A Chief turn's seal (session_env.rs): its turn session's alone.
    "OPTCHAT_TURN_SEAL",
    // The subagent preset's role flag.
    "OPTCHAT_SUBAGENT",
    // A stable Chief session's Chief (session_env.rs): its `cmux chief acp` alone.
    "CMUX_CHIEF_PARTICIPANT",
    // A Cloud chat's hosted MCP pick (session_env.rs, hosted_mcp_select.rs): that chat's alone.
    "CMUX_HOSTED_MCP_SERVERS",
    // A Chief subagent's task file (session_env.rs): that subagent's alone, so a daemon its shell
    // started never hands its task to every agent it runs.
    "CMUX_TASK_FILE",
    // A coding agent's mark for the commands its tools run.
    "AI_AGENT",
    // A terminal agent's answer to cmux's tools (the `claude` shim): a daemon its shell started
    // must not hold it over the live setting. A chat another Mac started gets its own in its
    // session env, applied after (`hub/cmux_tools_answer.rs`).
    "CMUX_AGENT_TOOLS_ANSWER",
    // A tool call's bound (leo-workspace tools/proc_env.py, glaeda-gh): the epoch second the call
    // and all it started should be gone, and the tool that set it. The fleet's orphan reaper ends a
    // process past it (exit 143), so a daemon a bounded command started handed it to every agent and
    // terminal, which died minutes later, also after a relaunch kept them.
    "CMUX_DEADLINE",
    "CMUX_DEADLINE_OWNER",
    // One command's wait cap (a caller sets these, 150 s, on a foreground wait it wants back
    // within a prompt cache's life). A daemon that command started
    // kept them, and so did every background task and agent it ran: 2026-11-27, a daemon
    // started from a capped `task-wait` call cut a background task (`cmux-gh wait pr ...
    // --timeout 2400`) to 150 s ("giving up after 150s with no change"), and handed every
    // task-wait in a task a deadline hours past.
    "GLAEDA_WAIT_CACHE_WARM_S",
    "TASK_WAIT_MAX_S",
    "TASK_WAIT_DEADLINE",
    // A Chief turn's tool scope (`agent_tools`: its preset's cmux tool list, its engine, the
    // folded servers and which servers it keeps): that turn's alone ([`CHIEF_TOOL_SCOPE_ENV`]).
    "CMUX_MCP_TOOLS",
    "CMUX_CHIEF_ENGINE",
    "CMUX_MCP_UPSTREAMS",
    "ACPMUX_AGENT_TOOL_SERVERS",
];

/// A Chief turn's tool scope, which a daemon must never hold as its own: a preset or a chat's
/// launch sets it per chat (`agent_tools::AgentTools::scoped`). On 2026-12-02 a daemon restarted
/// from a Chief turn's shell kept the turn's `CMUX_MCP_TOOLS`, and every chat of the machine (the
/// person's own and the Chief's subagents) then listed only the Chief's 39 cmux tools: no
/// `cmux_exec`, so no way to stop a background task. A start through the CLI drops them
/// ([`TURN_SCOPED_ENV`], `daemon/detached_spawn.rs`); a `daemon run` any other launcher started
/// with one of them runs itself again without them before anything else (`cli/entry.rs`,
/// [`daemon_start_scrub`]).
pub const CHIEF_TOOL_SCOPE_ENV: [&str; 4] =
    ["CMUX_MCP_TOOLS", "CMUX_CHIEF_ENGINE", "CMUX_MCP_UPSTREAMS", "ACPMUX_AGENT_TOOL_SERVERS"];

/// Return the Chief tool scope and Codex suggestion override to drop before
/// `daemon run` serves. Other commands keep them. In particular, `cmux mcp serve`
/// reads `CMUX_MCP_TOOLS` on purpose. The caller strips the program name and
/// any `acp` prefix from `args`.
pub fn daemon_start_scrub(
    args: &[std::ffi::OsString],
    env: impl IntoIterator<Item = std::ffi::OsString>,
) -> Vec<std::ffi::OsString> {
    if !crate::daemon_priority::is_daemon_run(args) {
        return Vec::new();
    }
    env.into_iter()
        .filter(|k| {
            CHIEF_TOOL_SCOPE_ENV.iter().any(|only| k.as_os_str() == *only)
                // Drop the override before the login shell supplies the person's own value.
                || k.to_str().is_some_and(is_chief_suggestion_override)
        })
        .collect()
}

/// The `GIT_*` settings a person exports for every git they run (how it reaches a remote, its
/// pager, its certificates): kept. Every other `GIT_*` is one process's git context.
const PERSON_GIT_ENV: [&str; 8] = [
    "GIT_SSH",
    "GIT_SSH_COMMAND",
    "GIT_SSH_VARIANT",
    "GIT_TERMINAL_PROMPT",
    "GIT_PAGER",
    "GIT_SSL_CAINFO",
    "GIT_SSL_CAPATH",
    "GIT_ASKPASS",
];

/// Whether `key` is one process's git context: what git sets for the hook or alias it runs
/// (`GIT_INDEX_FILE`, `GIT_DIR`, `GIT_PREFIX`, `GIT_EXEC_PATH`), a test's sandbox
/// (`GIT_CONFIG_GLOBAL`, `GIT_CONFIG_COUNT`/`KEY_n`/`VALUE_n`, `GIT_CONFIG_PARAMETERS`,
/// `GIT_AUTHOR_*`, `GIT_COMMITTER_*`), or a git wrapper's recursion marks (`LANE_GIT_GUARD_*`).
/// 2026-12-10: a commit's prepare-commit-msg hook asked `acpmux info` while the daemon was
/// down; that call started the daemon with the hook's env, and every chat it resumed got
/// `GIT_INDEX_FILE=.git/index` (each git in a linked worktree failed "index file open failed:
/// Not a directory"), the caller's deleted `GIT_CONFIG_GLOBAL` and its test author.
pub fn is_git_process_key(key: &str) -> bool {
    let git = key.starts_with("GIT_") && !PERSON_GIT_ENV.contains(&key);
    git || key.starts_with("LANE_GIT_GUARD_")
}

/// A shared terminal owner or daemon can start in a Chief shell. Detect
/// the preset's opt-out before either drops its cache key. A person's own
/// export outside Chief survives, including one with a custom cache key.
fn is_chief_suggestion_override(key: &str) -> bool {
    key == super::chief_builtins::CODEX_SUGGESTIONS_ENV
        && std::env::var_os(key).is_some_and(|v| v == "false")
        && std::env::var("CODEX_PROMPT_CACHE_KEY")
            .is_ok_and(|key| super::chief_builtins::is_chief_codex_cache_key(&key))
}

/// Check whether `key` belongs to the starter's turn, session or process.
/// Collect the matches before removing any keys so the Chief marker remains visible.
pub fn is_caller_scoped_key(key: &str) -> bool {
    is_prompt_cache_key(key)
        || TURN_SCOPED_ENV.contains(&key)
        || is_git_process_key(key)
        || is_chief_suggestion_override(key)
}

/// The caller-scoped keys in this process's own environment
/// ([`is_caller_scoped_key`]). Neither the daemon nor an agent inherits them,
/// whoever started it; an agent's profile, preset and session env are
/// applied after this removal, so a value set on purpose still wins.
pub(crate) fn inherited_caller_scoped_keys() -> Vec<std::ffi::OsString> {
    std::env::vars_os()
        .map(|(k, _)| k)
        .filter(|k| is_caller_scoped_key(&k.to_string_lossy()))
        .collect()
}

/// The keys `scrub_nested_claude_env` removes from the daemon's own
/// environment (none outside a Claude Code session).
pub(crate) fn nested_claude_keys() -> Vec<std::ffi::OsString> {
    if std::env::var_os("CLAUDECODE").is_none() {
        return Vec::new();
    }
    std::env::vars_os()
        .map(|(k, _)| k)
        .filter(|k| is_nested_claude_key(&k.to_string_lossy()))
        .collect()
}

/// Same, for cmux-process's builder (the daemon a command starts, `daemon/detached_spawn.rs`).
pub fn scrub_nested_claude_env_process(cmd: &mut cmux_process::Command) {
    for k in nested_claude_keys() {
        cmd.env_remove(k);
    }
    cmd.envs(crate::login_env::nested_overrides(None));
    cmd.env_remove(LAUNCH_CREDENTIAL_ENV);
    for key in CHIEF_CREDENTIAL_ENV {
        cmd.env_remove(key);
    }
}

/// Same, for tokio's process builder.
pub fn scrub_nested_claude_env_tokio(cmd: &mut tokio::process::Command) {
    scrub_nested_claude_env_tokio_for(cmd, None);
}

/// Same, for a harness of `family`: the login values put back are those of
/// that family's allow-list (`login_env::allowed`).
pub fn scrub_nested_claude_env_tokio_for(cmd: &mut tokio::process::Command, family: Option<&str>) {
    for k in nested_claude_keys() {
        cmd.env_remove(k);
    }
    cmd.envs(crate::login_env::nested_overrides(family));
    cmd.env_remove(LAUNCH_CREDENTIAL_ENV);
    for key in CHIEF_CREDENTIAL_ENV {
        cmd.env_remove(key);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "nested_env_tests.rs"]
mod tests;
