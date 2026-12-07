use cmux_action_catalog::{CMD, CTRL, OPT, SHIFT, Shortcut};
use unicode_width::UnicodeWidthStr;

use super::*;

fn strings(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn english() -> &'static Catalog {
    crate::localization::catalog_for_locale("en_US.UTF-8")
}

fn japanese() -> &'static Catalog {
    crate::localization::catalog_for_locale("ja_JP.UTF-8")
}

#[test]
fn every_welcome_action_exists_with_a_cmux_next_shortcut_and_localized_title() {
    let rows = resolve_shortcuts(english());
    assert_eq!(
        rows.len(),
        WELCOME_SHORTCUT_ACTIONS.len(),
        "every welcome action must exist in cmux-action-catalog with a default shortcut"
    );
    let expected = [
        ("newTab", "⌘N", "New Workspace"),
        ("newTab.default", "⌘T", "New Tab"),
        ("newSurface", "⌃`", "New Terminal Tab"),
        ("palette.newAgentChat", "⌘J S", "New Agent Chat"),
        ("home.openChiefDock", "⌘I", "Show/Hide Chief"),
        ("goToWorkspace", "⌘P", "Go to Workspace…"),
        ("commandPalette", "⇧⌘P", "Command Palette…"),
        ("toggleSidebar", "⌘B", "Toggle Left Sidebar"),
        ("splitRight", "⌘D", "Split Right"),
        ("splitDown", "⇧⌘D", "Split Down"),
        ("renameWorkspace", "⇧⌘R", "Rename Workspace…"),
        ("focusLocation", "⌘L", "Focus Location Bar"),
        ("openBrowser", "⇧⌘L", "New Browser Tab"),
        ("jumpToUnread", "⇧⌘U", "Jump to Latest Unread"),
        ("toggleUnread", "⌥⌘U", "Mark Tab Read/Unread"),
    ];
    let actual: Vec<(&str, &str, &str)> =
        rows.iter().map(|row| (row.action, row.keys.as_str(), row.label.as_str())).collect();
    assert_eq!(actual, expected);

    // Classic's Toggle Right Sidebar (⌘⌥B) was removed in cmux NEXT.
    assert!(!rows.iter().any(|row| row.label.contains("Right Sidebar")));

    let ja_rows = resolve_shortcuts(japanese());
    assert_eq!(ja_rows.len(), WELCOME_SHORTCUT_ACTIONS.len());
    assert_eq!(ja_rows[0].label, "新規ワークスペース");
    assert_eq!(ja_rows[2].label, "新規ターミナルタブ");
    assert_eq!(ja_rows[4].label, "Chief を表示/非表示");
}

#[test]
fn shortcut_glyph_formatting_matches_macos_menu_order() {
    assert_eq!(
        format_shortcut(&Shortcut { key: "p", modifiers: CMD | SHIFT | OPT | CTRL }),
        "⌃⌥⇧⌘P"
    );
    assert_eq!(format_shortcut(&Shortcut { key: "\r", modifiers: CTRL | CMD }), "⌃⌘↩");
    assert_eq!(format_shortcut(&Shortcut { key: "\t", modifiers: CTRL | SHIFT }), "⌃⇧⇥");
    assert_eq!(format_shortcut(&Shortcut { key: " ", modifiers: OPT | SHIFT }), "⌥⇧Space");
    assert_eq!(format_shortcut(&Shortcut { key: "\u{f700}", modifiers: OPT | CMD }), "⌥⌘↑");
    assert_eq!(format_shortcut(&Shortcut { key: "\u{f702}", modifiers: OPT | CMD }), "⌥⌘←");
    assert_eq!(format_shortcut(&Shortcut { key: "\u{f704}", modifiers: 0 }), "F1");
    assert_eq!(format_shortcut(&Shortcut { key: "\u{f70f}", modifiers: CMD }), "⌘F12");
}

#[test]
fn human_banner_matches_classic_logo_gradient_and_theme_colors() {
    let dark = render_human(english(), true, true);
    for rgb in [
        "0;212;255",
        "24;181;250",
        "48;150;245",
        "72;119;241",
        "96;88;239",
        "110;73;238",
        "124;58;237",
    ] {
        assert!(dark.contains(&format!("\x1b[38;2;{rgb}m")), "missing gradient stop {rgb}");
    }
    assert!(dark.contains("\x1b[38;2;130;130;140m"), "dark tagline color");
    assert!(dark.contains("\x1b[2m"), "dark subdued style");

    let light = render_human(english(), true, false);
    assert!(light.contains("\x1b[38;2;90;90;98m"), "light tagline color");
    assert!(light.contains("\x1b[38;2;100;100;108m"), "light subdued color");

    let plain = render_human(english(), false, true);
    assert!(!plain.contains("\x1b["), "NO_COLOR output must contain no ANSI escapes:\n{plain}");
    assert!(plain.contains("the open source terminal"));
    assert!(plain.contains("built for coding agents"));
    assert!(plain.contains("Shortcuts"));
    assert!(plain.contains("New Workspace"));
    assert!(plain.contains("New Terminal Tab"));
    assert!(plain.contains("New Agent Chat"));
    assert!(plain.contains("Show/Hide Chief"));
    assert!(!plain.contains("Toggle Right Sidebar"));
    assert!(plain.contains("https://cmux.com/docs"));
    assert!(plain.contains("https://discord.gg/xsgFEVrWCZ"));
    assert!(plain.contains("https://github.com/manaflow-ai/cmux (please leave a star ⭐)"));
    assert!(plain.contains("founders@cmux.com"));
    assert!(plain.contains("Run cmux --help for all commands."));
    assert!(plain.contains("Run cmux settings keyboard-shortcuts to edit shortcuts."));
    assert!(plain.contains("Run cmux feedback to report a bug."));

    // Every shortcut and link row's right column aligns at display column 22 (matching the logo).
    for expected in [
        "New Workspace",
        "New Terminal Tab",
        "New Agent Chat",
        "Command Palette…",
        "https://cmux.com/docs",
        "https://discord.gg/xsgFEVrWCZ",
        "founders@cmux.com",
    ] {
        let line = plain
            .lines()
            .find(|line| line.contains(expected))
            .unwrap_or_else(|| panic!("missing line for {expected}:\n{plain}"));
        let prefix = line.split(expected).next().unwrap_or_default();
        assert_eq!(UnicodeWidthStr::width(prefix), 2 + LABEL_COL_WIDTH, "misaligned row {line:?}");
    }
}

#[test]
fn japanese_banner_uses_japanese_copy_and_action_titles() {
    let plain = render_human(japanese(), false, true);
    assert!(plain.contains("オープンソースのターミナル"), "{plain}");
    assert!(plain.contains("ショートカット"), "{plain}");
    assert!(plain.contains("新規ワークスペース"), "{plain}");
    assert!(plain.contains("ドキュメント"), "{plain}");
    assert!(plain.contains("cmux settings keyboard-shortcuts"), "{plain}");
    assert!(plain.contains("cmux feedback"), "{plain}");
}

#[test]
fn json_payload_carries_shortcuts_links_and_commands() {
    let payload = json_payload(english());
    let shortcuts = payload["shortcuts"].as_array().expect("shortcuts array");
    assert_eq!(shortcuts.len(), WELCOME_SHORTCUT_ACTIONS.len());
    assert_eq!(shortcuts[0], json!({"action": "newTab", "keys": "⌘N", "label": "New Workspace"}));
    assert_eq!(payload["links"]["docs"], "https://cmux.com/docs");
    assert_eq!(payload["links"]["email"], "founders@cmux.com");
    assert_eq!(payload["commands"]["shortcuts"], "cmux settings keyboard-shortcuts");
    assert_eq!(payload["commands"]["feedback"], "cmux feedback");
}

#[test]
fn parse_accepts_empty_and_help_and_rejects_unknown_args() {
    assert_eq!(parse(&[], english()), Ok(Plan::Show));
    assert_eq!(parse(&strings(&["--"]), english()), Ok(Plan::Show));
    assert_eq!(parse(&strings(&["--help"]), english()), Ok(Plan::Help));
    assert_eq!(parse(&strings(&["-h"]), english()), Ok(Plan::Help));
    assert_eq!(parse(&strings(&["help"]), english()), Ok(Plan::Help));

    let err = parse(&strings(&["--bogus"]), english()).unwrap_err();
    assert!(err.contains("--bogus"), "{err}");
    let positional = parse(&strings(&["extra"]), english()).unwrap_err();
    assert!(positional.contains("extra"), "{positional}");
    let after_dash = parse(&strings(&["--", "--help"]), english()).unwrap_err();
    assert!(after_dash.contains("--help"), "{after_dash}");

    assert_eq!(run_if_requested(&strings(&["workspace", "list"])), None);
}

#[test]
fn root_help_lists_welcome_and_help_word_routes_to_welcome_help() {
    for locale in ["en_US.UTF-8", "ja_JP.UTF-8"] {
        let help = crate::localization::catalog_for_locale(locale).local_server.cmux_root_help;
        assert!(
            help.lines().any(|line| line.starts_with("  welcome ")),
            "{locale}: `cmux --help` must list welcome"
        );
    }
    let mut args = strings(&["help", "welcome"]);
    super::super::extra_help::rewrite_help_word_on(&mut args, super::super::Surface::Cmux);
    assert_eq!(args, strings(&["welcome", "--help"]));
}
