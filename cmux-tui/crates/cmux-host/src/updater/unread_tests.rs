use super::*;

fn unread() -> Result<Vec<String>, String> {
    Err("acpmux ls is unreadable".to_owned())
}

#[test]
fn an_unreadable_look_holds_for_the_bound_then_lets_the_update_go() {
    let mut hold = UnreadHold::default();
    let t0 = Instant::now();
    let first = hold.look(t0, unread());
    let why = first.busy.expect_err("an unreadable look holds");
    assert!(why.starts_with("acpmux ls is unreadable"), "keeps the census's unread start: {why}");
    assert!(why.contains("held at most 1800 s more"), "{why}");

    let mid = hold.look(t0 + UNREAD_MAX_HOLD / 2, unread());
    assert!(mid.busy.is_err(), "still inside the bound");

    let past = hold.look(t0 + UNREAD_MAX_HOLD, unread());
    assert_eq!(past, UnreadLook { busy: Ok(Vec::new()), bound_passed: true });
    let later = hold.look(t0 + UNREAD_MAX_HOLD * 3, unread());
    assert_eq!(later, UnreadLook { busy: Ok(Vec::new()), bound_passed: false }, "reported once");
}

#[test]
fn a_look_that_reads_ends_the_hold_and_busy_turns_still_hold() {
    let mut hold = UnreadHold::default();
    let t0 = Instant::now();
    assert!(hold.look(t0, unread()).busy.is_err());
    let turn = Ok(vec!["chat-a".to_owned()]);
    assert_eq!(
        hold.look(t0 + UNREAD_MAX_HOLD, turn.clone()).busy,
        turn,
        "a read turn holds, unbounded"
    );
    // The next unreadable stretch gets its own full bound.
    let again = t0 + UNREAD_MAX_HOLD * 2;
    assert!(hold.look(again, unread()).busy.is_err(), "a new hold starts");
    assert!(hold.look(again + UNREAD_MAX_HOLD - Duration::from_secs(1), unread()).busy.is_err());
    assert!(hold.look(again + UNREAD_MAX_HOLD, unread()).busy.is_ok());
}
