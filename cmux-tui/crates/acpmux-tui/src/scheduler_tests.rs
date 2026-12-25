use super::*;

fn after(base: Instant, delta: Duration) -> Instant {
    base.checked_add(delta).unwrap()
}

#[test]
fn unfocused_idle_parks_with_no_deadline() {
    let t0 = Instant::now();
    let mut sched = WakeSchedule::new(t0);
    assert_eq!(sched.next_deadline(t0, WakeInputs::default()), None);
}

#[test]
fn focused_idle_uses_relaxed_status_interval_and_4s_when_peers_exist() {
    let t0 = Instant::now();
    let mut sched = WakeSchedule::new(t0);

    let local_idle = WakeInputs { focused: true, ..WakeInputs::default() };
    assert_eq!(sched.next_deadline(t0, local_idle), Some(after(t0, IDLE_STATUS_REFRESH_INTERVAL)));

    let with_peers =
        WakeInputs { focused: true, has_peers_or_missing_url: true, ..WakeInputs::default() };
    let first_refresh = after(t0, STATUS_REFRESH_INTERVAL);
    assert_eq!(sched.next_deadline(t0, with_peers), Some(first_refresh));

    let actions = sched.fire(first_refresh, with_peers);
    assert_eq!(actions, WakeActions { refresh_status: true, ..WakeActions::default() });
    assert_eq!(
        sched.next_deadline(first_refresh, with_peers),
        Some(after(first_refresh, STATUS_REFRESH_INTERVAL))
    );
}

#[test]
fn focus_regain_refreshes_immediately_only_when_stale() {
    let t0 = Instant::now();
    let mut sched = WakeSchedule::new(t0);
    assert!(!sched.on_focus_gained(after(t0, Duration::from_secs(2))));
    let stale = after(t0, STATUS_REFRESH_INTERVAL);
    assert!(sched.on_focus_gained(stale));
    assert!(!sched.on_focus_gained(after(stale, Duration::from_secs(1))));
}

#[test]
fn animation_and_autoscroll_tick_at_80ms_and_park_immediately_when_stopped() {
    let t0 = Instant::now();
    let mut sched = WakeSchedule::new(t0);
    let dragging = WakeInputs { drag_autoscroll: true, ..WakeInputs::default() };

    let t1 = after(t0, ANIMATION_INTERVAL);
    assert_eq!(sched.next_deadline(t0, dragging), Some(t1));
    let actions = sched.fire(t1, dragging);
    assert_eq!(
        actions,
        WakeActions { animate_tick: true, autoscroll: true, ..WakeActions::default() }
    );
    // Next tick advances from `t2`, never bursting catch-up ticks after a pause.
    let t2 = after(t1, Duration::from_secs(5));
    assert!(sched.fire(t2, dragging).animate_tick);
    assert_eq!(sched.next_deadline(t2, dragging), Some(after(t2, ANIMATION_INTERVAL)));

    // Stopping drag-autoscroll immediately parks an unfocused idle loop.
    assert_eq!(sched.next_deadline(t2, WakeInputs::default()), None);
}

#[test]
fn capacity_wait_ticks_at_1hz_when_not_animating() {
    let t0 = Instant::now();
    let mut sched = WakeSchedule::new(t0);
    let waiting = WakeInputs { capacity_wait: true, ..WakeInputs::default() };

    let t1 = after(t0, CAPACITY_INTERVAL);
    assert_eq!(sched.next_deadline(t0, waiting), Some(t1));
    assert_eq!(
        sched.fire(t1, waiting),
        WakeActions { capacity_redraw: true, ..WakeActions::default() }
    );
    assert_eq!(sched.next_deadline(t1, waiting), Some(after(t1, CAPACITY_INTERVAL)));
    assert_eq!(sched.next_deadline(t1, WakeInputs::default()), None);
}

#[test]
fn finite_deadlines_wake_at_exact_earliest_instant_and_park_after() {
    let t0 = Instant::now();
    let mut sched = WakeSchedule::new(t0);
    let draft_at = after(t0, Duration::from_millis(250));
    let chord_at = after(t0, Duration::from_millis(500));
    let toast_at = after(t0, TOAST_TTL);
    let inputs = WakeInputs {
        toast_since: Some(t0),
        chord_deadline: Some(chord_at),
        draft_deadline: Some(draft_at),
        ..WakeInputs::default()
    };

    // Draft debounce is earliest (250 ms).
    assert_eq!(sched.next_deadline(t0, inputs), Some(draft_at));
    assert_eq!(sched.fire(draft_at, inputs), WakeActions::default());

    // After draft flushes, chord expiry is next (500 ms).
    let after_draft = WakeInputs { draft_deadline: None, ..inputs };
    assert_eq!(sched.next_deadline(draft_at, after_draft), Some(chord_at));
    assert_eq!(
        sched.fire(chord_at, after_draft),
        WakeActions { expire_chord: true, ..WakeActions::default() }
    );

    // After chord clears, toast expiry is next (1800 ms).
    let after_chord = WakeInputs { chord_deadline: None, ..after_draft };
    assert_eq!(sched.next_deadline(chord_at, after_chord), Some(toast_at));
    assert_eq!(
        sched.fire(toast_at, after_chord),
        WakeActions { expire_toast: true, ..WakeActions::default() }
    );

    // After toast clears, nothing remains: zero wakeups.
    assert_eq!(sched.next_deadline(toast_at, WakeInputs::default()), None);
}
