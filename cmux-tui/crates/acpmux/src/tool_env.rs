//! The env acpmux's own tool servers (`tools_mcp.rs`) read: the process env in their own
//! process, and a chat's env in the daemon's gateway (`mcp_gateway.rs`), which serves many chats
//! at once and so never sets the process env. A gateway request runs its server in a
//! [`scope`] with the env that chat's `acpmux tools-mcp` would have had; [`var`] reads that first
//! and the process env for any key it does not name, as a child of the daemon would, but a Chief
//! turn's tool scope.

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
    acpmux_placement::tool_env::install_reader(var);
    ENV.scope(Arc::new(env), f).await
}

/// [`scope`] for `f`, which does not wait.
pub fn sync_scope<R>(env: HashMap<String, String>, f: impl FnOnce() -> R) -> R {
    acpmux_placement::tool_env::install_reader(var);
    ENV.sync_scope(Arc::new(env), f)
}

/// Env var `key`: the [`scope`]'s value when it names it, else the process env's.
pub fn var(key: &str) -> Option<String> {
    var_in(key, |key| std::env::var(key).ok())
}

/// [`var`] with `process` for the process env. In a [`scope`], a Chief turn's tool scope
/// ([`crate::config::CHIEF_TOOL_SCOPE_ENV`]: the cmux tool list, engine, folded servers) comes
/// from the scope alone: the daemon's own value is no chat's. The gateway serves acpmux's own
/// tools in the daemon, not in a child, so the drops for children (`mcp_gateway::server_env`,
/// `agent/command.rs`) never covered it, and a daemon holding a Chief turn's `CMUX_MCP_TOOLS`
/// (one whose restart without them failed, `cli/entry.rs`) listed only the Chief's acpmux tools
/// to every chat with no list of its own, no `bg_stop` (2026-12-03).
fn var_in(key: &str, process: impl Fn(&str) -> Option<String>) -> Option<String> {
    match ENV.try_with(|env| env.get(key).cloned()) {
        Ok(Some(value)) => Some(value),
        Ok(None)
            if crate::config::CHIEF_TOOL_SCOPE_ENV.contains(&key)
                || matches!(key, "CMUX_CHIEF_OWNER_SOCKET" | "CMUX_CHIEF_HOME") =>
        {
            None
        }
        Ok(None)
            if ENV.with(|env| env.contains_key("CMUX_CHIEF_OWNER_SOCKET"))
                && (crate::config::chief_builtins::ROUTE_KEYS.contains(&key)
                    || crate::config::chief_builtins::cloud::LAUNCHER_KEYS.contains(&key)) =>
        {
            None
        }
        _ => process(key),
    }
}

/// Gateway tools run in the daemon and their CLI children inherit its
/// environment. Remove launcher credentials before applying a request's
/// own bindings, including the owner's current build space.
fn child_env() -> (Vec<&'static str>, Vec<(String, String)>) {
    use crate::config::chief_builtins::{ROUTE_KEYS, cloud};
    let mut set = scoped();
    let mut remove = Vec::new();
    if var("CMUX_CHIEF_OWNER_SOCKET").is_some_and(|v| !v.trim().is_empty()) {
        remove.extend_from_slice(cloud::LAUNCHER_KEYS);
        set.retain(|(key, _)| !cloud::LAUNCHER_KEYS.contains(&key.as_str()));
        if ENV.try_with(|_| ()).is_ok() {
            remove.extend_from_slice(ROUTE_KEYS);
        }
        match cloud::App::from_env(var) {
            Some(owner) => {
                if let Some(space) = owner.child_space() {
                    set.push((cmux_build_space::ENV.into(), space));
                }
            }
            None => set.push((cmux_build_space::ENV.into(), "unavailable".into())),
        }
    } else if ENV.try_with(|_| ()).is_ok() {
        remove.extend(["CMUX_CHIEF_OWNER_SOCKET", "CMUX_CHIEF_HOME"]);
    }
    (remove, set)
}

pub(crate) fn child(command: &mut tokio::process::Command) {
    let (remove, set) = child_env();
    for key in remove {
        command.env_remove(key);
    }
    command.envs(set);
}

pub(crate) fn bounded_child(command: &mut cmux_process::Command) {
    let (remove, set) = child_env();
    for key in remove {
        command.env_remove(key);
    }
    command.envs(set);
}

/// Explicit app selection is honored by older cmux CLIs as well.
/// A Chief tool call must never pick the build that launched acpmux.
pub(crate) fn chief_app_args() -> impl Iterator<Item = String> {
    var("CMUX_CHIEF_OWNER_SOCKET")
        .filter(|v| !v.is_empty())
        .and_then(|_| var("CMUX_SOCKET_PATH").filter(|v| !v.is_empty()))
        .map(|control| ["--app-socket".to_owned(), control])
        .into_iter()
        .flatten()
}

/// Before accepting a move, the CLI must know how to pin both its
/// first mint and its later refreshes. An older bundled CLI refuses the
/// unknown option instead of using the account of the launching app.
pub(crate) fn chief_move_args(words: &[String]) -> Vec<String> {
    let mut args: Vec<_> = chief_app_args().collect();
    let pinned = !args.is_empty();
    args.extend_from_slice(words);
    if pinned {
        args.push("--require-app-socket".into());
    }
    args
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
