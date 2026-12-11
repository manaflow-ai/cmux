//! Send to Chief on selected text is gone (Lawrence, 2026-12-01: "get rid of 'send to chief'"):
//! no `home.sendSelectionToChief` action, no catalog row titled "Send to Chief", and no catalog
//! string for it or with that English text, so no context menu (terminal, browser, Markdown or chat
//! selection), the palette, a shortcut, the CLI nor MCP offers it. Send To… stays on the selection
//! menus and reaches Chief like any other chat.
use cmux_action_catalog::{actions, find, strings};

#[test]
fn send_to_chief_has_no_action_title_or_string() {
    assert!(
        find("home.sendSelectionToChief").is_none(),
        "home.sendSelectionToChief is still an action"
    );
    let titled: Vec<_> = actions()
        .filter(|a| a.title.en.eq_ignore_ascii_case("Send to Chief"))
        .map(|a| a.id)
        .collect();
    assert!(titled.is_empty(), "these actions are titled Send to Chief: {titled:?}");
    let keys: Vec<_> = strings::entries()
        .filter(|(_, key, values)| {
            *key == "action.home.sendSelectionToChief"
                || values.first().is_some_and(|en| en.eq_ignore_ascii_case("Send to Chief"))
        })
        .map(|(_, key, _)| key)
        .collect();
    assert!(keys.is_empty(), "strings left for Send to Chief: {keys:?}");
}

#[test]
fn selected_text_still_offers_send_to() {
    let send_to = find("home.sendSelectionTo").expect("Send To… is an action");
    assert_eq!(send_to.title.en, "Send To…");
}
