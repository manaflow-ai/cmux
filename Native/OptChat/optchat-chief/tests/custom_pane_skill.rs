//! The Chief's custom-pane skill teaches the local web-app path, including
//! scoped `cmux.call` access and the App Store review flow.

use optchat_chief::skills;

#[test]
fn the_custom_pane_skill_ships_to_every_chief() {
    let dir = tempfile::tempdir().unwrap();
    let shared = skills::shared_dir(&dir.path().join("default"));
    let written = skills::install_builtin(&shared).unwrap();
    assert!(
        written.contains(&"cmux-custom-pane".to_owned()),
        "{written:?}"
    );

    let loaded = skills::load(&shared, &skills::chief_dir(&dir.path().join("default")));
    let skill = loaded
        .iter()
        .find(|s| s.name == "cmux-custom-pane")
        .expect("cmux-custom-pane loads");
    assert_eq!(
        skill.description,
        "Build the user a custom pane in cmux, a small web app of their own (a dashboard, board, tracker or panel) that reads and drives cmux through cmux.call, opened beside the chat with hot reload; also edit one or submit it to the cmux App Store for review. Use when the user asks for a pane, panel, widget, dashboard or web app inside cmux; a native macOS app (SwiftUI or AppKit) in a pane is cmux-native-pane instead."
    );

    let text = std::fs::read_to_string(&skill.path).unwrap();
    for needle in [
        "cmux-tui --json raw command --request-json",
        "cmux-app.v2.json",
        "cmux.call(op, params)",
        "resolves to the op's\n  value itself",
        "globalThis.cmux?.call",
        "agent_tree.list",
        "agent_tree:read",
        "compaction.slots",
        "optionalScopes",
        "cmux app store --app local/standup-board",
        "cmux app open --app local/standup-board",
        "messageHandlers?.cmuxPage",
        "Never\n  declare your own top-level `cmux`",
        "Submit for Review",
    ] {
        assert!(text.contains(needle), "skill lacks {needle}");
    }
}

/// The skill's helper must load beside the pane's non-configurable `cmux`
/// global: a top-level `const cmux`/`let cmux` would be a SyntaxError there.
#[test]
fn the_custom_pane_skill_never_declares_a_top_level_cmux() {
    let text = include_str!("../skills/cmux-custom-pane/SKILL.md");
    for bad in ["const cmux", "let cmux ", "var cmux", "{value: ["] {
        assert!(!text.contains(bad), "skill contains {bad}");
    }
    assert!(!text.contains("samples/apps/workspace-board"));
}
