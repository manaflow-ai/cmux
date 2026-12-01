//! The one line cmux adds to Claude Code's own startup banner in a cmux
//! terminal: how this session compacts. Claude Code's banner already shows
//! its version, model, folder and an overridden API base URL; what it cannot
//! know is whether pool's compaction handling runs around it.
//!
//! The line goes out as the `SessionStart` hook's `systemMessage`, which
//! Claude Code shows to the person and never adds to the model's context.
//! It shows once per process start (`startup` or `resume`), never after a
//! `/clear` or a compaction, and only for a session that compacts
//! differently from stock Claude Code: a launch whose compaction pool owns,
//! or a launch on the pool gateway that runs without that handling.

/// How the Claude session that ran the hook compacts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Compaction {
    /// `the pool launcher` launched it: the pool supervisor exported
    /// `pool_wire::HOOK_SOCKET_ENV`, passed `--autocompact` (380k-420k tokens),
    /// and types `/compact` into this terminal between turns when the
    /// gateway asks for an account rotation, never over a typed draft.
    Managed,
    /// Claude talks to the pool gateway (its `ANTHROPIC_BASE_URL`) but no pool
    /// supervisor runs: it compacts only at its own limit and stays on its
    /// account when that account runs low.
    Unmanaged,
    /// Any other route: stock Claude Code compaction, nothing to say.
    Stock,
}

/// The pool supervisor's hook socket variable (`sr claude2`, interactive).
pub(super) const POOL_HOOK_SOCKET_ENV: &str = "SR2_CLAUDE2_HOOK_SOCKET";

/// The local pool server's port (`pool serve-local`).
const POOL_LOCAL_PORT: &str = ":31416";

/// Classifies a session from its environment: the pool hook socket and the
/// API base URL Claude Code runs with.
pub(super) fn compaction(hook_socket: Option<&str>, base_url: Option<&str>) -> Compaction {
    if hook_socket.is_some_and(|socket| !socket.trim().is_empty()) {
        return Compaction::Managed;
    }
    if base_url.is_some_and(is_pool_gateway) {
        return Compaction::Unmanaged;
    }
    Compaction::Stock
}

/// Whether a base URL names the pool gateway (`pool-gateway.<tailnet>`) or the
/// local pool server.
fn is_pool_gateway(url: &str) -> bool {
    let url = url.trim().to_ascii_lowercase();
    let rest = url.split_once("://").map_or(url.as_str(), |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    host.split('.')
        .next()
        .is_some_and(|label| label.starts_with(acpmux::pool_wire::GATEWAY_HOST_LABEL))
        || host.ends_with(POOL_LOCAL_PORT)
}

/// The line for a `SessionStart` of `source`, or nil when there is none.
pub(super) fn message(compaction: Compaction, source: &str) -> Option<&'static str> {
    if !matches!(source, "startup" | "resume") {
        return None;
    }
    match compaction {
        Compaction::Managed => Some(MANAGED),
        Compaction::Unmanaged => Some(UNMANAGED),
        Compaction::Stock => None,
    }
}

/// The session's own environment, read in the hook (Claude Code passes its
/// environment, settings `env` included, to every hook it runs).
pub(super) fn from_environment() -> Compaction {
    let socket = std::env::var(POOL_HOOK_SOCKET_ENV).ok();
    let base = std::env::var("ANTHROPIC_BASE_URL").ok();
    compaction(socket.as_deref(), base.as_deref())
}

const MANAGED: &str = "cmux: pool manages compaction in this session. Claude compacts by about 400k tokens instead of waiting for its limit. When the account nears its usage limit, pool types /compact into this terminal between turns (never over a draft you are typing) and the session goes on with a fresh account.";

const UNMANAGED: &str = "cmux: this Claude uses the pool gateway without pool's compaction handling. It compacts only at Claude's own limit and cannot move to a fresh account when this one runs low. Start it with `the pool launcher` to turn that handling on.";

#[cfg(test)]
#[path = "session_banner_tests.rs"]
mod tests;
