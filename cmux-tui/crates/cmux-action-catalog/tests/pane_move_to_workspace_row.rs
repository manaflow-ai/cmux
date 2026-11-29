//! Move Pane to Workspace… (`pane.moveToWorkspace`, Lawrence 2026-11-28): the focused pane, with
//! every tab, into another workspace picked in the palette, as Move Tab to Workspace… does for one
//! tab. One registered action serves the palette, `cmux pane move-to-workspace --workspace <ws>`
//! and MCP; its siblings Move Pane to New Workspace and Move Pane to New Window stay their own rows.
use cmux_action_catalog::model::PALETTE;
use cmux_action_catalog::{find, strings};

#[test]
fn move_pane_to_workspace_picks_a_workspace_in_the_palette_and_on_the_cli() {
    let action = find("pane.moveToWorkspace").expect("Move Pane to Workspace…");
    assert_eq!(strings::resolve(&action.title, 0), "Move Pane to Workspace…");
    assert_ne!(action.surfaces & PALETTE, 0, "the row is in the palette");
    assert_eq!(action.targets, ["pane"]);
    assert_eq!(action.category, "pane");
    assert_eq!(action.cli_name, "pane move-to-workspace");
    let [workspace] = action.arguments else {
        panic!("one argument: {:?}", action.arguments.len())
    };
    assert_eq!(workspace.name, "workspace", "the same argument Move Tab to Workspace… takes");
    assert!(workspace.required);
    let tab = find("tab.moveToWorkspace").expect("Move Tab to Workspace…");
    assert_eq!(workspace.name, tab.arguments[0].name);
    for word in ["workspace", "pane", "send"] {
        assert!(action.keywords.contains(&word), "a search for {word:?} finds it");
    }
}

#[test]
fn every_pane_move_is_offered_in_the_palette() {
    for id in ["pane.moveToWorkspace", "pane.moveToNewWorkspace", "pane.moveToNewWindow"] {
        let action = find(id).unwrap_or_else(|| panic!("{id}"));
        assert_ne!(action.surfaces & PALETTE, 0, "{id} is not in the palette");
        assert!(action.cli_name.starts_with("pane move-to-"), "{id}: {}", action.cli_name);
    }
}
