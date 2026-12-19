//! Disabled provider switches in settings are not evidence of a Claude sign-in.

// Reads settings files only; starts no process.

use acpmux::claude_auth;
use serde_json::json;
use std::collections::BTreeMap;

#[test]
fn claude_auth_settings_provider_switches_match_environment_truthiness() {
    let unique =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let root =
        std::env::temp_dir().join(format!("claude-auth-settings-{}-{unique}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    for key in ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"] {
        for (case, (value, configured)) in [
            (json!(false), false),
            (json!(0), false),
            (json!("false"), false),
            (json!("FALSE"), false),
            (json!("0"), false),
            (json!(""), false),
            (json!(null), false),
            (json!(true), true),
            (json!(1), true),
            (json!("true"), true),
            (json!("1"), true),
        ]
        .into_iter()
        .enumerate()
        {
            // A Claude home of its own per case: `claude_auth` keeps a settings file's reading
            // until its (mtime, length, inode) changes, and rewriting `null` as `true` in place
            // (same length, same inode) within one coarse mtime tick (Linux CI) read the old one.
            let home = root.join(format!("{key}-{case}"));
            std::fs::create_dir(&home).unwrap();
            let env =
                BTreeMap::from([("CLAUDE_CONFIG_DIR".to_owned(), home.display().to_string())]);
            std::fs::write(
                home.join("settings.json"),
                json!({"env": {key: value, "ANTHROPIC_API_KEY": "fixture-key"}}).to_string(),
            )
            .unwrap();
            let found = claude_auth::find(&env);
            // Match this fixture's source, independently of any managed host settings.
            let suffix = format!(" in {}", home.join("settings.json").display());
            assert_eq!(
                found.sources.contains(&format!("{key}{suffix}")),
                configured,
                "{key}={value}"
            );
            assert!(found.sources.contains(&format!("ANTHROPIC_API_KEY{suffix}")));
        }
    }
    std::fs::remove_dir_all(root).unwrap();
}
