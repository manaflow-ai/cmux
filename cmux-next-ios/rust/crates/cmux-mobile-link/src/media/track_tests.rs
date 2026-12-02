#[test]
fn drops_spread_near_the_requested_share() {
    let dropped = (0..100_000u64).filter(|n| super::drop_this(*n, 50)).count();
    assert!((4_000..6_000).contains(&dropped), "{dropped}");
    assert_eq!((0..1000u64).filter(|n| super::drop_this(*n, 0)).count(), 0);
}
