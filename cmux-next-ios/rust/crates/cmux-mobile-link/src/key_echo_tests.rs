use super::*;
use std::time::Duration;

#[test]
fn spikes_keep_the_slowest_in_order_and_count_all() {
    let t0 = Instant::now();
    let mut w = Window::default();
    for (i, ms) in [20, 160, 900, 151, 150, 400, 300, 200, 700, 1000].into_iter().enumerate() {
        w.echo(ms, Some(ms / 2), t0 + Duration::from_secs(i as u64));
    }
    assert_eq!(w.spike_count, 8, "150 is not a spike, 151 is");
    assert_eq!(w.spikes.iter().map(|s| s.echo_ms).collect::<Vec<_>>(), vec![1000, 900, 700, 400, 300, 200]);
    assert_eq!(w.spikes[0].ack_ms, Some(500));
    assert_eq!(w.echo.len(), 10);
}

#[test]
fn a_long_burst_stays_bounded() {
    let mut w = Window::default();
    for i in 0..10_000u32 {
        w.ack(10 + i % 7);
    }
    assert!(w.ack.len() <= MAX_SAMPLES);
    let s = Summary::of(&w.ack).unwrap();
    assert!((10..=16).contains(&s.p50) && s.max <= 16);
}

#[test]
fn summary_is_nearest_rank() {
    assert_eq!(Summary::of(&[]), None);
    let s = Summary::of(&(1..=100).collect::<Vec<_>>()).unwrap();
    assert_eq!((s.n, s.p50, s.p95, s.p99, s.max), (100, 50, 95, 99, 100));
}
