//! `stopCause` per cause (`stop_cause.rs`).

use super::{StopCause, noted, resolved};

#[test]
fn each_cause_has_its_wire_name() {
    let names: Vec<_> = [
        StopCause::Person,
        StopCause::Requested,
        StopCause::Message,
        StopCause::Moved,
        StopCause::Quit,
        StopCause::Restart,
        StopCause::Agent,
    ]
    .into_iter()
    .map(StopCause::as_str)
    .collect();
    assert_eq!(names, ["person", "requested", "message", "moved", "quit", "restart", "agent"]);
}

#[test]
fn the_persons_stop_names_the_person() {
    let noted = Some(("t1".to_owned(), StopCause::Person));
    assert_eq!(resolved(noted, "t1", false, false), StopCause::Person);
}

#[test]
fn another_agents_stop_is_requested_not_the_persons() {
    let noted = Some(("t1".to_owned(), StopCause::Requested));
    assert_eq!(resolved(noted, "t1", false, false), StopCause::Requested);
}

#[test]
fn a_move_names_the_move() {
    let noted = Some(("t1".to_owned(), StopCause::Moved));
    assert_eq!(resolved(noted, "t1", false, false), StopCause::Moved);
}

/// Leo's NIGHTLY, 2026-12-08: a 9m 58s turn interrupted for another agent's message, carried
/// into the next turn, read "You stopped after 9m 58s".
#[test]
fn a_turn_interrupted_for_a_message_names_the_message() {
    assert_eq!(resolved(None, "t1", true, false), StopCause::Message);
}

#[test]
fn a_turn_its_harness_ended_while_the_daemon_stops_names_the_restart() {
    assert_eq!(resolved(None, "t1", false, true), StopCause::Restart);
}

#[test]
fn a_turn_nobody_stopped_names_its_agent() {
    assert_eq!(resolved(None, "t1", false, false), StopCause::Agent);
}

#[test]
fn a_cause_noted_for_another_turn_is_not_this_ones() {
    let noted = Some(("t0".to_owned(), StopCause::Person));
    assert_eq!(resolved(noted, "t1", false, false), StopCause::Agent);
}

#[test]
fn the_persons_stop_is_kept_over_a_later_stop_of_the_same_turn() {
    let first = noted(None, "t1", StopCause::Person);
    assert_eq!(
        noted(Some(first), "t1", StopCause::Requested),
        ("t1".to_owned(), StopCause::Person)
    );
}

#[test]
fn a_later_turns_note_replaces_an_earlier_turns() {
    let first = noted(None, "t0", StopCause::Person);
    assert_eq!(
        noted(Some(first), "t1", StopCause::Requested),
        ("t1".to_owned(), StopCause::Requested)
    );
}

#[test]
fn a_text_interrupt_cannot_replace_a_stop_in_either_order() {
    use StopCause::{Person, Requested, TextYield};
    assert_eq!(TextYield.as_str(), "requested");
    for stop in [Person, Requested] {
        for (a, b) in [(TextYield, stop), (stop, TextYield)] {
            let first = noted(None, "a", a);
            assert_eq!(noted(Some(first), "a", b), ("a".into(), stop));
        }
    }
    let previous = noted(None, "a", Person);
    assert_eq!(noted(Some(previous), "b", TextYield), ("b".into(), TextYield));
}
