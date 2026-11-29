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
    // This test's own meter and gate, leaked for the canary's `'static` borrows: no static,
    // so no other test reaches them.
    let meter: &'static Starved = Box::leak(Box::default());
    let gate: &'static Gate = Box::leak(Box::new(Gate::new()));
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let watch = gate.watch();
        let canary = tokio::spawn(canary(meter, gate));
        tokio::time::sleep(TICK * 3).await;
        assert!(gate.ticks() >= 1, "it runs while watched");
        drop(watch);
        // The tick under way ends; then it waits.
        tokio::time::sleep(TICK * 2).await;
        let resting = gate.ticks();
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_eq!(
            gate.ticks(),
            resting,
            "it woke {} times in 1 s with no watcher",
            gate.ticks() - resting
        );
        let _again = gate.watch();
        tokio::time::sleep(TICK * 3).await;
        assert!(gate.ticks() > resting, "a new watcher wakes it");
        canary.abort();
    });
}

/// A runtime whose one thread is blocked 1.5 s: the canary's next wake records it.
#[test]
fn a_blocked_runtime_reads_as_starved() {
    // This test's own meter and gate, leaked for the canary's `'static` borrows: no static,
    // so no other test reaches them.
    let meter: &'static Starved = Box::leak(Box::default());
    let gate: &'static Gate = Box::leak(Box::new(Gate::new()));
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let _watch = gate.watch();
        let canary = tokio::spawn(canary(meter, gate));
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
