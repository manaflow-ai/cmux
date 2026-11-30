//! Parity with the Swift `KeybindingPageWrites` routes it replaces: each case is one branch of the
//! old `toConfig`, `movesFamily`, `movesUnsetFamily` and `alternateIndex`, with the answer the Swift
//! gave on the same facts (NumberedShortcutPageTests, KeybindingsPageRowsTests,
//! KeybindingsFileRelaunchTests drive these through the page).

use super::*;
use serde_json::json;

fn target(source: Source) -> Target {
    Target { source, from_file: false, argument: None, when: None, keys: vec!["cmd k".into()] }
}

fn facts() -> Facts {
    Facts {
        keys: vec!["cmd k".into()],
        first_key: Some("k".into()),
        args_empty: true,
        ..Facts::default()
    }
}

#[test]
fn to_config_takes_one_key_in_the_actions_own_when() {
    assert!(to_config(&facts()));
    let mut chord = facts();
    chord.keys = vec!["ctrl k".into(), "s".into()];
    assert!(to_config(&chord));
    let mut three = facts();
    three.keys = vec!["a".into(), "b".into(), "c".into()];
    assert!(!to_config(&three), "three keys go to keybindings.json");
}

#[test]
fn to_config_needs_the_actions_own_context() {
    let mut scoped = facts();
    scoped.requiring = Some("terminalFocused".into());
    assert!(!to_config(&scoped), "no `when` sent: not the action's own");
    scoped.when = Some("terminalFocused".into());
    assert!(to_config(&scoped));
    scoped.when = Some("terminalFocused && !vim".into());
    assert!(!to_config(&scoped));
}

#[test]
fn to_config_reads_the_targets_when_over_the_actions() {
    let mut row = facts();
    row.requiring = Some("terminalFocused".into());
    row.target = Some(Target { when: Some("onHome".into()), ..target(Source::Default) });
    row.when = Some("onHome".into());
    assert!(to_config(&row));
    row.when = Some("terminalFocused".into());
    assert!(!to_config(&row));
    // A target with no `when` falls back to the action's own context, as the Swift `??` did.
    row.target = Some(target(Source::Default));
    assert!(to_config(&row));
    row.when = None;
    assert!(!to_config(&row));
}

#[test]
fn to_config_refuses_app_file_entries_and_families() {
    let mut app = facts();
    app.target = Some(target(Source::App));
    assert!(!to_config(&app));
    let mut file = facts();
    file.target = Some(Target { from_file: true, ..target(Source::User) });
    assert!(!to_config(&file));
    // A default entry's from_file flag is never set by the app; a user entry's is what counts.
    let mut default_flagged = facts();
    default_flagged.target = Some(Target { from_file: true, ..target(Source::Default) });
    assert!(to_config(&default_flagged));
    let mut family = facts();
    family.digits_family = true;
    assert!(!to_config(&family));
}

#[test]
fn moves_unset_family_needs_unset_no_args_own_when() {
    let mut unset = facts();
    unset.unset = true;
    assert!(moves_unset_family(&unset));
    unset.args_empty = false;
    assert!(!moves_unset_family(&unset));
    unset.args_empty = true;
    unset.when = Some("x".into());
    assert!(!moves_unset_family(&unset));
    assert!(!moves_unset_family(&facts()), "a bound family is not unset");
}

#[test]
fn moves_family_with_no_target_needs_a_digit() {
    let mut unset = facts();
    unset.unset = true;
    for digit in 1..=9 {
        unset.first_key = Some(digit.to_string());
        assert!(moves_family(&unset), "{digit}");
    }
    for key in ["0", "k", "12", "", "１"] {
        unset.first_key = Some(key.into());
        assert!(!moves_family(&unset), "{key:?}");
    }
    let mut bound = facts();
    bound.first_key = Some("1".into());
    assert!(!moves_family(&bound));
}

#[test]
fn moves_family_with_a_target_needs_its_digit_in_its_place() {
    let mut row = facts();
    row.first_key = Some("3".into());
    row.target = Some(Target { argument: Some("3".into()), ..target(Source::User) });
    assert!(moves_family(&row));
    row.first_key = Some("4".into());
    assert!(!moves_family(&row), "another key rebinds that digit alone");
    row.first_key = Some("3".into());
    row.when = Some("x".into());
    assert!(!moves_family(&row), "another place");
    row.when = None;
    row.target =
        Some(Target { argument: Some("3".into()), from_file: true, ..target(Source::User) });
    assert!(!moves_family(&row), "keybindings.json's digit");
    row.target = Some(Target { argument: Some("3".into()), ..target(Source::App) });
    assert!(!moves_family(&row));
    row.target = Some(Target { argument: Some("3".into()), ..target(Source::Default) });
    assert!(moves_family(&row));
}

#[test]
fn alternate_index_finds_one_of_several_cmux_json_keys() {
    let mut row = facts();
    row.configured = Some(vec![vec!["cmd j".into()], vec!["cmd k".into()]]);
    row.target = Some(target(Source::User));
    assert_eq!(alternate_index(&row), Some(1));
    row.target = Some(target(Source::Default));
    assert_eq!(alternate_index(&row), Some(1));
    row.target = Some(Target { keys: vec!["cmd x".into()], ..target(Source::User) });
    assert_eq!(alternate_index(&row), None);
}

#[test]
fn alternate_index_none_for_one_key_digits_apps_files() {
    let mut row = facts();
    row.target = Some(target(Source::User));
    row.configured = Some(vec![vec!["cmd k".into()]]);
    assert_eq!(alternate_index(&row), None, "one key is not alternates");
    row.configured = Some(vec![vec!["cmd j".into()], vec!["cmd k".into()]]);
    for source in [Source::App, Source::Ghostty, Source::GhosttyFallback] {
        row.target = Some(target(source));
        assert_eq!(alternate_index(&row), None, "{source:?}");
    }
    row.target = Some(Target { argument: Some("1".into()), ..target(Source::User) });
    assert_eq!(alternate_index(&row), None);
    row.target = Some(Target { from_file: true, ..target(Source::User) });
    assert_eq!(alternate_index(&row), None);
    row.target = None;
    assert_eq!(alternate_index(&row), None);
    row.target = Some(target(Source::User));
    row.configured = None;
    assert_eq!(alternate_index(&row), None);
}

#[test]
fn the_wire_shape_the_app_sends() {
    let facts: Facts = serde_json::from_value(json!({
        "target": {"source": "user", "fromFile": false, "argument": "2", "when": null, "keys": ["1048576 2"]},
        "keys": ["1048576 2"], "firstKey": "2", "when": null, "requiring": null,
        "digitsFamily": true, "unset": false, "configured": [["1048576 1"]],
    }))
    .unwrap();
    assert!(facts.args_empty, "absent argsEmpty: no args");
    let plan = serde_json::to_value(plan(&facts)).unwrap();
    assert_eq!(
        plan,
        json!({"toConfig": false, "movesUnsetFamily": false, "movesFamily": true, "alternateIndex": null})
    );
}

#[test]
fn sources_read_the_apps_names() {
    for (name, source) in [
        ("ghostty-fallback", Source::GhosttyFallback),
        ("default", Source::Default),
        ("app", Source::App),
        ("ghostty", Source::Ghostty),
        ("user", Source::User),
    ] {
        assert_eq!(serde_json::from_value::<Source>(json!(name)).unwrap(), source);
    }
}
