use super::{AFTER_TURN_WAIT, after_turn_poll_step, after_turn_wait};
use serde_json::json;
use std::time::Duration;

/// Item C: the mover's `--timeout` bounds the daemon's wait for the turn, never past 15 min.
#[test]
fn the_movers_timeout_bounds_the_wait_for_the_turn() {
    assert_eq!(after_turn_wait(&json!({})), AFTER_TURN_WAIT);
    assert_eq!(after_turn_wait(&json!({"afterTurnTimeoutMs": 30_000})), Duration::from_secs(30));
    assert_eq!(after_turn_wait(&json!({"afterTurnTimeoutMs": u64::MAX})), AFTER_TURN_WAIT);
}

#[test]
fn after_turn_poll_ramps_from_10ms_to_250ms() {
    assert_eq!(after_turn_poll_step(0), Duration::from_millis(10));
    assert_eq!(after_turn_poll_step(1), Duration::from_millis(25));
    assert_eq!(after_turn_poll_step(2), Duration::from_millis(50));
    assert_eq!(after_turn_poll_step(3), Duration::from_millis(100));
    assert_eq!(after_turn_poll_step(4), Duration::from_millis(250));
    assert_eq!(after_turn_poll_step(99), Duration::from_millis(250));
}
