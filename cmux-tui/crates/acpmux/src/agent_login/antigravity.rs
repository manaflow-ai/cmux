//! Where an Antigravity sign-in lives, read by its status and removed by its sign-out, and the
//! harness lifecycle journey test that walks every agent's sign-in end to end.

use super::{Agent, Cli, LoginError, end, lock_table, reason};
use std::path::{Path, PathBuf};

/// Both token formats belong to the directory passed to agy. For the native login this
/// is already ~/.gemini. An isolated store must never fall back to that login.
pub(super) fn antigravity_token_paths(store: &Path) -> [PathBuf; 2] {
    [
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ]
}

/// Disconnects Gemini CLI's Google OAuth login (`oauth_creds.json`), leaving any `GEMINI_API_KEY`
/// in `.env` and settings intact.
pub(super) fn sign_out_gemini(cli: &Cli, home: Option<&Path>) -> Result<(), LoginError> {
    let store = home.map(Path::to_owned).unwrap_or_else(|| cli.store(Agent::Gemini));
    let running = lock_table().get(&(Agent::Gemini, store.clone())).map(|e| e.id.clone());
    if let Some(id) = running {
        end(&id);
    }
    match crate::home_fs::remove_file(store.join("oauth_creds.json")) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
            Err(LoginError::new(reason::FAILED, "Could not disconnect Gemini CLI"))
        }
        _ => Ok(()),
    }
}

/// Disconnects only Antigravity's OAuth tokens so any shared `GEMINI_API_KEY` in `.env` stays
/// intact; in an isolated `home`, removes only that folder's tokens so `~/.gemini` is untouched.
pub(super) fn sign_out_in(cli: &Cli, home: Option<&Path>) -> Result<(), LoginError> {
    let store = home.map(Path::to_owned).unwrap_or_else(|| cli.store(Agent::Antigravity));
    let running = lock_table().get(&(Agent::Antigravity, store.clone())).map(|e| e.id.clone());
    if let Some(id) = running {
        end(&id);
    }
    if home.is_some() {
        super::antigravity_keychain::disconnect(&store)
            .map_err(|_| LoginError::new(reason::FAILED, "Could not disconnect Antigravity"))?;
    }
    for path in antigravity_token_paths(&store) {
        if let Err(e) = crate::home_fs::remove_file(path)
            && e.kind() != std::io::ErrorKind::NotFound
        {
            return Err(LoginError::new(reason::FAILED, "Could not disconnect Antigravity"));
        }
    }
    Ok(())
}

/// Arguments for `agy acp --login`, adding `--gemini-dir <store>` when isolated.
pub(super) fn login_args<'a>(cli: &Cli, home: Option<&Path>, store_arg: &'a str) -> Vec<&'a str> {
    if home.is_some() || cli.var("GEMINI_HOME").is_some() {
        vec!["acp", "--login", "--gemini-dir", store_arg]
    } else {
        vec!["acp", "--login"]
    }
}

/// No-op executable placed ahead of `PATH` as `open` and `xdg-open` whenever the caller (not the
/// CLI) opens the sign-in page: CLIs such as `agy acp --login` ignore `BROWSER=true` and
/// `NO_OPEN_BROWSER=1` on macOS and invoke `open <url>` via `PATH`, which would otherwise open a
/// duplicate browser tab beside cmux's own tab.
#[cfg(unix)]
const NO_BROWSER_SHIM: &str = "#!/bin/sh\n# cmux: prevents the sign-in CLI from opening a duplicate browser tab on its own.\nexit 0\n";

/// Prepends an owner-only `no-browser-bin` directory containing no-op `open` and `xdg-open`
/// shims to `cmd`'s `PATH` so CLIs that bypass `BROWSER=true` cannot open a second browser tab.
#[cfg(unix)]
pub(super) fn suppress_cli_browser_launch(
    folder: &Path,
    cli: &Cli,
    cmd: &mut tokio::process::Command,
) -> Result<(), LoginError> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;

    let bin = folder.join("no-browser-bin");
    super::private_dir(&bin)
        .map_err(|e| LoginError::new(reason::FAILED, format!("make no-browser dir: {e}")))?;
    for tool in ["open", "xdg-open"] {
        let path = bin.join(tool);
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o700)
            .open(&path)
            .map_err(|e| LoginError::new(reason::FAILED, format!("make {tool} shim: {e}")))?;
        file.write_all(NO_BROWSER_SHIM.as_bytes())
            .and_then(|()| file.sync_all())
            .map_err(|e| LoginError::new(reason::FAILED, format!("write {tool} shim: {e}")))?;
    }
    let base_path = cli.var("PATH").unwrap_or_else(|| "/usr/bin:/bin".to_owned());
    let joined =
        std::env::join_paths(std::iter::once(bin).chain(std::env::split_paths(&base_path)))
            .map_err(|e| LoginError::new(reason::FAILED, format!("build no-browser PATH: {e}")))?;
    cmd.env("PATH", joined);
    Ok(())
}

#[cfg(not(unix))]
pub(super) fn suppress_cli_browser_launch(
    _folder: &Path,
    _cli: &Cli,
    _cmd: &mut tokio::process::Command,
) -> Result<(), LoginError> {
    Ok(())
}

/// Applies browser-suppression environment variables and `PATH` shims for sign-in CLIs whose
/// page is opened by the caller (`!opens_itself`).
pub(super) fn prepare_browser_env(
    folder: &Path,
    cli: &Cli,
    agent: Agent,
    opens_itself: bool,
    cmd: &mut tokio::process::Command,
) -> Result<(), LoginError> {
    if !opens_itself {
        suppress_cli_browser_launch(folder, cli, cmd)?;
    }
    if agent == Agent::Antigravity {
        cmd.env("NO_BROWSER", "true");
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "antigravity_login_tests.rs"]
mod antigravity_login_tests;
