//! `owner.flags` against the fake: the three routes the app's Swift sent (CmuxFeatureFlags.swift,
//! CmuxFeatureFlagsAnalytics.swift), signed out with no Authorization and signed in with the
//! session, every HTTP status answered as `{status, body}`, and what is refused before a request.

use super::*;

fn flags(api: &str, credential: &str, args: Value) -> Result<Value, Failure> {
    let mut call = request(api, Auth::Owner, "owner.flags", args);
    call.credential = credential.into();
    go(&call)
}

const SNAPSHOT: &str = r#"{"env":"production","etag":"e1","evaluatedAt":"2026-12-10T00:00:00Z","ttlSeconds":300,"flags":{}}"#;

#[test]
fn each_route_posts_its_body_to_its_path_with_the_client_version_and_no_team() {
    let (origin, seen) = fake(|_| ok(SNAPSHOT));
    let api = format!("{origin}/prefix");
    let body = json!({ "distinctId": "i-1", "installId": "i-1", "appVersion": "1.2.3" });
    for route in ["evaluate", "exposures", "events"] {
        let args = json!({ "route": route, "body": body, "client_version": "1.2.3" });
        let answer = flags(&api, "session-1", args).unwrap();
        assert_eq!(answer, json!({ "status": 200, "body": SNAPSHOT }), "{route}");
    }
    let seen = seen.lock().unwrap();
    let targets: Vec<_> = seen.iter().map(Seen::target).collect();
    assert_eq!(
        targets,
        [
            "POST /prefix/v1/flags/evaluate",
            "POST /prefix/v1/flags/exposures",
            "POST /prefix/v1/flags/events",
        ]
    );
    for request in seen.iter() {
        assert_eq!(request.json(), body);
        assert_eq!(request.header("content-type").as_deref(), Some("application/json"));
        assert_eq!(request.header("x-cmux-client-version").as_deref(), Some("1.2.3"));
        assert_eq!(request.header("authorization").as_deref(), Some("Bearer session-1"));
        // The install's and the person's flags, never a team's; never the refresh token.
        assert_eq!(request.header("x-cmux-team"), None);
        assert_eq!(request.header("x-cmux-team-id"), None);
        assert_eq!(request.header("x-stack-refresh-token"), None);
        assert_eq!(request.header("x-cmux-account-token"), None);
    }
}

/// Flags are read before sign-in: an empty credential sends no Authorization at all, never an
/// empty bearer, and the body may come as the app's JSON text.
#[test]
fn signed_out_sends_no_authorization() {
    let (origin, seen) = fake(|_| ok(SNAPSHOT));
    let args = json!({ "route": "evaluate", "body_json": r#"{"installId":"i-1"}"# });
    assert_eq!(flags(&origin, "", args).unwrap(), json!({ "status": 200, "body": SNAPSHOT }));
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), "POST /v1/flags/evaluate");
    assert_eq!(seen[0].header("authorization"), None);
    assert_eq!(seen[0].header("x-cmux-client-version"), None);
    assert_eq!(seen[0].json(), json!({ "installId": "i-1" }));
}

#[test]
fn a_refusal_is_an_answer_and_an_echoed_session_comes_back_redacted() {
    for (status, text) in [(400, r#"{"error":"bad"}"#), (404, "not found"), (503, "")] {
        let (origin, _) = fake(move |_| Some((status, text.into())));
        let args = json!({ "route": "exposures", "body": {} });
        assert_eq!(flags(&origin, "", args).unwrap(), json!({ "status": status, "body": text }));
    }
    let echo = r#"{"error":"token tok-echo-1 is expired"}"#;
    let (origin, _) = fake(move |_| Some((401, echo.into())));
    let args = json!({ "route": "evaluate", "body": {} });
    let redacted = r#"{"error":"token [redacted] is expired"}"#;
    assert_eq!(
        flags(&origin, "tok-echo-1", args).unwrap(),
        json!({ "status": 401, "body": redacted })
    );
}

#[test]
fn an_install_token_another_auth_a_route_or_body_not_in_the_table_is_refused_before_any_request() {
    use base64::Engine as _;
    let (origin, seen) = fake(|_| ok("{}"));
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(serde_json::to_vec(&json!({ "inst": "i-1", "sub": "u" })).unwrap());
    let install = format!("e30.{payload}.sig");
    let good = json!({ "route": "evaluate", "body": {} });
    assert!(matches!(flags(&origin, &install, good.clone()), Err(Failure::Transport(_))));
    for auth in [Auth::Stack, Auth::Worker] {
        let call = request(&origin, auth, "owner.flags", good.clone());
        assert!(go(&call).is_err(), "{auth:?}");
    }
    for args in [
        json!({}),
        json!({ "body": {} }),
        json!({ "route": "evaluate" }),
        json!({ "route": "ops", "body": {} }),
        json!({ "route": "../v1/ops", "body": {} }),
        json!({ "route": "Evaluate", "body": {} }),
        json!({ "route": "evaluate", "body": [1] }),
        json!({ "route": "evaluate", "body": "{}" }),
        json!({ "route": "evaluate", "body_json": "{not json" }),
        json!({ "route": "evaluate", "body_json": "[1]" }),
        json!({ "route": "evaluate", "body": {}, "body_json": "{}" }),
        json!({ "route": "evaluate", "body": { "x": "a".repeat(70_000) } }),
        json!({ "route": "evaluate", "body": {}, "client_version": "" }),
        json!({ "route": "evaluate", "body": {}, "client_version": "1\r\nx-evil: 1" }),
        json!({ "route": "evaluate", "body": {}, "client_version": "v".repeat(65) }),
    ] {
        assert!(matches!(flags(&origin, "", args.clone()), Err(Failure::Transport(_))), "{args}");
    }
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn no_answer_by_the_deadline_is_timed_out() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    // Accepts and never answers.
    std::thread::spawn(move || {
        let held: Vec<_> = listener.incoming().take(4).collect();
        std::thread::sleep(Duration::from_secs(5));
        drop(held);
    });
    let args = json!({ "route": "evaluate", "body": {}, "timeout_ms": 1_000 });
    let failure = flags(&origin, "", args).unwrap_err();
    assert!(matches!(failure, Failure::TimedOut(_)), "{failure:?}");
}
