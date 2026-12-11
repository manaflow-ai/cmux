use super::*;

#[test]
fn a_failed_creation_ends_its_hold_as_failed_once() {
    let mut log = CreationHoldLog::default();
    log.creation_failed(1);
    assert_eq!(log.end(1, None, None), HoldEnd::CreationFailed);
    assert_eq!(log.end(1, None, None), HoldEnd::FocusLanded);
    assert_eq!(log.end(1, Some(HoldEnd::FocusLeft), None), HoldEnd::FocusLeft);
    log.creation_failed(2);
    log.window_closed(2);
    assert_eq!(log.last[&2], HoldEnd::WindowClosed);
    assert_eq!(log.end(2, None, None), HoldEnd::FocusLanded);
}

#[test]
fn a_page_hold_at_its_limit_expires_its_tab_until_the_page_arrives() {
    let mut log = CreationHoldLog::default();
    log.end(1, Some(HoldEnd::FocusLeft), Some("t"));
    assert!(log.page_expired.is_empty());
    log.end(1, Some(HoldEnd::LimitReached), Some("t"));
    assert!(log.page_expired.contains("t"));
    log.page_arrived("t");
    assert!(log.page_expired.is_empty());
}

#[test]
fn keys_that_went_with_a_closed_terminal_count_as_lost_at_the_end() {
    let mut log = CreationHoldLog::default();
    log.end(1, None, None);
    log.went_with_terminal(2);
    assert_eq!(log.note_ended(HoldEnd::FocusLanded, 1, 1), (Some(Note::Lost), 3));
    assert_eq!(log.lost_keys[&1], 3);
    assert_eq!(log.note_ended(HoldEnd::FocusLanded, 1, 0), (None, 0));
    assert_eq!(log.note_ended(HoldEnd::LimitReached, 1, 0), (Some(Note::Limit), 0));
    assert_eq!(log.note_ended(HoldEnd::ReplyBoundReached, 1, 0), (Some(Note::ReplyBound), 0));
    log.tab_keys_reduced(2, 1);
    log.tab_keys_reduced(1, 0);
    assert_eq!((log.cancelled_tab_key_pairs, log.lost_close_keys), (3, 1));
}
