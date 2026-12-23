use super::*;

#[test]
fn starved_time_sums_over_the_window_and_old_seconds_fall_out() {
    let t0 = Instant::now();
    let meter = Starved::new(t0);
    meter.record(t0 + Duration::from_secs(1), Duration::from_millis(900));
    meter.record(t0 + Duration::from_secs(2), Duration::from_millis(800));
    meter.record(t0 + Duration::from_secs(2), Duration::from_millis(10)); // slack
    let now = t0 + Duration::from_secs(3);
    assert_eq!(meter.within(now, Duration::from_secs(5)), Duration::from_millis(1700));
    assert_eq!(
        meter.within(now, Duration::from_secs(1)),
        Duration::from_secs(1),
        "never past the window"
    );
    assert_eq!(meter.within(t0 + Duration::from_secs(60), Duration::from_secs(5)), Duration::ZERO);
    // A second KEPT later reuses the slot and does not read the old one's time.
    let later = t0 + Duration::from_secs(1 + KEPT as u64);
    meter.record(later, Duration::from_millis(100));
    // A window covers its last second whole; `within` never reads more than the window, so a 0 s
    // window reads 0: one second reads the reused slot's 100 ms and nothing of the old slot.
    assert_eq!(meter.within(later, Duration::from_secs(1)), Duration::from_millis(100));
}

/// The canary wakes the process 10 times a second; with no link loop reading the meter that was
/// all an idle daemon did (cmux20-bench, 2026-11-28, acpmux-daemon idle: 11.37 wakeups/s against
/// a 1.0/s budget, 0.88/s before the canary). It sleeps while no link loop watches, and wakes
/// again when one does.
#[test]
fn the_canary_sleeps_while_no_link_loop_watches() {
    // test-hook-allow: holds no hook; this test's own meter, 'static only because the canary borrows it
    static METER: OnceLock<Starved> = OnceLock::new();
    // test-hook-allow: holds no hook; this test's own canary gate, 'static only because the canary borrows it
    static GATE: Gate = Gate::new();
    let meter = METER.get_or_init(Starved::default);
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let watch = GATE.watch();
        let canary = tokio::spawn(canary(meter, &GATE));
        tokio::time::sleep(TICK * 3).await;
        assert!(GATE.ticks() >= 1, "it runs while watched");
        drop(watch);
        // The tick under way ends; then it waits.
        tokio::time::sleep(TICK * 2).await;
        let resting = GATE.ticks();
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_eq!(
            GATE.ticks(),
            resting,
            "it woke {} times in 1 s with no watcher",
            GATE.ticks() - resting
        );
        let _again = GATE.watch();
        tokio::time::sleep(TICK * 3).await;
        assert!(GATE.ticks() > resting, "a new watcher wakes it");
        canary.abort();
    });
}

/// A runtime whose one thread is blocked 1.5 s: the canary's next wake records it.
#[test]
fn a_blocked_runtime_reads_as_starved() {
    // test-hook-allow: holds no hook; this test's own meter, 'static only because the canary borrows it
    static METER: OnceLock<Starved> = OnceLock::new();
    // test-hook-allow: holds no hook; this test's own canary gate, 'static only because the canary borrows it
    static GATE: Gate = Gate::new();
    let meter = METER.get_or_init(Starved::default);
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let _watch = GATE.watch();
        let canary = tokio::spawn(canary(meter, &GATE));
        tokio::time::sleep(Duration::from_millis(20)).await;
        std::thread::sleep(Duration::from_millis(1500));
        tokio::time::sleep(Duration::from_millis(250)).await;
        canary.abort();
    });
    let starved = meter.within(Instant::now(), Duration::from_secs(5));
    assert!(starved >= Duration::from_millis(1200), "starved {starved:?}");
}

/// The 2 s floor (cmux#54786) on a starved host: 3 s silent, 2.5 s of it starved, is a slow
/// reader, not a dead peer; 3 s silent on a host that ran is past the budget.
#[test]
fn a_starved_link_at_the_two_second_floor_is_not_dropped() {
    let floor = Duration::from_secs(2);
    let silent = Duration::from_secs(3);
    assert!(!past_budget(silent, Duration::ZERO, Duration::from_millis(2500), floor));
    assert!(!past_budget(silent, Duration::from_millis(1500), Duration::from_millis(1000), floor));
    assert!(past_budget(silent, Duration::ZERO, Duration::ZERO, floor));
    assert!(past_budget(silent, Duration::from_millis(500), Duration::from_millis(900), floor));
}

/// A healthy peer link keeps the 100 ms canary completely parked (0 ticks), arms it immediately
/// on a late tick, holds it through `CALM_HOLD` to avoid flapping, and parks it again once calm.
#[test]
fn demand_watch_keeps_canary_parked_while_healthy_and_arms_on_stress() {
    // test-hook-allow: holds no hook; this test's own meter, 'static only because the canary borrows it
    static METER: OnceLock<Starved> = OnceLock::new();
    // test-hook-allow: holds no hook; this test's own canary gate, 'static only because the canary borrows it
    static GATE: Gate = Gate::new();
    let meter = METER.get_or_init(Starved::default);
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let canary_task = tokio::spawn(canary(meter, &GATE));
        let mut demand = DemandWatch::with_gate(&GATE);
        let t0 = tokio::time::Instant::now();

        // Healthy ticks: canary stays completely parked (0 wakeups in 400 ms vs ~4 at 10 Hz).
        for step in 0..8 {
            demand.on_ping_tick(
                t0 + Duration::from_millis(50 * step),
                Duration::from_millis(5),
                false,
                false,
            );
            demand.on_settled(t0 + Duration::from_millis(50 * step + 2), true);
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(!demand.is_armed(), "healthy link must not arm the 10 Hz canary");
        assert_eq!(GATE.ticks(), 0, "canary must wake 0 times while all links are healthy");

        // A single late tick (> SLACK) arms the canary immediately.
        let stress_at = tokio::time::Instant::now();
        demand.on_ping_tick(stress_at, SLACK + Duration::from_millis(10), false, false);
        assert!(demand.is_armed(), "late tick must arm the canary");
        tokio::time::sleep(TICK * 3).await;
        assert!(GATE.ticks() >= 1, "canary must wake once armed on stress");

        // Calm ticks within CALM_HOLD keep it armed (hysteresis prevents flapping).
        demand.on_ping_tick(
            stress_at + CALM_HOLD - Duration::from_secs(1),
            Duration::ZERO,
            false,
            false,
        );
        demand.on_settled(stress_at + CALM_HOLD - Duration::from_secs(1), true);
        assert!(demand.is_armed(), "canary stays armed during CALM_HOLD");

        // Once CALM_HOLD passes with settled pongs, the canary parks back to 0 wakeups.
        demand.on_settled(stress_at + CALM_HOLD, true);
        assert!(!demand.is_armed(), "canary disarms once calm past CALM_HOLD");
        tokio::time::sleep(TICK * 2).await;
        let resting = GATE.ticks();
        tokio::time::sleep(Duration::from_millis(400)).await;
        assert_eq!(
            GATE.ticks(),
            resting,
            "canary woke {} times after parking back to calm",
            GATE.ticks() - resting
        );
        canary_task.abort();
    });
}

/// Unanswered pings (micro-starvation or lost pongs) and active probes arm the canary even when
/// the ping tick itself fired with zero lateness.
#[test]
fn demand_watch_arms_on_unanswered_ping_and_active_probe() {
    // test-hook-allow: holds no hook; this test's own canary gate
    static GATE: Gate = Gate::new();
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let mut demand = DemandWatch::with_gate(&GATE);
        let t0 = tokio::time::Instant::now();

        demand.on_ping_tick(t0, Duration::ZERO, true, false);
        assert!(demand.is_armed(), "unanswered ping must arm the canary");
        demand.on_ping_tick(t0 + CALM_HOLD, Duration::ZERO, false, true);
        assert!(demand.is_armed(), "active probe/replacement must extend the hold");
        demand.on_ping_tick(t0 + CALM_HOLD * 2, Duration::ZERO, false, false);
        assert!(!demand.is_armed(), "calm tick past extended CALM_HOLD disarms");
    });
}

/// Default peer timings (`ping_every = 500 ms`, `quiet_ping_every = 2 s`) already check
/// `SleepWatch` well within `SleepWatch::EVERY` (5 s), so no redundant 5 s interval is created.
/// Longer ping intervals keep the fallback interval.
#[test]
fn needs_wake_check_skips_redundant_timer_at_default_timings_and_keeps_it_for_long_pings() {
    let defaults = crate::peer_link::LinkTimings::default();
    assert!(
        !needs_wake_check(defaults.ping_every, defaults.quiet_ping_every),
        "default 500 ms / 2 s quiet ping already covers SleepWatch::EVERY (5 s)"
    );
    assert!(!needs_wake_check(Duration::from_millis(500), None));
    assert!(!needs_wake_check(crate::peer_link::SleepWatch::EVERY, None));
    assert!(needs_wake_check(Duration::from_secs(6), None));
    assert!(
        needs_wake_check(Duration::from_secs(2), Some(Duration::from_secs(4))),
        "quiet + ping = 6 s > SleepWatch::EVERY (5 s) keeps fallback wake_check"
    );
}
