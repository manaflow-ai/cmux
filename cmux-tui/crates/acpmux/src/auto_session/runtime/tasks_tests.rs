use super::*;

#[test]
fn a_harness_name_is_what_the_store_takes() {
    assert_eq!(harness_name("claude"), "claude");
    assert_eq!(harness_name("Claude Code"), "claudecode");
    assert_eq!(harness_name("-odd"), "agent");
    assert_eq!(harness_name(""), "agent");
    assert_eq!(harness_name(&"x".repeat(40)).len(), 32);
}

#[test]
fn a_request_error_carries_the_refusals_own_reason() {
    use cmux_auto_session::cloud::NotSent;
    let reason = |error: &RpcError| {
        error
            .data
            .as_ref()
            .and_then(|d| d.get("reason"))
            .and_then(|r| r.as_str())
            .map(str::to_owned)
    };
    let signed_out =
        cloud_error(&AutoCloudError::not_sent(NotSent::SignedOut, "cmux is not signed in"));
    assert_eq!(reason(&signed_out).as_deref(), Some("auto.signed_out"));
    assert!(signed_out.message.contains("cmux is not signed in"), "{}", signed_out.message);
    let silent = cloud_error(&AutoCloudError::transport("connection reset"));
    assert_eq!(reason(&silent).as_deref(), Some("auto.unreachable"));
}
