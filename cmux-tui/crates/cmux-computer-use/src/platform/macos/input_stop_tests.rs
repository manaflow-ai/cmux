//! The person's Stop inside the real event loops, with a sink where the event would go to macOS:
//! what was sent when the stop came, and what still comes after it.

use std::cell::RefCell;
use std::sync::Arc;

use super::*;
use crate::stop::{End, Stops, enter};

const KEY_DOWN: u32 = 10;
const KEY_UP: u32 = 11;

unsafe extern "C" {
    fn CGEventGetType(event: CFTypeRef) -> u32;
}

/// The types of the events sent so far; the person acts once `at` of them went out.
struct Sink {
    sent: Vec<u32>,
    at: usize,
    person: Box<dyn Fn()>,
}

thread_local! {
    static SINK: RefCell<Option<Sink>> = const { RefCell::new(None) };
}

/// Takes `event` in place of macOS while a test on this thread listens.
pub(super) fn sink(event: &Cf) -> bool {
    SINK.with(|sink| {
        let mut sink = sink.borrow_mut();
        let Some(sink) = sink.as_mut() else { return false };
        // SAFETY: event is a live CGEvent.
        sink.sent.push(unsafe { CGEventGetType(event.ptr()) });
        if sink.sent.len() == sink.at {
            (sink.person)();
        }
        true
    })
}

/// Runs `call` as a call of session `s1`; the person stops it (or everyone) at event `at`.
fn run(
    at: usize,
    all: bool,
    call: impl FnOnce(&Posting) -> DResult<()>,
) -> (DResult<()>, Vec<u32>) {
    let stops = Arc::new(Stops::default());
    let _running = enter(&stops, "s1");
    let person = Box::new(move || {
        if all {
            stops.revoke_all();
        } else {
            stops.stop("s1");
        }
    });
    SINK.with(|sink| *sink.borrow_mut() = Some(Sink { sent: vec![], at, person }));
    let out = call(&Posting::hid());
    let sent = SINK.with(|sink| sink.borrow_mut().take()).expect("the sink is still there").sent;
    (out, sent)
}

fn stopped(all: bool) -> DResult<()> {
    let end = if all { End::Revoked } else { End::Stopped };
    Err(DesktopError::Stopped { end, acted: true })
}

#[test]
fn a_long_text_ends_with_the_key_it_was_on() {
    let text = "Some long text, 40 characters in a line\n".repeat(50);
    assert_eq!(text.len(), 2000);
    for all in [false, true] {
        // The stop comes between the press and the release of key 11.
        let (out, sent) = run(21, all, |p| type_text(p, &text));
        assert_eq!(out, stopped(all));
        assert_eq!(sent, [KEY_DOWN, KEY_UP].repeat(11), "the pressed key is released, no other");
    }
    let (out, sent) = run(usize::MAX, true, |p| type_text(p, &text));
    assert_eq!(out, Ok(()));
    assert_eq!(sent.len(), 4000);
}

#[test]
fn a_drag_releases_the_button_and_moves_no_further() {
    let (from, to) = (Point { x: 100.0, y: 100.0 }, Point { x: 400.0, y: 100.0 });
    for all in [false, true] {
        let (out, sent) = run(5, all, |p| drag(p, from, to, Button::Left, false));
        assert_eq!(out, stopped(all));
        let moved = [MOUSE_MOVED, LEFT_DOWN, LEFT_DRAGGED, LEFT_DRAGGED, LEFT_DRAGGED];
        assert_eq!(sent, [&moved[..], &[LEFT_UP]].concat());
    }
}

#[test]
fn a_double_click_stops_after_the_first() {
    for all in [false, true] {
        let gap = std::time::Duration::ZERO;
        let at = Point { x: 100.0, y: 100.0 };
        let (out, sent) = run(2, all, |p| click(p, at, Button::Left, 2, 0, gap, false));
        assert_eq!(out, stopped(all));
        assert_eq!(sent, [MOUSE_MOVED, LEFT_DOWN, LEFT_UP]);
    }
}
