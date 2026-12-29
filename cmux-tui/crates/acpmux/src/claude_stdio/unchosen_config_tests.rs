//! Claude Code saved defaultMode + harness_config integration test.

use super::*;
use serde_json::{Value, json};

#[test]
fn an_unchosen_mode_is_the_persons_saved_claude_default_mode() {
    let home = tempfile::tempdir().unwrap();
    std::fs::write(
        home.path().join("settings.json"),
        r#"{"permissions": {"defaultMode": "acceptEdits", "allow": []}}"#,
    )
    .unwrap();
    let dir = home.path().to_str().unwrap().to_owned();
    let profile = |argv: Value| -> crate::config::HarnessProfile {
        serde_json::from_value(
            json!({"kind": "claude-stdio", "argv": argv, "env": {"CLAUDE_CONFIG_DIR": dir}}),
        )
        .unwrap()
    };
    assert_eq!(unchosen_mode(&profile(json!(["claude"]))), "acceptEdits");
    let plain = profile(json!(["claude"]));
    let plan = spawn_plan(&plain, None, false, Some("fresh"), None, unchosen_mode(&plain), None);
    let at = plan.args.iter().position(|a| a == "--permission-mode").expect("a mode");
    assert_eq!(plan.args[at + 1], "acceptEdits", "{:?}", plan.args);
    assert_eq!(
        unchosen_mode(&profile(json!(["claude", "--dangerously-skip-permissions"]))),
        "bypassPermissions"
    );
    for (saved, want) in [
        (Some("default"), "default"),
        (Some("plan"), "plan"),
        (Some("bypassPermissions"), "bypassPermissions"),
        (Some("dontAsk"), OWN_MODE),
        (Some(""), OWN_MODE),
        (None, OWN_MODE),
    ] {
        assert_eq!(unchosen_mode_given(&plain, saved), want, "{saved:?}");
    }
    assert_eq!(
        crate::harness_config::claude_saved_mode(r#"{"permissions":{"defaultMode":" plan "}}"#),
        Some("plan".into())
    );
    assert_eq!(crate::harness_config::claude_saved_mode("not json"), None);
}

#[test]
fn catalog_canonical_claude_model_ids() {
    // Leo, 2026-11-22: Claude Code refused `fable-5.2` (`unrecognized_model`).
    assert_eq!(model_id("fable-5.2"), "claude-fable-5-2");
    assert_eq!(model_id("Fable 5.2"), "claude-fable-5-2");
    assert_eq!(model_id("opus-5.5[1m]"), "claude-opus-5-5[1m]");
}
