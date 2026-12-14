use std::sync::{Arc, Mutex};

use super::*;
use crate::desktop::Rect;

fn p(x: f64, y: f64) -> Point {
    Point { x, y }
}

fn mv(session: &str, x: f64, y: f64) -> CursorEvent {
    CursorEvent::Move { session: session.into(), label: "agent".into(), at: p(x, y) }
}

fn hide(session: &str) -> CursorEvent {
    CursorEvent::Hide { session: session.into() }
}

#[derive(Default)]
struct Seen(Mutex<Vec<CursorEvent>>);

impl CursorSink for Seen {
    fn show(&self, event: CursorEvent) {
        self.0.lock().unwrap().push(event);
    }
}

#[test]
fn the_cursor_glides_to_each_action_and_hides_when_its_owner_ends() {
    let mut track = Track::default();
    assert_eq!(track.apply(&mv("a", 10.0, 20.0)), Draw::Glide(p(10.0, 20.0)));
    let click = CursorEvent::Click {
        session: "b".into(),
        label: "other".into(),
        at: p(5.0, 6.0),
        button: "left".into(),
        count: 1,
    };
    assert_eq!(track.apply(&click), Draw::Glide(p(5.0, 6.0)));
    // Typing with no point keeps the cursor where it is.
    let typing = CursorEvent::Typing {
        session: "a".into(),
        label: "agent".into(),
        at: None,
        text: "hi".into(),
    };
    assert_eq!(track.apply(&typing), Draw::Nothing);
    // An unrelated session ends: the cursor stays for the owner.
    assert_eq!(track.apply(&hide("a")), Draw::Nothing);
    assert_eq!(track.apply(&hide("b")), Draw::Hide);
    // A second hide draws nothing.
    assert_eq!(track.apply(&hide("b")), Draw::Nothing);
}

#[test]
fn ending_the_pointer_owner_hides_even_while_another_session_is_active() {
    let mut track = Track::default();
    track.apply(&mv("a", 1.0, 2.0));
    track.apply(&mv("b", 3.0, 4.0));
    let look = CursorEvent::Look {
        session: "a".into(),
        label: "other".into(),
        at: Some(p(100.0, 200.0)),
        rect: None,
    };
    assert_eq!(track.apply(&look), Draw::Nothing);
    assert_eq!(track.owner(), Some("b"));
    assert_eq!(track.apply(&hide("b")), Draw::Hide);
    assert!(!track.shown());
    assert_eq!(track.owner(), None);
    // A read cannot resurrect a cursor that belonged to the stopped agent.
    assert_eq!(track.apply(&look), Draw::Nothing);
    assert!(!track.shown());
    assert_eq!(track.apply(&mv("a", 5.0, 6.0)), Draw::Glide(p(5.0, 6.0)));
    assert_eq!(track.owner(), Some("a"));
}

#[test]
fn a_refusal_that_ends_the_session_hides_its_cursor() {
    let mut track = Track::default();
    track.apply(&mv("b", 2.0, 2.0));
    track.apply(&mv("a", 1.0, 1.0));
    let stopped = CursorEvent::Refused {
        session: "a".into(),
        label: "agent".into(),
        at: None,
        reason: "Stopped".into(),
        ends: true,
    };
    assert_eq!(track.apply(&stopped), Draw::Hide);
}

#[test]
fn a_look_without_a_point_aims_at_the_window_it_reads() {
    let look = CursorEvent::Look {
        session: "a".into(),
        label: "agent".into(),
        at: None,
        rect: Some(Rect { x: 100.0, y: 200.0, width: 40.0, height: 20.0 }),
    };
    assert_eq!(target(&look), Some(p(120.0, 210.0)));
    let drag = CursorEvent::Drag {
        session: "a".into(),
        label: "agent".into(),
        from: p(0.0, 0.0),
        to: p(9.0, 9.0),
    };
    assert_eq!(target(&drag), Some(p(9.0, 9.0)));
}

#[test]
fn the_glide_starts_at_the_old_point_and_ends_at_the_new_one() {
    let (a, b) = (p(0.0, 0.0), p(100.0, 50.0));
    assert_eq!(glide(a, b, 0.0), a);
    assert_eq!(glide(a, b, 1.0), b);
    assert_eq!(glide(a, b, 7.0), b);
    let mid = glide(a, b, 0.5);
    // Ease-out: past halfway at half time.
    assert!(mid.x > 50.0 && mid.x < 100.0, "{mid:?}");
}

#[test]
fn codex_glide_uses_critically_damped_approach_with_no_overshoot() {
    let (a, b) = (p(0.0, 0.0), p(400.0, 200.0));
    let (p0, done0) = codex_glide(a, b, Duration::ZERO);
    assert_eq!(p0, a);
    assert!(!done0);
    let (p1, done1) = codex_glide(a, b, Duration::from_millis(80));
    assert!(!done1);
    assert!(p1.x > 180.0 && p1.x < 400.0, "{p1:?}");
    assert!(p1.y > 90.0 && p1.y < 200.0, "{p1:?}");
    // No overshoot even past settle.
    let (pend, done_end) = codex_glide(a, b, Duration::from_secs(2));
    assert_eq!(pend, b);
    assert!(done_end);
    // Short hop settles faster than a long hop.
    let (_, short_done) = codex_glide(p(0.0, 0.0), p(40.0, 0.0), Duration::from_millis(320));
    let (_, long_done) = codex_glide(p(0.0, 0.0), p(1200.0, 0.0), Duration::from_millis(320));
    assert!(short_done && !long_done);
}

#[test]
fn show_cursor_off_draws_nothing_and_hides_what_is_up() {
    let seen = Arc::new(Seen::default());
    let gate = ShowCursor::new(seen.clone(), true);
    gate.show(mv("a", 1.0, 1.0));
    gate.set(false);
    gate.show(mv("a", 2.0, 2.0));
    gate.show(mv("b", 3.0, 3.0));
    assert_eq!(*seen.0.lock().unwrap(), vec![mv("a", 1.0, 1.0), hide("a")]);
    // Back on, the next action draws again.
    gate.set(true);
    gate.show(mv("b", 4.0, 4.0));
    gate.show(hide("b"));
    assert_eq!(seen.0.lock().unwrap()[2..], [mv("b", 4.0, 4.0), hide("b")]);
}

#[test]
fn show_cursor_off_from_the_start_draws_nothing() {
    let seen = Arc::new(Seen::default());
    let gate = ShowCursor::new(seen.clone(), false);
    gate.show(mv("a", 1.0, 1.0));
    gate.set(false);
    assert!(seen.0.lock().unwrap().is_empty());
}

// #65900: a cursor whose turn end never reached the worker stayed on screen for good.
#[test]
fn a_cursor_with_no_event_for_the_linger_hides_and_the_next_event_shows_it() {
    assert_eq!(LINGER, Duration::from_secs(20));
    let mut track = Track::default();
    assert_eq!(track.expire(), Draw::Nothing, "nothing drawn, nothing to hide");
    track.apply(&mv("a", 1.0, 2.0));
    track.apply(&mv("b", 3.0, 4.0));
    assert!(track.shown());
    assert_eq!(track.expire(), Draw::Hide);
    assert!(!track.shown());
    assert_eq!(track.expire(), Draw::Nothing);
    // Every session was forgotten: a late hide of one draws nothing.
    assert_eq!(track.apply(&hide("a")), Draw::Nothing);
    // The agent acts again: the cursor comes back at its point.
    assert_eq!(track.apply(&mv("a", 5.0, 6.0)), Draw::Glide(p(5.0, 6.0)));
    assert_eq!(track.apply(&hide("a")), Draw::Hide);
}

// #74466: a task's first look, typing or keys put the cursor at the window's center (the middle
// of the screen) before the agent pointed anywhere.
#[test]
fn a_look_typing_keys_or_pause_never_shows_or_moves_the_cursor() {
    let mut track = Track::default();
    let center = Some(p(756.0, 507.0));
    let look = CursorEvent::Look {
        session: "a".into(),
        label: "agent".into(),
        at: center,
        rect: Some(Rect { x: 0.0, y: 33.0, width: 1512.0, height: 949.0 }),
    };
    let typing = CursorEvent::Typing {
        session: "a".into(),
        label: "agent".into(),
        at: center,
        text: "hi".into(),
    };
    let keys = CursorEvent::Keys {
        session: "a".into(),
        label: "agent".into(),
        at: center,
        keys: "cmd+s".into(),
    };
    let paused = CursorEvent::Paused { session: "a".into(), label: "agent".into(), at: center };
    for event in [&look, &typing, &keys, &paused] {
        assert_eq!(track.apply(event), Draw::Nothing, "{event:?}");
        assert!(!track.shown(), "{event:?}");
    }
    // The first real action shows it at that action's point.
    assert_eq!(track.apply(&mv("a", 10.0, 20.0)), Draw::Glide(p(10.0, 20.0)));
    // Up now, it stays where the agent last pointed.
    for event in [&look, &typing, &keys, &paused] {
        assert_eq!(track.apply(event), Draw::Nothing, "{event:?}");
    }
    assert!(track.shown());
    // The session owns the pointer: its end hides the cursor.
    assert_eq!(track.apply(&hide("a")), Draw::Hide);
    // A look still names its window's center for Show Cursor and the preview.
    assert_eq!(target(&look), center);
    assert_eq!(pointer_point(&look), None);
}

#[test]
fn a_new_cursor_starts_at_the_persons_pointer_and_glides_to_the_action() {
    let at = p(400.0, 300.0);
    assert_eq!(first_show(at, Some(p(10.0, 900.0))), (p(10.0, 900.0), Some(at)));
    // No pointer to read, or already there: it appears at the point.
    assert_eq!(first_show(at, None), (at, None));
    assert_eq!(first_show(at, Some(at)), (at, None));
}

#[test]
fn latest_frame_collapses_a_stalled_main_queue_and_preserves_final_hide() {
    let mailbox = LatestFrame::new();
    assert!(mailbox.publish(Draw::Glide(p(0.0, 0.0))));
    for i in 1..1000 {
        assert!(!mailbox.publish(Draw::Glide(p(f64::from(i), 0.0))));
    }
    assert!(!mailbox.publish(Draw::Hide));
    // The sole scheduled callback applies the final visibility, not 1000 old frames.
    assert_eq!(mailbox.take(), Some(Draw::Hide));
    assert_eq!(mailbox.take(), None);
    // A genuinely new action can schedule the next callback.
    assert!(mailbox.publish(Draw::Glide(p(5.0, 6.0))));
    assert_eq!(mailbox.take(), Some(Draw::Glide(p(5.0, 6.0))));
}

#[test]
fn latest_frame_allows_one_new_callback_while_a_previous_frame_is_applying() {
    let mailbox = LatestFrame::new();
    assert!(mailbox.publish(Draw::Glide(p(1.0, 1.0))));
    let applying = mailbox.take();
    assert_eq!(applying, Some(Draw::Glide(p(1.0, 1.0))));
    // While the first callback is applying, Stop schedules one follow-up.
    assert!(mailbox.publish(Draw::Hide));
    // A later legitimate pointer action supersedes it in that same slot.
    assert!(!mailbox.publish(Draw::Glide(p(2.0, 2.0))));
    assert_eq!(mailbox.take(), Some(Draw::Glide(p(2.0, 2.0))));
    assert_eq!(mailbox.take(), None);
}
