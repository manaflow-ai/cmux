//! Terminal Theme is gone (Lawrence 2026-12-07: "in cmd shift p get rid of terminal theme; we
//! should only have app theme and workspace theme"). A terminal has no theme of its own: it
//! follows its workspace theme, then its space's, then the app theme. So the palette offers no
//! `terminal.setTheme` or `terminal.clearTheme`, no action is titled "Terminal Theme", and the
//! only theme actions left are the workspace ones and the space (room) ones above them.
use cmux_action_catalog::model::PALETTE;
use cmux_action_catalog::{actions, find, strings};

#[test]
fn terminal_theme_has_no_action_or_string() {
    for id in ["terminal.setTheme", "terminal.clearTheme"] {
        assert!(find(id).is_none(), "{id} is still an action");
    }
    let titled: Vec<_> =
        actions().filter(|a| a.title.en.contains("Terminal Theme")).map(|a| a.id).collect();
    assert!(titled.is_empty(), "actions still titled Terminal Theme: {titled:?}");
    let keys: Vec<_> = strings::entries()
        .filter(|(_, key, _)| key.starts_with("action.terminal.") && key.contains("Theme"))
        .map(|(_, key, _)| key)
        .collect();
    assert!(keys.is_empty(), "strings left for Terminal Theme: {keys:?}");
}

#[test]
fn palette_theme_actions_are_workspace_and_space_only() {
    let mut ids: Vec<_> = actions()
        .filter(|a| {
            a.surfaces & PALETTE != 0
                && (a.id.ends_with(".setTheme") || a.id.ends_with(".clearTheme"))
        })
        .map(|a| a.id)
        .collect();
    ids.sort_unstable();
    assert_eq!(
        ids,
        ["space.clearTheme", "space.setTheme", "workspace.clearTheme", "workspace.setTheme"],
        "the palette's theme actions"
    );
}
