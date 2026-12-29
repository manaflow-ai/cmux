use super::*;
use serde_json::json;

#[test]
fn stuck_classifies_harness_failures_and_clears_only_after_success() {
    for (error, kind, reason) in [
        ("API Error: 503 authentication_failed", "", StuckReason::HarnessUnavailable),
        ("HTTP 500 Internal Server Error", "", StuckReason::HarnessUnavailable),
        ("Selected model is at capacity", "", StuckReason::Capacity),
        ("HTTP 403 Forbidden", "", StuckReason::Auth),
        ("OAuth token expired", "", StuckReason::Auth),
        ("could not launch", "spawn.failed", StuckReason::SpawnFailed),
    ] {
        let mut failures = HarnessFailures::default();
        let failed = json!({"status":"failed", "errorText":error, "errorKind":kind});
        for seq in 1..=3 {
            observe_failures(&mut failures, &failed, seq, seq * 100);
            assert_eq!(failures.stuck().is_some(), seq == 3, "{error}");
        }
        assert_eq!(failures.stuck().map(|s| (s.0, s.1)), Some((reason, 300)));
        observe_failures(&mut failures, &failed, 3, 999); // duplicate log replay
        observe_failures(&mut failures, &json!({"status":"cancelled"}), 4, 400);
        assert_eq!(failures.stuck().unwrap().1, 300);
        observe_failures(
            &mut failures,
            &json!({"status":"completed", "stopReason":"end_turn"}),
            5,
            500,
        );
        assert!(failures.stuck().is_none());
    }
}

#[test]
fn stuck_ignores_unrelated_errors_and_redacts_credentials() {
    for error in [
        "simulated internal error",
        "retry after 2503s",
        "tool use was rejected",
        "HTTP 403 permission denied",
        "403 permission_error: this key cannot use the model",
    ] {
        assert_eq!(classify(&json!({}), error), None);
    }
    let mut failures = HarnessFailures::default();
    let failed = json!({"status":"failed", "errorText":"HTTP 503 https://alice:password@example.com Bearer secret-token"});
    for seq in 1..=3 {
        observe_failures(&mut failures, &failed, seq, seq);
    }
    let error = failures.stuck().unwrap().2;
    assert!(!error.contains("password"), "{error}");
    assert!(!error.contains("secret-token"), "{error}");
    for (error, secret) in [
        (r#"HTTP 503 password="correct horse, battery staple" retry"#, "horse"),
        (r#"HTTP 503 {"api_key": "a b\"c, d"} retry"#, "c, d"),
        ("HTTP 503 secret='one two, three'", "two"),
        (r#"HTTP 401 Authorization: Bearer "abc123""#, "abc123"),
        (r#"HTTP 401 Authorization: Basic 'dXNlcjpwYXNz word'"#, "word"),
        (r#"HTTP 503 token="cut off before the quote"#, "before"),
    ] {
        let redacted = redact(error);
        assert!(!redacted.contains(secret), "{redacted}");
        assert!(redacted.starts_with("HTTP "), "{redacted}");
    }
}

/// A chat's agent never ran when each of its turns ended with the agent gone before it answered;
/// any other result, a turn without a result, or turns from before the count say it may have.
#[test]
fn agent_never_ran_counts_only_turns_whose_agent_was_gone() {
    let exited = json!({"status":"failed", "errorKind":"agent.exited",
        "errorText":"mkdir /tmp/launcher: operation not permitted"});
    let spawn =
        json!({"status":"failed", "errorKind":"spawn.failed", "errorText":"could not launch"});
    let mut failures = HarnessFailures::default();
    assert!(!failures.agent_never_ran(0), "no turn counted");
    for seq in 1..=4 {
        observe_failures(&mut failures, if seq % 2 == 0 { &spawn } else { &exited }, seq, seq);
    }
    observe_failures(&mut failures, &exited, 4, 9); // duplicate log replay
    assert!(failures.agent_never_ran(4));
    assert!(!failures.agent_never_ran(5), "a fifth turn has no result yet, or predates the count");
    let round_trip: HarnessFailures =
        serde_json::from_value(serde_json::to_value(&failures).unwrap()).unwrap();
    assert!(round_trip.agent_never_ran(4), "kept in the chat's metadata");
    assert!(
        serde_json::from_value::<HarnessFailures>(json!({"throughSeq": 4}))
            .is_ok_and(|f| !f.agent_never_ran(4)),
        "a chat saved before the count reads as may-have-run"
    );
    // Stuck, then one completed turn: the stuck streak clears, the count remembers it ran.
    observe_failures(&mut failures, &json!({"status":"completed", "stopReason":"end_turn"}), 5, 5);
    assert!(failures.stuck().is_none());
    observe_failures(&mut failures, &exited, 6, 6);
    assert!(!failures.agent_never_ran(6), "one turn ran");
    let mut exits = HarnessFailures::default();
    observe_failures(&mut exits, &exited, 1, 1);
    assert!(exits.agent_never_ran(1));
    assert!(!exits.ran_after(1).agent_never_ran(1), "unstuck by work: its agent ran");
    let mut cancelled = HarnessFailures::default();
    observe_failures(&mut cancelled, &json!({"status":"cancelled"}), 1, 1);
    assert!(!cancelled.agent_never_ran(1), "a cancelled turn may have called its model");
}

/// A turn that failed before its prompt reached an agent (`fail_unstarted_turn`'s
/// `agentStarted: false`) counts as one whose agent never ran, typed or not: a remote start's
/// refusal ("remote chain refused", "cannot start for a remote connection") and a host that did
/// not answer carry no `errorKind`. It is not reported as a spawn failure for that.
#[test]
fn an_unstarted_turn_counts_as_its_agent_never_running() {
    let refusals = [
        json!({"status":"failed", "agentStarted": false,
            "errorText":"remote chain refused: /home/x is not a folder this user owns"}),
        json!({"status":"failed", "agentStarted": false, "errorText":
            "this harness's program \"/usr/local/bin/claude\" cannot start for a remote connection"}),
        json!({"status":"failed", "agentStarted": false,
            "errorText":"the agent host did not answer as its agent started"}),
    ];
    let mut failures = HarnessFailures::default();
    for (seq, refusal) in refusals.iter().enumerate() {
        observe_failures(&mut failures, refusal, seq as u64 + 1, seq as u64 + 1);
        let text = refusal["errorText"].as_str().unwrap_or_default();
        assert_ne!(classify(refusal, text), Some(StuckReason::SpawnFailed), "{refusal}");
    }
    assert!(failures.agent_never_ran(3));
    let mut untyped = HarnessFailures::default();
    observe_failures(
        &mut untyped,
        &json!({"status":"failed", "errorText":"remote chain refused: x"}),
        1,
        1,
    );
    assert!(!untyped.agent_never_ran(1), "a failure that does not say its agent never started");
}

#[test]
fn gateway_unreachable_429_is_harness_unavailable_not_capacity() {
    let unreachable = "API Error: Request rejected (429) · inference gateway unreachable from this machine; retrying (dial tcp 127.0.0.1:4026: connect: connection refused)";
    let turn = json!({"status": "failed", "errorText": unreachable});
    assert_eq!(classify(&turn, unreachable), Some(StuckReason::HarnessUnavailable));

    let own_limit =
        "API Error: Request rejected (429) · This request would exceed your account's rate limit";
    let limit_turn = json!({"status": "failed", "errorText": own_limit});
    assert_eq!(classify(&limit_turn, own_limit), Some(StuckReason::Capacity));

    let pool_limit =
        "API Error: Request rejected (429) · no non-exhausted claude accounts available";
    let pool_turn = json!({"status": "failed", "errorText": pool_limit});
    assert_eq!(classify(&pool_turn, pool_limit), Some(StuckReason::Capacity));
}
