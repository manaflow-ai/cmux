use super::{usage_limit_reached, usage_limit_reached_compact};
use serde_json::json;

#[test]
fn only_a_used_up_window_is_a_limit_reached_compact() {
    let some = json!({"windows": [{"id": "session", "usedPercent": 99.9, "resetsAt": 2_000}]});
    let full = json!({"windows": [{"id": "session", "usedPercent": 100.0}]});
    let resets = json!({"windows": [{"id": "session", "usedPercent": 100.0, "resetsAt": 2_000}]});
    let some_c = crate::store::CompactJson::from(some);
    let full_c = crate::store::CompactJson::from(full);
    let resets_c = crate::store::CompactJson::from(resets);
    assert!(!usage_limit_reached_compact(None, 1_000));
    assert!(!usage_limit_reached_compact(Some(&some_c), 1_000));
    assert!(usage_limit_reached_compact(Some(&full_c), 1_000));
    assert!(usage_limit_reached_compact(Some(&resets_c), 1_999));
    assert!(!usage_limit_reached_compact(Some(&resets_c), 2_000));
    assert!(usage_limit_reached(Some(&resets), 1_999));
}
