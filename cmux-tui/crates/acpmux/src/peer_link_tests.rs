use super::*;

/// A refused host key waits seconds, then minutes, and never past its cap: unlike a
/// refused login it costs the remote nothing, and an hour's wait kept a link down for 2 h.
#[test]
fn a_refused_host_key_waits_a_bounded_backoff() {
    assert_eq!(Backoff::host_key_refused(1, 0.0), Backoff::HOST_KEY_REFUSED_BASE);
    assert_eq!(Backoff::host_key_refused(2, 0.0), 2 * Backoff::HOST_KEY_REFUSED_BASE);
    let cap = Backoff::HOST_KEY_REFUSED_CAP;
    for n in 1..1_000 {
        assert!(Backoff::host_key_refused(n, 1.0) <= cap + cap / 5);
    }
    assert_eq!(Backoff::host_key_refused(u32::MAX, 0.0), cap);
    assert!(Backoff::host_key_refused(1, 1.0) < Backoff::login_refused(1, 0.0));
}

#[test]
fn a_sleep_is_the_wall_clock_running_ahead_of_the_monotonic_one() {
    let start = tokio::time::Instant::now();
    let mut watch = SleepWatch::new(1_000_000, start);
    // Awake: both clocks moved 5 s.
    assert_eq!(watch.check_at(1_005_000, start + Duration::from_secs(5)), None);
    // Scheduling noise under the slack is no sleep.
    assert_eq!(watch.check_at(1_015_000, start + Duration::from_secs(9)), None);
    // Asleep for 10 minutes: the wall clock moved 10 min 5 s, the monotonic one 5 s.
    let slept = watch.check_at(1_620_000, start + Duration::from_secs(14));
    assert_eq!(slept, Some(Duration::from_secs(600)));
    // The watch counts from the wake on.
    assert_eq!(watch.check_at(1_625_000, start + Duration::from_secs(19)), None);
}

#[test]
fn an_unforced_reconnect_keeps_a_ready_link_and_a_young_handshake() {
    let young = Duration::from_secs(30);
    let mut link = Link::default();
    assert!(!link.keeps_on_reconnect(1_000, young), "a link that never opened is replaced");
    link.opened(1_000);
    assert!(link.keeps_on_reconnect(20_000, young), "a handshake 19 s old is left to finish");
    assert!(!link.keeps_on_reconnect(40_000, young), "a handshake 39 s old may never finish");
    link.ready(40_000);
    link.overdue();
    assert!(link.keeps_on_reconnect(500_000, young), "a ready link slow to answer is kept");
    link.down(600_000, STABLE);
    assert!(!link.keeps_on_reconnect(600_001, young), "a link that is down is replaced");
}

#[test]
fn a_wall_clock_set_back_is_no_sleep() {
    let start = tokio::time::Instant::now();
    let mut watch = SleepWatch::new(2_000_000, start);
    assert_eq!(watch.check_at(1_000_000, start + Duration::from_secs(5)), None);
    assert_eq!(watch.check_at(1_005_000, start + Duration::from_secs(10)), None);
}

#[test]
fn a_write_during_a_wake_probe_gives_up_at_the_probes_deadline() {
    let now = std::time::Instant::now();
    let budget = Duration::from_secs(80);
    assert_eq!(write_deadline(now, budget, None), now + budget);
    let probe = now + WAKE_PROBE;
    assert_eq!(write_deadline(now, budget, Some(probe)), probe);
    // A probe further off than the budget leaves the budget.
    assert_eq!(
        write_deadline(now, Duration::from_secs(5), Some(probe)),
        now + Duration::from_secs(5)
    );
}

const STABLE: Duration = Duration::from_secs(60);

#[test]
fn a_link_goes_connected_then_reconnecting_then_connected() {
    let mut link = Link::default();
    assert_eq!(link.state(), PeerState::Connecting);
    link.opened(1_000);
    assert_eq!(link.state(), PeerState::Degraded, "handshaking");
    link.ready(2_000);
    assert_eq!(link.state(), PeerState::Connected);
    link.overdue();
    assert_eq!(link.state(), PeerState::Degraded, "a ping went unanswered");
    link.heard(3_000);
    assert_eq!(link.state(), PeerState::Connected);
    assert!(!link.down(10_000, STABLE), "ready 8s: not stable");
    assert_eq!(link.state(), PeerState::Reconnecting);
    assert_eq!((link.last_seen, link.down_since, link.attempts), (Some(3_000), Some(10_000), 1));
    link.down(40_000, STABLE);
    assert_eq!(link.state(), PeerState::Reconnecting, "attempts go on");
    assert_eq!((link.down_since, link.attempts), (Some(10_000), 2), "down since the first");
    link.opened(50_000);
    link.ready(51_000);
    assert_eq!(link.state(), PeerState::Connected);
    assert_eq!((link.down_since, link.attempts), (None, 0));
    assert!(link.down(51_000 + 61_000, STABLE), "ready 61s: stable");
}

#[test]
fn a_peer_never_reached_is_offline_and_a_saved_one_is_reconnecting() {
    let mut link = Link::default();
    link.down(1_000, STABLE);
    assert_eq!(link.state(), PeerState::Offline);
    let mut saved = Link::default();
    saved.seed(Some(500));
    assert_eq!(saved.state(), PeerState::Reconnecting);
    saved.down(1_000, STABLE);
    assert_eq!(saved.state(), PeerState::Reconnecting);
    saved.seed(Some(1));
    assert_eq!(saved.last_seen, Some(500), "a seed never overrides what this run saw");
}

#[test]
fn retry_parking_survives_cache_seed_and_ends_at_a_successful_handshake() {
    let mut link = Link::default();
    let mut backoff = Backoff::default();
    // Retries park once a link is down `COLD_AFTER_MS` (#74142), not a day.
    let day = COLD_AFTER_MS;
    link.seed(Some(1_000));
    assert!(link.retry_delay(&mut backoff, 1_000 + day, 0.0) <= Backoff::CAP);
    link.seed_outage(Some(1_000));
    assert!(link.retry_delay(&mut backoff, 1_000 + day - 1, 0.0) <= Backoff::CAP);
    assert_eq!(link.retry_delay(&mut backoff, 1_000 + day, 0.0), Duration::from_secs(3_600));
    assert_eq!(link.retry_delay(&mut backoff, 1_000 + day, 1.0), Duration::from_secs(3_660));
    link.opened(day + 2_000);
    link.down(day + 2_001, STABLE);
    assert!(link.retry_delay(&mut backoff, day + 2_001, 0.0) >= Duration::from_secs(3_600));
    link.opened(day + 3_000);
    link.ready(day + 3_001);
    link.down(day + 3_002, STABLE);
    assert!(link.retry_delay(&mut backoff, day + 3_002, 0.0) <= Backoff::CAP);
}

#[test]
fn parked_schedule_retains_only_the_remaining_wait_and_recovery_clears_it() {
    let now = 86_400_001;
    let mut link = Link::default();
    link.seed_outage(Some(0));
    let delay = link.schedule_retry(&mut Backoff::default(), now, 0.0);
    assert_eq!(delay, Duration::from_secs(3_600));
    assert_eq!(link.parked_retry_wait(now + 120_000), Some(Duration::from_secs(3_480)));
    assert_eq!(link.parked_retry_wait(now + 3_600_000), None);
    assert_eq!(
        link.parked_retry_wait(0),
        Some(Duration::from_secs(3_660)),
        "clock correction is bounded"
    );
    link.opened(now + 2_000);
    link.ready(now + 2_001);
    assert_eq!(link.next_retry_at, None);
    assert_eq!(link.parked_retry_wait(now + 2_001), None);
}

/// A computer that slept through an outage starts its retry clock over at the wake: the hour
/// asleep is not an hour of a machine that is gone, so the next attempts are the quick ladder,
/// not the cold park. The outage itself (`down_since`, what a list shows) is kept.
#[test]
fn a_wake_starts_the_retry_clock_over_and_keeps_the_outage() {
    let mut link = Link::default();
    let mut backoff = Backoff::default();
    link.down(0, STABLE);
    let woke = 70 * 60 * 1_000;
    assert_eq!(link.retry_delay(&mut backoff, woke, 0.0), Duration::from_secs(3_600));
    link.woke(woke);
    assert_eq!(link.down_since, Some(0), "the outage is kept");
    assert!(link.cold(woke), "still cold for its rows");
    let mut fresh = Backoff::default();
    assert_eq!(link.retry_delay(&mut fresh, woke + 1, 0.0), Backoff::BASE / 2);
    assert!(link.retry_delay(&mut fresh, woke + COLD_AFTER_MS - 1, 0.0) <= Backoff::CAP);
    assert_eq!(
        link.retry_delay(&mut fresh, woke + COLD_AFTER_MS, 0.0),
        Duration::from_secs(3_600),
        "down a whole cold span awake: parked again"
    );
    link.opened(woke + COLD_AFTER_MS + 1);
    link.ready(woke + COLD_AFTER_MS + 2);
    link.down(woke + COLD_AFTER_MS + 3, STABLE);
    let later = woke + 2 * COLD_AFTER_MS + 3;
    assert_eq!(
        link.retry_delay(&mut fresh, later, 0.0),
        Duration::from_secs(3_600),
        "a handshake ends the wake's restart: the next outage counts from its own start"
    );
}

#[test]
fn a_peer_parked_when_the_daemon_starts_reports_its_next_retry_and_is_parked() {
    // 2026-11-14: four lane VMs, stopped for a week; after a daemon restart
    // `machine ls` showed nextRetryAt null with a countdown frozen in the error text.
    let day = PARK_AFTER_MS;
    let mut link = Link::default();
    link.seed_outage(Some(0));
    link.schedule_retry(&mut Backoff::default(), day + 1, 0.0);
    let mut restarted = Link::default();
    restarted.seed_outage(link.down_since);
    restarted.next_retry_at = link.next_retry_at;
    let now = day + 1 + 600_000;
    assert_eq!(restarted.park_at_start(now), Some(Duration::from_secs(3_000)));
    assert_eq!(restarted.retry_at, Some(now + 3_000_000), "nextRetryAt is reported");
    assert!(restarted.parked(now));
    assert!(!restarted.parked(day - 1), "under a day down is not parked");
    restarted.opened(now + 1);
    restarted.ready(now + 2);
    assert!(!restarted.parked(now + 3), "a handshake ends the parking");
    assert_eq!(Link::default().park_at_start(now), None, "never down: nothing parked");
}

#[test]
fn a_parked_peer_retrying_now_is_not_parked_while_its_handshake_runs() {
    let day = PARK_AFTER_MS;
    let mut link = Link::default();
    link.seed_outage(Some(0));
    assert!(link.parked(day + 1));
    link.opened(day + 2);
    assert!(!link.parked(day + 3), "the hourly retry's handshake is running");
    link.down(day + 4, Duration::from_secs(60));
    assert!(link.parked(day + 5), "the retry failed: parked again");
}

#[test]
fn backoff_doubles_within_jittered_bounds_up_to_the_cap() {
    let mut low = Backoff::default();
    let mut high = Backoff::default();
    let mut step = Backoff::BASE;
    for _ in 0..12 {
        let (lo, hi) = (low.next(0.0), high.next(0.999_999));
        assert_eq!(lo, step / 2);
        assert!(hi <= step && hi > step.mul_f64(0.99), "{hi:?} for {step:?}");
        step = (step * 2).min(Backoff::CAP);
    }
    assert_eq!(low.next(0.0), Backoff::CAP / 2, "capped, never zero");
    assert!(high.next(1.0) <= Backoff::CAP);
    low.reset();
    assert_eq!(low.next(0.0), Backoff::BASE / 2);
    let j = jitter();
    assert!((0.0..1.0).contains(&j));
}

#[test]
fn a_wanted_peer_retries_within_seconds_however_long_the_backoff_grew() {
    // The schedule a failed handshake starts: 0.25-0.5 s, 0.5-1 s, 1-2 s, 2-4 s, ...
    let mut backoff = Backoff::default();
    let steps: Vec<_> = (0..4).map(|_| backoff.next(0.999_999)).collect();
    for (step, cap) in steps.iter().zip([500, 1_000, 2_000, 4_000]) {
        assert!(*step <= Duration::from_millis(cap), "{steps:?}");
    }
    assert_eq!(Backoff::wanted(Duration::from_millis(300), 0.0), Duration::from_millis(300));
    for _ in 0..12 {
        let delay = backoff.next(0.999_999);
        let wanted = Backoff::wanted(delay, 0.999_999);
        assert!(wanted <= Backoff::WANTED_CAP && wanted <= delay, "{wanted:?} for {delay:?}");
    }
    assert_eq!(Backoff::wanted(Backoff::CAP, 0.0), Backoff::WANTED_CAP / 2, "never zero");
    let parked = Duration::from_secs(3_600);
    assert!(Backoff::wanted(parked, 1.0) <= Backoff::WANTED_CAP, "a parked peer too");
}

#[test]
fn a_wanted_peer_that_keeps_failing_backs_off_to_the_slow_cap() {
    for failures in 0..=Backoff::WANTED_FAST_FAILURES {
        assert_eq!(Backoff::wanted_cap(failures), Backoff::WANTED_CAP, "{failures}");
    }
    let mut last = Backoff::WANTED_CAP;
    for failures in Backoff::WANTED_FAST_FAILURES..40 {
        let cap = Backoff::wanted_cap(failures);
        assert!(cap >= last && cap <= Backoff::WANTED_SLOW_CAP, "{failures}: {cap:?}");
        last = cap;
    }
    assert_eq!(last, Backoff::WANTED_SLOW_CAP);
    assert_eq!(Backoff::wanted_cap(u32::MAX), Backoff::WANTED_SLOW_CAP);
    let long = Backoff::wanted_after(Backoff::CAP, 0.999_999, 20);
    assert!(long > Backoff::WANTED_CAP && long <= Backoff::WANTED_SLOW_CAP, "{long:?}");
    assert_eq!(Backoff::wanted_after(Backoff::CAP, 0.0, 20), Backoff::WANTED_SLOW_CAP / 2);
    assert_eq!(Backoff::wanted(Backoff::CAP, 0.0), Backoff::WANTED_CAP / 2);
}

#[test]
fn the_unreachable_error_names_the_state_age_and_last_error() {
    let mut link = Link::default();
    link.opened(0);
    link.ready(0);
    link.down(1_000, STABLE);
    let e = unreachable_error("huge-blue", &link, Some("connect timed out"), 40_000);
    assert!(e.message.contains("huge-blue (reconnecting, last seen 40s ago: connect timed out)"));
    assert!(e.message.contains("acpmux machine ls"));
    let data = e.data.unwrap();
    assert_eq!(data["reason"], "peer_unreachable");
    assert_eq!(data["retryable"], true);
    assert_eq!(data["try"], "acpmux machine ls");
    assert_eq!(data["peerState"], "reconnecting");
    assert_eq!(data["lastSeen"], 0);
    let never = describe("gone", &Link::default(), None, 5);
    assert_eq!(never, "gone (connecting, never reached)");
}

/// A request waits for a link that was heard moments ago or has not tried yet, never for
/// one that never answered or has been quiet for long (`Peer::await_reconnect`).
#[test]
fn a_request_waits_only_for_a_link_on_its_way_back() {
    assert!(Link::default().coming_back(0), "its first attempt has not ended");
    let mut blip = Link::default();
    blip.opened(0);
    blip.ready(0);
    blip.down(1_000, STABLE);
    assert!(blip.coming_back(COMING_BACK_MS - 1), "heard moments ago");
    assert!(!blip.coming_back(COMING_BACK_MS + 1), "quiet for long");
    let mut never = Link::default();
    never.down(1_000, STABLE);
    assert!(!never.coming_back(1_001), "never reached: refused at once");
}

#[test]
fn host_ls_labels_old_and_new_daemons() {
    assert_eq!(state_label(&json!({"connected": true}), 0), "connected");
    assert_eq!(state_label(&json!({"connected": false}), 0), "offline");
    let down = json!({"connected": false, "state": "reconnecting", "lastSeen": 1_000});
    assert_eq!(state_label(&down, 181_000), "reconnecting (seen 3m ago)");
    let asleep =
        json!({"connected": false, "state": "offline", "link": "paused", "lastSeen": 1_000});
    assert_eq!(state_label(&asleep, 181_000), "paused (seen 3m ago)");
    assert_eq!(ago(59_000), "59s");
    assert_eq!(ago(3 * 3_600_000), "3h");
}

/// Timings with a 6 s start (a ping each 2 s, 3 misses) and no hold: the budget tests' arithmetic.
fn six_s() -> LinkTimings {
    LinkTimings {
        ping_every: Duration::from_secs(2),
        ping_misses: 3,
        slow_hold: Duration::ZERO,
        ..LinkTimings::default()
    }
}

/// How many links a peer loses in `hours` when it pauses `stall` once each `every`: each drop
/// opens straight back 3 s later, and the link settles each 20 s as its ping ticks do.
fn drops_of_a_pausing_peer(t: &LinkTimings, stall: Duration, every: Duration, hours: u64) -> u32 {
    let secs = Duration::from_secs;
    let mut budget = SilenceBudget::new(t);
    let mut now = tokio::time::Instant::now();
    let end = now + secs(hours * 3600);
    let mut drops = 0;
    while now < end {
        if stall >= budget.current() {
            drops += 1;
            now += budget.current();
            budget.dropped(now, 0);
            // Other links heard frames meanwhile: the network was up.
            budget.dial_struggled(1);
            now += secs(3);
            budget.opened(now);
        } else {
            now += stall;
            budget.answered_after(stall, now);
        }
        let next = now + every;
        while now < next {
            now += secs(20);
            budget.settle(now);
        }
    }
    drops
}

/// Leo's Mac, 2026-12-01: about 100 peers lost 6,244 links to silence in 12.5 h, 6,283 opened
/// straight back, and one peer's drops came 6 minutes apart at the median. The budget went
/// 2 s -> 12 s at each drop and was back at 2 s four minutes later, in time for the next pause.
#[tokio::test(start_paused = true)]
async fn a_peer_that_pauses_each_few_minutes_drops_once_not_each_time() {
    let secs = Duration::from_secs;
    let held = LinkTimings::default();
    let unheld = LinkTimings { slow_hold: Duration::ZERO, ..LinkTimings::default() };
    // A 3 s pause each 6 minutes, for 12 hours: 120 pauses.
    assert_eq!(drops_of_a_pausing_peer(&unheld, secs(3), secs(360), 12), 119, "each pause");
    assert_eq!(drops_of_a_pausing_peer(&held, secs(3), secs(360), 12), 1, "the first only");
    // Pauses an hour and a half apart each come after the hold ended: such a peer drops at
    // each, and is found dead within the start budget in between, as before.
    assert_eq!(drops_of_a_pausing_peer(&held, secs(3), secs(5400), 12), 8);
}

#[tokio::test(start_paused = true)]
async fn a_slow_peers_budget_is_kept_for_the_hold_and_a_drop_inside_it_doubles_both() {
    let t = LinkTimings::default();
    let secs = Duration::from_secs;
    let mut budget = SilenceBudget::new(&t);
    let start = tokio::time::Instant::now();
    assert_eq!(budget.held(start), None);
    budget.dropped(start, 0);
    budget.opened(start + secs(1));
    assert_eq!(budget.current(), SilenceBudget::SLOW_PEER);
    assert_eq!(budget.held(start + secs(1)), Some((SilenceBudget::SLOW_PEER, SilenceBudget::HOLD)));
    // Calm for most of the hold: the steps down stop at what the drop taught.
    let mut at = start + secs(1);
    for _ in 0..50 {
        at += t.stable_after;
        budget.settle(at);
        assert_eq!(budget.current(), SilenceBudget::SLOW_PEER);
    }
    // A late answer still raises it, and it comes back down to the kept budget, not the start.
    // The pause it answered was one the hold covered, so the hold starts over.
    budget.answered_after(secs(10), at);
    assert_eq!(budget.current(), secs(20));
    assert_eq!(budget.held(at), Some((SilenceBudget::SLOW_PEER, SilenceBudget::HOLD)));
    budget.settle(at + t.stable_after);
    budget.settle(at + t.stable_after * 2);
    assert_eq!(budget.current(), SilenceBudget::SLOW_PEER);
    // The hold over, the budget steps back to the start as before the hold.
    let over = at + SilenceBudget::HOLD;
    assert_eq!(budget.held(over), None);
    for step in 1..=3 {
        budget.settle(over + t.stable_after * step);
    }
    assert_eq!(budget.current(), t.silence_budget());
    // A drop inside a hold: twice the budget, kept twice as long.
    let over = over + t.stable_after * 3;
    budget.dropped(over, 0);
    budget.opened(over + secs(1));
    budget.dropped(over + secs(600), 0);
    budget.opened(over + secs(601));
    assert_eq!(
        budget.held(over + secs(601)),
        Some((SilenceBudget::SLOW_PEER * 2, SilenceBudget::HOLD * 2))
    );
    // A network loss inside it puts the budget back, but not under what the hold keeps.
    budget.dropped(over + secs(700), 0);
    budget.dial_struggled(0);
    budget.opened(over + secs(760));
    assert_eq!(budget.current(), SilenceBudget::SLOW_PEER * 2);
    // Never past the day, nor the 80 s.
    let mut at = over + secs(800);
    for _ in 0..12 {
        budget.dropped(at, 0);
        budget.opened(at + secs(1));
        at += secs(60);
    }
    assert_eq!(budget.held(at).map(|(kept, _)| kept), Some(SilenceBudget::CAP));
    assert!(budget.held(at).is_some_and(|(_, left)| left <= SilenceBudget::HOLD_CAP));
}

#[test]
fn the_hold_setting_turns_the_hold_off_and_a_fixed_ping_never_holds() {
    let secs = Duration::from_secs;
    let fixed = LinkTimings { fixed_silence: true, ..LinkTimings::default() };
    let off = LinkTimings { slow_hold: Duration::ZERO, ..LinkTimings::default() };
    for t in [fixed, off] {
        let mut budget = SilenceBudget::new(&t);
        let start = tokio::time::Instant::now();
        budget.dropped(start, 0);
        budget.opened(start + secs(1));
        assert_eq!(budget.held(start + secs(1)), None);
    }
}

#[tokio::test(start_paused = true)]
async fn a_late_answering_peer_gets_more_silence_and_gives_it_back_once_calm() {
    let t = six_s();
    let mut budget = SilenceBudget::new(&t);
    let start = tokio::time::Instant::now();
    let secs = Duration::from_secs;
    assert_eq!(budget.current(), secs(6));
    budget.answered_after(secs(2), start);
    assert_eq!(budget.current(), secs(6), "an answer within half the budget changes nothing");
    budget.answered_after(secs(5), start);
    assert_eq!(budget.current(), secs(10), "twice the late gap");
    budget.dropped(start, 0);
    budget.opened(start + t.connect + secs(1));
    assert_eq!(budget.current(), secs(10), "a peer gone for longer than a connect was gone");
    budget.dropped(start, 0);
    budget.opened(start + secs(1));
    assert_eq!(budget.current(), secs(20), "one that opens straight back was slow: doubled");
    budget.opened(start + secs(2));
    assert_eq!(budget.current(), secs(20), "once per drop");
    for _ in 0..4 {
        budget.dropped(start, 0);
        budget.opened(start);
    }
    assert_eq!(budget.current(), SilenceBudget::CAP, "never past the old 80 s");
    // Calm: answers 3 s apart, then a step down each `stable_after`, to the start.
    budget.answered_after(secs(3), start);
    budget.settle(start + t.stable_after - secs(1));
    assert_eq!(budget.current(), SilenceBudget::CAP, "not calm for long enough yet");
    let mut at = start + t.stable_after;
    budget.settle(at);
    assert_eq!(budget.current(), secs(40));
    for want in [20, 10, 6, 6] {
        at += t.stable_after;
        budget.settle(at);
        assert_eq!(budget.current(), secs(want));
    }
    // A step down never goes under twice the longest gap meanwhile.
    budget.answered_after(secs(9), at);
    assert_eq!(budget.current(), secs(18));
    budget.answered_after(secs(8), at);
    budget.settle(at + t.stable_after);
    assert_eq!(budget.current(), secs(16));
}

/// cosmic-gray at load 80 to 100: its pongs came 2 to 5 s late, and a request's probe gave up
/// after a fixed 2 s. The measured round trip sets the probe's wait and keeps the budget up
/// while the peer stays late; a fast peer keeps the 2 s probe and the 6 s budget.
#[tokio::test(start_paused = true)]
async fn a_measured_slow_round_trip_widens_the_probe_and_keeps_the_budget() {
    let t = six_s();
    let probe = Duration::from_secs(2);
    let ms = Duration::from_millis;
    let secs = Duration::from_secs;
    let start = tokio::time::Instant::now();
    let mut fast = SilenceBudget::new(&t);
    for _ in 0..20 {
        fast.answered_in(ms(40), start);
    }
    assert_eq!(fast.probe_wait(probe), probe, "a fast peer: a dead network still found in 2 s");
    assert_eq!(fast.current(), secs(6));

    let mut slow = SilenceBudget::new(&t);
    assert_eq!(slow.probe_wait(probe), probe, "nothing measured yet");
    for late in [3_000, 4_500, 2_500, 5_000, 3_500, 4_000] {
        slow.answered_in(ms(late), start);
    }
    let wait = slow.probe_wait(probe);
    assert!(wait >= secs(6), "a probe waits past the peer's late answers: {wait:?}");
    assert!(wait <= slow.current(), "never past the budget: {wait:?}");
    assert!(slow.current() >= secs(12), "{:?}", slow.current());
    // Calm for a while, still late: the budget does not fall back under what it needs.
    let mut at = start;
    for _ in 0..5 {
        at += t.stable_after;
        slow.answered_in(ms(4_000), at);
        slow.settle(at);
    }
    assert!(slow.current() >= slow.rto() * 2, "{:?} < 2 x {:?}", slow.current(), slow.rto());
    // The load goes: answers fast again, and it comes back down to the start.
    for _ in 0..60 {
        slow.answered_in(ms(40), at);
    }
    for _ in 0..6 {
        at += t.stable_after;
        slow.settle(at);
    }
    assert_eq!(slow.current(), secs(6));
    assert_eq!(slow.probe_wait(probe), probe);
    // A fixed `ACPMUX_PEER_PING_SECS` keeps both.
    let fixed = LinkTimings { fixed_silence: true, ..t };
    let mut fixed = SilenceBudget::new(&fixed);
    fixed.answered_in(secs(5), start);
    assert_eq!((fixed.current(), fixed.probe_wait(probe)), (secs(6), probe));
}

/// Run 43783279032: 10 s network drops grew the budget 6 -> 12 -> 20 s, and each later drop
/// took the grown budget to be noticed. A redial that failed first was a network loss.
#[tokio::test(start_paused = true)]
async fn a_network_loss_neither_grows_the_budget_nor_keeps_a_grown_one() {
    let t = six_s();
    let mut budget = SilenceBudget::new(&t);
    let start = tokio::time::Instant::now();
    let secs = Duration::from_secs;
    budget.answered_after(secs(5), start);
    assert_eq!(budget.current(), secs(10));
    budget.dropped(start, 0);
    budget.dial_struggled(0);
    budget.opened(start + secs(1));
    assert_eq!(
        budget.current(),
        secs(6),
        "a redial that failed first: back at the start, not doubled"
    );
    budget.dropped(start, 0);
    budget.dial_struggled(0);
    budget.opened(start + secs(1));
    assert_eq!(
        budget.current(),
        secs(6),
        "a connect started over while the network was down: same"
    );
    budget.dropped(start, 0);
    budget.opened(start + secs(1));
    assert_eq!(budget.current(), secs(12), "a clean reopen still reads as a slow peer");
}

/// A coordinator, 2026-11-28 21:33Z: a loaded lane answered 3 to 7 s late, and its first
/// redial failed too (the lane was slow to take an ssh login) while the coordinator's 100
/// other links heard frames. Each redial read as a network loss put the budget back at 2 s,
/// and the lane's link dropped at each next stall, each a new `initialize` and a 1.3 MB
/// list. Counted over ten 5 s stalls: the drops, which are handshakes.
#[tokio::test(start_paused = true)]
async fn a_slow_peer_whose_redial_fails_while_others_answer_keeps_its_budget() {
    let t = LinkTimings::default();
    let secs = Duration::from_secs;
    let drops = |others_heard: bool| {
        let mut budget = SilenceBudget::new(&t);
        let mut now = tokio::time::Instant::now();
        let mut frames = 0u64;
        let mut drops = 0;
        for _ in 0..10 {
            let stall = secs(5);
            if stall >= budget.current() {
                drops += 1;
                now += budget.current();
                budget.dropped(now, frames);
                if others_heard {
                    frames += 40;
                }
                budget.dial_struggled(frames);
                now += secs(9);
                budget.opened(now);
            } else {
                now += stall;
                budget.answered_after(stall, now);
            }
            now += secs(20);
            budget.settle(now);
        }
        drops
    };
    assert_eq!(drops(false), 10, "no other link heard a frame: a network loss each time");
    assert_eq!(drops(true), 1, "the network was up: a slow peer, which drops once");
}

/// A request probe that dropped a link which opened again at once found a slow peer: the
/// budget doubles and requests stop probing it until the budget is back at the start.
#[tokio::test(start_paused = true)]
async fn a_slow_peer_found_by_a_request_probe_is_not_probed_again() {
    let t = six_s();
    let mut budget = SilenceBudget::new(&t);
    let start = tokio::time::Instant::now();
    let secs = Duration::from_secs;
    assert!(budget.may_probe());
    budget.probe_dropped(0);
    budget.opened(start);
    assert_eq!(budget.current(), secs(12));
    assert!(!budget.may_probe(), "slow, not gone");
    budget.settle(start + t.stable_after);
    assert_eq!(budget.current(), secs(6));
    assert!(budget.may_probe(), "calm again: requests may check the link");
    budget.probe_dropped(0);
    budget.dial_struggled(0);
    budget.opened(start);
    assert!(
        budget.may_probe() && budget.current() == secs(6),
        "a probe drop whose redial failed was a network loss"
    );
}

#[test]
fn the_replace_setting_is_off_by_default_and_never_past_the_budget() {
    let t = LinkTimings::default();
    assert_eq!(t.replace_after, None);
    assert_eq!(t.replace_at(Duration::from_secs(6)), Duration::from_secs(6));
    let early = LinkTimings { replace_after: Some(Duration::from_secs(5)), ..t };
    assert_eq!(early.replace_at(Duration::from_secs(6)), Duration::from_secs(5));
    assert_eq!(early.replace_at(Duration::from_secs(4)), Duration::from_secs(4));
}

#[test]
fn a_set_ping_interval_keeps_the_silence_budget_fixed() {
    let t = LinkTimings { ping_every: Duration::from_secs(5), fixed_silence: true, ..six_s() };
    let mut budget = SilenceBudget::new(&t);
    let now = tokio::time::Instant::now();
    budget.answered_after(Duration::from_secs(14), now);
    budget.dropped(now, 0);
    budget.opened(now);
    assert_eq!(budget.current(), Duration::from_secs(15));
    let slow = LinkTimings { ping_every: Duration::from_secs(40), ..six_s() };
    assert_eq!(SilenceBudget::new(&slow).current(), Duration::from_secs(120), "over the cap");
}

#[test]
fn env_sets_the_connect_handshake_and_ping_deadlines() {
    let t = LinkTimings::default();
    // A dead host is found in 2 s: its chats' recovery waits on nothing longer.
    assert_eq!(t.silence_budget(), Duration::from_secs(2));
    assert_eq!(t.send, Duration::from_secs(80));
    assert!(t.connect >= Duration::from_secs(30) && t.handshake >= t.connect);
}

/// Offline needs two independent signals: the link failed twice in a row since it was last
/// ready, and the hub has had no heartbeat from the machine in `BEAT_FRESH_MS`. On 2026-11-29 a
/// lane VM was called offline every few minutes on one failed ssh dial while it still heartbeat
/// to the hub and its helpers ran.
#[test]
fn offline_needs_two_failed_dials_and_a_silent_hub() {
    let now = 10_000_000;
    let fresh = Some(now - 30_000);
    let old = Some(now - BEAT_FRESH_MS - 1);
    let mut link = Link::default();
    link.opened(now - 60_000);
    link.ready(now - 60_000);
    assert!(!offline_verdict(&link, None, now), "a ready link is never offline");

    link.down(now - 20_000, Duration::from_secs(30));
    assert!(!offline_verdict(&link, None, now), "one failed dial is no verdict");
    link.down(now - 10_000, Duration::from_secs(30));
    assert!(offline_verdict(&link, None, now), "two failed dials and no hub word");
    assert!(offline_verdict(&link, old, now), "two failed dials and a stale hub heartbeat");
    assert!(!offline_verdict(&link, fresh, now), "the hub still hears it: not offline");

    let mut idle = Link::default();
    idle.opened(now - 60_000);
    idle.ready(now - 60_000);
    idle.idle();
    assert_eq!(idle.state(), PeerState::Idle);
    assert!(!offline_verdict(&idle, None, now), "a link closed for disuse is not offline");

    let mut restart = Link::default();
    restart.opened(now - 60_000);
    restart.ready(now - 60_000);
    restart.restarting(now - 5_000);
    assert!(!offline_verdict(&restart, None, now), "a daemon restart is not offline");
}

#[test]
fn a_young_outage_keeps_a_wanted_peer_on_the_fast_cap() {
    let young = Some(Backoff::WANTED_FAST_OUTAGE - Duration::from_secs(1));
    let old = Some(Backoff::WANTED_FAST_OUTAGE);
    assert_eq!(Backoff::outage_failures(12, young), 0);
    assert_eq!(Backoff::wanted_cap(Backoff::outage_failures(12, young)), Backoff::WANTED_CAP);
    assert_eq!(Backoff::outage_failures(12, old), 12);
    assert_eq!(Backoff::outage_failures(12, None), 12);
    // A 60 s blackout: the doubling delay is bounded by the 1 s cap through all of it.
    let wait = Backoff::wanted_after(Backoff::CAP, 0.999_999, Backoff::outage_failures(9, young));
    assert!(wait <= Backoff::WANTED_CAP, "{wait:?}");
}

#[test]
fn a_150_s_network_drop_is_still_retried_on_the_fast_cap() {
    // remote-ssh-reconnect drops the network for 20, 90 and 150 s and wants the link back within
    // 5 s of its return; past the fast window the bound grows to `WANTED_SLOW_CAP` (15 s), and the
    // 150 s drop came back in 12.3 s (2026-12-14).
    let drop = Some(Duration::from_secs(150));
    assert_eq!(Backoff::outage_failures(12, drop), 0);
    let wait = Backoff::wanted_after(Backoff::CAP, 0.999_999, Backoff::outage_failures(12, drop));
    assert!(wait <= Backoff::WANTED_CAP, "{wait:?}");
    // A machine that is off for good still slows down past the window.
    assert_eq!(Backoff::outage_failures(12, Some(Backoff::WANTED_FAST_OUTAGE)), 12);
}
