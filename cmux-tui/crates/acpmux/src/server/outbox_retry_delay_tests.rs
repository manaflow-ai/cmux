use super::*;

pub(super) fn delivery(created_at: u64, projection: bool) -> Delivery {
    let mut request = json!({"sessionId": "gone/lane", "_meta": {"acpmux": {"promptId": "p"}}});
    if projection {
        request["_meta"]["acpmux"]["forwardProjection"] = json!({"text": "x"});
    }
    Delivery {
        id: "d".into(),
        target: "gone/lane".into(),
        request,
        caller: None,
        unproven_caller: None,
        not_terminal: false,
        state: State::Queued,
        attempts: 0,
        never_sent: true,
        resends: 0,
        resent_at: 0,
        relay_post: None,
        relay_unreached: false,
        direct_maybe: false,
        broker_maybe: false,
        open_on_peer: false,
        pin: None,
        proof: None,
        error: None,
        accepted: None,
        created_at,
        updated_at: created_at,
    }
}

/// A message to a machine that stays down keeps being tried after the schedule runs out,
/// for a day, each wait twice the one before up to [`RETRY_TAIL_CAP_SECS`]; a projection
/// intent keeps the bounded schedule.
#[test]
fn a_message_keeps_trying_for_a_day_after_the_schedule_runs_out() {
    let d = delivery(1_000, false);
    let (mut delays, mut tail) = (RETRY_DELAYS_SECS.iter(), 0);
    for want in RETRY_DELAYS_SECS {
        assert_eq!(retry_delay(&mut delays, &mut tail, &d, 2_000), Some(*want));
    }
    let last = RETRY_DELAYS_SECS.last().copied().unwrap();
    assert_eq!(retry_delay(&mut delays, &mut tail, &d, 2_000), Some(2 * last), "doubled");
    assert_eq!(RETRY_TAIL_CAP_SECS, 2 * last, "the cap is the first doubled wait");
    assert_eq!(
        retry_delay(&mut delays, &mut tail, &d, 1_000 + RETRY_FOR_MS - 1),
        Some(RETRY_TAIL_CAP_SECS),
        "capped, not doubled again"
    );
    assert_eq!(
        retry_delay(&mut delays, &mut tail, &d, 1_000 + RETRY_FOR_MS),
        None,
        "a day later it fails"
    );
    let intent = delivery(1_000, true);
    let (mut delays, mut tail) = (RETRY_DELAYS_SECS.iter(), 0);
    for _ in RETRY_DELAYS_SECS {
        assert!(retry_delay(&mut delays, &mut tail, &intent, 2_000).is_some());
    }
    assert_eq!(retry_delay(&mut delays, &mut tail, &intent, 2_000), None);
}

/// A message whose target never answers, tried for its whole day on the schedule (each wait
/// slept in full, `retry_sleep` cutting the last at the day's end), costs about one attempt per
/// [`RETRY_TAIL_CAP_SECS`] of its day: 10 on the schedule and about 47 capped after it, not one
/// every 15 minutes (about 100) as before the doubling tail.
#[test]
fn a_never_answered_message_costs_one_attempt_per_capped_wait_in_its_day() {
    let d = delivery(0, false);
    let (mut delays, mut tail, mut now, mut attempts) = (RETRY_DELAYS_SECS.iter(), 0, 0, 0);
    while !expired(&d, now) {
        attempts += 1;
        let Some(secs) = retry_delay(&mut delays, &mut tail, &d, now) else { break };
        now += retry_sleep(&d, secs, now).as_millis() as u64;
    }
    let capped = (RETRY_FOR_MS / 1000 / RETRY_TAIL_CAP_SECS) as usize;
    assert!(attempts <= RETRY_DELAYS_SECS.len() + 1 + capped, "{attempts} attempts in a day");
    assert!(attempts >= RETRY_DELAYS_SECS.len(), "the schedule still runs: {attempts}");
}

/// When the first attempt after `outage_end_ms` lands for a message handed over at
/// `created_at`, every attempt before it failing (the hub answering 503 mesh.unavailable, the
/// link down) and no gate or peer wake ending a wait: the outbox's own schedule alone.
fn first_attempt_after(created_at: u64, outage_end_ms: u64) -> u64 {
    let d = delivery(created_at, false);
    let (mut delays, mut tail, mut now) = (RETRY_DELAYS_SECS.iter(), 0, created_at);
    while now < outage_end_ms {
        let Some(secs) = retry_delay(&mut delays, &mut tail, &d, now) else { return u64::MAX };
        now += retry_sleep(&d, secs, now).as_millis() as u64;
    }
    now
}

/// The replayed fleet-host outage (2026-11-28 20:56Z to 2026-11-29 02:12Z, notices held 27 to
/// 329 minutes): messages handed over each minute of a five and a half hour outage are all tried
/// again within [`RETRY_TAIL_CAP_SECS`] of its end. Before the cap the doubling tail (1, 2, 4 h)
/// left some of them up to 240 minutes past the end of that outage (480 past a ten hour one),
/// as that host showed with its 329 minute wait.
#[test]
fn a_message_queued_in_an_outage_is_tried_within_the_cap_of_its_end() {
    let minute = 60_000;
    for outage_min in [60, 330, 600, 1_200] {
        let end = outage_min * minute;
        let worst =
            (0..outage_min).map(|at| first_attempt_after(at * minute, end) - end).max().unwrap();
        assert!(
            worst <= RETRY_TAIL_CAP_SECS * 1000,
            "{outage_min} min outage: tried {} min after its end",
            worst / minute
        );
    }
}

/// A message's wait stops at the end of its day; a projection intent's wait is never cut,
/// even when the intent is older than a day (a restart resumed it).
#[test]
fn only_a_messages_wait_is_cut_at_the_end_of_its_day() {
    let day_end = 1_000 + RETRY_FOR_MS;
    assert_eq!(retry_sleep(&delivery(1_000, false), 900, 2_000), Duration::from_secs(900));
    assert_eq!(retry_sleep(&delivery(1_000, false), 900, day_end - 5_000), Duration::from_secs(5));
    assert_eq!(retry_sleep(&delivery(1_000, false), 900, day_end + 1), Duration::ZERO);
    assert_eq!(retry_sleep(&delivery(1_000, true), 900, day_end + 1), Duration::from_secs(900));
}

/// A message a day old is not sent (after a restart too); a projection intent is not timed.
#[test]
fn a_message_past_its_day_is_expired() {
    let d = delivery(1_000, false);
    assert!(!expired(&d, 1_000 + RETRY_FOR_MS - 1));
    assert!(expired(&d, 1_000 + RETRY_FOR_MS));
    assert!(!expired(&delivery(1_000, true), 1_000 + 10 * RETRY_FOR_MS));
}

/// Resuming a `projection_only` intent after daemon restarts must keep its persisted attempt
/// budget instead of starting `RETRY_DELAYS_SECS` over from index 0: an intent at attempt 7 gets
/// only the remaining tail delays, and one already past the schedule settles on its next try.
#[test]
fn a_projection_intent_keeps_its_retry_budget_across_restarts() {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let mut partial = delivery(1_000, true);
    partial.id = "proj-partial".into();
    partial.state = State::Held;
    partial.attempts = 7;
    hub.outbox.remember_forward(partial.clone()).unwrap();
    let mut delays = cancel::initial_delays(&hub, &partial.id);
    let mut tail = 0;
    let remaining: Vec<u64> = RETRY_DELAYS_SECS[7..].to_vec();
    for want in remaining {
        assert_eq!(retry_delay(&mut delays, &mut tail, &partial, 2_000), Some(want));
        partial.attempts += 1;
    }
    assert_eq!(retry_delay(&mut delays, &mut tail, &partial, 2_000), None);

    let mut exhausted = delivery(1_000, true);
    exhausted.id = "proj-exhausted".into();
    exhausted.state = State::Held;
    exhausted.attempts = (RETRY_DELAYS_SECS.len() as u32) + 9;
    hub.outbox.remember_forward(exhausted.clone()).unwrap();
    let mut delays = cancel::initial_delays(&hub, &exhausted.id);
    let mut fresh = RETRY_DELAYS_SECS.iter();
    assert_eq!(retry_delay(&mut delays, &mut tail, &exhausted, 2_000), None);
    assert_eq!(retry_delay(&mut fresh, &mut tail, &exhausted, 2_000), None);
}
