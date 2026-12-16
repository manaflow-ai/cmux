//! Whether an agent runs under a cmux-tui daemon, read from its environment.
//!
//! Yes or no only, never the socket's path: the daemon socket lint
//! (daemon_skew_lint_tests.rs) lets a file ask through [`under_cmux_daemon`] and connect
//! elsewhere without an exemption, because a bool cannot be dialed. This file must never
//! connect. A connect to the daemon goes through `SocketDaemon::request`.

/// The variable a cmux-tui daemon sets for the agents it starts.
const DAEMON_ENV: &str = "CMUX_TUI_SOCKET";

/// The same name, for tests that build an agent's environment.
#[cfg(test)]
pub(crate) const DAEMON_ENV_FOR_TESTS: &str = DAEMON_ENV;

/// Whether `env` (an agent's environment) says it runs under a cmux-tui daemon.
pub(crate) fn under_cmux_daemon(env: impl Fn(&str) -> Option<String>) -> bool {
    env(DAEMON_ENV).is_some_and(|v| !v.is_empty())
}
