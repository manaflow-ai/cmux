//! What an agent's shells get from the app: its URL opener and its zsh layer.

use super::*;

/// The app's URL opener next to its bundled CLI (`<Resources>/bin/cmux-open-url`,
/// scripts/cmux-next/url-open), by the bare name an agent finds first on [`agent_path`].
const URL_OPENER: &str = "cmux-open-url";

/// The `BROWSER` an agent gets: the app's URL opener, as the app's terminals get
/// (BundledCLIEnvironment.swift), so a sign-in or device-code page a tool opens
/// (`gh auth login`, `aws sso login`, Python's webbrowser, `open <url>`) lands in a
/// cmux browser tab and not in the default browser. Set before the agent's shells
/// run the user's files, so a `.zprofile` that sets `BROWSER=open` only when it is
/// unset (prezto's stock one) keeps it. `None` when this daemon already has a
/// `BROWSER` or the person added `BROWSER` to `loginEnvAllow` (theirs wins), or
/// without a bundled CLI whose bin dir holds an executable opener (an older app).
pub fn agent_browser_env() -> Option<&'static str> {
    if std::env::var_os("BROWSER").is_some_and(|v| !v.is_empty()) || extra_exact("BROWSER") {
        return None;
    }
    let bin = std::env::var_os(BUNDLED_CLI_ENV)
        .map(PathBuf::from)
        .filter(|cli| cli.is_absolute())
        .and_then(|cli| cli.parent().map(std::path::Path::to_path_buf))?;
    is_executable(&bin.join(URL_OPENER)).then_some(URL_OPENER)
}

#[cfg(unix)]
fn is_executable(path: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(path: &std::path::Path) -> bool {
    path.is_file()
}

/// The app's agent zsh layer, `<Resources>/cmux-cli-path/zsh-agent`, next to
/// the bundled CLI (`<Resources>/bin/cmux`).
const AGENT_ZSH_LAYER: &str = "cmux-cli-path/zsh-agent";
/// The user's ZDOTDIR while the agent layer stands in for it.
pub const AGENT_USER_ZDOTDIR_ENV: &str = "CMUX_CLI_AGENT_ZDOTDIR";

/// The variables that keep the app's `cmux` first in the shells an agent
/// starts for its commands. [`agent_path`] puts it first in the agent's own
/// PATH, but Codex and Claude Code run each command in a fresh `zsh -lc`,
/// which reads the user's `.zprofile` again; that often prepends
/// `~/.local/bin`, where an old PyPI `cmux` lives (0.13.4 lacks this app's
/// verbs). `ZDOTDIR` names the app's agent layer
/// (Resources/cmux-cli-path/zsh-agent/.zshenv), which runs the user's files
/// from the user's ZDOTDIR, saved in [`AGENT_USER_ZDOTDIR_ENV`], and moves the
/// bundled CLI back to the front after each. Returns (the layer for
/// `ZDOTDIR`, the user's ZDOTDIR or none); `None` without a bundled CLI or
/// without the layer next to it (an older app). Other shells ignore ZDOTDIR.
pub fn agent_shell_env() -> Option<(OsString, Option<OsString>)> {
    let resources = std::env::var_os(BUNDLED_CLI_ENV)
        .map(PathBuf::from)
        .filter(|cli| cli.is_absolute())
        .and_then(|cli| cli.parent()?.parent().map(std::path::Path::to_path_buf))?;
    let layer = resources.join(AGENT_ZSH_LAYER);
    if !layer.join(".zshenv").is_file() {
        return None;
    }
    // The user's ZDOTDIR: the daemon's, else the login shell's. A daemon
    // started from an agent's shell already has the layer: keep its saved one.
    let current = std::env::var_os("ZDOTDIR").or_else(|| var("ZDOTDIR").map(OsString::from));
    let user = match current {
        Some(dir) if std::path::Path::new(&dir) == layer => {
            std::env::var_os(AGENT_USER_ZDOTDIR_ENV)
        }
        other => other,
    }
    .filter(|dir| !dir.is_empty());
    Some((layer.into_os_string(), user))
}
