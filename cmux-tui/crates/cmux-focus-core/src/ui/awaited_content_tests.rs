use super::*;

fn pane(selected: Option<&str>, shown: Option<&str>, kind: Option<Kind>, live: bool) -> Pane {
    Pane {
        selected_tab: selected.map(Into::into),
        shown_tab: shown.map(Into::into),
        shown_kind: kind,
        selected_is_live_terminal: live,
        shown_page_ready: true,
    }
}

fn content(tab: &str, kind: Kind) -> Option<AwaitedContent> {
    Some(AwaitedContent { tab: tab.into(), kind })
}

#[test]
fn a_focused_terminal_is_awaited_until_its_surface_shows() {
    let t = Kind::Terminal;
    assert_eq!(awaited(t, "t", Some(&pane(Some("t"), None, None, true)), true), content("t", t));
    assert_eq!(awaited(t, "t", Some(&pane(Some("t"), Some("t"), Some(t), true)), true), None);
    assert_eq!(awaited(t, "t", None, true), content("t", t));
    assert_eq!(awaited(t, "t", None, false), None);
}

#[test]
fn a_dead_or_unselected_terminal_is_not_awaited() {
    let t = Kind::Terminal;
    assert_eq!(awaited(t, "t", Some(&pane(Some("t"), None, None, false)), true), None);
    assert_eq!(awaited(t, "t", Some(&pane(Some("other"), None, None, true)), true), None);
    assert_eq!(reading(t, "t", Some(&pane(None, None, None, true)), true), "none_selected");
}

#[test]
fn a_restored_browser_tab_is_awaited_until_its_page_exists() {
    let b = Kind::Browser;
    assert_eq!(
        awaited(b, "b", Some(&pane(Some("b"), Some("b"), None, false)), true),
        content("b", b)
    );
    assert_eq!(awaited(b, "b", Some(&pane(Some("b"), Some("b"), Some(b), false)), true), None);
    assert_eq!(awaited(b, "b", Some(&pane(Some("other"), None, None, false)), true), None);
    assert!(!AwaitedContent { tab: "b".into(), kind: b }.has_terminal_lane());
    assert!(AwaitedContent { tab: "t".into(), kind: Kind::Terminal }.has_terminal_lane());
}

#[test]
fn a_shown_browser_tab_is_awaited_until_its_page_is_ready() {
    let b = Kind::Browser;
    let mut shown = pane(Some("b"), Some("b"), Some(b), false);
    shown.shown_page_ready = false;
    assert_eq!(awaited(b, "b", Some(&shown), true), content("b", b));
    shown.shown_page_ready = true;
    assert_eq!(awaited(b, "b", Some(&shown), true), None);
    assert!(page_ready(None, None));
    assert!(!page_ready(Some(false), Some(true)));
    assert!(page_ready(None, Some(true)));
}

#[test]
fn a_page_hold_lets_app_shortcuts_pass_while_empty_but_keeps_page_actions() {
    assert!(
        !page_hold_keeps(true, true, Some("nextTab"), false),
        "Ctrl-Tab waited for a cold tab's page"
    );
    assert!(page_hold_keeps(true, true, Some("focusLocation"), false));
    assert!(page_hold_keeps(true, true, None, false));
    assert!(page_hold_keeps(false, true, None, false));
    assert!(page_hold_keeps(true, false, Some("nextTab"), false), "a shortcut passed a held key");
}

#[test]
fn a_page_action_passes_an_empty_page_hold_once_the_page_exists() {
    assert!(!page_hold_keeps(true, true, Some("focusLocation"), true));
    assert!(page_hold_keeps(true, true, Some("focusLocation"), false));
    assert!(page_hold_keeps(true, false, Some("focusLocation"), true), "Cmd-L passed held keys");
    assert!(page_hold_keeps(true, true, None, true));
    assert!(page_hold_keeps(false, true, None, true));
}

#[test]
fn a_focused_agent_or_page_tab_is_awaited_as_a_page_until_it_shows() {
    let b = Kind::Browser;
    assert_eq!(awaited(b, "a", Some(&pane(Some("a"), None, None, false)), true), content("a", b));
    assert_eq!(awaited(b, "a", Some(&pane(Some("a"), Some("a"), Some(b), false)), true), None);
}
