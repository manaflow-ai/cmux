use super::*;

#[test]
fn a_wait_on_the_clock_runs_from_its_last_progress() {
    let clock = LinkProgressClock::new();
    assert_eq!(clock.last_progress_ms(), None);
    assert_eq!(clock.stall_left_ms(1_000, 30_000, 1_000), Some(30_000));
    clock.progressed(25_000);
    assert_eq!(clock.last_progress_ms(), Some(25_000));
    // Past the old fixed 30 s, still moving.
    assert_eq!(clock.stall_left_ms(1_000, 30_000, 31_000), Some(24_000));
    assert_eq!(clock.stall_left_ms(1_000, 30_000, 55_000), None);
}

#[test]
fn held_keys_go_after_the_hold_with_no_progress_since() {
    // Typed 12 s ago, offline for 12 s, no progress: past the 10 s hold.
    assert_eq!(
        held_keys_expiry(vec![12_000], false, Some(12_000), None, 10_000, 60_000),
        Some(HeldKeysExpiryReason::Offline)
    );
    // The link moved 5 s ago: held.
    assert_eq!(held_keys_expiry(vec![12_000], false, Some(12_000), Some(5_000), 10_000, 60_000), None);
    assert_eq!(
        held_keys_expiry(vec![61_000], false, None, Some(0), 10_000, 60_000),
        Some(HeldKeysExpiryReason::Ceiling)
    );
    assert_eq!(held_keys_expiry(vec![], true, None, None, 10_000, 60_000), None);
}
