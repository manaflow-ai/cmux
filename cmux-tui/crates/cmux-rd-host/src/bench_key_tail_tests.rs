use super::*;

/// 294 presses that showed at 30-45 ms and 6 lost to a stall, the shape of a 6 s freeze in a 300-key run.
fn run() -> Vec<f64> {
    (0..294).map(|i| 30.0 + f64::from(i % 16)).collect()
}

#[test]
fn a_lost_press_counts_at_the_wait_bound_so_a_stall_reaches_the_tail() {
    let mut shown = run();
    let before = pct(&mut shown.clone());
    let after = pct_with_lost(&shown, 6, KEY_WAIT_BOUND_MS);
    // Before: the stall is invisible, every percentile is a shown press.
    assert_eq!(before["n"], 294);
    assert_eq!(before["p95"], 45.0);
    assert_eq!(before["p99"], 45.0);
    // After: 2 % lost puts p99 and p99.9 at the bound; p50 and p95 barely move.
    assert_eq!(after["n"], 300);
    assert_eq!(after["lost"], 6);
    assert_eq!(after["p50"], 38.0);
    assert_eq!(after["p95"], 45.0);
    assert_eq!(after["p99"], 1000.0);
    assert_eq!(after["p99_9"], 1000.0);
    assert_eq!(after["max"], 1000.0);
    shown.sort_by(f64::total_cmp);
    assert_eq!(
        pct_with_lost(&shown, 0, KEY_WAIT_BOUND_MS)["p95"],
        before["p95"],
        "no loss, same p95"
    );
}

#[test]
fn a_run_that_lost_every_press_still_reports() {
    let got = pct_with_lost(&[], 3, KEY_WAIT_BOUND_MS);
    assert_eq!((got["n"].as_u64(), got["p50"].as_f64()), (Some(3), Some(1000.0)));
    assert!(pct_with_lost(&[], 0, KEY_WAIT_BOUND_MS).is_null());
}
