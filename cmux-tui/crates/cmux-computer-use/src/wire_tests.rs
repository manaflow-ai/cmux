use super::*;

#[test]
fn hex_round_trip_and_secret_compare() {
    let s = [1u8, 0xab, 0xff];
    assert_eq!(unhex(&hex(&s)).unwrap(), s);
    assert!(unhex("abc").is_none() && unhex("zz").is_none());
    assert!(same_secret(&s, &s) && !same_secret(&s, &[1, 0xab]));
}

#[test]
fn call_scope_is_optional_on_the_wire() {
    let request = CallRequest {
        id: 1,
        method: "tools/call".into(),
        name: Some("status".into()),
        arguments: serde_json::json!({}),
        session: "s".into(),
        label: "Agent".into(),
        call_id: None,
        tag: None,
        scope: None,
    };
    let value = serde_json::to_value(request).unwrap();
    assert!(value.get("scope").is_none());
}
