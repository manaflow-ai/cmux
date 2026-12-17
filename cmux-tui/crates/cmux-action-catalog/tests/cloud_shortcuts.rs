//! Cloud's default keys match classic cmux (`Sources/KeyboardShortcutSettings.swift` on main), for
//! muscle memory: Cmd-Y is New Cloud Workspace and Shift-Cmd-Y New Cloud Machine.
//!
//! Classic has no browser history key, so Cmd-Y was free there. Here Show Browser History keeps
//! Cmd-Y while a browser has the keyboard: it requires `browserFocused`, so it is the more specific
//! default and wins there (the binding table ranks by required facts, as Cmd-R is Reload in a page
//! and Rename Tab elsewhere); everywhere else Cmd-Y opens a Cloud workspace.
use cmux_action_catalog::{CMD, SHIFT, actions, find};

/// Every action whose default shortcut is `key` with exactly `modifiers`, with its required facts.
fn on(key: &str, modifiers: u8) -> Vec<(&'static str, Vec<&'static str>)> {
    actions()
        .iter()
        .filter(|a| a.default_shortcut.is_some_and(|s| s.key == key && s.modifiers == modifiers))
        .map(|a| (a.id, a.requires.to_vec()))
        .collect()
}

#[test]
fn cmd_y_is_new_cloud_workspace_and_shift_cmd_y_new_cloud_machine() {
    let workspace = find("newCloudWorkspace").unwrap().default_shortcut.unwrap();
    assert_eq!((workspace.key, workspace.modifiers), ("y", CMD));
    let machine = find("newCloudMachine").unwrap().default_shortcut.unwrap();
    assert_eq!((machine.key, machine.modifiers), ("y", SHIFT | CMD));
}

#[test]
fn cmd_y_shows_browser_history_only_while_a_browser_has_the_keyboard() {
    let mut owners = on("y", CMD);
    owners.sort();
    assert_eq!(
        owners,
        [("browserShowHistory", vec!["browserFocused"]), ("newCloudWorkspace", vec![])],
        "Cmd-Y: New Cloud Workspace everywhere, Show Browser History in a focused browser only"
    );
}

#[test]
fn shift_cmd_y_is_new_cloud_machine_alone() {
    assert_eq!(on("y", SHIFT | CMD), [("newCloudMachine", vec![])]);
}

#[test]
fn both_cloud_keys_reach_the_keyboard_and_the_menu() {
    for id in ["newCloudWorkspace", "newCloudMachine"] {
        let action = find(id).unwrap();
        assert!(action.requires.is_empty(), "{id} runs with no context fact");
        assert_eq!(action.main_menu, Some("file"), "{id} shows its key in the File menu");
    }
}
