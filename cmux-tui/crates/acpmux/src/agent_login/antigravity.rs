//! Where an Antigravity sign-in lives, read by its status and removed by its sign-out, and the
//! harness lifecycle journey test that walks every agent's sign-in end to end.

use std::path::{Path, PathBuf};

/// Both token formats belong to the directory passed to agy. For the native login this
/// is already ~/.gemini. An isolated store must never fall back to that login.
pub(super) fn antigravity_token_paths(store: &Path) -> [PathBuf; 2] {
    [
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ]
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;
