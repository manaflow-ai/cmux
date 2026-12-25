//! Shift-Cmd-L always opens the New Tab page with its browser omnibar.
//!
//! - `Cmd-T` remains `newTab.default`'s catalog shortcut (`when: None`, no arguments).
//! - `Shift-Cmd-L` is bound in `SCOPED_DEFAULTS` to `newTab.page` (`when: None`, no argument,
//!   no arguments, `source: "default"`), so terminal-first work styles cannot intercept it.
//! - `openBrowser` remains available on the palette, keyboard rebind, context menu, and CLI
//!   (`tab new-browser`).
use cmux_action_catalog::{Binding, CMD, SHIFT, actions, bindings, find, json};

/// Every default binding table loaded by the app's binding table.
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
fn shift_cmd_l_always_opens_new_tab_page() {
    let new_tab = find("newTab.default").expect("newTab.default exists");
    let cmd_t = new_tab.default_shortcut.expect("newTab.default has Cmd-T");
    assert_eq!((cmd_t.key, cmd_t.modifiers), ("t", CMD));
    assert!(new_tab.requires.is_empty(), "Cmd-T is unscoped");

    // No catalog action claims Shift-Cmd-L as its default shortcut.
    let catalog_owners: Vec<&str> = actions()
        .filter(|a| {
            a.default_shortcut.is_some_and(|s| s.key == "l" && s.modifiers == (SHIFT | CMD))
        })
        .map(|a| a.id)
        .collect();
    assert!(
        catalog_owners.is_empty(),
        "Shift-Cmd-L should not be a catalog default shortcut: {catalog_owners:?}"
    );

    // Exactly one default binding claims Shift-Cmd-L, and it routes identically to Cmd-T.
    let matches: Vec<&Binding> = binding_tables()
        .into_iter()
        .flatten()
        .filter(|b| {
            b.keys.len() == 1 && b.keys[0].key == "l" && b.keys[0].modifiers == (SHIFT | CMD)
        })
        .collect();
    assert_eq!(
        matches.len(),
        1,
        "expected exactly one default binding for Shift-Cmd-L: {matches:?}"
    );
    let binding = matches[0];
    assert_eq!(binding.command, "newTab.page");
    assert!(find("newTab.page").is_some(), "newTab.page exists");
    assert_eq!(binding.when, None, "Shift-Cmd-L must be unscoped like Cmd-T");
    assert_eq!(binding.argument, None);
    assert!(binding.arguments.is_empty());
    assert_eq!(binding.source, "default");

    // openBrowser has no default shortcut, while staying a valid action with optional URL.
    let open_browser = find("openBrowser").expect("openBrowser exists");
    assert_eq!(open_browser.default_shortcut, None);
    assert_eq!(open_browser.cli_name, "tab new-browser");
}

#[test]
fn catalog_json_exports_shift_cmd_l_for_new_tab_page() {
    let value = json::catalog_value(0);
    let scoped =
        value["key_binding_defaults"]["scoped_defaults"].as_array().expect("scoped_defaults array");
    let entry = scoped
        .iter()
        .find(|row| {
            row["keys"].as_array().is_some_and(|keys| {
                keys.len() == 1
                    && keys[0]["key"] == "l"
                    && keys[0]["modifiers"].as_array().is_some_and(|m| {
                        m.len() == 2
                            && m.iter().any(|v| v == "shift")
                            && m.iter().any(|v| v == "cmd")
                    })
            })
        })
        .expect("Shift-Cmd-L exported in scoped_defaults");
    assert_eq!(entry["command"], "newTab.page");
    assert!(entry["when_text"].is_null());
    assert!(entry["argument"].is_null());
    assert!(entry["arguments"].as_object().is_some_and(|m| m.is_empty()));
    assert_eq!(entry["source"], "default");

    let new_tab_page = value["actions"]
        .as_array()
        .expect("actions array")
        .iter()
        .find(|a| a["id"] == "newTab.page")
        .expect("newTab.page action exported");
    assert_eq!(new_tab_page["opensWorkspaceContent"], true);
    let aliases = new_tab_page["computed"]["default_aliases"]
        .as_array()
        .expect("newTab.page computed.default_aliases");
    assert!(
        aliases.iter().any(|a| {
            a["when"].is_null()
                && a["keys"].as_array().is_some_and(|keys| {
                    keys.len() == 1
                        && keys[0]["key"] == "l"
                        && keys[0]["modifiers"].as_array().is_some_and(|m| {
                            m.len() == 2
                                && m.iter().any(|v| v == "shift")
                                && m.iter().any(|v| v == "cmd")
                        })
                })
        }),
        "Shift-Cmd-L missing from newTab.page computed.default_aliases: {aliases:?}"
    );

    let open_browser = value["actions"]
        .as_array()
        .expect("actions array")
        .iter()
        .find(|a| a["id"] == "openBrowser")
        .expect("openBrowser action exported");
    assert!(open_browser["defaultShortcut"].is_null());
}
