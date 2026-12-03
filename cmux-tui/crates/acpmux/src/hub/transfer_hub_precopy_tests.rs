use super::*;
use std::time::Duration;

fn prepared(sizes: &[u64]) -> Value {
    let files: Vec<Value> =
        sizes.iter().map(|size| json!({"path": "events/000001.ndjson", "size": size})).collect();
    json!({"prepareId": "pre-1", "files": files})
}

#[test]
fn a_small_stage_waits_seconds_not_the_move_cap() {
    // The echo chat's prefix: a few KB. Its stage that never answers must not hold a move.
    assert_eq!(stage_wait(&prepared(&[4096])), STAGE_BASE_WAIT);
    assert!(stage_wait(&prepared(&[4096])) < Duration::from_secs(5));
    assert_eq!(stage_wait(&json!({})), STAGE_BASE_WAIT);
}

#[test]
fn a_big_stage_waits_for_its_bytes_up_to_the_cap() {
    let mib = 1u64 << 20;
    assert_eq!(
        stage_wait(&prepared(&[10 * mib, 5 * mib])),
        STAGE_BASE_WAIT + Duration::from_secs(15)
    );
    assert_eq!(stage_wait(&prepared(&[u64::MAX, u64::MAX])), STAGE_WAIT);
}
