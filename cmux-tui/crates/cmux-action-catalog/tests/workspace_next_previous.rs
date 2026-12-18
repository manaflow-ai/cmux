//! Next / Previous Workspace (Aziz, 2026-12-18): actions that step the sidebar's workspaces, with no default
//! keys. People pick their own on Settings > Shortcuts, in keybindings.json or with `cmux keybinding set`.
use cmux_action_catalog::{KEYBOARD, PALETTE, find};

#[test]
fn next_and_previous_workspace_are_rebindable_and_unbound_by_default() {
    for id in ["workspace.next", "workspace.previous"] {
        let action = find(id).unwrap_or_else(|| panic!("{id} is an action"));
        assert!(action.surfaces & KEYBOARD != 0, "{id} is on Settings > Shortcuts");
        assert!(action.surfaces & PALETTE != 0, "{id} is in the palette");
        assert!(action.default_shortcut.is_none(), "{id} ships unbound");
        assert!(action.requires.is_empty(), "{id} works from any focus: {:?}", action.requires);
    }
}
