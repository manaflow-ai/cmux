use super::retry_after_ms;

#[test]
fn the_wait_doubles_up_to_thirty_seconds() {
    let waits: Vec<u64> = (0..8).map(retry_after_ms).collect();
    assert_eq!(waits, [0, 1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]);
    assert_eq!(retry_after_ms(u32::MAX), 30_000);
}
