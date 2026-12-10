use super::*;

#[test]
fn a_fast_tick_reports_nothing() {
    let mut steps = MaintenanceSteps::default();
    steps.record("ledgers", Duration::from_millis(3));
    steps.record("incremental_vacuum", Duration::from_millis(40));
    assert_eq!(steps.slow_report(SLOW_MAINTENANCE_TICK), None);
}

#[test]
fn a_slow_tick_names_its_slowest_step() {
    let mut steps = MaintenanceSteps::default();
    steps.record("ledgers", Duration::from_millis(5));
    steps.record("checkpoint", Duration::from_millis(900));
    steps.record("seal", Duration::from_millis(11_000));
    steps.record("incremental_vacuum", Duration::from_millis(400));
    assert_eq!(
        steps.slow_report(SLOW_MAINTENANCE_TICK).as_deref(),
        Some("slow journal maintenance: 12305 ms (4 steps; slowest seal 11000 ms)")
    );
}

/// A session that stays over a limit is deferred on every tick for the same reason (each 30 s:
/// 2,880 lines a day). The reason is logged when it starts and when it changes.
#[test]
fn a_deferral_is_logged_when_its_reason_is_new_and_not_on_each_tick() {
    let control = JournalMaintenanceControl::default();
    let over = "checkpoint contains more than 4096 terminals";
    assert!(control.note_deferred(over), "the first deferred tick is logged");
    for _ in 0..100 {
        assert!(!control.note_deferred(over), "the same reason on a later tick is not logged");
    }
    assert!(control.note_deferred("database is locked"), "another reason is logged");
    assert!(control.note_deferred(over), "the first reason is logged when it comes back");
    control.note_not_deferred();
    assert!(control.note_deferred(over), "a deferral after a tick that ran is logged");
    assert_eq!(control.deferrals_logged(), 4, "four lines for 104 deferred ticks");
}
