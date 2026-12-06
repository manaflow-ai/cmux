//! `owner.account` against the fake: each of the four routes' method, path, headers and body as the
//! app's Swift sent them (ported from CloudAccountAPITests), every HTTP status answered as
//! `{status, body}` for the app's own refusal reading, and what is refused before any request.

use super::*;

/// Cloud's mount on the API origin (`CloudAccountAPI.mount`).
const MOUNT: &str = "/v1/cloud/v2";

fn account(api: &str, args: Value) -> Result<Value, Failure> {
    go(&request(api, Auth::Owner, "owner.account", args))
}

#[test]
fn each_route_goes_to_its_path_under_the_mount_with_the_session_the_account_token_and_the_team() {
    let (origin, seen) = fake(|_| ok(r#"{"state":"off"}"#));
    let api = format!("{origin}{MOUNT}");
    let checkout = json!({ "kind": "inference", "pack": "p10", "success_url": "https://cmux.com/billing",
        "cancel_url": "https://cmux.com/billing" });
    for (method, path, body) in [
        ("GET", "v1/model-route/inference", None),
        ("PUT", "v1/model-route/retention", Some(json!({ "consent": true }))),
        ("GET", "v1/account/usage", None),
        ("POST", "v1/model-route/credits/checkout", Some(checkout.clone())),
    ] {
        let mut args = json!({ "method": method, "path": path });
        if let Some(body) = body {
            args["body"] = body;
        }
        let answer = account(&api, args).unwrap();
        assert_eq!(answer, json!({ "status": 200, "body": r#"{"state":"off"}"# }), "{path}");
    }
    let seen = seen.lock().unwrap();
    let targets: Vec<_> = seen.iter().map(Seen::target).collect();
    assert_eq!(
        targets,
        [
            "GET /v1/cloud/v2/v1/model-route/inference",
            "PUT /v1/cloud/v2/v1/model-route/retention",
            "GET /v1/cloud/v2/v1/account/usage",
            "POST /v1/cloud/v2/v1/model-route/credits/checkout",
        ]
    );
    for request in seen.iter() {
        assert_eq!(request.header("authorization").as_deref(), Some("Bearer access"));
        assert_eq!(request.header("x-cmux-account-token").as_deref(), Some("access"));
        assert_eq!(request.header("x-cmux-team").as_deref(), Some("team-1"));
        assert_eq!(request.header("accept").as_deref(), Some("application/json"));
        // Owner auth: never the Stack refresh token or classic's headers.
        assert_eq!(request.header("x-stack-refresh-token"), None);
        assert_eq!(request.header("x-cmux-team-id"), None);
    }
    // A read sends no body; a write its JSON object as the app built it.
    assert!(seen[0].body.is_empty() && seen[2].body.is_empty());
    assert_eq!(seen[0].header("content-type"), None);
    assert_eq!(seen[1].json(), json!({ "consent": true }));
    assert_eq!(seen[1].header("content-type").as_deref(), Some("application/json"));
    assert_eq!(seen[3].json(), checkout);
}

#[test]
fn a_body_may_come_as_the_apps_json_text_and_no_team_sends_no_team_header() {
    let (origin, seen) = fake(|_| ok("{}"));
    let mut call = request(
        &origin,
        Auth::Owner,
        "owner.account",
        json!({ "method": "PUT", "path": "/v1/model-route/retention", "body_json": r#"{"team_enabled":false}"# }),
    );
    call.team = None;
    go(&call).unwrap();
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].target(), "PUT /v1/model-route/retention");
    assert_eq!(seen[0].json(), json!({ "team_enabled": false }));
    assert_eq!(seen[0].header("x-cmux-team"), None);
    assert_eq!(seen[0].header("x-cmux-account-token").as_deref(), Some("access"));
}

#[test]
fn a_refusal_is_an_answer_its_status_and_body_as_sent() {
    let words = r#"{"error":"purchases are not available here"}"#;
    let (origin, _) = fake(move |_| Some((403, words.into())));
    let args = json!({ "method": "POST", "path": "v1/model-route/credits/checkout", "body": {} });
    assert_eq!(account(&origin, args).unwrap(), json!({ "status": 403, "body": words }));
    let nested = r#"{"error":{"code":"inference.team_admin_required","message":"only a team admin can change this"}}"#;
    let (origin, _) = fake(move |_| Some((403, nested.into())));
    let args = json!({ "method": "PUT", "path": "v1/model-route/retention", "body": { "team_enabled": true } });
    assert_eq!(account(&origin, args).unwrap(), json!({ "status": 403, "body": nested }));
    for (status, text) in [(401, ""), (404, "not found"), (502, "bad gateway"), (503, "{}")] {
        let (origin, _) = fake(move |_| Some((status, text.into())));
        let args = json!({ "method": "GET", "path": "v1/account/usage" });
        assert_eq!(account(&origin, args).unwrap(), json!({ "status": status, "body": text }));
    }
}

#[test]
fn no_answer_is_a_transport_failure_not_an_answer() {
    let (origin, seen) = fake(|_| None);
    let failure = account(&origin, json!({ "method": "GET", "path": "v1/model-route/inference" }))
        .unwrap_err();
    assert!(matches!(failure, Failure::Transport(_)), "{failure:?}");
    assert_eq!(seen.lock().unwrap().len(), 1);
    // A loopback backend that is not running is `no_backend` when the build says it is local.
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let mut local = request(
        &format!("http://127.0.0.1:{port}"),
        Auth::Owner,
        "owner.account",
        json!({ "method": "GET", "path": "v1/account/usage" }),
    );
    local.local_only = true;
    assert_eq!(go(&local).unwrap_err(), Failure::NoBackend);
}

#[test]
fn a_route_not_in_the_table_a_wrong_body_or_another_auth_is_refused_before_any_request() {
    let (origin, seen) = fake(|_| ok("{}"));
    for args in [
        json!({}),
        json!({ "method": "GET" }),
        json!({ "path": "v1/account/usage" }),
        json!({ "method": "GET", "path": "v1/model-route/retention" }),
        json!({ "method": "DELETE", "path": "v1/account/usage" }),
        json!({ "method": "get", "path": "v1/account/usage" }),
        json!({ "method": "GET", "path": "v1/account/usage/../../v1/ops" }),
        json!({ "method": "GET", "path": "v1/account/usage?team=x" }),
        json!({ "method": "GET", "path": "//v1/account/usage" }),
        json!({ "method": "PUT", "path": "v1/model-route/account" }),
        json!({ "method": "GET", "path": "v1/account/usage", "body": {} }),
        json!({ "method": "PUT", "path": "v1/model-route/retention" }),
        json!({ "method": "PUT", "path": "v1/model-route/retention", "body": [true] }),
        json!({ "method": "PUT", "path": "v1/model-route/retention", "body_json": "{not json" }),
        json!({ "method": "PUT", "path": "v1/model-route/retention", "body_json": "[1]" }),
        json!({ "method": "PUT", "path": "v1/model-route/retention", "body": {}, "body_json": "{}" }),
        json!({ "method": "POST", "path": "v1/model-route/credits/checkout",
            "body": { "pack": "x".repeat(70_000) } }),
    ] {
        let refused = account(&origin, args.clone());
        assert!(matches!(refused, Err(Failure::Transport(_))), "{args}: {refused:?}");
    }
    for auth in [Auth::Stack, Auth::Worker] {
        let call = request(
            &origin,
            auth,
            "owner.account",
            json!({ "method": "GET", "path": "v1/account/usage" }),
        );
        assert!(matches!(go(&call), Err(Failure::Transport(_))), "{auth:?}");
    }
    assert!(seen.lock().unwrap().is_empty());
}

/// A control plane that takes the connection and never answers: the call ends at its one deadline
/// (the app's 15 s, or `timeout_ms` held to 1 to 60 s) as `timed_out` naming the route.
#[test]
fn the_whole_call_has_one_deadline() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming().flatten() {
            held.push(stream);
        }
    });
    for (timeout_ms, expected) in
        [(None, 15), (Some(2_000), 2), (Some(10), 1), (Some(3_600_000), 60)]
    {
        let mut args = json!({ "method": "GET", "path": "v1/model-route/inference" });
        if let Some(ms) = timeout_ms {
            args["timeout_ms"] = json!(ms);
        }
        // Paused time: the runtime moves its clock to the next deadline while it waits.
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .start_paused(true)
            .build()
            .unwrap();
        let call = request(&origin, Auth::Owner, "owner.account", args);
        let (failure, waited) = runtime.block_on(async {
            let started = tokio::time::Instant::now();
            let failure = perform(&call, Zeroizing::new(Vec::new())).await.unwrap_err();
            (failure, started.elapsed())
        });
        assert_eq!(
            failure,
            Failure::TimedOut("/v1/model-route/inference".into()),
            "{timeout_ms:?}"
        );
        let expected = Duration::from_secs(expected);
        assert!(
            waited >= expected && waited < expected + Duration::from_secs(1),
            "{timeout_ms:?}: {waited:?}"
        );
    }
}
