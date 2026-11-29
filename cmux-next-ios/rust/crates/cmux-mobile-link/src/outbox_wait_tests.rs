use super::*;

#[test]
fn buckets_cover_every_value_and_stay_within_an_eighth() {
    let mut last = 0;
    for us in (0..5_000u64).chain([1 << 20, (1 << 20) + 1, 999_999, 600_000_000, u64::MAX / 2, u64::MAX]) {
        let index = bucket(us);
        assert!(index >= last || us > 5_000, "monotonic at {us}");
        last = index;
        let top = upper(index);
        if index < BUCKETS - 1 {
            assert!(top >= us, "{us} in bucket {index} topped at {top}");
            assert!(top - us <= us / 8 + 1, "{us} -> {top} is over an eighth high");
        }
    }
}

#[test]
fn percentiles_are_nearest_rank_and_capped_at_the_max() {
    let mut wait = OutboxWait::default();
    assert_eq!(wait.summary(), None);
    for us in 1..=100u64 {
        wait.record(us * 100); // 100 µs .. 10 ms
    }
    let s = wait.summary().unwrap();
    assert_eq!(s.n, 100);
    assert!((5_000..=5_000 + 5_000 / 8).contains(&s.p50), "{s:?}");
    assert!((9_900..=10_000).contains(&s.p99), "{s:?}");
    assert_eq!(s.max, 10_000);
    let one = {
        let mut w = OutboxWait::default();
        w.record(1_234);
        w.summary().unwrap()
    };
    assert_eq!((one.p50, one.p99, one.max), (1_234, 1_234, 1_234));
}

#[test]
fn take_empties_and_merge_adds() {
    let mut a = OutboxWait::default();
    a.record(10);
    let mut b = OutboxWait::default();
    b.record(2_000_000);
    a.merge(&b);
    assert_eq!((a.n(), a.summary().unwrap().max), (2, 2_000_000));
    let taken = a.take();
    assert_eq!((taken.n(), a.n()), (2, 0));
    let mut huge = OutboxWait::default();
    huge.record(u64::MAX);
    assert_eq!(huge.summary().unwrap().max, MAX_US);
}
