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

/// New Cloud Machine and the app's machine list ask the control plane's own machine routes (the
/// Cloud bridge's `createMachine` and `machines`), as the person, for the active team. Nothing else
/// under `v1/machines` is sent: a machine's own actions (`pause`, `delete`, `exec`) stay the bridge's.
#[test]
fn the_machine_list_and_new_cloud_machine_go_to_the_control_planes_machine_routes() {
    let (origin, seen) = fake(|_| ok(r#"{"machines":[]}"#));
    let api = format!("{origin}{MOUNT}");
    account(&api, json!({ "method": "GET", "path": "v1/machines" })).unwrap();
    let create = json!({ "size": "sm", "name": "machine-3" });
    account(&api, json!({ "method": "POST", "path": "v1/machines", "body": create })).unwrap();
    {
        let seen = seen.lock().unwrap();
        let targets: Vec<_> = seen.iter().map(Seen::target).collect();
        assert_eq!(targets, ["GET /v1/cloud/v2/v1/machines", "POST /v1/cloud/v2/v1/machines"]);
        assert!(seen[0].body.is_empty());
        assert_eq!(seen[1].json(), create);
        for request in seen.iter() {
            assert_eq!(request.header("authorization").as_deref(), Some("Bearer access"));
            assert_eq!(request.header("x-cmux-team").as_deref(), Some("team-1"));
        }
    }
    for args in [
        json!({ "method": "POST", "path": "v1/machines" }),
        json!({ "method": "GET", "path": "v1/machines", "body": {} }),
        json!({ "method": "POST", "path": "v1/machines/m_1/delete", "body": {} }),
        json!({ "method": "POST", "path": "v1/machines/m_1/exec", "body": { "cmd": ["true"] } }),
        json!({ "method": "GET", "path": "v1/machines/m_1" }),
    ] {
        let refused = account(&api, args.clone());
        assert!(matches!(refused, Err(Failure::Transport(_))), "{args}: {refused:?}");
    }
    assert_eq!(seen.lock().unwrap().len(), 2, "a refused route sends nothing");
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

/// A refusal that echoes the call's credential comes back with it replaced: the answer goes on to
/// the caller (and from there to the app's log) like any other, and the token must not.
#[test]
fn a_refusal_that_echoes_the_token_comes_back_redacted() {
    for status in [401, 403, 500] {
        let echo = r#"{"error":"token tok-echo-1 is expired","token":"tok-echo-1"}"#;
        let (origin, seen) = fake(move |_| Some((status, echo.into())));
        let args = json!({ "method": "GET", "path": "v1/account/usage" });
        let mut call = request(&origin, Auth::Owner, "owner.account", args);
        call.credential = "tok-echo-1".into();
        let redacted = r#"{"error":"token [redacted] is expired","token":"[redacted]"}"#;
        assert_eq!(go(&call).unwrap(), json!({ "status": status, "body": redacted }));
        let seen = seen.lock().unwrap();
        assert_eq!(seen[0].header("x-cmux-account-token").as_deref(), Some("tok-echo-1"));
    }
}

#[test]
fn an_empty_2xx_a_conflict_a_rate_limit_and_a_redirect_are_answers_as_sent() {
    for (status, text) in [
        (200, ""),
        (204, ""),
        (409, r#"{"state":"unavailable","reason":"not_configured"}"#),
        (429, r#"{"error":"slow down"}"#),
    ] {
        let (origin, _) = fake(move |_| Some((status, text.into())));
        let args = json!({ "method": "GET", "path": "v1/account/usage" });
        assert_eq!(account(&origin, args).unwrap(), json!({ "status": status, "body": text }));
    }
}

/// A 3xx is answered, never followed (the app's URLSession followed one): a redirect would carry
/// the account token header to the address it names.
#[test]
fn a_redirect_is_answered_not_followed() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let targets = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&targets);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut head = Vec::new();
            let mut byte = [0_u8; 1];
            while !head.ends_with(b"\r\n\r\n") && stream.read(&mut byte).unwrap_or(0) == 1 {
                head.push(byte[0]);
            }
            let line = String::from_utf8_lossy(&head).lines().next().unwrap_or_default().to_owned();
            log.lock().unwrap().push(line);
            let moved = r#"{"moved":true}"#;
            let _ = stream.write_all(
                format!(
                    "HTTP/1.1 307 Temporary Redirect\r\nlocation: /v1/ops\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{moved}",
                    moved.len()
                )
                .as_bytes(),
            );
        }
    });
    let args = json!({ "method": "GET", "path": "v1/model-route/inference" });
    assert_eq!(
        account(&origin, args).unwrap(),
        json!({ "status": 307, "body": r#"{"moved":true}"# })
    );
    assert_eq!(*targets.lock().unwrap(), ["GET /v1/model-route/inference HTTP/1.1"]);
}

#[test]
fn an_install_token_is_refused_before_any_request_and_a_session_is_sent() {
    use base64::Engine as _;
    let jwt = |claims: Value| {
        let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(serde_json::to_vec(&claims).unwrap());
        format!("e30.{payload}.sig")
    };
    let (origin, seen) = fake(|_| ok("{}"));
    let args = json!({ "method": "GET", "path": "v1/account/usage" });
    let mut install = request(&origin, Auth::Owner, "owner.account", args.clone());
    install.credential = jwt(json!({ "inst": "i-1", "sub": "u" }));
    assert!(matches!(go(&install), Err(Failure::Transport(_))));
    assert!(seen.lock().unwrap().is_empty());
    let mut session = request(&origin, Auth::Owner, "owner.account", args);
    session.credential = jwt(json!({ "sub": "u" }));
    go(&session).unwrap();
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0].header("x-cmux-account-token"), Some(session.credential));
}

#[test]
fn no_answer_is_a_transport_failure_not_an_answer() {
    let (origin, seen) = fake(|_| None);
    let failure = account(&origin, json!({ "method": "GET", "path": "v1/model-route/inference" }))
        .unwrap_err();
    assert!(matches!(failure, Failure::Transport(_)), "{failure:?}");
    assert_eq!(seen.lock().unwrap().len(), 1);
    // A loopback backend that is not running is `no_backend` (the shared `Http`'s, tested once in
    // `a_local_backend_that_is_not_running_is_no_backend`: a dropped port here could be another
    // test's fake by the time it is dialed).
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

/// The deadline holds the answer's body too: a control plane whose headers come well inside it and
/// whose body then stalls ends the call at the deadline as `timed_out`, not at a bound of the
/// body's own that starts with the headers (which would end it 1.2 s later). The clock is paused:
/// it moves only while the call waits for time, never while the server has something to do.
#[test]
fn the_deadline_holds_a_body_that_stalls_after_its_headers() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let (asked, was_asked) = std::sync::mpsc::channel();
    let (answer, may_answer) = std::sync::mpsc::channel::<()>();
    let (sent, was_sent) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let Ok((mut stream, _)) = listener.accept() else { return };
        let mut head = Vec::new();
        let mut byte = [0_u8; 1];
        while !head.ends_with(b"\r\n\r\n") && stream.read(&mut byte).unwrap_or(0) == 1 {
            head.push(byte[0]);
        }
        let _ = asked.send(());
        let _ = may_answer.recv();
        let part = concat!(
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 64\r\n\r\n",
            r#"{"state":"#
        );
        let _ = sent.send(stream.write_all(part.as_bytes()).is_ok());
        // The rest of the body never comes; the connection stays open until the client drops it.
        let _ = stream.read_to_end(&mut Vec::new());
    });
    let args = json!({ "method": "GET", "path": "v1/model-route/inference", "timeout_ms": 2_000 });
    let call = request(&origin, Auth::Owner, "owner.account", args);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .start_paused(true)
        .build()
        .unwrap();
    let (failure, waited) = runtime.block_on(async {
        // The clock stands still while a blocking task runs.
        let server = tokio::spawn(async move {
            tokio::task::spawn_blocking(move || was_asked.recv().unwrap()).await.unwrap();
            tokio::time::sleep(Duration::from_millis(1_200)).await;
            let wrote = tokio::task::spawn_blocking(move || {
                answer.send(()).unwrap();
                was_sent.recv().unwrap()
            });
            assert!(wrote.await.unwrap(), "the headers came before the deadline");
        });
        let started = tokio::time::Instant::now();
        let failure = perform(&call, Zeroizing::new(Vec::new())).await.unwrap_err();
        let waited = started.elapsed();
        server.await.unwrap();
        (failure, waited)
    });
    assert_eq!(failure, Failure::TimedOut("/v1/model-route/inference".into()));
    let deadline = Duration::from_secs(2);
    assert!(waited >= deadline && waited < deadline + Duration::from_millis(800), "{waited:?}");
}

/// The four routes' answers as the control plane gives them (`account_routes.json`: its handlers'
/// bodies, and a refusal recorded from the dev Worker) come back byte for byte as `{status, body}`,
/// each from the request the app's Swift sent. The app's reading of the same file is
/// CmuxNextCloudUITests' CloudAccountRouteFixtureTests.
#[test]
fn each_route_answers_the_control_planes_recorded_body_byte_for_byte() {
    let fixtures: Value = serde_json::from_str(include_str!("account_routes.json")).unwrap();
    for answer in fixtures["answers"].as_array().unwrap() {
        let (status, body) = (answer["status"].as_u64().unwrap(), answer["body"].to_string());
        let reply = body.clone();
        let (origin, seen) = fake(move |_| Some((u16::try_from(status).unwrap(), reply.clone())));
        let mut args = json!({ "method": answer["method"], "path": answer["path"] });
        if !answer["request"].is_null() {
            args["body_json"] = json!(answer["request"].to_string());
        }
        let api = format!("{origin}{MOUNT}");
        assert_eq!(
            account(&api, args).unwrap(),
            json!({ "status": status, "body": body }),
            "{}",
            answer["name"]
        );
        let seen = seen.lock().unwrap();
        let path = answer["path"].as_str().unwrap();
        assert_eq!(
            seen[0].target(),
            format!("{} {MOUNT}/{path}", answer["method"].as_str().unwrap())
        );
        let sent =
            if answer["request"].is_null() { Value::Null } else { answer["request"].clone() };
        assert_eq!(seen[0].json(), sent, "{}", answer["name"]);
    }
}
