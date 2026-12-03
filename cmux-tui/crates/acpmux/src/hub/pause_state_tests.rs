use super::*;
use serde_json::json;

const POOL: &str = "API Error: 503 no non-exhausted claude accounts available; next account frees up in 47m (retry after 2766s).";

#[test]
fn a_waiting_retry_is_a_pause_with_its_reason_and_time() {
    // 2026-11-24T22:41:00Z
    let row = json!({"retry": {"attempt": 1, "of": 4, "reason": "capacity", "nextAt": 1_795_560_060_000_u64,
        "promptId": "p", "turnId": "t"}, "lastTurn": {"status": "failed", "errorText": POOL}});
    let state = of_row(&row).unwrap();
    assert_eq!(
        state,
        PauseState::Paused { reason: "capacity".into(), resumes_at: Some(1_795_560_060_000) }
    );
    assert_eq!(short_line(&state), "paused: capacity, resumes 22:41Z");
}

#[test]
fn a_rate_limit_hold_and_a_retry_being_decided_are_pauses() {
    let held = json!({"rateLimitedUntil": 1_795_560_060_000_u64});
    assert_eq!(short_line(&of_row(&held).unwrap()), "paused: rate limit, resumes 22:41Z");
    let deciding =
        json!({"retryDeciding": true, "lastTurn": {"status": "failed", "errorText": POOL}});
    assert_eq!(short_line(&of_row(&deciding).unwrap()), "paused: capacity, resumes soon");
}

#[test]
fn a_failed_turn_with_nothing_to_continue_it_is_stranded_with_its_cause() {
    for (error, want) in [
        (POOL, "capacity"),
        ("API Error: Repeated 529 Overloaded errors", "capacity"),
        ("No space left on device (os error 28)", "disk"),
        ("agent process closed", "agent_exited"),
        ("API Error: 400 invalid_request_error: bad", "refused"),
        ("simulated internal error", "error"),
    ] {
        let row = json!({"status": "idle", "lastTurn": {"status": "failed", "errorText": error}});
        match of_row(&row) {
            Some(PauseState::Stranded { cause, .. }) => assert_eq!(cause, want, "{error}"),
            other => panic!("{error}: {other:?}"),
        }
    }
    assert!(
        is_outage("capacity") && is_outage("disk") && !is_outage("refused") && !is_outage("auth")
    );
}

#[test]
fn a_running_queued_or_finished_chat_is_neither() {
    let failed = json!({"status": "failed", "errorText": POOL});
    assert_eq!(of_row(&json!({"status": "running", "lastTurn": failed})), None);
    assert_eq!(of_row(&json!({"queued": 1, "lastTurn": failed})), None);
    assert_eq!(of_row(&json!({"turn": {"turnId": "t2"}, "lastTurn": failed})), None);
    assert_eq!(of_row(&json!({"lastTurn": {"status": "completed"}})), None);
    assert_eq!(of_row(&json!({})), None);
}

#[test]
fn an_antigravity_quota_row_names_the_pool_out_and_the_one_with_room() {
    // 2026-12-02 07:46:18Z, word for word.
    let claude = "Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 4h25m5s.";
    let ended = 1_796_197_578_199_u64;
    let row = json!({"status": "idle", "lastTurn": {"status": "failed", "errorText": claude, "endedAt": ended}});
    let state = of_row(&row).unwrap();
    assert_eq!(
        row_line(&row, &state),
        "stranded: rate limit; Claude pool out until 12:11Z; Gemini has room"
    );
    let gemini = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 11m24s.";
    let row = json!({"status": "idle", "lastTurn": {"status": "failed", "errorText": gemini, "endedAt": 1_796_197_107_857_u64}});
    assert_eq!(
        row_line(&row, &of_row(&row).unwrap()),
        "stranded: rate limit; Gemini pool out until 07:49Z"
    );
    let other = json!({"status": "idle", "lastTurn": {"status": "failed", "errorText": POOL}});
    assert_eq!(row_line(&other, &of_row(&other).unwrap()), "stranded: capacity");
}

/// scw-1 2026-12-01 00:05Z, word for word: a route's 503 for an account whose refresh failed weeks ago.
const ROUTE_SIGNED_OUT: &str = "unexpected status 503 Service Unavailable: refresh selected account: token refresh previously failed (401): refresh_token_expired: Your session has expired. Please log in again.: reauth required; recorded at 2026-11-14T23:16:37Z, url: http://100.89.225.106:31415/v1/responses";

#[test]
fn a_route_whose_account_is_signed_out_never_reads_as_capacity() {
    // Leo, 2026-11-30: "you are \"waiting for capacity\" FOR FUCKING NOTHING".
    let waiting = json!({"retry": {"attempt": 3, "of": 4, "reason": "transport", "nextAt": 1_795_560_060_000_u64,
        "promptId": "p", "turnId": "t"}, "lastTurn": {"status": "failed", "errorText": ROUTE_SIGNED_OUT}});
    assert_eq!(
        short_line(&of_row(&waiting).unwrap()),
        "paused: route account signed out, resumes 22:41Z"
    );
    let deciding = json!({"retryDeciding": true, "lastTurn": {"status": "failed", "errorText": ROUTE_SIGNED_OUT}});
    assert_eq!(
        short_line(&of_row(&deciding).unwrap()),
        "paused: route account signed out, resumes soon"
    );
    let stranded =
        json!({"status": "idle", "lastTurn": {"status": "failed", "errorText": ROUTE_SIGNED_OUT}});
    assert_eq!(short_line(&of_row(&stranded).unwrap()), "stranded: route account signed out");
    assert!(is_outage(ROUTE_ACCOUNT_SIGNED_OUT));
    // A real pool-capacity 503 keeps its reason.
    let pool = json!({"retryDeciding": true, "lastTurn": {"status": "failed", "errorText": POOL}});
    assert_eq!(short_line(&of_row(&pool).unwrap()), "paused: capacity, resumes soon");
}
