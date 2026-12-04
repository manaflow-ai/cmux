//! The agent chat's right-click menu, simplified (Lawrence, 2026-12-03: "get rid of right click
//! point at element. simplify change background/theme/follow desktop wallpaper").
//!
//! - Point at Element… is in no right-click menu: not the chat's (it sat in Tools ▸ there), the
//!   tab's, the pane's, the workspace row's or a sidebar item's, and no hand-built menu lists it.
//!   The picker stays an action the command palette, its key and the CLI run.
//! - The chat menu's three appearance rows (Change Background…, Theme ▸, Follow Desktop Wallpaper)
//!   are one Appearance ▸ row: the two background rows, a separator, then Theme ▸.
//! - No other menu repeats those rows outside an Appearance folder, except the window background's
//!   own menu, whose every row is about the background.
use cmux_action_catalog::context_menus::{self, Entry};
use cmux_action_catalog::hand_built_menus::MENUS;
use cmux_action_catalog::{Decision, PALETTE, find};

const POINTER: &str = "agentPane.togglePointerInspector";
const CHANGE_BACKGROUND: &str = "appearance.changeBackground";
const FOLLOW_DESKTOP: &str = "appearance.background.followDesktop";
const THEME: &str = "workspace.setTheme";

fn menu(context: &str) -> context_menus::Menu {
    context_menus::menus().into_iter().find(|m| m.context == context).expect(context)
}

/// Every id in `entries`, with the folder it sits in (None at the top level).
fn placed(
    entries: &[Entry],
    folder: Option<&'static str>,
    out: &mut Vec<(&'static str, Option<&'static str>)>,
) {
    for entry in entries {
        match entry {
            Entry::Action(id) | Entry::Choices(id) => out.push((id, folder)),
            Entry::Separator => {}
            Entry::Submenu(id, children) => {
                out.push((id, folder));
                placed(children, folder, out);
            }
            Entry::Folder(name, children) => placed(children, Some(name), out),
        }
    }
}

#[test]
fn no_right_click_menu_offers_point_at_element() {
    for menu in context_menus::menus() {
        let mut ids = context_menus::referenced_ids(&menu.entries);
        ids.extend(
            menu.selection.as_deref().map(context_menus::referenced_ids).unwrap_or_default(),
        );
        assert!(!ids.contains(&POINTER), "the {} menu offers Point at Element…", menu.context);
    }
    let pointer = find(POINTER).expect("Point at Element stays an action");
    assert!(
        pointer.surface_plan.context_menus.is_empty(),
        "{:?}",
        pointer.surface_plan.context_menus
    );
    for menu in MENUS {
        assert!(
            !menu.rows.contains(&POINTER),
            "the hand-built {} menu lists Point at Element…",
            menu.name
        );
    }
}

#[test]
fn point_at_element_stays_in_the_command_palette() {
    let pointer = find(POINTER).expect("Point at Element stays an action");
    assert_eq!(pointer.surface_plan.palette, Decision::Offered);
    assert_ne!(pointer.surfaces & PALETTE, 0);
    assert_eq!(pointer.cli_name, "agent toggle-ui-pointer");
}

#[test]
fn the_chat_menu_shows_one_appearance_row() {
    let chat = menu("agentChat");
    let appearance: Vec<&Entry> =
        chat.entries.iter().filter(|e| matches!(e, Entry::Folder("appearance", _))).collect();
    let [Entry::Folder(_, children)] = appearance.as_slice() else {
        panic!("the chat menu has no single Appearance ▸ row: {:?}", chat.entries);
    };
    assert_eq!(
        children,
        &vec![
            Entry::Action(CHANGE_BACKGROUND),
            Entry::Action(FOLLOW_DESKTOP),
            Entry::Separator,
            Entry::Choices(THEME),
        ],
    );
    for id in [CHANGE_BACKGROUND, FOLLOW_DESKTOP, THEME] {
        assert!(
            !chat.entries.contains(&Entry::Action(id))
                && !chat.entries.contains(&Entry::Choices(id)),
            "{id} is still a top-level row of the chat menu"
        );
    }
}

#[test]
fn no_other_menu_repeats_the_appearance_rows_outside_appearance() {
    for menu in context_menus::menus() {
        if menu.context == "windowBackground" {
            continue;
        }
        let mut rows = Vec::new();
        placed(&menu.entries, None, &mut rows);
        if let Some(selection) = &menu.selection {
            placed(selection, None, &mut rows);
        }
        for (id, folder) in rows {
            if [CHANGE_BACKGROUND, FOLLOW_DESKTOP, THEME].contains(&id) {
                assert_eq!(
                    folder,
                    Some("appearance"),
                    "the {} menu shows {id} outside Appearance ▸",
                    menu.context
                );
            }
        }
    }
}
