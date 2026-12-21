//! Environment keys that the daemon owns in every terminal it spawns.
//!
//! A terminal-creating command may carry a caller `env` (for example the
//! app's login-shell environment). That env is merged over the daemon's own
//! environment, but a caller must never replace a value that the daemon owns:
//! with its own `CMUX_TUI_SOCKET`, `CMUX_TUI_TERMINAL_ID` or `CMUX_TUI_HOOK` a
//! terminal could talk to the daemon as another terminal or run another hook
//! helper. Every spawn path that merges a caller env uses [`merge_caller_env`],
//! so the daemon value always wins for each key in [`DAEMON_OWNED_ENV_KEYS`].
//!
//! The Ghostty shell-integration keys ([`INTEGRATION_OWNED_ENV_KEYS`]) belong
//! to whoever integrates the shell. When the daemon integrates the default
//! shell itself, it drops caller values for them
//! ([`strip_integration_owned`]). When the caller gave the program (a
//! frontend that resolved Ghostty's integration itself under
//! `terminal-frontend-shell-integration-v1`), the caller's values stay: they
//! give the caller no power beyond the argv, `ZDOTDIR` and `ENV` it already
//! chooses.
//!
//! `PATH` is not owned: a caller may supply it. The daemon keeps its
//! `claude` and `codex` shim directory first on it
//! ([`keep_shim_first_on_path`]), and the integrated shell keeps it first
//! after the user's startup files (`CMUX_TUI_AGENT_SHIMS`).
//!
//! Warnings name the dropped key only; a caller value is never logged.

/// Keys the daemon always owns. A caller value for one of them is dropped.
pub const DAEMON_OWNED_ENV_KEYS: [&str; 18] = [
    "CMUX_TUI_SOCKET",
    "CMUX_BROWSER_HOST_SOCKET",
    "CMUX_MUX_SOCKET",
    "CMUX_TUI_HOOK",
    // The absolute path of the daemon build's own `cmux` (own_build_helpers.rs).
    "CMUX_TUI_CLI",
    "CMUX_TUI_TERMINAL_ID",
    "CMUX_TUI_SESSION_ID",
    "CMUX_SIDEBAR",
    "CMUX_TUI_AGENT_BROWSER_PROVIDER",
    "AGENT_BROWSER_PROVIDER",
    "AGENT_BROWSER_PLUGINS",
    "AGENT_BROWSER_SESSION",
    "CMUX_TUI_CLAUDE_WRAPPER_ACTIVE",
    // The agent shim directory the shell integration keeps first on PATH
    // (`shell_integration::AGENT_SHIMS_ENV`).
    "CMUX_TUI_AGENT_SHIMS",
    // The terminal's launch credential (plans/cmux-next/identity.md section 2).
    "CMUX_LAUNCH_CREDENTIAL",
    // An incognito workspace's terminal (`shell_integration::INCOGNITO_ENV`):
    // set by the daemon from the workspace, never by a caller.
    "CMUX_TUI_INCOGNITO",
    // Where the terminal's shell saves its state for a freed tab
    // (`shell_state::SHELL_STATE_ENV`): a caller value would point the
    // shell's save and restore at another terminal's files.
    "CMUX_TUI_SHELL_STATE",
    // The terminal's own shell history file (`terminal_history::HISTORY_FILE_ENV`):
    // a caller value would point the shell at another terminal's history (an app
    // started from a classic terminal inherits classic's).
    "CMUX_HISTORY_FILE",
];

/// Ghostty shell-integration keys. The daemon owns them only when it
/// integrates the default shell itself.
pub const INTEGRATION_OWNED_ENV_KEYS: [&str; 8] = [
    "GHOSTTY_ZSH_ZDOTDIR",
    "GHOSTTY_BASH_ENV",
    "GHOSTTY_BASH_INJECT",
    "GHOSTTY_BASH_UNEXPORT_HISTFILE",
    "GHOSTTY_SHELL_INTEGRATION_XDG_DIR",
    // The app's bundled-CLI layer over the injection (`shell_integration::cli_path`).
    "CMUX_CLI_ZSH_ZDOTDIR",
    "CMUX_CLI_BASH_ENV",
    "CMUX_CLI_FISH_XDG_DIR",
];

/// The daemon's socket keys for every terminal it creates: `CMUX_TUI_SOCKET`
/// and `CMUX_MUX_SOCKET` (the daemon socket), and `CMUX_BROWSER_HOST_SOCKET`
/// when the daemon runs a browser host (`browser_host::terminal_env`).
pub fn add_daemon_socket_env(socket_path: &std::path::Path, options: &mut crate::SurfaceOptions) {
    let socket = socket_path.display().to_string();
    options.extra_env.push(("CMUX_TUI_SOCKET".into(), socket.clone()));
    options.extra_env.push(("CMUX_MUX_SOCKET".into(), socket));
    let has_host = crate::browser_host::host_binary_exists();
    options.extra_env.extend(crate::browser_host::terminal_env(socket_path, has_host));
}

/// Whether two environment keys name the same variable. Windows env keys
/// ignore case (the child gets one value for `Path` and `PATH`), so a caller
/// key that differs only in case must still match a daemon-owned key.
pub fn same_env_key(left: &str, right: &str) -> bool {
    if cfg!(windows) { left.eq_ignore_ascii_case(right) } else { left == right }
}

/// Whether the daemon always owns `key`.
pub fn is_daemon_owned(key: &str) -> bool {
    DAEMON_OWNED_ENV_KEYS.iter().any(|owned| same_env_key(owned, key))
}

/// Set `key` to `value` in `env`, replacing every earlier entry for `key`.
pub fn set_env(env: &mut Vec<(String, String)>, key: &str, value: &str) {
    env.retain(|(name, _)| !same_env_key(name, key));
    env.push((key.to_string(), value.to_string()));
}

/// Merge the caller's `env` over the daemon's `env`. A caller value for a
/// daemon-owned key is dropped, so the daemon value (or its absence) stays.
/// Every other caller key replaces the daemon's entry. Returns the names of
/// the dropped keys, without their values.
pub(crate) fn merge_caller_env(
    env: &mut Vec<(String, String)>,
    caller: &[(String, String)],
) -> Vec<String> {
    let mut dropped = Vec::new();
    for (key, value) in caller {
        if is_daemon_owned(key) {
            if !dropped.contains(key) {
                dropped.push(key.clone());
            }
            continue;
        }
        set_env(env, key, value);
    }
    dropped
}

/// Remove the integration-owned keys from `env` before the daemon integrates
/// the default shell. Returns the names of the removed keys.
pub(crate) fn strip_integration_owned(env: &mut Vec<(String, String)>) -> Vec<String> {
    let mut dropped = Vec::new();
    env.retain(|(key, _)| {
        let owned = INTEGRATION_OWNED_ENV_KEYS.iter().any(|owned| same_env_key(owned, key));
        if owned && !dropped.contains(key) {
            dropped.push(key.clone());
        }
        !owned
    });
    dropped
}

/// Put `shim_dir` first on the `PATH` in `env`, followed by the other
/// entries in their order, with no second copy of `shim_dir`. Does nothing
/// without a shim directory or a `PATH` entry.
pub(crate) fn keep_shim_first_on_path(env: &mut Vec<(String, String)>, shim_dir: Option<&str>) {
    let Some(shim_dir) = shim_dir.filter(|dir| !dir.is_empty()) else { return };
    let Some(path) =
        env.iter().rev().find(|(key, _)| same_env_key(key, "PATH")).map(|(_, value)| value.clone())
    else {
        return;
    };
    set_env(env, "PATH", &path_with_dir_first(&path, shim_dir));
}

fn path_with_dir_first(path: &str, dir: &str) -> String {
    let rest = path.split(PATH_SEPARATOR).filter(|entry| *entry != dir);
    let mut entries = vec![dir];
    if !path.is_empty() {
        entries.extend(rest);
    }
    entries.join(PATH_SEPARATOR)
}

/// Put the app's bundled CLI (`<Resources>/bin/cmux`) dir first on the
/// `PATH` in `env`, followed by the other entries, and name it in
/// `CMUX_BUNDLED_CLI_PATH`, over a caller's values. Run it after the caller
/// env is merged and before [`keep_shim_first_on_path`], so the shim stays
/// first. Does nothing without a bundled CLI or a `PATH` entry.
pub(crate) fn keep_bundled_cli_first(env: &mut Vec<(String, String)>, bundled_cli: Option<&str>) {
    let Some(cli) = bundled_cli.filter(|cli| !cli.is_empty()) else { return };
    let Some(dir) = std::path::Path::new(cli).parent().and_then(|dir| dir.to_str()) else {
        return;
    };
    set_env(env, BUNDLED_CLI_ENV, cli);
    let Some(path) =
        env.iter().rev().find(|(key, _)| same_env_key(key, "PATH")).map(|(_, value)| value.clone())
    else {
        return;
    };
    set_env(env, "PATH", &path_with_dir_first(&path, dir));
}

/// The app's bundled CLI (`<Resources>/bin/cmux`), which the app puts in the
/// daemon's environment.
pub const BUNDLED_CLI_ENV: &str = "CMUX_BUNDLED_CLI_PATH";

/// The bundled CLI in this daemon's own environment, when it is an
/// executable file. A daemon from an older app has none.
pub fn bundled_cli_from_process_env() -> Option<String> {
    let cli = std::env::var(BUNDLED_CLI_ENV).ok().filter(|cli| !cli.is_empty())?;
    is_executable_file(std::path::Path::new(&cli)).then_some(cli)
}

#[cfg(unix)]
fn is_executable_file(path: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::metadata(path)
        .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable_file(path: &std::path::Path) -> bool {
    path.is_file()
}

const PATH_SEPARATOR: &str = if cfg!(windows) { ";" } else { ":" };

/// The warning for a dropped caller key. It names the key only: a caller
/// value can hold a secret and is never logged.
pub(crate) fn dropped_key_warning(key: &str) -> String {
    format!("cmux-tui: warning: dropped caller env key {key}: the daemon owns this key")
}

/// Log a warning line for each dropped key.
pub(crate) fn warn_dropped(keys: &[String]) {
    for key in keys {
        eprintln!("{}", dropped_key_warning(key));
    }
}
