//! Settings this process reads from its environment and removes before any
//! thread starts, so no child it spawns inherits them.

use std::path::PathBuf;

use super::{CLOUD_TEMPLATE_ENV, CloudTemplateEnv};

/// Reads `CMUX_LINK_TOKEN_VERIFIER` into the link's once-only setting and
/// removes it from the process environment (cloud-client-contract.md 1.7,
/// G3/G4). Also takes the brain's tools socket (`CMUX_TUI_CHIEF_TOOLS_SOCKET`,
/// chief-inspect) the same way, so no shell, agent or hook the daemon spawns
/// learns the path.
///
/// # Safety
///
/// The caller must call this as the first statement of `main`, while no
/// other thread exists: removing an environment variable is unsound while
/// another thread can read the environment.
#[cfg(unix)]
pub(crate) unsafe fn take_link_token_from_env() {
    remember_chief_tools_socket();
    // The first-party app directory override is for this process only
    // (cx-e0cs): no shell, agent or server the daemon spawns inherits it.
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { cmux_tui_core::first_party_dir::take_from_process_env() };
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { take_launch_credential() };
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { cmux_link::token::take_from_process_env() };
    // SAFETY: as above.
    unsafe { cmux_tui_core::server::take_chief_tools_socket_from_env() };
    // SAFETY: as above.
    unsafe { cmux_tui_core::chief_brains::take_from_env() };
}

/// cmux-link and its token verifier exist only on unix; nothing to take.
///
/// # Safety
///
/// No requirement on these targets; `unsafe` keeps the call site identical
/// on every platform.
#[cfg(not(unix))]
pub(crate) unsafe fn take_link_token_from_env() {
    remember_chief_tools_socket();
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { cmux_tui_core::first_party_dir::take_from_process_env() };
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { take_launch_credential() };
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { cmux_tui_core::server::take_chief_tools_socket_from_env() };
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { cmux_tui_core::chief_brains::take_from_env() };
}

/// Read the Cloud template settings and remove them from this process's
/// environment, so no terminal host, shell, agent, or plugin it spawns
/// inherits them; then set a `cmux chat` start's Cloud credential. Must run
/// before any thread starts.
pub(crate) fn take_cloud_template_env() {
    const KEYS: [&str; 3] = [
        "CMUX_TUI_ADOPT_TEMPLATE_TERMINAL",
        "CMUX_TUI_TEMPLATE_BOUND_FILE",
        "CMUX_TUI_TEMPLATE_WORKSPACE_NAME",
    ];
    let settings = CloudTemplateEnv {
        adopt: std::env::var(KEYS[0]).is_ok_and(|value| value == "1"),
        bound_file: std::env::var_os(KEYS[1]).filter(|value| !value.is_empty()).map(PathBuf::from),
        workspace_name: std::env::var(KEYS[2]).ok().filter(|value| !value.is_empty()),
    };
    for key in KEYS {
        // SAFETY: called first in run_main, before this process starts any
        // thread, so no other thread can read the environment concurrently.
        unsafe { std::env::remove_var(key) };
    }
    let _ = CLOUD_TEMPLATE_ENV.set(settings);
    // `cmux chat --cloud-token-file|--cloud-token-stdin`: the Cloud credential set for this
    // process and its children before any thread starts (chat_start/cloud_token.rs). Arguments
    // that are not UTF-8 are no chat start's: nothing to read.
    #[cfg(unix)]
    if let Ok(args) =
        std::env::args_os().skip(1).map(|a| a.into_string()).collect::<Result<Vec<_>, _>>()
    {
        // SAFETY: as above: run_main's first statements, before this process starts any thread.
        unsafe { super::cli::chat_start::cloud_token::take_from_args(&args) };
    }
}

/// The `CMUX_TUI_CHIEF_TOOLS_SOCKET` this process started with, kept before
/// `take_link_token_from_env` removes it, so `server ensure` hands it to the
/// owner it spawns (OwnerSpec.chief_tools_socket): the variable is removed
/// from this process, so the owner would not inherit it.
static CHIEF_TOOLS_SOCKET: std::sync::OnceLock<Option<PathBuf>> = std::sync::OnceLock::new();

fn remember_chief_tools_socket() {
    let value = std::env::var_os("CMUX_TUI_CHIEF_TOOLS_SOCKET")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    let _ = CHIEF_TOOLS_SOCKET.set(value);
}

/// The terminal launch credential this process was started with
/// (plans/cmux-next/identity.md section 2). It names the one terminal that
/// started this process, so it is taken out of the environment at once: a
/// daemon, owner, TUI or helper this process starts never acts as that
/// terminal, and only the CLI sends it, to that terminal's own session.
static LAUNCH_CREDENTIAL: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();

/// # Safety
///
/// As [`take_link_token_from_env`]: no other thread may exist yet.
unsafe fn take_launch_credential() {
    let name = cmux_tui_core::launch_credential::LAUNCH_CREDENTIAL_ENV;
    let value = std::env::var(name).ok().filter(|value| !value.is_empty());
    // SAFETY: forwarded from this function's own contract (see # Safety).
    unsafe { std::env::remove_var(name) };
    let _ = LAUNCH_CREDENTIAL.set(value);
}

/// The launch credential this process was started with (see above).
pub(crate) fn launch_credential() -> Option<String> {
    LAUNCH_CREDENTIAL.get().cloned().flatten()
}

/// The brain tools socket this process was started with (see above).
pub(crate) fn chief_tools_socket() -> Option<PathBuf> {
    CHIEF_TOOLS_SOCKET.get().cloned().flatten()
}

/// Agent caller claims (cx-4nar). An owner an agent started (a Chief turn,
/// an acpmux session) must not pass them to a person's terminals in it, or
/// `--all-sessions` there refuses the person (cli/federation.rs
/// `agent_marker`). acpmux sets the first three in every agent (agent.rs
/// `spawn`); the Chief's turn env sets the owner socket (optchat-chief
/// cmux_env.rs), a route to the Chief's own owner; cmux-tasks reads the
/// principal, class and harness (owner.rs). The one list for both owner
/// starts: a detached owner drops them from its command
/// (local_owner.rs `configure_detached_owner_environment`), a foreground
/// owner from its own environment (`take_agent_caller_env`).
pub(crate) const AGENT_CALLER_ENV: [&str; 7] = [
    "ACPMUX_ENV",
    "ACPMUX_SESSION_ID",
    "ACPMUX_SESSION_NAME",
    "CMUX_CHIEF_OWNER_SOCKET",
    "CMUX_AGENT_PRINCIPAL",
    "CMUX_AGENT_CLASS",
    "CMUX_AGENT_HARNESS",
];

/// acpmux session variables beyond [`AGENT_CALLER_ENV`]: the session's token,
/// its token socket, temp folder and host nonce (`ACPMUX_SESSION_*`,
/// `ACPMUX_HOST_NONCE`), and acpmux's mark of the agent's session
/// (`CMUX_AGENT_SESSION`). `ACPMUX_HOME` and `ACPMUX_SOCKET` stay: they name
/// which acpmux a build uses (per-build isolation), not a session.
const ACPMUX_SESSION_PREFIX: &str = "ACPMUX_SESSION_";
/// `ACPMUX_CALLER_SUBAGENT` is the subagent mark acpmux puts in a background
/// task's env, so `acpmux` calls in it are named as that subagent.
/// `CMUX_AGENT_TOOLS_ANSWER` is a terminal agent's answer to cmux's tools (the
/// `claude` shim): an owner it started must not give it to every terminal.
const ACPMUX_SESSION_ENV: [&str; 4] = [
    "ACPMUX_HOST_NONCE",
    "CMUX_AGENT_SESSION",
    "ACPMUX_CALLER_SUBAGENT",
    "CMUX_AGENT_TOOLS_ANSWER",
];

/// Codex's marks of its own process: its sandbox (`CODEX_SANDBOX`,
/// `CODEX_SANDBOX_NETWORK_DISABLED`, any `CODEX_SANDBOX_*`) and its session
/// ids. They exist only inside a Codex session.
const CODEX_SESSION_PREFIX: &str = "CODEX_SANDBOX";
const CODEX_SESSION_ENV: [&str; 2] = ["CODEX_THREAD_ID", "CODEX_SESSION_ID"];

/// The calling agent's app control socket and its password. cmux sets no
/// value of its own for a terminal `agent start` opens (an app terminal gets
/// its app's own values in its launch env), so an owner an agent started
/// drops them: the password is a credential, and the path names the
/// caller's app. An owner a person started keeps them.
const CALLER_APP_SOCKET_ENV: [&str; 2] = ["CMUX_SOCKET_PASSWORD", "CMUX_SOCKET_PATH"];

/// Whether `key` marks its process as one an agent runs.
fn marks_agent_caller(key: &str) -> bool {
    AGENT_CALLER_ENV.contains(&key)
        || key.starts_with(ACPMUX_SESSION_PREFIX)
        || key.starts_with(CODEX_SESSION_PREFIX)
        || CODEX_SESSION_ENV.contains(&key)
        || matches!(key, "CLAUDECODE" | "AI_AGENT")
}

/// The environment keys of the agent that started an owner, from the names
/// in `env` (W5-R, bench round 4 A6): [`AGENT_CALLER_ENV`], the acpmux
/// session's own variables, a Chief turn's messaging credential
/// (`acpmux::config::CHIEF_CREDENTIAL_ENV`: `MUX_AGENT_TOKEN_FILE`,
/// `OPTCHAT_CHIEF_PARTICIPANT`), the starter's turn values acpmux never passes on
/// (`acpmux::config::is_caller_scoped_key`), and, when the starter runs inside
/// a Claude Code session (`CLAUDECODE`), what that session plants for its
/// children (`acpmux::config::is_nested_claude_key`: `CLAUDE*`, its
/// `ANTHROPIC_*` proxy and auth, ...). Every terminal an owner hosts inherits
/// its environment: a resumed Claude Code that kept them turned transcript
/// saving off, and the starter's messaging token and acpmux token reached a
/// process that is not the starter. The person's own values come back from
/// the login shell each terminal starts. Codex's sandbox mark and session
/// ids go too, and when an agent started the owner, the caller's app socket
/// and its password ([`CALLER_APP_SOCKET_ENV`]).
const CHIEF_CREDENTIAL_ENV: [&str; 2] = ["MUX_AGENT_TOKEN_FILE", "OPTCHAT_CHIEF_PARTICIPANT"];

fn is_prompt_cache_key(key: &str) -> bool {
    key.starts_with("DISABLE_PROMPT_CACHING")
        || key.starts_with("ENABLE_PROMPT_CACHING_1H")
        || key == "FORCE_PROMPT_CACHING_5M"
}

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

fn is_caller_scoped_key(key: &str) -> bool {
    is_prompt_cache_key(key) || TURN_SCOPED_ENV.contains(&key)
}

fn is_nested_claude_key(key: &str) -> bool {
    key.starts_with("CLAUDE")
        || key.starts_with("ANTHROPIC_")
        || key.starts_with("CMUX_CLAUDE_")
        || key.starts_with("SUBROUTER_CLAUDE_")
        || key == "NODE_OPTIONS"
        || is_prompt_cache_key(key)
}

pub(crate) fn agent_caller_keys<I, K>(env: I) -> Vec<K>
where
    I: IntoIterator<Item = K>,
    K: AsRef<std::ffi::OsStr>,
{
    let keys: Vec<K> = env.into_iter().collect();
    let inside_claude = keys.iter().any(|key| key.as_ref() == "CLAUDECODE");
    let agent_caller = keys.iter().any(|key| key.as_ref().to_str().is_some_and(marks_agent_caller));
    keys.into_iter()
        .filter(|key| {
            let Some(key) = key.as_ref().to_str() else { return false };
            AGENT_CALLER_ENV.contains(&key)
                || ACPMUX_SESSION_ENV.contains(&key)
                || key.starts_with(ACPMUX_SESSION_PREFIX)
                || key.starts_with(CODEX_SESSION_PREFIX)
                || CODEX_SESSION_ENV.contains(&key)
                || (agent_caller && CALLER_APP_SOCKET_ENV.contains(&key))
                || CHIEF_CREDENTIAL_ENV.contains(&key)
                || is_caller_scoped_key(key)
                || (inside_claude && is_nested_claude_key(key))
        })
        .collect()
}

/// Remove the agent caller claims ([`agent_caller_keys`]) from this process's
/// environment when it runs as a foreground owner (`server start`,
/// `--headless`, the interactive mux), so no terminal host, shell or hook it
/// spawns inherits them. The process acts for the person whose terminals it
/// hosts, not for the agent that started it.
///
/// # Safety
///
/// The caller must call this while no other thread exists: removing an
/// environment variable is unsound while another thread can read the
/// environment.
pub(crate) unsafe fn take_agent_caller_env() {
    for key in agent_caller_keys(std::env::vars_os().map(|(key, _)| key)) {
        // SAFETY: forwarded from this function's own contract (see # Safety).
        unsafe { std::env::remove_var(key) };
    }
}
