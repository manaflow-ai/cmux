use super::*;

#[test]
fn an_id_prefix_resolves_only_when_unique() {
    let records = json!([
        {"id": "ws_1a2b0000000000000000000000000000"},
        {"id": "ws_1a2c0000000000000000000000000000"},
        {"id": "ws_9f000000000000000000000000000000"},
    ]);
    assert_eq!(
        unique_prefix("workspace", "ws_9", &records).ok().as_deref(),
        Some("ws_9f000000000000000000000000000000")
    );
    let ambiguous = unique_prefix("workspace", "ws_1a", &records).unwrap_err();
    assert_eq!(ambiguous["code"], "selector.ambiguous");
    assert_eq!(ambiguous["details"]["candidates"].as_array().map(Vec::len), Some(2));
    let missing = unique_prefix("workspace", "ws_77", &records).unwrap_err();
    assert_eq!(missing["code"], "selector.not_found");
}

#[test]
fn a_partial_id_has_fewer_than_32_hex_digits() {
    assert!(is_partial_id("ws_1a", "ws"));
    assert!(!is_partial_id("ws_0123456789abcdef0123456789abcdef", "ws"));
    assert!(!is_partial_id("ws_", "ws"));
    assert!(!is_partial_id("ws_XY", "ws"));
}

/// An agent that read only "the cmux app is not connected" took over the
/// person's window with Computer Use (2026-12-04): the refusal names the
/// host it reached and the background routes, and forbids that fallback.
#[test]
fn engine_unavailable_names_the_host_and_the_background_route() {
    let error = json!({
        "code": "closed",
        "message": "engine_unavailable: cef: the cmux app is not connected to the browser host",
    });
    let hinted = with_route_hint(error, std::path::Path::new("/tmp/x/browser-host.sock"));
    let message = hinted["message"].as_str().unwrap();
    assert!(
        message.starts_with("engine_unavailable: cef: the cmux app is not connected"),
        "{message}"
    );
    assert!(message.contains("/tmp/x/browser-host.sock"), "{message}");
    assert!(message.contains("cmux browser <tab_id> snapshot"), "{message}");
    assert!(message.contains("Never switch the person's window"), "{message}");
    assert_eq!(hinted["code"], "closed");
    let other = json!({"code": "invalid", "message": "session: expected a name"});
    assert_eq!(with_route_hint(other.clone(), std::path::Path::new("/x")), other);
}
