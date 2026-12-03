use super::*;

#[test]
fn sweep_quarantines_on_a_window_over_threshold_only() {
    use net::AbuseCounts as C;
    let c = |smtp, rate| C { smtp_packets: smtp, rate_packets: rate, ..C::default() };
    // Off: no threshold, no quarantine however much was dropped.
    assert_eq!(sweep_reason(0, 0, c(1000, 1000), c(0, 0)), None);
    // The window's delta counts, not the running total.
    assert_eq!(sweep_reason(5, 0, c(104, 0), c(100, 0)), None);
    assert!(sweep_reason(5, 0, c(105, 0), c(100, 0)).unwrap().contains("5 tcp/25"));
    assert!(sweep_reason(0, 50, c(0, 80), c(0, 20)).unwrap().contains("60 new connections"));
    // A reset counter (chain rebuilt) counts from zero, not as a huge wrap.
    assert_eq!(sweep_reason(5, 0, c(3, 0), c(100, 0)), None);
    assert!(sweep_reason(5, 0, c(7, 0), c(100, 0)).is_some());
}
