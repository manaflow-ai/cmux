use super::*;

#[test]
fn a_fresh_file_is_the_count() {
    let now = 1_000_000;
    assert_eq!(fresh(&encode(2, now - 1_000), now), Some(2));
    assert_eq!(fresh(&encode(0, now), now), Some(0));
    assert_eq!(fresh(br#"{"localTurns":3,"at":999000}"#, now), Some(3));
}

#[test]
fn a_stale_future_or_broken_file_is_no_answer() {
    let now = 1_000_000;
    assert_eq!(fresh(&encode(1, now - FRESH.as_millis() as u64 - 1), now), None);
    assert_eq!(fresh(&encode(1, now + 6_000), now), None);
    assert_eq!(fresh(b"{\"localTurns\":", now), None);
    assert_eq!(fresh(b"", now), None);
}

#[test]
fn the_file_is_one_line() {
    assert_eq!(encode(4, 7), b"{\"localTurns\":4,\"at\":7}\n".to_vec());
}
