use super::*;

#[test]
fn capacity_failures_are_consecutive_and_end_once() {
    let mut retries = Retries::default();
    assert!(!retries.observe(1, MAX_CAPACITY_RETRIES));
    assert!(!retries.observe(1, MAX_CAPACITY_RETRIES));
    assert!(!retries.observe(2, MAX_CAPACITY_RETRIES), "a model response starts a new sequence");
    assert!(!retries.observe(2, MAX_CAPACITY_RETRIES));
    assert!(retries.observe(2, MAX_CAPACITY_RETRIES));
    assert!(!retries.observe(2, MAX_CAPACITY_RETRIES));
}

#[test]
fn a_signed_out_route_ends_at_its_first_retry() {
    let mut retries = Retries::default();
    assert!(retries.observe(1, 1));
    assert!(!retries.observe(1, 1), "its later reconnects end nothing more");
}

#[test]
fn a_signed_out_route_fails_in_codex_words_and_pauses_as_such() {
    // A Codex GUI turn, 2026-12-02: "Reconnecting... 1" with this for 47 minutes.
    let codex = "unexpected status 503 Service Unavailable: refresh selected account: token refresh previously failed (401): refresh_token_invalidated: Your session has ended. Please log in again.: reauth required; recorded at 2026-10-08T05:10:27Z";
    assert!(crate::turn_errors::is_route_account_signed_out(codex));
    let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {
        "routeAccountSignedOut": {"error": codex, "attempts": 1}}}});
    let e = Hub::capacity_retry_error(&answer).unwrap();
    assert!(e.message.starts_with(codex), "{}", e.message);
    assert!(crate::turn_errors::is_route_account_signed_out(&e.message));
    assert_eq!(crate::turn_errors::resume_cause(&e.message, &e.message), Some("transport"));
    assert_eq!(
        crate::hub::pause_state::cause(&e.message),
        crate::hub::pause_state::ROUTE_ACCOUNT_SIGNED_OUT
    );
    assert_eq!(e.data.as_ref().unwrap()["detail"], "route_account_signed_out");
}
