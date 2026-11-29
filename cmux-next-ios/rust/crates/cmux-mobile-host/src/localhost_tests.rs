use super::*;

#[test]
fn a_port_is_a_number_or_its_text_and_never_zero_or_out_of_range() {
    assert_eq!(port(&serde_json::json!({"port": 3000})).unwrap(), 3000);
    assert_eq!(port(&serde_json::json!({"port": "5173"})).unwrap(), 5173);
    for bad in [
        serde_json::json!({}),
        serde_json::json!({"port": 0}),
        serde_json::json!({"port": 70000}),
        serde_json::json!({"port": "x"}),
        serde_json::json!({"port": -1}),
        serde_json::json!({"host": "10.0.0.2", "port": "80:80"}),
    ] {
        assert_eq!(port(&bad).unwrap_err().code, "bad_request", "{bad}");
    }
}
