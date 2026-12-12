use super::*;

const RET: u64 = 1;
const P: u64 = 2;

#[test]
fn return_waits_behind_queued_text_and_runs_after_it_landed() {
    let mut tail = TypeAheadTail::default();
    tail.hold(RET, "page-1", false);
    assert!(tail.holds("page-1"));
    tail.text_was_taken("page-1");
    assert_eq!(tail.settle("page-1"), vec![RET]);
    assert!(tail.settle("page-1").is_empty(), "the keys run once");
}

#[test]
fn keys_typed_after_return_keep_their_order() {
    let mut tail = TypeAheadTail::default();
    tail.hold(RET, "page-1", true);
    tail.hold(P, "page-1", true);
    tail.hold(3, "page-1", true);
    assert_eq!(tail.count("page-1"), 3);
    assert_eq!(tail.settle("page-1"), vec![RET, P, 3]);
}

#[test]
fn return_behind_text_that_never_landed_is_dropped() {
    let mut tail = TypeAheadTail::default();
    tail.hold(RET, "page-1", false);
    assert!(tail.settle("page-1").is_empty());
    assert!(tail.is_empty());
}

#[test]
fn keys_for_another_page_are_dropped() {
    let mut tail = TypeAheadTail::default();
    tail.hold(RET, "page-1", true);
    tail.hold(4, "page-2", true);
    assert!(!tail.holds("page-1"));
    assert!(tail.settle("page-1").is_empty());
    assert_eq!(tail.settle("page-2"), vec![4]);
}

#[test]
fn only_plain_return_starts_the_tail() {
    let mut tail = TypeAheadTail::default();
    assert!(tail.takes(RETURN, false, "page-1", true));
    assert!(tail.takes(KEYPAD_ENTER, false, "page-1", true));
    assert!(!tail.takes(RETURN, false, "page-1", false), "no text waits: Return goes on");
    assert!(!tail.takes(RETURN, true, "page-1", true));
    assert!(!tail.takes(0, false, "page-1", true), "text is queued, not held");
    tail.hold(RET, "page-1", false);
    assert!(tail.takes(0, false, "page-1", true));
    assert!(!tail.takes(ESCAPE, false, "page-1", true), "Escape cancels what waits");
    assert!(!tail.takes(0, true, "page-1", true));
    assert!(!tail.takes(0, false, "page-2", false));
}
