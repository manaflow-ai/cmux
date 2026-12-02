use super::*;
use serde_json::json;

#[test]
fn keys_sort_by_bytes_and_escapes_match_swift() {
    let v = json!({"b": 1, "a": {"z": [true, null, "x\u{1}\u{8}\u{c}\n\r\t\"\\é"], "Z": -2}, "é": 3});
    assert_eq!(
        canonical(&v).unwrap(),
        "{\"a\":{\"Z\":-2,\"z\":[true,null,\"x\\u0001\\b\\f\\n\\r\\t\\\"\\\\é\"]},\"b\":1,\"é\":3}"
    );
    assert_eq!(canonical(&json!({"f": 1.5})), Err(NotCanonical));
}
