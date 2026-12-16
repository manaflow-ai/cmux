//! Where an Antigravity sign-in lives, read by its status and removed by its sign-out, and the
//! harness lifecycle journey test that walks every agent's sign-in end to end.

use super::{Agent, Cli, LoginError, end, lock_table, machine_sign_out};
use std::path::{Path, PathBuf};

/// Every file an Antigravity sign-in can live in: the ACP token, and the `agy` CLI's token
/// both in the store (`GEMINI_HOME` moved) and under the home's `.gemini`. Status reads them
/// all and sign-out removes them all, so a sign-out leaves no token [`super::signed_in_at`] still
/// reads (the lifecycle journey's moved-store step).
pub(super) fn antigravity_token_paths(cli: &Cli, store: &Path) -> Vec<PathBuf> {
    let mut paths = vec![
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ];
    let home_token = cli.home().join(".gemini/antigravity-cli/antigravity-oauth-token");
    if !paths.contains(&home_token) {
        paths.push(home_token);
    }
    paths
}

/// Signs Antigravity out: in an isolated `home`, removes only that folder's tokens so `~/.gemini`
/// stays intact; otherwise runs machine sign-out on the default store.
pub(super) async fn sign_out_in(cli: &Cli, home: Option<&Path>) -> Result<(), LoginError> {
    let store = home.map(Path::to_path_buf).unwrap_or_else(|| cli.store(Agent::Antigravity));
    let running = lock_table().get(&(Agent::Antigravity, store)).map(|e| e.id.clone());
    if let Some(id) = running {
        end(&id);
    }
    if let Some(home) = home {
        machine_sign_out::remove_login(Agent::Antigravity, home)?;
        let left = machine_sign_out::remaining(Agent::Antigravity, home);
        if !left.is_empty() {
            return Err(LoginError::new(
                machine_sign_out::STILL_SIGNED_IN,
                format!("antigravity is still signed in here: {}", left.join(", ")),
            ));
        }
        return Ok(());
    }
    machine_sign_out::sign_out(cli, Agent::Antigravity).await.map(|_| ())
}

/// Arguments for `agy acp --login`, adding `--gemini-dir <store>` when isolated.
pub(super) fn login_args<'a>(
    cli: &Cli,
    home: Option<&Path>,
    store_arg: &'a str,
) -> Vec<&'a str> {
    if home.is_some() || cli.var("GEMINI_HOME").is_some() {
        vec!["acp", "--login", "--gemini-dir", store_arg]
    } else {
        vec!["acp", "--login"]
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;
