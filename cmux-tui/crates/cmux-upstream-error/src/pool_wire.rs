//! The spellings the hosted model pool's gateway and launchers read: request headers, env
//! names, paths and launcher program names. They are that service's own names, so they are
//! written here once and nowhere else in the client; every other module names the constant.
//! Request headers and paths use the gateway's neutral aliases; the env names, state paths
//! and launcher names stay as the external launchers spell them.

/// [`LAUNCHER`] as a literal, for `concat!` (test fixtures build paths and argv with it).
#[macro_export]
macro_rules! pool_launcher {
    () => {
        "sr2"
    };
}

/// [`LAUNCHER_WRAPPER`] as a literal, for `concat!`.
#[macro_export]
macro_rules! pool_launcher_wrapper {
    () => {
        "claude-sr2"
    };
}

/// Request header: the admission class of a request (`interactive`, `background`, ...).
pub const PRIORITY_HEADER: &str = "X-Cmux-Pool-Priority";
/// Request header: the sticky session that keeps a conversation on one upstream account.
pub const SESSION_HEADER: &str = "X-Cmux-Pool-Session";
/// Request header: which agent family is calling (`claude`, `codex`).
pub const AGENT_HEADER: &str = "X-Cmux-Pool-Agent";
/// Request header: how the gateway retries a refused call (`autonomous`).
pub const RETRY_POLICY_HEADER: &str = "X-Subrouter-Retry-Policy";

/// Env: the priority a launch asks for; acpmux turns it into [`PRIORITY_HEADER`].
pub const PRIORITY_ENV: &str = "SUBROUTER_PRIORITY";
/// Env: the conversation key a proxy turns into [`SESSION_HEADER`].
pub const SESSION_KEY_ENV: &str = "SUBROUTER_SESSION_KEY";
/// Env: `1` asks acpmux to send [`SESSION_KEY_ENV`] as [`SESSION_HEADER`] itself.
pub const SESSION_HEADER_ENV: &str = "SUBROUTER_SESSION_HEADER";
/// Env: the proxy launcher's server URL.
pub const PROXY_URL_ENV: &str = "SUBROUTER_URL";
/// Env: the gateway the pool launcher reaches.
pub const LAUNCHER_BASE_URL_ENV: &str = "SUBROUTER2_BASE_URL";
/// Env: `0` turns the gateway's cost labels off.
pub const COST_LABELS_ENV: &str = "SUBROUTER2_COST_LABELS";
/// Env: where the proxy launcher keeps its state (default [`STATE_DIR`] under home).
pub const STATE_DIR_ENV: &str = "SUBROUTER_STATE_DIR";
/// Env prefix of the proxy launcher's per-account Claude settings.
pub const CLAUDE_ENV_PREFIX: &str = "SUBROUTER_CLAUDE_";
/// Env: the hook socket the pool launcher opens for terminal compaction.
pub const HOOK_SOCKET_ENV: &str = "SR2_CLAUDE2_HOOK_SOCKET";
/// Env: where the pool's health cache is (default [`POOL_HEALTH_CACHE`] under home).
pub const POOL_CACHE_ENV: &str = "SR2_POOL_CACHE";
/// Env: the pool launcher's own compaction threshold.
pub const AUTO_COMPACT_TOKENS_ENV: &str = "SR2_AUTO_COMPACT_TOKENS";

/// The placeholder `ANTHROPIC_AUTH_TOKEN` the proxy route sends (the gateway ignores it).
pub const PROXY_AUTH_TOKEN: &str = "subrouter";
/// The placeholder token the pool launcher gives Claude Code (the gateway ignores it).
pub const LAUNCHER_AUTH_TOKEN: &str = "subrouter2";
/// The proxy launcher's state directory under home.
pub const STATE_DIR: &str = ".subrouter";
/// The proxy launcher's server list under home.
pub const SERVERS_JSON: &str = ".subrouter/codex/servers.json";
/// The pool's health cache under home.
pub const POOL_HEALTH_CACHE: &str = ".cache/sr2-pool/health.json";
/// The first DNS label of the gateway's host.
pub const GATEWAY_HOST_LABEL: &str = "sr2-gateway";
/// The gateway's readiness path.
pub const READY_PATH: &str = "/_pool/ready";

/// The pool launcher program.
pub const LAUNCHER: &str = pool_launcher!();
/// The wrapper that runs Claude Code through [`LAUNCHER`], and the profiles named for it.
pub const LAUNCHER_WRAPPER: &str = pool_launcher_wrapper!();
/// The proxy launcher's long program name (`sr` is its short one).
pub const PROXY_PROGRAM: &str = "subrouter";
/// The prefix the proxy launcher puts on its own error lines.
pub const PROXY_ERROR_PREFIX: &str = "subrouter:";
/// The prefix the pool launcher puts on its route line.
pub const LAUNCHER_ROUTE_PREFIX: &str = "sr2 route:";
/// The name prefix of the pool's probe machines.
pub const PROBE_MACHINE_PREFIX: &str = "sr2-";

/// Whether `program` (a path, a program or a profile name) is the pool launcher or its wrapper.
pub fn is_launcher(program: &str) -> bool {
    let base = std::path::Path::new(program.trim()).file_name().and_then(|n| n.to_str());
    base.is_some_and(|b| {
        b == LAUNCHER
            || b == LAUNCHER_WRAPPER
            || b.strip_prefix(LAUNCHER_WRAPPER).is_some_and(|rest| rest.starts_with('-'))
    })
}
