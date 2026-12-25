//! Shift-Cmd-L opens the unified browser/chat surface.
//!
//! `openBrowser` owns the shortcut, so terminal-first and chat-first work styles
//! take the same browser-tab path.
use cmux_action_catalog::{bindings, find, json, Binding, CMD, SHIFT};

fn binding_tables() -> [&'static [Binding]; 11] {
    [
        bindings::TAB_CYCLE_ALIASES,
        bindings::WORKSPACES_AS_TABS,
        bindings::HOME_CHAT_SWITCHING,
        bindings::SCOPED_DEFAULTS,
        bindings::PANE_RESIZE_ALIASES,
        bindings::PANE_FOCUS_ALIASES,
        bindings::FOCUS_HISTORY_ALIASES,
        bindings::ZOOM_ALIASES,
        bindings::SPACE_ALIASES,
        bindings::PALETTE_KEYS,
        bindings::LIST_NAVIGATION,
    ]
}

#[test]
fn shift_cmd_l_opens_browser() {
    let open_browser = find("openBrowser").expect("openBrowser exists");
    let shortcut = open_browser
        .default_shortcut
        .expect("openBrowser has Shift-Cmd-L");
    assert_eq!((shortcut.key, shortcut.modifiers), ("l", SHIFT | CMD));
    let aliases: Vec<&Binding> = binding_tables()
        .into_iter()
        .flatten()
        .filter(|b| {
            b.keys.len() == 1 && b.keys[0].key == "l" && b.keys[0].modifiers == (SHIFT | CMD)
        })
        .collect();
    assert!(
        aliases.is_empty(),
        "Shift-Cmd-L must come from openBrowser's catalog shortcut: {aliases:?}"
    );
}

#[test]
fn catalog_json_exports_shift_cmd_l_for_open_browser() {
    let value = json::catalog_value(0);
    let open_browser = value["actions"]
        .as_array()
        .expect("actions array")
        .iter()
        .find(|a| a["id"] == "openBrowser")
        .expect("openBrowser action exported");
    let shortcut = &open_browser["defaultShortcut"];
    assert_eq!(shortcut["key"], "l");
    assert!(shortcut["modifiers"].as_array().is_some_and(|m| {
        m.len() == 2 && m.iter().any(|v| v == "shift") && m.iter().any(|v| v == "cmd")
    }));
}
