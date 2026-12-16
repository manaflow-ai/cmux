use super::*;

fn never(_: &str) -> bool {
    false
}

#[test]
fn a_detached_session_is_kept_between_its_calls() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    assert!(d.touch("cli", t0, never).is_empty());
    // The next CLI process calls a minute later: the session (its ids) is still there.
    assert!(d.touch("cli", t0 + Duration::from_secs(60), never).is_empty());
    assert!(d.contains("cli"));
    // Its idle clock restarted at its last call.
    let later = t0 + Duration::from_secs(60) + DETACHED_IDLE - Duration::from_secs(1);
    assert!(d.touch("other", later, never).is_empty());
    assert!(d.contains("cli"));
}

#[test]
fn a_detached_session_idle_past_the_limit_ends_on_the_next_call() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("cli", t0, never);
    d.touch("remote:mini:a", t0, never);
    let ended = d.touch("remote:mini:a", t0 + DETACHED_IDLE, never);
    // The caller itself never ends on its own call; the idle one does.
    assert_eq!(ended.len(), 1);
    assert_eq!(ended[0].0, "cli");
    assert!(!d.contains("cli"));
    assert!(d.contains("remote:mini:a"));
}

#[test]
fn past_the_cap_the_least_recently_used_end_first() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    for i in 0..DETACHED_MAX {
        assert!(d.touch(&format!("s{i}"), t0 + Duration::from_secs(i as u64), never).is_empty());
    }
    // s0 calls again: s1 is now the oldest.
    d.touch("s0", t0 + Duration::from_secs(100), never);
    let ended = d.touch("new", t0 + Duration::from_secs(101), never);
    assert_eq!(ended.len(), 1);
    assert_eq!(ended[0].0, "s1");
    assert_eq!(d.len(), DETACHED_MAX);
    assert!(d.contains("s0") && d.contains("new"));
}

#[test]
fn an_attached_session_is_never_ended_here() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("agent", t0, never);
    // The agent attached since: its attach's close ends it, not the idle clock.
    let ended = d.touch("cli", t0 + DETACHED_IDLE * 2, |s| s == "agent");
    assert!(ended.is_empty());
    assert!(!d.contains("agent"));
    // An attached caller is not tracked at all.
    assert!(d.touch("agent", t0, |s| s == "agent").is_empty());
    assert!(!d.contains("agent"));
}

#[test]
fn forget_drops_a_session_that_ended_another_way() {
    let mut d = Detached::default();
    d.touch("cli", Instant::now(), never);
    d.forget("cli");
    assert!(!d.contains("cli"));
}

#[test]
fn a_touch_invalidates_queued_expiry_even_if_the_session_expires_again() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("cli", t0, never);
    let first = d.touch("other", t0 + DETACHED_IDLE, never)[0].clone();
    d.touch("cli", t0 + DETACHED_IDLE, never);
    let second = d.touch("other", t0 + DETACHED_IDLE * 2, never)[0].clone();
    assert_eq!(first.0, "cli");
    assert_eq!(second.0, "cli");
    assert!(!d.take_expiry(&first.0, first.1));
    assert!(d.take_expiry(&second.0, second.1));
    assert!(!d.take_expiry(&second.0, second.1));
}

#[test]
fn forgetting_a_session_invalidates_its_queued_expiry() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("cli", t0, never);
    let expired = d.touch("other", t0 + DETACHED_IDLE, never)[0].clone();
    d.forget("cli");
    assert!(!d.take_expiry(&expired.0, expired.1));
}

#[test]
fn an_idle_session_ends_on_the_servers_clock_with_no_call_coming() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("cli", t0, never);
    d.touch("remote:mini:a", t0 + Duration::from_secs(60), never);
    // Not idle long enough yet: nothing ends.
    assert!(d.expire(t0 + DETACHED_IDLE - Duration::from_secs(1), never).is_empty());
    // Its app quit and no one calls again: the sweep still ends it, and only it.
    let ended = d.expire(t0 + DETACHED_IDLE, never);
    assert_eq!(ended.iter().map(|(s, _)| s.as_str()).collect::<Vec<_>>(), ["cli"]);
    assert!(!d.contains("cli"));
    assert!(d.contains("remote:mini:a"));
    // Its expiry is claimable once, as a call's would be.
    assert!(d.take_expiry("cli", ended[0].1));
    assert!(!d.take_expiry("cli", ended[0].1));
}

#[test]
fn the_sweep_never_ends_an_attached_session() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("chat", t0, never);
    assert!(d.expire(t0 + DETACHED_IDLE * 2, |s| s == "chat").is_empty());
    assert!(!d.contains("chat"), "an attached session is its attach's to end, not tracked here");
}

#[test]
fn attached_only_calls_never_allocate_detached_entries() {
    let mut d = Detached::default();
    let now = Instant::now();
    for count in [1usize, 2, 4, 8, 16, 32] {
        for session in 0..count {
            assert!(d.touch(&format!("attached-{session}"), now, |_| true).is_empty());
        }
        assert!(d.last.is_empty());
        assert_eq!(
            d.last.capacity(),
            0,
            "attached calls should leave the detached map unallocated"
        );
        assert!(d.pending.is_empty());
    }
}

#[test]
fn attached_calls_expire_idle_detached_sessions_and_invalidate_their_own_tickets() {
    let mut d = Detached::default();
    let now = Instant::now();
    d.touch("old", now, never);
    d.touch("attaching", now, never);
    let first = d.expire(now + DETACHED_IDLE, never);
    let (_, old_ticket) = first.iter().find(|(s, _)| s == "attaching").expect("expiry");
    d.touch("fresh", now + DETACHED_IDLE, never);
    d.touch("idle", now + DETACHED_IDLE, never);
    let later = now + DETACHED_IDLE * 2;
    d.touch("fresh", later - Duration::from_secs(1), never);
    // A newly attached caller cancels its old expiry even while another
    // detached session needs cleanup.
    let ended = d.touch("attaching", later, |s| s == "attaching");
    assert!(!d.take_expiry("attaching", *old_ticket));
    assert!(!d.contains("attaching"));
    assert!(d.contains("fresh"));
    assert!(!d.contains("idle"));
    assert_eq!(ended.iter().map(|(s, _)| s.as_str()).collect::<Vec<_>>(), ["idle"]);
}

#[test]
fn detached_cursor_hides_after_brief_idle_while_keeping_session_state() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("cli", t0, never);
    assert!(d.has_active_cursor());
    // Still visible just before DETACHED_CURSOR_IDLE.
    assert!(d.idle_cursors(t0 + DETACHED_CURSOR_IDLE - Duration::from_millis(1), never).is_empty());
    // Hides once DETACHED_CURSOR_IDLE elapses, while the session itself stays alive.
    let idled = d.idle_cursors(t0 + DETACHED_CURSOR_IDLE, never);
    assert_eq!(idled.len(), 1);
    let Some((session, ticket)) = idled.into_iter().next() else {
        panic!("expected one idled cursor");
    };
    assert_eq!(session, "cli");
    assert!(!d.has_active_cursor());
    assert!(d.contains("cli"), "element ids and last looks stay until DETACHED_IDLE");
    assert!(d.take_cursor_idle(&session, ticket));
    assert!(!d.take_cursor_idle(&session, ticket));
}

#[test]
fn a_new_detached_call_invalidates_a_queued_cursor_idle() {
    let mut d = Detached::default();
    let t0 = Instant::now();
    d.touch("cli", t0, never);
    let Some((session, ticket)) =
        d.idle_cursors(t0 + DETACHED_CURSOR_IDLE, never).into_iter().next()
    else {
        panic!("expected one idled cursor");
    };
    // Another CLI call arrives before the queued idle runs on the lane.
    d.touch("cli", t0 + DETACHED_CURSOR_IDLE + Duration::from_millis(10), never);
    assert!(!d.take_cursor_idle(&session, ticket));
    assert!(d.has_active_cursor());
}
