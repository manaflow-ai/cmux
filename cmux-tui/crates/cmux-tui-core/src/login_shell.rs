//! Start the frontend's macOS shell in login-shell mode without invoking
//! macOS's login(1), which can drop into an interactive authentication prompt.
//!
//! The daemon marks frontend shell launches. Hosted PTYs consume that marker
//! and start the selected shell with a login argv[0], keeping the recorded
//! command, working directory, and launch environment intact. Daemon-local
//! PTYs strip the marker without changing their launch.

/// Requests a login shell. Never reaches the shell.
pub(crate) const MARKER: &str = "CMUX_TUI_LOGIN_SHELL";

/// Daemon env: `1` turns the login-shell start off.
const DISABLE: &str = "CMUX_TUI_NO_LOGIN_SHELL";

/// Replace the bootstrap process with the selected login shell (`-zsh`).
/// `$0` and `$@` are the shell's argv, so no argument is quoted into it.
#[cfg(target_os = "macos")]
const SCRIPT: &str = "export SHELL=\"$0\"; exec -l \"$0\" \"$@\"";

/// Marks `env` for a login-shell start of `argv`, the frontend's shell
/// (macOS only).
pub(crate) fn mark(env: &mut Vec<(String, String)>, argv: Option<&[String]>) {
    if !cfg!(target_os = "macos")
        || std::env::var_os(DISABLE).is_some_and(|value| value == "1")
        || !argv.is_some_and(crate::workspace_registry::relaunch_store::is_interactive_shell)
    {
        return;
    }
    env.retain(|(key, _)| key != MARKER);
    env.push((MARKER.to_owned(), "1".to_owned()));
}

/// Whether `key` is the marker: a spawner never passes it to the child.
pub(crate) fn is_marker(key: &str) -> bool {
    key == MARKER
}

/// The argv the spawner runs for `argv` with launch env `env`: a login-shell
/// start when `env` is marked and `argv` is an interactive shell, else None
/// (run `argv` itself).
pub(crate) fn wrap(argv: &[String], env: &[(String, String)]) -> Option<Vec<String>> {
    if !env.iter().any(|(key, value)| is_marker(key) && value == "1") {
        return None;
    }
    if !crate::workspace_registry::relaunch_store::is_interactive_shell(argv) {
        return None;
    }
    login_argv(argv)
}

#[cfg(target_os = "macos")]
fn login_argv(argv: &[String]) -> Option<Vec<String>> {
    // Bash's `exec -l` supplies the login argv[0] without shell-specific
    // flags; `-p` prevents the bootstrap from sourcing BASH_ENV.
    let mut wrapped = ["/bin/bash", "--noprofile", "--norc", "-p", "-c", SCRIPT]
        .map(String::from)
        .to_vec();
    wrapped.extend(argv.iter().cloned());
    Some(wrapped)
}

#[cfg(not(target_os = "macos"))]
fn login_argv(_argv: &[String]) -> Option<Vec<String>> {
    None
}
