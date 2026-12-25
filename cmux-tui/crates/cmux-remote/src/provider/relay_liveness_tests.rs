use super::*;

const HEARTBEAT: Duration = Duration::from_secs(15);

fn start() -> (Instant, SystemTime) {
    (Instant::now(), SystemTime::UNIX_EPOCH + Duration::from_secs(1_800_000_000))
}

#[test]
fn a_quiet_live_registration_pings_on_its_heartbeat() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    for s in 1..15 {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Idle, "{s}");
    }
    let (m, w) = at(15);
    assert_eq!(live.check(m, w), Check::Ping);
    live.on_inbound();
    let (m, w) = at(16);
    assert_eq!(live.check(m, w), Check::Idle);
}

#[test]
fn an_unanswered_ping_is_a_dead_registration() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    let (m, w) = at(15);
    assert_eq!(live.check(m, w), Check::Ping);
    let (m, w) = at(17);
    assert_eq!(live.check(m, w), Check::Idle);
    let (m, w) = at(18);
    assert_eq!(live.check(m, w), Check::Dead);
}

/// A short pause (30 s, inside the relay's 45 s): the monotonic clock
/// stands still while the wall clock moves. The next check pings at once,
/// and a dead registration is found within PONG_TIMEOUT, long before the
/// next heartbeat.
#[test]
fn a_short_pause_pings_at_once_and_finds_a_dead_registration_in_seconds() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let (m, w) = (mono + Duration::from_secs(5), wall + Duration::from_secs(5));
    assert_eq!(live.check(m, w), Check::Idle);
    // Paused 30 s: monotonic +1 s (the next check), wall +31 s.
    let resumed = (m + CHECK_INTERVAL, w + Duration::from_secs(31));
    assert_eq!(live.check(resumed.0, resumed.1), Check::Ping);
    let later = |s: u64| (resumed.0 + Duration::from_secs(s), resumed.1 + Duration::from_secs(s));
    let (m, w) = later(2);
    assert_eq!(live.check(m, w), Check::Idle);
    let (m, w) = later(3);
    assert_eq!(live.check(m, w), Check::Dead);
}

/// A pause past the relay's 45 s: the registration is dead at once, with
/// no ping and no pong timeout.
#[test]
fn a_resume_past_the_relays_retirement_is_a_dead_registration_at_once() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let (m, w) = (mono + CHECK_INTERVAL, wall + CHECK_INTERVAL + Duration::from_secs(600));
    assert_eq!(live.check(m, w), Check::Resumed);
}

/// A pause past the relay's 45 s on a VM provider that keeps every guest
/// clock running through it: the monotonic clock moves as far as the wall
/// clock, so the wall clock never steps past it. The loop still did not
/// look for ten minutes, so the registration is dead at once, with no
/// ping into the dead socket and no 3 s pong timeout.
#[test]
fn a_resume_whose_clocks_all_kept_running_is_a_dead_registration_at_once() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let (m, w) = (mono + CHECK_INTERVAL, wall + CHECK_INTERVAL);
    assert_eq!(live.check(m, w), Check::Idle);
    let paused = Duration::from_secs(600);
    assert_eq!(live.check(m + paused, w + paused), Check::Resumed);
}

/// A stall inside the relay's 45 s with both clocks moving together is no
/// resume: the registration may have survived, so it is pinged as before.
#[test]
fn a_monotonic_gap_inside_the_relays_retirement_pings_instead() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let gap = RELAY_RETIRES_SILENT - CHECK_INTERVAL;
    assert_eq!(live.check(mono + gap, wall + gap), Check::Ping);
}

/// A credential source failed three times before a pause (its backoff
/// is up to 8 s); the resume registers at once and starts the backoff over.
#[test]
fn a_young_registration_probes_every_check_and_finds_a_silent_death_in_seconds() {
    let (mono, wall) = start();
    let mut live = Liveness::new(Duration::from_secs(10), mono, wall);
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    // Answered probes every second while young.
    for s in 1..=3 {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Ping, "{s}");
        live.on_inbound();
    }
    // The socket dies silently: the probe at 4 s goes unanswered.
    let (m, w) = at(4);
    assert_eq!(live.check(m, w), Check::Ping);
    let (m, w) = at(5);
    assert_eq!(live.check(m, w), Check::Idle);
    let (m, w) = at(6);
    assert_eq!(live.check(m, w), Check::Idle);
    let (m, w) = at(7);
    assert_eq!(live.check(m, w), Check::Dead, "found 3 s after the death, not 13 s");
}

/// A just-restored machine stalls the daemon for seconds (its memory faults
/// back in) with a young probe out. The answer arrived during the stall,
/// unread: the next check is a stall, not a death, and the answer read
/// after it keeps the registration (11-26 09:47:45 died 4 s after it
/// registered and cost the first dial 4 to 17 s).
#[test]
fn a_stall_with_a_ping_out_is_no_dead_registration() {
    let (mono, wall) = start();
    let mut live = Liveness::new(Duration::from_secs(10), mono, wall);
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    let (m, w) = at(1);
    assert_eq!(live.check(m, w), Check::Ping);
    // The loop does not run from 1 s to 5 s.
    let (m, w) = at(5);
    assert_eq!(live.check(m, w), Check::Stalled(Duration::from_secs(4)));
    live.on_inbound();
    let (m, w) = at(6);
    assert_eq!(live.check(m, w), Check::Ping);
}

/// A stall does not hide a real death: the ping waits one more
/// PONG_TIMEOUT of awake time, then the registration is dead.
#[test]
fn a_stalled_ping_still_unanswered_is_a_dead_registration() {
    let (mono, wall) = start();
    let mut live = Liveness::new(Duration::from_secs(10), mono, wall);
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    let (m, w) = at(1);
    assert_eq!(live.check(m, w), Check::Ping);
    let (m, w) = at(5);
    assert_eq!(live.check(m, w), Check::Stalled(Duration::from_secs(4)));
    for s in 6..8 {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Idle, "{s}");
    }
    let (m, w) = at(8);
    assert_eq!(live.check(m, w), Check::Dead);
}

#[test]
fn a_registration_past_young_falls_back_to_its_heartbeat() {
    let (mono, wall) = start();
    let mut live = Liveness::new(Duration::from_secs(10), mono, wall);
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    let young = YOUNG.as_secs();
    for s in 1..young {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Ping, "{s}");
        live.on_inbound();
    }
    // The last young probe was at young - 1; the next is a heartbeat later.
    for s in young..young - 1 + 10 {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Idle, "{s}");
    }
    let (m, w) = at(young - 1 + 10);
    assert_eq!(live.check(m, w), Check::Ping);
}

#[test]
fn a_resume_registers_with_no_backoff_and_starts_the_backoffs_over() {
    let mut retry = Retry::new();
    for _ in 0..3 {
        retry.wait(Ended::Credential, 1.0);
    }
    assert_eq!(retry.wait(Ended::Credential, 1.0), Duration::from_secs(8));
    assert_eq!(retry.wait(Ended::Resumed, 1.0), Duration::ZERO);
    assert_eq!(retry.wait(Ended::Credential, 1.0), FIRST_CREDENTIAL_BACKOFF);
    assert_eq!(retry.wait(Ended::Relay, 1.0), FIRST_BACKOFF);
}

#[test]
fn the_clock_watch_sees_a_pause_and_not_a_steady_clock() {
    let (mono, wall) = start();
    let mut clocks = ClockWatch::new(mono, wall);
    let steady = clocks.look(mono + CHECK_INTERVAL, wall + CHECK_INTERVAL);
    assert_eq!(steady, Look { wall_ahead: Duration::ZERO, mono_step: CHECK_INTERVAL });
    assert!(!steady.outlived_relay());
    let (m, w) = (mono + CHECK_INTERVAL * 2, wall + CHECK_INTERVAL * 2 + RELAY_RETIRES_SILENT);
    let at_retirement = clocks.look(m, w);
    assert_eq!(at_retirement.wall_ahead, RELAY_RETIRES_SILENT);
    assert!(!at_retirement.outlived_relay(), "the relay retires past 45 s, not at it");
    let (m, w) = (m + CHECK_INTERVAL, w + CHECK_INTERVAL + Duration::from_secs(46));
    let past = clocks.look(m, w);
    assert_eq!(past.wall_ahead, Duration::from_secs(46));
    assert!(past.outlived_relay());
    let back = clocks.look(m + CHECK_INTERVAL, w - Duration::from_secs(600));
    assert_eq!(back.wall_ahead, Duration::ZERO, "a clock set back is no resume");
    assert!(!back.outlived_relay());
    // Every guest clock kept running through a 46 s pause: no wall step,
    // but a monotonic gap past the relay's retirement.
    let gap = Duration::from_secs(46);
    let (m, w) = (m + CHECK_INTERVAL + gap, w - Duration::from_secs(600) + gap);
    let running = clocks.look(m, w);
    assert_eq!(running, Look { wall_ahead: Duration::ZERO, mono_step: gap });
    assert!(running.outlived_relay());
}

/// A ping sent just before a pause is overdue after it: the resume wins,
/// so the registration goes again with no backoff.
#[test]
fn a_ping_outstanding_across_a_pause_ends_as_a_resume() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let (m, w) = (mono + HEARTBEAT, wall + HEARTBEAT);
    assert_eq!(live.check(m, w), Check::Ping);
    let paused = Duration::from_secs(600);
    assert_eq!(live.check(m + paused, w + paused), Check::Resumed);
}

#[test]
fn a_wall_clock_set_backwards_or_a_small_step_is_no_resume() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    let m = mono + CHECK_INTERVAL;
    assert_eq!(live.check(m, wall - Duration::from_secs(60)), Check::Idle);
    let m2 = m + CHECK_INTERVAL;
    assert_eq!(
        live.check(m2, wall - Duration::from_secs(60) + CHECK_INTERVAL + CLOCK_JUMP),
        Check::Idle
    );
}

#[test]
fn backoff_is_jittered_from_100ms_doubles_to_5s_and_resets() {
    let mut backoff = Backoff::new();
    assert_eq!(backoff.next(0.5), Duration::from_millis(50));
    assert_eq!(backoff.next(1.0), Duration::from_millis(200));
    assert_eq!(backoff.next(0.0), Duration::ZERO);
    for _ in 0..10 {
        backoff.next(0.5);
    }
    assert_eq!(backoff.next(1.0), MAX_BACKOFF);
    backoff.reset();
    assert_eq!(backoff.next(1.0), FIRST_BACKOFF);
    let unit = random_unit();
    assert!((0.0..1.0).contains(&unit) || unit == 1.0);
}

#[test]
fn credential_backoff_doubles_from_1s_to_a_60s_cap() {
    let mut backoff = Backoff::credential();
    assert_eq!(backoff.next(1.0), FIRST_CREDENTIAL_BACKOFF);
    assert_eq!(backoff.next(1.0), Duration::from_secs(2));
    for _ in 0..20 {
        backoff.next(0.5);
    }
    assert_eq!(backoff.next(1.0), MAX_CREDENTIAL_BACKOFF);
    backoff.reset();
    assert_eq!(backoff.next(1.0), FIRST_CREDENTIAL_BACKOFF);
}

#[test]
fn a_busy_relay_is_waited_out_by_its_retry_after_with_jitter_on_top() {
    let told = Some(Duration::from_secs(5));
    for unit in [0.0, 0.25, 0.5, 0.999] {
        let mut retry = Retry::new();
        let wait = retry.wait(Ended::Busy { retry_after: told }, unit);
        assert!(wait >= Duration::from_secs(5), "never under Retry-After: {wait:?} at {unit}");
        assert!(wait <= Duration::from_millis(7_500), "jitter is half again at most: {wait:?}");
    }
    // A Retry-After past the cap is waited out for the cap.
    let mut retry = Retry::new();
    let wait = retry.wait(Ended::Busy { retry_after: Some(Duration::from_secs(3600)) }, 0.0);
    assert_eq!(wait, MAX_BUSY_BACKOFF);
}

#[test]
fn a_busy_relay_with_no_retry_after_backs_off_doubling_to_a_minute_never_near_zero() {
    let mut retry = Retry::new();
    let mut waits = Vec::new();
    for _ in 0..10 {
        waits.push(retry.wait(Ended::Busy { retry_after: None }, 0.0));
    }
    // Even the luckiest draw waits half the ceiling: 0.5 s, 1, 2, 4 ... capped at 30 s.
    assert_eq!(waits[0], FIRST_BUSY_BACKOFF / 2);
    assert_eq!(waits[1], FIRST_BUSY_BACKOFF);
    assert!(waits.windows(2).all(|w| w[1] >= w[0]), "{waits:?}");
    assert_eq!(*waits.last().unwrap(), MAX_BUSY_BACKOFF / 2);
    let mut top = Retry::new();
    for _ in 0..10 {
        assert!(top.wait(Ended::Busy { retry_after: None }, 0.999) <= MAX_BUSY_BACKOFF);
    }
    // A ready registration starts over.
    retry.ready();
    assert_eq!(retry.wait(Ended::Busy { retry_after: None }, 0.0), FIRST_BUSY_BACKOFF / 2);
}

/// The before and after number: asks to a relay that stays full for 60 s, at a middle draw.
#[test]
fn a_full_relay_is_asked_a_handful_of_times_a_minute_not_dozens() {
    fn asks(mut wait: impl FnMut() -> Duration) -> u32 {
        let (mut at, mut n) = (Duration::ZERO, 0);
        while at < Duration::from_secs(60) {
            n += 1;
            at += wait() + Duration::from_millis(5);
        }
        n
    }
    let mut before = Retry::new();
    let before = asks(|| before.wait(Ended::Relay, 0.5));
    let mut after = Retry::new();
    let after = asks(|| after.wait(Ended::Busy { retry_after: Some(Duration::from_secs(1)) }, 0.5));
    eprintln!("relay-503 asks in 60 s at a middle draw: before {before}, after {after}");
    assert!(after < before, "before {before}, after {after}");
    assert!(after <= 50, "{after}");
}

/// Told its VM pauses: no heartbeat while the VM waits to be frozen (a Pong after the freeze
/// resumes it), and one ping at once when it runs again.
#[test]
fn a_held_registration_sends_nothing_until_its_vm_runs_again() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    live.hold(mono, wall, Duration::from_secs(120));
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    for s in 1..60 {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Idle, "{s}");
    }
    // Frozen 30 s (inside the relay's 45 s): the next check pings at once.
    let (m, w) = at(60);
    assert_eq!(live.check(m + CHECK_INTERVAL, w + Duration::from_secs(31)), Check::Ping);
}

/// A hold that no pause followed (the platform refused it) ends at its bound.
#[test]
fn a_hold_with_no_pause_ends_at_its_bound() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);
    live.hold(mono, wall, Duration::from_secs(120));
    let at = |s: u64| (mono + Duration::from_secs(s), wall + Duration::from_secs(s));
    for s in 1..120 {
        let (m, w) = at(s);
        assert_eq!(live.check(m, w), Check::Idle, "{s}");
    }
    let (m, w) = at(120);
    assert_eq!(live.check(m, w), Check::Ping);
}

/// Steady-state idle registrations sleep directly to the next heartbeat instead of waking at 1 Hz,
/// while young, in-flight ping, and held phases retain their exact `CHECK_INTERVAL` (1 s) cadence
/// anchored on the last check (never drifting on unrelated loop events).
#[test]
fn next_check_at_skips_idle_1hz_ticks_in_steady_state() {
    let (mono, wall) = start();
    let heartbeat = Duration::from_secs(10);
    let mut live = Liveness::new(heartbeat, mono, wall);

    // Young phase (< 20 s): keeps 1 s probing cadence.
    assert_eq!(live.next_check_at(), mono + CHECK_INTERVAL);

    // Advance past YOUNG (last_ping at 19 s, Pong arrives immediately).
    let t19 = mono + Duration::from_secs(19);
    let w19 = wall + Duration::from_secs(19);
    assert_eq!(live.check(t19, w19), Check::Ping);
    // While awaiting Pong, deadline stays fixed at `t19 + CHECK_INTERVAL` regardless of unrelated
    // loop wakeups (e.g. busy circuits completing every 200 ms).
    assert_eq!(live.next_check_at(), t19 + CHECK_INTERVAL);
    assert_eq!(live.next_check_at(), t19 + CHECK_INTERVAL);
    live.on_inbound();

    // Right at YOUNG boundary (20 s): next check jumps straight to last_ping + heartbeat (29 s).
    let t20 = mono + YOUNG;
    let w20 = wall + YOUNG;
    assert_eq!(live.check(t20, w20), Check::Idle);
    assert_eq!(live.next_check_at(), t19 + heartbeat);

    // Count steady-state wakeups over 5 minutes (300 s) with 10 s heartbeat: 30 pings instead of 300.
    let mut now = t20;
    let mut now_w = w20;
    let end = t20 + Duration::from_secs(300);
    let mut wakeups = 0_usize;
    let mut pings = 0_usize;
    while live.next_check_at() < end {
        let next = live.next_check_at();
        assert!(next > now, "next_check_at must strictly advance");
        now_w += next.duration_since(now);
        now = next;
        wakeups += 1;
        if live.check(now, now_w) == Check::Ping {
            pings += 1;
            live.on_inbound();
        }
    }
    assert_eq!(wakeups, 30);
    assert_eq!(pings, 30);

    // Held for a VM pause: returns to 1 s cadence until the hold clears.
    live.hold(now, now_w, Duration::from_secs(60));
    assert_eq!(live.next_check_at(), now + CHECK_INTERVAL);
}

/// Entering `hold()` several seconds into a steady-state idle sleep must not mistake the prior
/// idle time for a post-pause resume and prematurely cancel the hold on the first held check.
#[test]
fn a_hold_after_idle_sleep_is_not_cancelled_by_prior_idle_time() {
    let (mono, wall) = start();
    let mut live = Liveness::with_young(HEARTBEAT, Duration::ZERO, mono, wall);

    // 5 s of normal steady-state idle elapsed since the last check (no 1 Hz checks happened).
    let t5 = mono + Duration::from_secs(5);
    let w5 = wall + Duration::from_secs(5);
    live.hold(t5, w5, Duration::from_secs(120));

    // First held check 1 s later must stay Idle (not cancel the hold and ping).
    let t6 = t5 + CHECK_INTERVAL;
    let w6 = w5 + CHECK_INTERVAL;
    assert_eq!(live.check(t6, w6), Check::Idle);
    assert!(live.is_held(), "prior idle sleep must not cancel an active pause hold");

    // A genuine 30 s freeze after entering the hold still wakes immediately with a Ping.
    let t7 = t6 + CHECK_INTERVAL;
    let w_resumed = w6 + CHECK_INTERVAL + Duration::from_secs(30);
    assert_eq!(live.check(t7, w_resumed), Check::Ping);
    assert!(!live.is_held());
}

/// A relay lease whose heartbeat exceeds `RELAY_RETIRES_SILENT` caps each sleep below 45 s so a
/// healthy host never triggers `Look::outlived_relay` or spins.
#[test]
fn next_check_at_caps_long_heartbeats_below_relay_retirement() {
    let (mono, wall) = start();
    let long_hb = Duration::from_secs(120);
    let mut live = Liveness::with_young(long_hb, Duration::ZERO, mono, wall);
    let mut now = mono;
    let mut now_w = wall;
    let mut ticks = 0_usize;
    loop {
        let next = live.next_check_at();
        let step = next.duration_since(now);
        assert!(step > Duration::ZERO && step < RELAY_RETIRES_SILENT, "step={step:?}");
        now_w += step;
        now = next;
        ticks += 1;
        match live.check(now, now_w) {
            Check::Idle => assert!(ticks < 4, "must reach ping in 3 steps, got {ticks}"),
            Check::Ping => {
                assert_eq!(now.duration_since(mono), long_hb);
                break;
            }
            other => {
                assert_eq!(other, Check::Ping, "unexpected check outcome for healthy long lease");
                break;
            }
        }
    }
}
