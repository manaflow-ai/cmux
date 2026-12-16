use super::*;

#[derive(Default)]
struct Recorded {
    frames: Vec<Point>,
    hides: usize,
}

impl Overlay for Recorded {
    fn show_at(&mut self, p: Point) {
        self.frames.push(p);
    }

    fn hide(&mut self) {
        self.hides += 1;
    }
}

fn mv(session: &str, x: f64, y: f64) -> CursorEvent {
    CursorEvent::Move { session: session.into(), label: "agent".into(), at: Point { x, y } }
}

fn look(session: &str) -> CursorEvent {
    CursorEvent::Look {
        session: session.into(),
        label: "agent".into(),
        at: Some(Point { x: 100.0, y: 100.0 }),
        rect: None,
    }
}

fn hide(session: &str) -> CursorEvent {
    CursorEvent::Hide { session: session.into() }
}

#[test]
fn only_pointer_events_acquire_the_cursor() {
    let now = Instant::now();
    let mut motion = Motion::default();
    let mut overlay = Recorded::default();
    motion.event(look("b"), now, &mut overlay);
    assert!(overlay.frames.is_empty());
    assert_eq!(motion.wait(now), None);
    motion.event(mv("a", 1.0, 2.0), now, &mut overlay);
    motion.event(look("b"), now, &mut overlay);
    motion.event(hide("b"), now, &mut overlay);
    assert_eq!(overlay.frames, vec![Point { x: 1.0, y: 2.0 }]);
    assert_eq!(overlay.hides, 0);
    motion.event(hide("a"), now, &mut overlay);
    assert_eq!(overlay.hides, 1);
    assert_eq!(motion.wait(now), None);
}

#[test]
fn unrelated_activity_cannot_keep_an_idle_cursor_visible() {
    let now = Instant::now();
    let mut motion = Motion::default();
    let mut overlay = Recorded::default();
    motion.event(mv("a", 1.0, 2.0), now, &mut overlay);
    let later = now + LINGER;
    motion.event(look("b"), later, &mut overlay);
    motion.tick(later, &mut overlay);
    assert_eq!(overlay.hides, 1);
    assert_eq!(motion.wait(later), None);
}

#[test]
fn owner_activity_refreshes_idle_expiry_without_moving_the_pointer() {
    let now = Instant::now();
    let mut motion = Motion::default();
    let mut overlay = Recorded::default();
    motion.event(mv("a", 1.0, 2.0), now, &mut overlay);
    let refresh = now + LINGER / 2;
    motion.event(look("a"), refresh, &mut overlay);
    motion.tick(now + LINGER, &mut overlay);
    assert_eq!(overlay.hides, 0);
    assert_eq!(overlay.frames.len(), 1);
    assert_eq!(motion.wait(now + LINGER), Some(LINGER / 2));
    motion.tick(refresh + LINGER, &mut overlay);
    assert_eq!(overlay.hides, 1);
}

#[test]
fn ending_owner_cancels_in_flight_glide() {
    let now = Instant::now();
    let mut motion = Motion::default();
    let mut overlay = Recorded::default();
    motion.event(mv("a", 1.0, 2.0), now, &mut overlay);
    motion.event(mv("a", 300.0, 200.0), now, &mut overlay);
    assert_eq!(motion.wait(now), Some(FRAME));
    motion.event(hide("a"), now, &mut overlay);
    motion.tick(now + FRAME, &mut overlay);
    assert_eq!(overlay.frames.len(), 1);
    assert_eq!(overlay.hides, 1);
    assert_eq!(motion.wait(now), None);
}

#[test]
fn a_small_new_move_cancels_the_old_glide() {
    let now = Instant::now();
    let mut motion = Motion::default();
    let mut overlay = Recorded::default();
    motion.event(mv("a", 1.0, 2.0), now, &mut overlay);
    motion.event(mv("a", 300.0, 200.0), now, &mut overlay);
    motion.event(mv("a", 1.5, 2.0), now, &mut overlay);
    motion.tick(now + FRAME, &mut overlay);
    assert_eq!(overlay.frames, vec![Point { x: 1.0, y: 2.0 }, Point { x: 1.5, y: 2.0 }]);
    assert_eq!(motion.wait(now + FRAME), Some(LINGER - FRAME));
}
