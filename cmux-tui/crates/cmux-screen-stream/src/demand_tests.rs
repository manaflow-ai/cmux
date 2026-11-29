use super::*;

#[test]
fn rung_covers_the_long_edge_and_never_the_display() {
    assert_eq!(rung(1179, 3456), Some(1280));
    assert_eq!(rung(960, 3456), Some(960));
    assert_eq!(rung(5000, 6000), Some(3840));
    assert_eq!(rung(3000, 3456), None);
    assert_eq!(rung(100, 0), Some(960));
}

#[test]
fn a_downsize_holds_six_seconds() {
    let mut d = ViewerDemand::new();
    assert!(!d.report(1179, 3456, false, 0.0));
    assert!(!d.report(1179, 3456, false, 5.9));
    assert!(d.report(1179, 3456, false, 6.0));
    assert_eq!(d.cap(), Some(1280));
    assert!(!d.report(1179, 3456, false, 7.0));
}

#[test]
fn a_pinch_raises_at_once_and_a_reversal_holds_longer() {
    let mut d = ViewerDemand::new();
    d.report(1000, 3456, false, 0.0);
    assert!(d.report(1000, 3456, false, 6.0));
    assert_eq!(d.cap(), Some(1280));
    // Raising within 30 s of the step down waits the downsize hold.
    assert!(!d.report(1800, 3456, false, 10.0));
    assert!(!d.report(1800, 3456, false, 13.0));
    assert!(d.report(1800, 3456, false, 16.0));
    assert_eq!(d.cap(), Some(1920));
    // After a raise, a raise waits 3 s.
    assert!(!d.report(5000, 3456, false, 20.0));
    assert!(d.report(5000, 3456, false, 23.0));
    assert_eq!(d.cap(), None);
    // A pinch raises at once.
    let mut d = ViewerDemand::new();
    d.report(1000, 3456, false, 0.0);
    d.report(1000, 3456, false, 6.0);
    assert!(d.report(3000, 3456, true, 6.5));
    assert_eq!(d.cap(), None);
}

#[test]
fn a_report_without_size_or_back_at_the_cap_drops_the_pending_change() {
    let mut d = ViewerDemand::new();
    d.report(1000, 3456, false, 0.0);
    assert!(!d.report(0, 3456, false, 3.0));
    assert!(!d.report(1000, 3456, false, 6.0));
    assert!(d.report(1000, 3456, false, 12.0));
}

#[test]
fn fit_scales_to_even_sides() {
    assert_eq!(fit(3456.0, 2234.0, Some(1280)), (1280.0, 828.0));
    assert_eq!(fit(1000.0, 500.0, Some(1280)), (1000.0, 500.0));
    assert_eq!(fit(1000.0, 500.0, None), (1000.0, 500.0));
    assert_eq!(fit(4000.0, 1.0, Some(960)), (960.0, 2.0));
}
