use super::*;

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
fn observations_do_not_acquire_or_steal_the_windows_cursor() {
    let now = Instant::now();
    let mut activity = Activity::default();
    assert_eq!(activity.event(&look("b"), now), Draw::Nothing);
    assert!(activity.owner.is_none());
    assert_eq!(activity.event(&mv("a", 1.0, 2.0), now), Draw::Glide(Point { x: 1.0, y: 2.0 }));
    assert_eq!(activity.event(&look("b"), now), Draw::Nothing);
    assert_eq!(activity.event(&hide("b"), now), Draw::Nothing);
    assert_eq!(activity.event(&hide("a"), now), Draw::Hide);
    assert!(activity.owner.is_none());
}

#[test]
fn unrelated_activity_cannot_extend_the_idle_deadline() {
    let now = Instant::now();
    let mut activity = Activity::default();
    activity.event(&mv("a", 1.0, 2.0), now);
    activity.event(&look("b"), now + LINGER / 2);
    assert!(activity.expire(now + LINGER));
    assert!(!activity.expire(now + LINGER));
}

#[test]
fn owner_activity_refreshes_without_moving_and_terminal_refusal_hides() {
    let now = Instant::now();
    let mut activity = Activity::default();
    activity.event(&mv("a", 1.0, 2.0), now);
    let refresh = now + LINGER / 2;
    assert_eq!(activity.event(&look("a"), refresh), Draw::Nothing);
    assert!(!activity.expire(now + LINGER));
    let stopped = CursorEvent::Refused {
        session: "a".into(),
        label: "agent".into(),
        at: None,
        reason: "Stopped".into(),
        ends: true,
    };
    assert_eq!(activity.event(&stopped, refresh), Draw::Hide);
    assert!(activity.owner.is_none());
}

#[test]
fn stationary_cursor_uses_only_the_idle_check_timer() {
    assert_eq!(tick_interval(true), 16);
    assert_eq!(tick_interval(false), 250);
}
