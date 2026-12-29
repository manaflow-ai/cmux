use super::{usage_limit_reached, usage_limit_reached_compact};
use serde_json::json;

#[test]
fn only_a_used_up_window_is_a_limit_reached_compact() {
    let some = json!({"windows": [{"id": "session", "usedPercent": 99.9, "resetsAt": 2_000}]});
    let full = json!({"windows": [{"id": "session", "usedPercent": 100.0}]});
    let resets = json!({"windows": [{"id": "session", "usedPercent": 100.0, "resetsAt": 2_000}]});
    let some_c = crate::store::CompactJson::from(some);
    let full_c = crate::store::CompactJson::from(full);
    let resets_c = crate::store::CompactJson::from_value(&resets);
    assert!(!usage_limit_reached_compact(None, 1_000));
    assert!(!usage_limit_reached_compact(Some(&some_c), 1_000));
    assert!(usage_limit_reached_compact(Some(&full_c), 1_000));
    assert!(usage_limit_reached_compact(Some(&resets_c), 1_999));
    assert!(!usage_limit_reached_compact(Some(&resets_c), 2_000));
    assert!(usage_limit_reached(Some(&resets), 1_999));
}

#[test]
fn usage_limit_reached_compact_matches_value_on_malformed_and_edge_cases() {
    let cases = [
        // Wrong-typed resetsAt: string or float -> Value::as_i64() is None -> limit reached!
        (json!({"windows": [{"usedPercent": 100.0, "resetsAt": "soon"}]}), 3_000, true),
        (json!({"windows": [{"usedPercent": 100.0, "resetsAt": 2000.0}]}), 3_000, true),
        // Wrong-typed usedPercent -> ignored
        (json!({"windows": [{"usedPercent": "100", "resetsAt": 5_000}]}), 1_000, false),
        // Non-object / malformed entries before a valid reached window must not abort scanning
        (
            json!({"windows": [null, 42, "bad", [1, 2], {"usedPercent": 100, "resetsAt": 2_000}]}),
            1_500,
            true,
        ),
        (json!({"windows": [null, {"usedPercent": 100, "resetsAt": 1_000}, "tail"]}), 1_500, false),
        // Non-array windows or non-object root
        (json!({"windows": "not-an-array"}), 1_000, false),
        (json!({"windows": {"usedPercent": 100}}), 1_000, false),
        (json!([1, 2, 3]), 1_000, false),
        (json!("string-root"), 1_000, false),
    ];
    for (val, now, expected) in cases {
        let compact = crate::store::CompactJson::from_value(&val);
        assert_eq!(usage_limit_reached(Some(&val), now), expected, "value parity for {val}");
        assert_eq!(
            usage_limit_reached_compact(Some(&compact), now),
            expected,
            "compact parity for {val}"
        );
    }
}

#[test]
fn usage_limit_reached_compact_handles_duplicate_keys_and_escaped_keys_and_u64_max_reset() {
    // Duplicate `windows` key and duplicate `resetsAt`/`usedPercent` keys use last-wins parity.
    let dup_windows = crate::store::CompactJson::from_raw_for_test(
        r#"{"windows":[{"usedPercent":100,"resetsAt":5000}],"windows":[{"usedPercent":10,"resetsAt":5000}]}"#,
    );
    assert!(!usage_limit_reached_compact(Some(&dup_windows), 1_000));

    let dup_fields = crate::store::CompactJson::from_raw_for_test(
        r#"{"windows":[{"usedPercent":100,"usedPercent":50,"resetsAt":5000},{"usedPercent":100,"resetsAt":5000,"resetsAt":500}]}"#,
    );
    assert!(!usage_limit_reached_compact(Some(&dup_fields), 1_000));

    // Escaped key names and `u64::MAX` `resetsAt` (as_i64() == None -> treated as reached).
    let escaped = crate::store::CompactJson::from_raw_for_test(
        r#"{"\u0077indows":[{"\u0075sedPercent":100,"resetsAt":18446744073709551615}]}"#,
    );
    let escaped_val: serde_json::Value = serde_json::from_str(escaped.as_str()).unwrap();
    assert!(usage_limit_reached(Some(&escaped_val), 1_000));
    assert!(usage_limit_reached_compact(Some(&escaped), 1_000));
}
