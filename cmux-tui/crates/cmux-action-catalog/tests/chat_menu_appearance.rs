//! The agent chat's right-click menu, simplified (Lawrence, 2026-12-03: "simplify change
//! background/theme/follow desktop wallpaper").
//!
//! - The chat menu's three appearance rows (Change Background…, Theme ▸, Follow Desktop Wallpaper)
//!   are one Appearance ▸ row: the two background rows, a separator, then Theme ▸.
//! - No other menu repeats those rows outside an Appearance folder, except the window background's
//!   own menu, whose every row is about the background.
use cmux_action_catalog::context_menus::{self, Entry};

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
