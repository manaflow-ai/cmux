use std::collections::HashMap;
use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use serde_json::{Map, Value, json};
use zeroize::Zeroizing;

use crate::machine_io::{self, Op, Route, RouteChoice};
use crate::{
    Auth, CALLS, CLOUD_BACKEND_REQUEST_HEADER, CLOUD_BACKEND_RESOLVED_HEADER,
    CLOUD_COHORT_REASON_HEADER, CloudBackendDiagnostics, Failure, ON_CLOUD_V3, Request,
    answer_line, answer_line_with_diagnostics, effective_cloud_backend,
    effective_cloud_backend_with_gate, is_cloud_vm_call, parse_cloud_backend,
    perform_with_diagnostics, refused_on_cloud_v3, refused_on_cloud_v3_with_gate,
};

#[derive(Debug, Clone)]
struct Captured {
    path: String,
    headers: HashMap<String, String>,
}

fn spawn_fake_server(
    handler: impl Fn(&Captured) -> (u16, Vec<(&'static str, &'static str)>, String)
    + Send
    + Sync
    + 'static,
) -> (String, Arc<Mutex<Vec<Captured>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let seen_bg = Arc::clone(&seen);
    let handler = Arc::new(handler);
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let seen = Arc::clone(&seen_bg);
            let handler = Arc::clone(&handler);
            thread::spawn(move || handle_connection(stream, seen, handler));
        }
    });
    (origin, seen)
}

fn handle_connection(
    mut stream: std::net::TcpStream,
    seen: Arc<Mutex<Vec<Captured>>>,
    handler: Arc<
        dyn Fn(&Captured) -> (u16, Vec<(&'static str, &'static str)>, String) + Send + Sync,
    >,
) {
    let mut buf = [0u8; 8192];
    let n = stream.read(&mut buf).unwrap_or(0);
    let raw = String::from_utf8_lossy(&buf[..n]);
    let mut lines = raw.split("\r\n");
    let first = lines.next().unwrap_or_default();
    let path = first.split_whitespace().nth(1).unwrap_or_default().to_owned();
    let mut headers = HashMap::new();
    for line in lines {
        if line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
        }
    }
    let captured = Captured { path, headers };
    seen.lock().unwrap().push(captured.clone());
    let (status, extra_headers, body) = handler(&captured);
    let mut response = format!(
        "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in extra_headers {
        response.push_str(&format!("{k}: {v}\r\n"));
    }
    response.push_str("\r\n");
    response.push_str(&body);
    let _ = stream.write_all(response.as_bytes());
}

fn test_request(origin: &str, cloud_backend: Option<&str>) -> Request {
    Request {
        call: "machine.setup_desktop".into(),
        api: origin.into(),
        auth: Auth::Worker,
        credential: "test-token".into(),
        refresh: None,
        team: Some("team_test".into()),
        app_version: Some("cmux-next".into()),
        local_only: false,
        cloud_backend: cloud_backend.map(str::to_owned),
        args: json!({ "id": "vm_0123456789abcdefghij" })
            .as_object()
            .cloned()
            .unwrap_or_else(Map::new),
    }
}

#[test]
fn parse_cloud_backend_accepts_v1_and_v3_and_fails_closed_otherwise() {
    assert_eq!(parse_cloud_backend(Some("v1")), Some("v1"));
    assert_eq!(parse_cloud_backend(Some(" V3 \n")), Some("v3"));
    assert_eq!(parse_cloud_backend(None), None);
    assert_eq!(parse_cloud_backend(Some("")), None);
    assert_eq!(parse_cloud_backend(Some("   ")), None);
    assert_eq!(parse_cloud_backend(Some("v2")), None);
    assert_eq!(parse_cloud_backend(Some("v3\r\nX-Evil: 1")), None);
    assert_eq!(parse_cloud_backend(Some("prod")), None);
}

#[test]
fn cloud_backend_header_is_sent_only_for_valid_overrides_and_diagnostics_are_captured() {
    let (origin, seen) = spawn_fake_server(|req| {
        if req.headers.get(&CLOUD_BACKEND_REQUEST_HEADER.to_ascii_lowercase()).map(String::as_str)
            == Some("v1")
        {
            (
                200,
                vec![
                    (CLOUD_BACKEND_RESOLVED_HEADER, "v1"),
                    (CLOUD_COHORT_REASON_HEADER, "debug_header"),
                ],
                r#"{"ok":true}"#.into(),
            )
        } else {
            (200, vec![], r#"{"ok":true}"#.into())
        }
    });
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();

    // Default (None): no header sent, no diagnostics added to answer_line.
    let (default_res, default_diag) =
        rt.block_on(perform_with_diagnostics(&test_request(&origin, None), Zeroizing::new(vec![])));
    assert_eq!(default_res.as_ref().unwrap(), &json!({ "ok": true }));
    assert_eq!(default_diag, None);
    assert_eq!(
        answer_line_with_diagnostics(&default_res, default_diag.as_ref()),
        answer_line(&default_res)
    );

    // Invalid override: fails closed, no header sent.
    let (bad_res, bad_diag) = rt.block_on(perform_with_diagnostics(
        &test_request(&origin, Some("v99")),
        Zeroizing::new(vec![]),
    ));
    assert!(bad_res.is_ok());
    assert_eq!(bad_diag, None);

    // Explicit v1 override: sends header and captures resolved backend + cohort reason.
    let (v1_res, v1_diag) = rt.block_on(perform_with_diagnostics(
        &test_request(&origin, Some(" V1 ")),
        Zeroizing::new(vec![]),
    ));
    assert!(v1_res.is_ok());
    assert_eq!(
        v1_diag,
        Some(CloudBackendDiagnostics {
            resolved_backend: "v1".into(),
            cohort_reason: Some("debug_header".into()),
            status_code: 200,
        })
    );
    let encoded: Value =
        serde_json::from_str(&answer_line_with_diagnostics(&v1_res, v1_diag.as_ref())).unwrap();
    assert_eq!(encoded["cloud_backend_diagnostics"]["resolved_backend"], "v1");
    assert_eq!(encoded["cloud_backend_diagnostics"]["cohort_reason"], "debug_header");

    let calls = seen.lock().unwrap();
    assert_eq!(calls.len(), 3);
    assert!(!calls[0].headers.contains_key("x-cmux-cloud-backend"));
    assert!(!calls[1].headers.contains_key("x-cmux-cloud-backend"));
    assert_eq!(calls[2].headers.get("x-cmux-cloud-backend").map(String::as_str), Some("v1"));
}

#[test]
fn machine_io_isolates_429_cooldowns_and_headers_across_backends() {
    let (origin, seen) = spawn_fake_server(|req| {
        let backend = req.headers.get("x-cmux-cloud-backend").map(String::as_str);
        if req.path.ends_with("/client-session") {
            match backend {
                None => (
                    429,
                    vec![],
                    r#"{"ok":false,"error":{"code":"cloud.rate_limited","message":"slow down"}}"#
                        .into(),
                ),
                Some("v1") => (
                    403,
                    vec![
                        (CLOUD_BACKEND_RESOLVED_HEADER, "v1"),
                        (CLOUD_COHORT_REASON_HEADER, "v1_bridge"),
                    ],
                    r#"{"ok":false,"error":{"code":"cloud.provider.unsupported","message":"proxy"}}"#
                        .into(),
                ),
                _ => (500, vec![], "{}".into()),
            }
        } else {
            let headers = match backend {
                Some("v1") => vec![
                    (CLOUD_BACKEND_RESOLVED_HEADER, "v1"),
                    (CLOUD_COHORT_REASON_HEADER, "v1_bridge"),
                ],
                _ => vec![],
            };
            (200, headers, r#"{"exitCode":0,"stdout":"ok","stderr":""}"#.into())
        }
    });
    let dir = tempfile::tempdir().unwrap();
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let client = machine_io::http_client().unwrap();

    let base_req = machine_io::Request {
        api: origin.clone(),
        credential: "test-token".into(),
        team: Some("team_test".into()),
        machine: "vm_0123456789abcdefghij".into(),
        op: Op::Exec,
        path: None,
        data_base64: None,
        mode: None,
        command: Some("echo ok".into()),
        timeout_ms: Some(5_000),
        cache_dir: Some(dir.path().to_path_buf()),
        route: RouteChoice::Auto,
        app_version: Some("cmux-next".into()),
        local_only: false,
        max_bytes: None,
        answer_within_ms: None,
        cloud_backend: None,
    };

    // 1) Default backend hits 429 on client-session mint -> records ProxyUntil cooldown for default.
    let (route1, ans1) = rt.block_on(machine_io::perform(&client, &base_req, || 1_000_000));
    assert_eq!(route1, Route::Proxy);
    assert_eq!(ans1.status, 200);
    assert_eq!(ans1.backend_diagnostics, None);

    // 2) Second call on default backend honors the cached 429 cooldown (skips mint, goes straight to proxy).
    let (_, _) = rt.block_on(machine_io::perform(&client, &base_req, || 1_005_000));

    // 3) Switching to v1 on the SAME API/team/machine/credential MUST NOT inherit default's 429 cooldown:
    //    it attempts its own client-session mint with X-Cmux-Cloud-Backend: v1 and records v1 diagnostics.
    let v1_req = machine_io::Request { cloud_backend: Some("v1".into()), ..base_req };
    let (route3, ans3) = rt.block_on(machine_io::perform(&client, &v1_req, || 1_006_000));
    assert_eq!(route3, Route::Proxy);
    assert_eq!(ans3.status, 200);
    assert_eq!(
        ans3.backend_diagnostics,
        Some(CloudBackendDiagnostics {
            resolved_backend: "v1".into(),
            cohort_reason: Some("v1_bridge".into()),
            status_code: 200,
        })
    );

    let calls = seen.lock().unwrap();
    // Call 0: default mint (429), Call 1: default proxy,
    // Call 2: default proxy (skipped mint due to 429 cooldown),
    // Call 3: v1 mint (NOT blocked by default cooldown!), Call 4: v1 proxy.
    assert_eq!(calls.len(), 5, "calls: {calls:?}");
    assert!(calls[0].path.ends_with("/client-session"));
    assert!(!calls[0].headers.contains_key("x-cmux-cloud-backend"));
    assert!(calls[1].path.ends_with("/exec"));
    assert!(calls[2].path.ends_with("/exec"));
    assert!(calls[3].path.ends_with("/client-session"));
    assert_eq!(calls[3].headers.get("x-cmux-cloud-backend").map(String::as_str), Some("v1"));
    assert!(calls[4].path.ends_with("/exec"));
    assert_eq!(calls[4].headers.get("x-cmux-cloud-backend").map(String::as_str), Some("v1"));
}

/// Production addresses, also with the trailing dots a full name may have.
const PRODUCTION: &[&str] = &[
    "https://cmux.com",
    "https://cmux.com.",
    "https://cmux.com..",
    "https://api.cmux.com",
    "https://api.cmux.com.",
    "https://vm.cmux.com",
    "https://cloud-api.cmux.dev",
    "https://cloud-api.cmux.dev.",
    "https://api.cmux.dev",
    "https://vm.cmux.dev",
    "https://vm.cmux.dev.",
    "https://platform.cmux.dev",
    "https://platform.cmux.dev.",
    "https://cmux-platform-production.debussy.workers.dev",
];

/// A request that asks for `v3` goes to a production address without the header, whoever built it:
/// the finished request is read, nothing is sent.
#[test]
fn a_request_to_a_production_address_names_no_backend() {
    let header = |api: &str, backend: Option<&str>| {
        let http = crate::http::Http::new(&test_request(api, backend)).unwrap();
        let url = http.url(&["v1", "machines"], &[]);
        let named: (Option<&str>, &[(&'static str, String)]) = (Some("key-1"), &[]);
        let built = http.builder(reqwest::Method::POST, url, named, Duration::from_secs(1));
        let built = built.build().unwrap();
        // The other headers are there: this is the request that would go.
        assert_eq!(built.headers()["idempotency-key"], "key-1");
        assert_eq!(built.headers()["authorization"], "Bearer test-token");
        built
            .headers()
            .get(CLOUD_BACKEND_REQUEST_HEADER)
            .map(|value| value.to_str().unwrap().to_owned())
    };
    for api in PRODUCTION {
        assert_eq!(header(api, Some("v3")), None, "{api}");
    }
    assert_eq!(header("https://vm-staging.cmux.dev", Some("v3")).as_deref(), Some("v3"));
    assert_eq!(header("https://vm-staging.cmux.dev", None), None);
}

#[test]
fn production_origins_and_non_vm_calls_always_drop_cloud_backend() {
    // An address this build does not know is treated like production.
    let unknown = [
        "not-a-url",
        "https://api.standin.invalid",
        "https://a-new-address.cmux.dev",
        "https://vm.cmux.dev/a/prefix",
    ];
    for prod in PRODUCTION.iter().copied().chain(unknown) {
        assert_eq!(effective_cloud_backend(Some("v3"), prod, "machine.io"), None);
        assert_eq!(effective_cloud_backend(Some("v3"), prod, "vm.scp_endpoint"), None);
    }

    for dev in [
        "http://127.0.0.1:7338",
        "http://localhost:7338",
        "http://[::1]:7338",
        "https://vm-staging.cmux.dev",
        "https://vm-staging.cmux.dev/a/prefix",
        "https://cloud-api-staging.cmux.dev",
        "https://cmux-platform-staging.debussy.workers.dev",
        "https://cmux-api-preview-12.debussy.workers.dev",
    ] {
        assert_eq!(effective_cloud_backend(Some("v3"), dev, "machine.io"), Some("v3"));
        assert_eq!(effective_cloud_backend(Some("v3"), dev, "vm.scp_endpoint"), Some("v3"));
        // Release / Nightly build gate (allow_debug_override = false) fails closed even on dev/staging origins.
        assert_eq!(effective_cloud_backend_with_gate(Some("v3"), dev, "machine.io", false), None);
        assert_eq!(
            effective_cloud_backend_with_gate(Some("v3"), dev, "vm.scp_endpoint", false),
            None
        );
        for non_vm in ["owner.handoffs", "owner.account", "artifacts.read", "previews.refresh"] {
            assert!(!is_cloud_vm_call(non_vm));
            assert_eq!(effective_cloud_backend(Some("v3"), dev, non_vm), None);
        }
    }

    // Wire proof: non-VM call (`owner.handoffs`) against a local dev server MUST NOT send X-Cmux-Cloud-Backend.
    let (origin, seen) =
        spawn_fake_server(|_| (200, vec![], r#"{"handoffs":[],"nextCursor":null}"#.into()));
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let owner_req = Request {
        call: "owner.handoffs".into(),
        auth: Auth::Owner,
        args: Map::new(),
        ..test_request(&origin, Some("v3"))
    };
    let (res, _) = rt.block_on(perform_with_diagnostics(&owner_req, Zeroizing::new(vec![])));
    assert_eq!(res.unwrap(), json!([]));
    let calls = seen.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert!(!calls[0].headers.contains_key("x-cmux-cloud-backend"));
}

#[test]
fn direct_machine_io_propagates_minted_and_cached_backend_diagnostics() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let origin_for_server = origin.clone();
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let origin_for_conn = origin_for_server.clone();
            thread::spawn(move || {
                let mut stream = stream;
                let mut buf = [0u8; 8192];
                let n = stream.read(&mut buf).unwrap_or(0);
                let raw = String::from_utf8_lossy(&buf[..n]);
                let path = raw
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or_default();
                let (headers, body) = if path.ends_with("/client-session") {
                    (
                        format!(
                            "{CLOUD_BACKEND_RESOLVED_HEADER}: v1\r\n{CLOUD_COHORT_REASON_HEADER}: direct_mint\r\n"
                        ),
                        json!({
                            "ok": true,
                            "value": {
                                "machine": "vm_0123456789abcdefghij",
                                "vm_id": "vm-direct-1",
                                "linux_user": "cmux",
                                "token": "direct-token-1",
                                "expires_at": 2_000_000_u64,
                                "api_base_url": origin_for_conn,
                                "ssh": null
                            }
                        })
                        .to_string(),
                    )
                } else {
                    (
                        String::new(),
                        json!({ "statusCode": 0, "stdout": "hi", "stderr": "" }).to_string(),
                    )
                };
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n{headers}\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes());
            });
        }
    });

    let dir = tempfile::tempdir().unwrap();
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let client = machine_io::http_client().unwrap();
    let req = machine_io::Request {
        api: origin,
        credential: "test-token".into(),
        team: Some("team_test".into()),
        machine: "vm_0123456789abcdefghij".into(),
        op: Op::Exec,
        path: None,
        data_base64: None,
        mode: None,
        command: Some("echo hi".into()),
        timeout_ms: Some(5_000),
        cache_dir: Some(dir.path().to_path_buf()),
        route: RouteChoice::Auto,
        app_version: Some("cmux-next".into()),
        local_only: false,
        max_bytes: None,
        answer_within_ms: None,
        cloud_backend: Some("v1".into()),
    };

    let expected = Some(CloudBackendDiagnostics {
        resolved_backend: "v1".into(),
        cohort_reason: Some("direct_mint".into()),
        status_code: 200,
    });
    // Fresh direct mint carries diagnostics.
    let (route1, ans1) = rt.block_on(machine_io::perform(&client, &req, || 1_000_000));
    assert_eq!(route1, Route::Direct);
    assert_eq!(ans1.backend_diagnostics, expected);
    // Cached direct session still carries diagnostics.
    let (route2, ans2) = rt.block_on(machine_io::perform(&client, &req, || 1_005_000));
    assert_eq!(route2, Route::Direct);
    assert_eq!(ans2.backend_diagnostics, expected);
}

/// A build that chose v3 is told when a call has no route there, and no backend gets the call:
/// not the default one of the address it names, and not production.
#[test]
fn a_call_without_a_route_on_v3_says_so_and_sends_nothing() {
    let (origin, seen) = spawn_fake_server(|_| (200, vec![], "{}".into()));
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let mut refused = 0;
    let without = |call: &&str| is_cloud_vm_call(call) && !ON_CLOUD_V3.contains(call);
    for call in CALLS.into_iter().filter(without) {
        for api in [origin.as_str(), "https://cloud-api.cmux.dev"] {
            let request = Request { call: call.into(), ..test_request(api, Some("v3")) };
            let (answer, _) =
                rt.block_on(perform_with_diagnostics(&request, Zeroizing::new(vec![])));
            let failure = answer.unwrap_err();
            assert!(matches!(&failure, Failure::Http { status: 501, .. }), "{call}: {failure:?}");
            let said = failure.to_string();
            assert!(said.contains("not available on Cloud v3 yet"), "{call}: {said}");
            assert!(said.contains(call), "{call}: {said}");
        }
        refused += 1;
    }
    assert_eq!(refused, 25);
    assert!(seen.lock().unwrap().is_empty());

    // A released build has no such choice, and a build that chose nothing is not asked.
    assert!(refused_on_cloud_v3_with_gate(Some("v3"), &origin, "machine.io", false).is_none());
    for chosen in [None, Some(""), Some("v1")] {
        assert!(refused_on_cloud_v3(chosen, &origin, "machine.io").is_none(), "{chosen:?}");
    }
    assert!(refused_on_cloud_v3(Some("v3"), &origin, "owner.handoffs").is_none());
}

/// A call with a route on v3, at an address no backend is named to: the choice would be dropped and
/// the call would run on the default backend, so it is refused and the address is the reason.
#[test]
fn a_call_on_v3_to_an_address_that_is_told_no_backend_is_refused() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    for call in ON_CLOUD_V3 {
        for (api, named) in [
            ("https://cloud-api.cmux.dev", "https://cloud-api.cmux.dev"),
            ("https://user:secret@api.cmux.com/a", "https://api.cmux.com"),
            ("not-a-url", "this address"),
        ] {
            let request = Request {
                call: (*call).into(),
                args: json!({"action": "list"}).as_object().unwrap().clone(),
                ..test_request(api, Some("v3"))
            };
            let (answer, _) =
                rt.block_on(perform_with_diagnostics(&request, Zeroizing::new(vec![])));
            let failure = answer.unwrap_err();
            assert!(matches!(&failure, Failure::Http { status: 501, .. }), "{call}: {failure:?}");
            let said = failure.to_string();
            assert!(said.contains(&format!("but {named} is not an address")), "{call}: {said}");
            assert!(said.contains("Nothing was sent") && !said.contains("secret"), "{said}");
            // The same call by a build that chose nothing, or released, is not held.
            for (chosen, gate) in [(None, true), (Some("v1"), true), (Some("v3"), false)] {
                assert!(refused_on_cloud_v3_with_gate(chosen, api, call, gate).is_none());
            }
        }
        assert!(refused_on_cloud_v3(Some("v3"), "http://127.0.0.1:7338", call).is_none());
    }
}

/// The same for one file operation or command on a machine, asked without the daemon.
#[test]
fn a_machine_operation_is_refused_on_v3_and_sends_nothing() {
    let (origin, seen) = spawn_fake_server(|_| (200, vec![], "{}".into()));
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let client = machine_io::http_client().unwrap();
    for op in ["dir", "read", "stat", "write", "mkdir", "remove", "exec"] {
        for route in ["auto", "proxy"] {
            let request: machine_io::Request = serde_json::from_value(json!({
                "api": origin, "credential": "test-token", "machine": "vm_0123456789abcdefghij",
                "op": op, "route": route, "path": "/home/cmux/a", "data_base64": "YQ==",
                "command": "echo ok", "cloud_backend": "v3",
            }))
            .unwrap();
            let (ran, answer) = rt.block_on(machine_io::perform(&client, &request, || 1_000_000));
            // `none` would tell the caller to send the request itself.
            assert_ne!(ran, Route::None, "{op}");
            assert_eq!(answer.status, 501, "{op}");
            assert_eq!(answer.code.as_deref(), Some("cloud.not_available"), "{op}");
            let said = answer.body["error"]["message"].as_str().unwrap();
            assert!(said.contains("not available on Cloud v3 yet"), "{op}: {said}");
        }
    }
    assert!(seen.lock().unwrap().is_empty());
}
