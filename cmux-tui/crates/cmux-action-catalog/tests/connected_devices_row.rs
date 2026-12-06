//! Connected Devices… (`terminal.connectedDevices`) opens the tab's terminal's shared-size popover
//! (its grid, every device showing it, this Mac's Terminal Size When Shared) from the tab's
//! right-click, at the menu's top level, and from the palette. Aziz, 2026-12-04: "Similar
//! configuration should be accessible via the context menu of the tab on Mac."
use cmux_action_catalog::context_menus::{ESSENTIALS, Entry};
use cmux_action_catalog::model::{CONTEXT_MENU, PALETTE};
use cmux_action_catalog::{find, strings};

#[test]
fn connected_devices_is_a_tab_row_and_a_palette_row() {
    let action = find("terminal.connectedDevices").expect("Connected Devices…");
    assert_eq!(strings::resolve(&action.title, 0), "Connected Devices…");
    assert_eq!(
        action.category, "terminal",
        "a terminal action: the App binds a handler (HandlerCoverage)"
    );
    assert_eq!(action.targets, ["tab"], "it acts on the right-clicked tab's terminal");
    assert_ne!(action.surfaces & PALETTE, 0, "the palette finds it");
    assert_ne!(action.surfaces & CONTEXT_MENU, 0, "the tab's right-click shows it");
    assert!(
        action.surface_plan.context_menus.iter().any(|placement| placement.context == "tab"),
        "it is placed on the tab menu"
    );
    for word in ["iphone", "phone", "device", "size", "resize", "dimensions", "take over"] {
        assert!(action.keywords.contains(&word), "a search for {word:?} finds it");
    }
}

#[test]
fn connected_devices_is_at_the_top_of_the_tab_menu() {
    let (_, tab) =
        ESSENTIALS.iter().find(|(menu, _)| *menu == "tab").expect("the tab menu's essentials");
    assert!(
        tab.top.contains(&Entry::Action("terminal.connectedDevices")),
        "shown only while another device shows the terminal, so it sits at the top level, not in More"
    );
}
