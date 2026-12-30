//! Parity tests for Wave 90 fast paths across JSONC parsing/editing, URL link
//! rules, keybindings normalization/bare-key checks, and atomic file publishing.

use std::os::unix::fs::PermissionsExt;

use cmux_config::jsonc;
use cmux_config::keybindings::{bare, stroke};
use cmux_config::link_rules::pattern::{Matcher, matches};
use serde_json::json;

#[test]
fn jsonc_zero_copy_strip_and_zero_alloc_member_start_parity() {
    let clean = r#"{"terminal":{"fontSize":14,"fontFamily":"JetBrains Mono"},"items":[{"k":1}]}"#;
    assert_eq!(jsonc::strip(clean).unwrap(), clean);
    let parsed = jsonc::parse(clean).unwrap();
    assert_eq!(parsed["terminal"]["fontSize"], json!(14));

    let doc = "\u{feff}{\n  // duplicate key test\n  \"a\": { \"x\": 1 },\n  \"a\": { \"y\": 2, \"items\": [{\"z\": 3}] },\n  \"esc\\u0020key\": true,\n}\n";
    assert_eq!(jsonc::member_start(doc, &["a".into(), "x".into()]), None);
    let y_pos = jsonc::member_start(doc, &["a".into(), "y".into()]).unwrap();
    assert!(doc[y_pos..].starts_with("\"y\""));
    let esc_pos = jsonc::member_start(doc, &["esc key".into()]).unwrap();
    assert!(doc[esc_pos..].starts_with("\"esc\\u0020key\""));
    assert_eq!(jsonc::member_start("{\"a\": 1} trailing", &["a".into()]), None);

    let edited = jsonc::set(doc, &["a".into(), "y".into()], &json!(99)).unwrap();
    assert_eq!(jsonc::parse(&edited).unwrap()["a"]["y"], json!(99));
    let removed = jsonc::remove(&edited, &["a".into(), "y".into()]).unwrap();
    assert!(jsonc::parse(&removed).unwrap()["a"].get("y").is_none());
}

#[test]
fn link_rules_inline_ascii_glob_and_small_seen_overflow_parity() {
    let rule_sets: &[Vec<&str>] = &[
        vec!["*github.com/*/pull/*", "https://docs.rs/cmux?*", "LITERAL.Example"],
        vec![r"*foo\*bar\?baz*", r"*trailing\", "***multi***star***", "a?b?c"],
        vec!["https://.*example\\.com/.*", "re:^https://(a|b)\\.org/[0-9]+$"],
        // >8 rules to exercise SmallSeen spill into HashSet
        vec![
            "rule1.invalid",
            "rule2.invalid",
            "rule3.invalid",
            "rule4.invalid",
            "rule5.invalid",
            "rule6.invalid",
            "rule7.invalid",
            "rule8.invalid",
            "rule9.invalid",
            "rule1.invalid",
            "*target-hit.dev/*",
        ],
    ];
    let urls = [
        "https://GITHUB.COM/manaflow-ai/cmux/pull/91034",
        "https://docs.rs/cmux123",
        "https://literal.example/path",
        "https://host/foo*bar?baz/end",
        "https://host/trailing\\",
        "https://host/multi-mid-star-end",
        "https://host/axbyc",
        "https://sub.example.com/page",
        "https://a.org/42",
        "https://target-hit.dev/ok",
        "https://nomatch.invalid/none",
        "https://café.example/path",
    ];
    for rules in rule_sets {
        let matcher = Matcher::new(rules);
        for url in urls {
            assert_eq!(
                matches(rules, url),
                matcher.matches(url),
                "parity mismatch for rules={rules:?} url={url}"
            );
        }
    }
}

#[test]
fn keybindings_fast_stroke_and_bare_bitmask_parity() {
    assert_eq!(stroke::normalize("⌘+⇧+Return").as_deref(), Some("cmd+shift+return"));
    assert_eq!(
        stroke::normalize("CoMmAnD+OpTiOn+OpenBracket").as_deref(),
        Some("cmd+opt+leftbracket")
    );
    assert_eq!(stroke::normalize("CTRL+F12").as_deref(), Some("ctrl+f12"));
    assert_eq!(stroke::normalize("ctrl+f020").as_deref(), Some("ctrl+f020"));
    assert_eq!(stroke::normalize("CTRL+F005").as_deref(), Some("ctrl+f005"));
    assert_eq!(stroke::normalize("cmd++").as_deref(), Some("cmd+plus"));
    assert_eq!(stroke::normalize("cmd+invalidkeyname"), None);

    assert!(bare::may_bind(Some("diffViewerFocused && !textInputFocus")));
    assert!(bare::may_bind(Some("keyMode == 'resize' && !terminalFocused")));
    assert!(!bare::may_bind(Some("diffViewerFocused && textInputFocus")));
    assert!(!bare::may_bind(Some("diffViewerFocused || markdownReadOnlyFocused")));
}

#[test]
fn fsio_publish_preserves_symlink_permissions_and_creates_missing_parent() {
    let dir = std::env::temp_dir().join(format!(
        "cmux-config-perf-parity-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let nested = dir.join("a/b/settings.json");
    cmux_config::fsio::publish(&nested, "{\"ok\":1}\n").unwrap();
    assert_eq!(std::fs::read_to_string(&nested).unwrap(), "{\"ok\":1}\n");

    let target = dir.join("real.json");
    std::fs::write(&target, "old").unwrap();
    std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o640)).unwrap();
    let link = dir.join("link.json");
    std::os::unix::fs::symlink(&target, &link).unwrap();

    cmux_config::fsio::publish(&link, "new").unwrap();
    assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
    assert_eq!(std::fs::read_to_string(&target).unwrap(), "new");
    assert_eq!(std::fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o640);

    let _ = std::fs::remove_dir_all(&dir);
}
