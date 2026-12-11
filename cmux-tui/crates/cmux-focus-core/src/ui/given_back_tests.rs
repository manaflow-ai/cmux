use super::*;

const LONG: i64 = 60_000_000_000;

#[test]
fn keys_reach_only_a_terminal_of_the_window_they_were_typed_in() {
    let mut input = GivenBackInput::new(LONG);
    assert_eq!(input.deliver(b"ls\r", None, Some("A"), false, 0), None);
    assert_eq!(
        input.deliver(b"", None, Some("B"), true, 1),
        None,
        "keys typed in window A reached window B"
    );
    assert_eq!(input.deliver(b"", None, Some("A"), true, 2).as_deref(), Some(&b"ls\r"[..]));
    assert_eq!(
        input.deliver(b"rm", None, None, true, 3),
        None,
        "keys of no known window were typed"
    );
    assert!(input.is_empty());
}

#[test]
fn keys_of_a_closed_starting_pane_reach_no_other_terminal() {
    let mut input = GivenBackInput::new(LONG);
    assert_eq!(input.deliver(b"rm -r build\r", Some("starting"), Some("A"), false, 0), None);
    input.creation_closed("starting");
    assert_eq!(input.deliver(b"", None, Some("A"), true, 1), None);
    assert_eq!(input.deliver(b"y\r", Some("starting"), Some("A"), true, 2), None);
    assert_eq!(input.deliver(b"", None, Some("A"), true, 3), None);
}

#[test]
fn keys_of_other_creations_still_go_to_their_window() {
    let mut input = GivenBackInput::new(LONG);
    let _ = input.deliver(b"a", Some("failed"), Some("A"), false, 0);
    let _ = input.deliver(b"b", Some("starting"), Some("A"), false, 1);
    let _ = input.deliver(b"c", None, Some("A"), false, 2);
    input.creation_closed("starting");
    assert_eq!(input.deliver(b"", None, Some("A"), true, 3).as_deref(), Some(&b"ac"[..]));
}

#[test]
fn keys_held_past_the_limit_are_dropped() {
    let mut input = GivenBackInput::default();
    let _ = input.deliver(b"x", None, Some("A"), false, 0);
    assert_eq!(
        input.deliver(b"", None, Some("A"), true, DEFAULT_LIMIT_NS).as_deref(),
        Some(&b"x"[..]),
        "at the limit"
    );
    let _ = input.deliver(b"y", None, Some("A"), false, 10);
    assert_eq!(
        input.deliver(b"", None, Some("A"), true, 10 + DEFAULT_LIMIT_NS + 1),
        None,
        "past the limit"
    );
}

#[test]
fn keys_from_another_window_replace_the_held_ones() {
    let mut input = GivenBackInput::new(LONG);
    let _ = input.deliver(b"a", None, Some("A"), false, 0);
    let _ = input.deliver(b"b", None, Some("B"), false, 1);
    assert_eq!(input.deliver(b"", None, Some("A"), true, 2), None);
    assert_eq!(input.deliver(b"", None, Some("B"), true, 3).as_deref(), Some(&b"b"[..]));
}

#[test]
fn the_closed_list_keeps_the_last_ones() {
    let mut input = GivenBackInput::new(LONG);
    for n in 0..40 {
        input.creation_closed(&format!("t{n}"));
    }
    assert_eq!(input.deliver(b"x", Some("t0"), Some("A"), true, 0).as_deref(), Some(&b"x"[..]));
    assert_eq!(input.deliver(b"x", Some("t39"), Some("A"), true, 1), None);
}
