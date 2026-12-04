//! Point at Element… is in no menu (Lawrence, 2026-12-03: "get rid of right click point at element",
//! then "get rid of point at element" on a chat message's "…" menu). No right-click menu the catalog
//! builds offers it: not the agent chat's (it sat in Tools ▸ there), the tab's, the pane's, the
//! workspace row's or a sidebar item's; and no hand-built menu lists it as a row. The chat page's
//! own rows (background, message "…", composer and selection menus) are pinned in the app's
//! AgentPaneDevToolsMenuTests. The picker stays an action the command palette and the CLI run.
use cmux_action_catalog::context_menus;
use cmux_action_catalog::hand_built_menus::MENUS;
use cmux_action_catalog::{Decision, PALETTE, find};

const POINTER: &str = "agentPane.togglePointerInspector";

#[test]
fn no_menu_offers_point_at_element() {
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
    for action in cmux_action_catalog::actions() {
        for placement in action.surface_plan.context_menus {
            let label = placement.label.as_ref().map_or(action.title.en, |l| l.en);
            assert!(
                !label.starts_with("Point at Element"),
                "{} places a row titled {label:?} in the {} menu",
                action.id,
                placement.context
            );
        }
    }
}

#[test]
fn point_at_element_stays_in_the_command_palette() {
    let pointer = find(POINTER).expect("Point at Element stays an action");
    assert_eq!(pointer.surface_plan.palette, Decision::Offered);
    assert_ne!(pointer.surfaces & PALETTE, 0);
    assert_eq!(pointer.cli_name, "agent toggle-ui-pointer");
}
