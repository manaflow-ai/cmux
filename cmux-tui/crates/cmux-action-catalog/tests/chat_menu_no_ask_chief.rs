//! The agent chat's right-click menu has no Ask Chief About This… row (Lawrence, 2026-12-03: "get rid of ask
//! chief about this"), nor its menu for selected text. The action stays on the sidebar's workspace row and the
//! tab menu.
use cmux_action_catalog::context_menus::{self, Entry};
use cmux_action_catalog::find;

const ASK_CHIEF: &str = "home.messageAbout";

#[test]
fn the_chat_menu_has_no_ask_chief_row() {
    let chat =
        context_menus::menus().into_iter().find(|m| m.context == "agentChat").expect("agentChat");
    let mut ids = context_menus::referenced_ids(&chat.entries);
    ids.extend(chat.selection.as_deref().map(context_menus::referenced_ids).unwrap_or_default());
    assert!(!ids.contains(&ASK_CHIEF), "the chat menu offers Ask Chief About This…");
    let ask = find(ASK_CHIEF).expect("Ask Chief About This… stays an action");
    assert!(ask.surface_plan.context_menus.iter().all(|p| p.context != "agentChat"));
    // No separator at either end or two in a row.
    assert!(!matches!(chat.entries.first(), Some(Entry::Separator)));
    assert!(!matches!(chat.entries.last(), Some(Entry::Separator)));
    assert!(!chat.entries.windows(2).any(|w| matches!(w, [Entry::Separator, Entry::Separator])));
}

#[test]
fn ask_chief_stays_on_the_workspace_row_and_tab_menus() {
    let ask = find(ASK_CHIEF).unwrap();
    for context in ["workspaceRow", "tab"] {
        assert!(ask.surface_plan.context_menus.iter().any(|p| p.context == context), "{context}");
    }
}
