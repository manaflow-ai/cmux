//! Go Back / Go Forward's default keys (Lawrence 2026-12-02: "get rid of cmd[] shortcuts for
//! navigating history, only allow cmd opt <> potentially we should add cmd opt [] if it doesnt
//! conflict with anything").
//!
//! - Opt-Cmd-, / Opt-Cmd-. are the titlebar's Go Back / Go Forward in every pane.
//! - Cmd-[ / Cmd-] switch pane surfaces outside browser content. A browser page keeps those
//!   keys for its own Back / Forward (Chrome and Safari's), which need that page to have the keyboard.
//! - Opt-Cmd-[ / Opt-Cmd-] stay Previous / Next Space (spaces-overhaul-DESIGN.md "Keys"), so they
//!   are not history keys too. In the code editor (Monaco) they are Fold / Unfold.
use cmux_action_catalog::{Binding, CMD, OPT, actions, bindings, find};

const HISTORY: &[&str] =
    &["focusHistoryBack", "focusHistoryForward", "focusHistoryLast", "focusHistoryBackSession"];

/// Every default binding list, as the app's binding table loads them.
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

/// Every default key on `(key, modifiers)`: (command, its scope as text).
fn defaults_on(key: &str, modifiers: u8) -> Vec<(&'static str, String)> {
    let mut found = Vec::new();
    for action in actions() {
        if action.default_shortcut.is_some_and(|s| s.key == key && s.modifiers == modifiers) {
            found.push((action.id, format!("requires {:?}", action.requires)));
        }
    }
    for binding in binding_tables().into_iter().flatten() {
        if binding.keys.first().is_some_and(|s| s.key == key && s.modifiers == modifiers) {
            found.push((binding.command, format!("when {:?}", binding.when)));
        }
    }
    found
}

#[test]
fn cmd_brackets_never_run_go_back_or_go_forward() {
    for key in ["[", "]"] {
        let on_key = defaults_on(key, CMD);
        let history: Vec<_> = on_key.iter().filter(|(id, _)| HISTORY.contains(id)).collect();
        assert!(history.is_empty(), "Cmd-{key} runs location history: {history:?}");
        for (id, _) in &on_key {
            let action = find(id).unwrap_or_else(|| panic!("{id} is a binding, not a catalog key"));
            assert!(
                action.requires.contains(&"browserFocused")
                    || action.requires.contains(&"markdownFocused")
                    || *id == "nextSurface"
                    || *id == "prevSurface",
                "Cmd-{key} = {id} must be page-scoped history or pane switching"
            );
        }
    }
}

#[test]
fn cmd_brackets_switch_surfaces_only_for_content_outside_browser_pages() {
    for (key, id) in [("[", "prevSurface"), ("]", "nextSurface")] {
        let binding = bindings::TAB_CYCLE_ALIASES
            .iter()
            .find(|binding| {
                binding.command == id
                    && binding
                        .keys
                        .first()
                        .is_some_and(|shortcut| shortcut.key == key && shortcut.modifiers == CMD)
            })
            .expect("plain Cmd bracket surface alias");
        assert_eq!(binding.when, Some("focus == content && !browserFocused"));
    }
}

#[test]
fn go_back_and_go_forward_are_opt_cmd_comma_and_period() {
    for (id, key) in [("focusHistoryBack", ","), ("focusHistoryForward", ".")] {
        let shortcut = find(id).and_then(|a| a.default_shortcut).expect("a default key");
        assert_eq!((shortcut.key, shortcut.modifiers), (key, OPT | CMD), "{id}");
    }
}

#[test]
fn opt_cmd_brackets_stay_previous_and_next_space() {
    for (key, space) in [("[", "space.previous"), ("]", "space.next")] {
        let on_key = defaults_on(key, OPT | CMD);
        assert!(on_key.iter().any(|(id, _)| *id == space), "Opt-Cmd-{key} is {space}: {on_key:?}");
        assert!(
            on_key.iter().all(|(id, _)| !HISTORY.contains(id)),
            "Opt-Cmd-{key} is {space}, so it is no history key: {on_key:?}"
        );
    }
}
