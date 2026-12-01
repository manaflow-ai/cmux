#[test]
fn a_return_is_counted_and_harmless_on_any_allocator() {
    let before = super::returns_on_this_thread();
    let kept = vec![7u8; 1 << 20];
    drop(vec![0u8; 8 << 20]);
    super::return_freed();
    assert_eq!(super::returns_on_this_thread(), before + 1);
    assert!(kept.iter().all(|b| *b == 7));
}
