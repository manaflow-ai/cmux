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

#[test]
fn request_debug_uses_only_safe_correlation_metadata() {
    let request = CallRequest {
        id: 42,
        method: "tools/call".into(),
        name: Some("type_text".into()),
        arguments: serde_json::json!({"text": "fixture-private-input"}),
        session: "fixture-private-session".into(),
        label: "fixture-private-label".into(),
        call_id: Some("fixture-private-call".into()),
        tag: Some("fixture-private-tag".into()),
        scope: Some(TargetScope {
            app_id: "fixture-private-app".into(),
            window_id: "fixture-private-window".into(),
        }),
    };
    for diagnostic in [format!("{request:?}"), format!("{request:#?}")] {
        assert!(diagnostic.contains("CallRequest"));
        assert!(diagnostic.contains("42"));
        assert!(!diagnostic.contains("fixture-private-"));
    }
    let value = serde_json::to_value(&request).unwrap();
    assert_eq!(value["arguments"]["text"], "fixture-private-input");
    assert_eq!(serde_json::from_value::<CallRequest>(value).unwrap(), request);
}

#[test]
fn endpoint_debug_omits_authentication_material_and_local_paths() {
    let endpoint = Endpoint {
        socket: "fixture-private-socket".into(),
        secret: "fixture-private-authentication".into(),
        pid: Some(42),
        protocol: PROTOCOL,
    };
    for diagnostic in [format!("{endpoint:?}"), format!("{endpoint:#?}")] {
        assert!(diagnostic.contains("Endpoint"));
        assert!(diagnostic.contains("42"));
        assert!(!diagnostic.contains("fixture-private-"));
    }
    let value = serde_json::to_value(&endpoint).unwrap();
    assert_eq!(value["secret"], "fixture-private-authentication");
    assert_eq!(serde_json::from_value::<Endpoint>(value).unwrap(), endpoint);
}
