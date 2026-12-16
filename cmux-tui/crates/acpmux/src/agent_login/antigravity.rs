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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;
