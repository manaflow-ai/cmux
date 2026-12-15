//! Where an Antigravity sign-in lives, read by its status and removed by its sign-out, and the
//! harness lifecycle journey test that walks every agent's sign-in end to end.

use super::Cli;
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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "claude_wrapper_tests.rs"]
mod claude_wrapper_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;
