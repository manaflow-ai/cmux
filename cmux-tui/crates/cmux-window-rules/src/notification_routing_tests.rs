//! Mirrors the app's `UnreadRingClickReadTests` (strip press) and `ApprovalBannerTests`.
use super::*;

const DISTANCE: f64 = 4.0;

fn ids(list: &[&str]) -> Vec<String> {
    list.iter().map(|id| id.to_string()).collect()
}

#[test]
fn a_press_that_stays_put_is_a_click_into_its_pane() {
    let release = press_release(false, (10.0, 10.0), (10.0, 10.0), DISTANCE, true, true);
    assert_eq!(release, Release { hold_ends: true, click: Click::Pane });
    let release = press_release(false, (10.0, 10.0), (10.0, 10.0), DISTANCE, true, false);
    assert_eq!(release.click, Click::Tab);
}

#[test]
fn a_press_that_drags_reads_nothing_and_keeps_its_hold() {
    let far = (10.0 + DISTANCE + 40.0, 10.0 - 120.0);
    let release = press_release(false, (10.0, 10.0), far, DISTANCE, true, true);
    assert_eq!(release, Release { hold_ends: false, click: Click::None });
}

#[test]
fn a_drag_that_comes_back_still_dragged() {
    assert!(!press_drags(false, (0.0, 0.0), (3.0, 0.0), DISTANCE));
    let dragged = press_drags(false, (0.0, 0.0), (DISTANCE + 40.0, 0.0), DISTANCE);
    assert!(dragged);
    let release = press_release(dragged, (0.0, 0.0), (0.0, 0.0), DISTANCE, true, true);
    assert_eq!(release.click, Click::None);
    assert!(!release.hold_ends);
}

#[test]
fn a_stale_request_ends_the_hold_but_reads_nothing() {
    let release = press_release(false, (0.0, 0.0), (0.0, 0.0), DISTANCE, false, true);
    assert_eq!(release, Release { hold_ends: true, click: Click::None });
}

#[test]
fn a_press_resolves_at_once_only_for_the_persons_pointer() {
    assert!(press_resolves_at_once(false, false));
    assert!(!press_resolves_at_once(true, false));
    assert!(!press_resolves_at_once(false, true));
}

#[test]
fn holds_end_on_input_unless_a_press_is_down() {
    assert!(holds_end(true, false));
    assert!(!holds_end(true, true));
    assert!(!holds_end(false, false));
}

#[test]
fn a_moved_tabs_focus_is_no_look_until_the_next_input() {
    let moved = ids(&["moved"]);
    assert!(unheld(&moved, &moved).is_empty());
    assert!(unheld(&[], &moved).is_empty());
    assert_eq!(unheld(&moved, &[]), moved);
    let pass = view_pass(&[], &moved, &[]);
    assert_eq!(pass.next, Vec::<String>::new());
    // Held tabs stay remembered as viewed and keep their mark.
    let held = view_pass(&moved, &moved, &[]);
    assert_eq!(held.held, moved);
    assert!(held.entered.is_empty());
    assert_eq!(held.next, moved);
}

#[test]
fn a_tab_entering_view_clears_its_mark_once() {
    let first = view_pass(&ids(&["a", "b"]), &[], &ids(&["a"]));
    assert_eq!(first.entered, ids(&["b"]));
    assert_eq!(first.next, ids(&["a", "b"]));
    assert!(view_pass(&ids(&["a", "b"]), &[], &first.next).entered.is_empty());
}

#[test]
fn a_held_alert_delivers_once() {
    assert!(alert_settles(false));
    assert!(!alert_settles(true));
    assert_eq!(PROGRAM_ALERT_WAIT_MS, 1500);
}

#[test]
fn a_tab_no_window_shows_is_hidden() {
    assert_eq!(seen(true, false, true), Seen { app_active: true, ..Default::default() });
    let shown = seen(true, true, true);
    assert!(shown.tab_selected && shown.pane_on_screen && shown.window_shown && shown.focused);
    assert!(!seen(true, true, false).focused);
}

fn ask() -> ApprovalFacts {
    ApprovalFacts {
        has_tab: true,
        has_answerer: true,
        from_agent: true,
        warning: true,
        has_session: true,
        on_local_host: true,
        ..Default::default()
    }
}

#[test]
fn only_an_agent_ask_on_a_local_chat_reads_a_prompt() {
    assert_eq!(approval_applies(ask()), Approval::Read);
    assert_eq!(approval_applies(ApprovalFacts { has_tab: false, ..ask() }), Approval::NoTab);
    for plain in [
        ApprovalFacts { has_answerer: false, ..ask() },
        ApprovalFacts { from_agent: false, ..ask() },
        ApprovalFacts { warning: false, ..ask() },
        ApprovalFacts { has_session: false, ..ask() },
        ApprovalFacts { on_local_host: false, ..ask() },
    ] {
        assert_eq!(approval_applies(plain), Approval::Plain);
    }
}

#[test]
fn an_ask_read_meanwhile_posts_no_banner() {
    assert!(approval_still_unread(None, 5));
    assert!(approval_still_unread(Some((4, false)), 5));
    assert!(approval_still_unread(Some((5, true)), 5));
    assert!(!approval_still_unread(Some((5, false)), 5));
    assert!(!approval_still_unread(Some((6, true)), 5));
}

#[test]
fn a_hands_banner_goes_to_the_hands_unless_always() {
    assert_eq!(approval_route("hand-approval.x", false, true), Route::Hand);
    assert_eq!(approval_route("hand-approval.x", true, true), Route::Take);
    assert_eq!(approval_route("hand-approval.x", false, false), Route::Take);
    assert_eq!(approval_route("approval.1", false, true), Route::Take);
    assert_eq!(approval_step(true), Step::Acknowledge);
    assert_eq!(approval_step(false), Step::Open);
}

#[test]
fn the_pet_replies_only_to_its_tabs_unread_notice() {
    let ok = ReplyFacts {
        types: true,
        has_surface: true,
        located: true,
        terminal: true,
        marker_unread: true,
        marker_is_notice: true,
        ..Default::default()
    };
    assert!(pet_reply_allowed(ok));
    assert!(!pet_reply_allowed(ReplyFacts { text_empty: true, ..ok }));
    assert!(!pet_reply_allowed(ReplyFacts { marker_unread: false, ..ok }));
    assert!(!pet_reply_allowed(ReplyFacts { marker_is_notice: false, ..ok }));
    assert!(!pet_reply_allowed(ReplyFacts { terminal: false, ..ok }));
    assert!(reply_types(false, true) && !reply_types(true, true) && !reply_types(false, false));
    assert!(pet_takes(true, true) && !pet_takes(true, false) && !pet_takes(false, true));
    assert!(pet_keeps(true) && !pet_keeps(false));
}

#[test]
fn web_handlers_keep_the_last_thirty_two() {
    let mut order = Vec::new();
    for n in 0..WEB_CLICK_LIMIT {
        let (next, evicted) = web_click_added(&order, &format!("b{n}"), WEB_CLICK_LIMIT);
        assert_eq!(evicted, None);
        order = next;
    }
    let (order, evicted) = web_click_added(&order, "new", WEB_CLICK_LIMIT);
    assert_eq!(evicted.as_deref(), Some("b0"));
    assert_eq!(order.len(), WEB_CLICK_LIMIT);
    assert_eq!(order.last().map(String::as_str), Some("new"));
}
