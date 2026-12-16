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
    // An explicit `GEMINI_HOME` selects an isolated account store. In that mode the
    // native `~/.gemini` token belongs to another account and must not affect status,
    // account labels, finish validation, or sign-out for this store.
    if cli.var("GEMINI_HOME").is_none() {
        let home_token = cli.home().join(".gemini/antigravity-cli/antigravity-oauth-token");
        if !paths.contains(&home_token) {
            paths.push(home_token);
        }
    }
    paths
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    fn cli(home: &Path, gemini_home: Option<&Path>) -> Cli {
        let mut env = BTreeMap::new();
        env.insert("HOME".into(), home.display().to_string());
        if let Some(gemini_home) = gemini_home {
            env.insert("GEMINI_HOME".into(), gemini_home.display().to_string());
        }
        Cli { env, ..Cli::default() }
    }

    #[test]
    fn isolated_store_does_not_read_native_cli_token() {
        let root = std::env::temp_dir().join(format!("cmux-agy-token-paths-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let native_home = root.join("native");
        let isolated = root.join("isolated");
        let native_token = native_home.join(".gemini/antigravity-cli/antigravity-oauth-token");
        std::fs::create_dir_all(native_token.parent().unwrap()).unwrap();
        std::fs::create_dir_all(&isolated).unwrap();
        std::fs::write(&native_token, "native").unwrap();

        let isolated_cli = cli(&native_home, Some(&isolated));
        let paths = antigravity_token_paths(&isolated_cli, &isolated);
        assert!(!paths.contains(&native_token));

        let native_cli = cli(&native_home, None);
        let paths = antigravity_token_paths(&native_cli, &native_home.join(".gemini"));
        assert!(paths.contains(&native_token));
        let _ = std::fs::remove_dir_all(root);
    }
}
