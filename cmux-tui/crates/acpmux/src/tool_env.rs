//! The env acpmux's own tool servers (`tools_mcp.rs`) read: the process env in their own
//! process, and a chat's env in the daemon's gateway (`mcp_gateway.rs`), which serves many chats
//! at once and so never sets the process env. A gateway request runs its server in a
//! [`scope`] with the env that chat's `acpmux tools-mcp` would have had; [`var`] reads that first
//! and the process env for any key it does not name, as a child of the daemon would.

use std::collections::HashMap;
use std::future::Future;
use std::sync::Arc;

tokio::task_local! {
    static ENV: Arc<HashMap<String, String>>;
}

/// The folder of the chat a gateway request serves (its harness's `Launch::cwd`), set in its
/// [`scope`]. A child this request starts runs there: the daemon's own folder is its state
/// directory, and an `acpmux new` with no `--cwd` started a session in it (the trust card asked
/// to trust `~/.acpmux`, Leo 2026-11-29).
pub const CALLER_CWD_ENV: &str = "ACPMUX_CALLER_CWD";

/// The folder a child of this request runs in: the [`scope`]'s chat folder while it is a
/// folder, else none (the process's own, as before).
pub fn caller_cwd() -> Option<std::path::PathBuf> {
    ENV.try_with(|env| env.get(CALLER_CWD_ENV).cloned())
        .ok()
        .flatten()
        .map(std::path::PathBuf::from)
        .filter(|dir| dir.is_absolute() && dir.is_dir())
}

/// Runs `f` with [`var`] reading `env` before the process env.
pub async fn scope<F: Future>(env: HashMap<String, String>, f: F) -> F::Output {
    ENV.scope(Arc::new(env), f).await
}

/// [`scope`] for `f`, which does not wait.
pub fn sync_scope<R>(env: HashMap<String, String>, f: impl FnOnce() -> R) -> R {
    ENV.sync_scope(Arc::new(env), f)
}

/// Env var `key`: the [`scope`]'s value when it names it, else the process env's.
pub fn var(key: &str) -> Option<String> {
    ENV.try_with(|env| env.get(key).cloned()).ok().flatten().or_else(|| std::env::var(key).ok())
}

/// The [`scope`]'s env, empty outside one: what a child this request starts must carry, since
/// it inherits only the process env, never the scope (a gateway chat's caller token among it).
pub fn scoped() -> Vec<(String, String)> {
    ENV.try_with(|env| env.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
        .unwrap_or_default()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "tool_env_tests.rs"]
mod tests;
