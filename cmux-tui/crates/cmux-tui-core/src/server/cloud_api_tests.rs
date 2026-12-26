//! The `cloud.*` Cloud API operations end to end: a test daemon on a real socket, the SDK's raw
//! client (`cmux::raw::Client::request_raw`), and each call family against a fake Cloud API on a
//! local port. Covers the result shapes, the scrub of a refusal and refused fields.

use std::io::{BufRead as _, Read as _, Write as _};
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine as _;
use serde_json::{Map, Value, json};

use super::*;

const VM: &str = "vm_abcdefghij0123456789";

/// One request the fake saw: its request line, its header lines (names lowercased, values as
/// sent) and its body.
#[derive(Debug, Clone)]
struct Seen {
    line: String,
    headers: String,
    body: Vec<u8>,
}

impl Seen {
    fn header(&self, name: &str) -> Option<String> {
        let prefix = format!("{name}: ");
        self.headers.lines().find_map(|l| l.strip_prefix(&prefix).map(|v| v.trim().to_owned()))
    }
}

/// A Cloud API that answers every request with `reply(seen)` (status, body).
fn fake(
    reply: impl Fn(&Seen) -> (u16, String) + Send + Sync + 'static,
) -> (String, Arc<Mutex<Vec<Seen>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&seen);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut buffer = Vec::new();
            let mut chunk = [0_u8; 65536];
            let (head, body) = loop {
                let n = stream.read(&mut chunk).unwrap_or(0);
                buffer.extend_from_slice(&chunk[..n]);
                if let Some(end) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
                    let head = lowercase_names(&String::from_utf8_lossy(&buffer[..end]));
                    let length = head
                        .lines()
                        .find_map(|l| l.strip_prefix("content-length: "))
                        .and_then(|v| v.trim().parse::<usize>().ok())
                        .unwrap_or(0);
                    if buffer.len() >= end + 4 + length || n == 0 {
                        let line = String::from_utf8_lossy(&buffer[..end])
                            .lines()
                            .next()
                            .unwrap_or_default()
                            .to_owned();
                        break ((line, head), buffer[end + 4..].to_vec());
                    }
                } else if n == 0 {
                    break ((String::new(), String::new()), Vec::new());
                }
            };
            let seen = Seen { line: head.0, headers: head.1, body };
            let (status, text) = reply(&seen);
            log.lock().unwrap().push(seen);
            let _ = stream.write_all(
                format!(
                    "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{text}",
                    text.len()
                )
                .as_bytes(),
            );
        }
    });
    (origin, seen)
}

/// `head` with each header name lowercased and every value kept as sent.
fn lowercase_names(head: &str) -> String {
    head.lines()
        .map(|line| match line.split_once(':') {
            Some((name, value)) => format!("{}:{value}", name.to_ascii_lowercase()),
            None => line.to_owned(),
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// A test daemon serving its own socket; the socket is removed on drop.
struct Daemon {
    socket: PathBuf,
    /// The daemon's durable state (registry, journal, request records).
    state: PathBuf,
}

impl Daemon {
    fn start(name: &str) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let session = format!(
            "cloud-api-{name}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let state = std::env::temp_dir().join(format!("{session}-state"));
        let mux = Mux::open_persistent(&session, crate::SurfaceOptions::default(), &state).unwrap();
        let socket = crate::server::serve(mux, None).unwrap();
        Self { socket, state }
    }

    fn client(&self) -> cmux::raw::Client {
        let config = cmux::raw::ClientConfig::from_socket_path(&self.socket)
            .with_timeout(Duration::from_secs(30));
        cmux::raw::Client::connect(config).unwrap()
    }

    /// One `cmux.protocol/2` request for `operation`: the response's `result`, or the protocol
    /// error's code, message and details.
    fn send(
        &self,
        operation: &str,
        mut params: Value,
        key: Option<&str>,
    ) -> Result<Value, (String, String, Value)> {
        params["machine"] = json!("current");
        params["session"] = json!("current");
        let mut request = Map::new();
        request.insert("protocol".into(), json!("cmux.protocol/2"));
        request.insert("type".into(), json!("request"));
        request.insert("id".into(), json!("cloud-api-test"));
        request.insert("operation".into(), json!(operation));
        request.insert("params".into(), params);
        if let Some(key) = key {
            request.insert("idempotency_key".into(), json!(key));
        }
        match self.client().request_raw(request) {
            Ok(response) => Ok(response["result"].clone()),
            Err(cmux::raw::Error::Protocol { code, message, details, .. }) => {
                Err((code, message, details))
            }
            Err(other) => panic!("{operation}: {other}"),
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        crate::server::cleanup(&self.socket);
        let _ = std::fs::remove_dir_all(&self.state);
    }
}

fn params(origin: &str, auth: &str, args: Value) -> Value {
    json!({"api": origin, "auth": auth, "access_token": "secret-access",
        "refresh_token": "secret-refresh", "team": "team_1", "app_version": "cmux-next",
        "args": args})
}

#[test]
fn every_call_of_the_library_is_one_of_this_modules_operations() {
    for name in cmux_cloud_api::CALLS {
        let wire = format!("cloud.{name}");
        let operation: ResourceOperation = serde_json::from_value(json!(wire))
            .unwrap_or_else(|_| panic!("{wire} is no operation"));
        assert!(handles(operation), "{wire}");
        assert_eq!(operation.wire_name(), wire);
    }
    let catalog: Value =
        serde_json::from_str(include_str!("../../../../spec/resource-operations-v2.json")).unwrap();
    let ours = catalog["operations"]
        .as_object()
        .unwrap()
        .keys()
        .filter_map(|name| serde_json::from_value::<ResourceOperation>(json!(name)).ok())
        .filter(|operation| handles(*operation))
        .count();
    assert_eq!(ours, cmux_cloud_api::CALLS.len());
}

#[test]
fn a_classic_vm_call_is_refused_at_once_and_sends_nothing() {
    let (origin, seen) = fake(|_| (200, "{}".into()));
    let daemon = Daemon::start("vm-gone");
    let (code, _, details) = daemon
        .send("cloud.vm.firewall_list", params(&origin, "stack", json!({})), None)
        .unwrap_err();
    assert_eq!(code, "operation.failed");
    assert_eq!(details["extra"]["failure"]["status"], 501);
    assert_eq!(details["extra"]["failure"]["code"], "cloud.not_available");
    assert!(seen.lock().unwrap().is_empty());
}

/// The one classic `/api/vm` call left (`cloud.classic.vm`): the person's classic VMs, with the Stack
/// session's headers, so cmux NEXT lists and opens them before they move to cmux Cloud.
#[test]
fn the_classic_vm_list_reaches_classic_with_the_stack_session() {
    let (origin, seen) =
        fake(|_| (200, r#"{"vms":[{"id":"vm_a","status":"paused","displayName":"box"}]}"#.into()));
    let daemon = Daemon::start("classic-vm");
    let result = daemon
        .send("cloud.classic.vm", params(&origin, "stack", json!({"verb": "list"})), Some("c-1"))
        .unwrap();
    assert_eq!(
        result["value"],
        json!({"machines": [{"id": "vm_a", "name": "box", "status": "paused", "stage": "paused"}]})
    );
    let seen = seen.lock().unwrap();
    assert!(seen[0].line.starts_with("GET /api/vm "));
    assert_eq!(seen[0].header("x-stack-refresh-token").as_deref(), Some("secret-refresh"));
    assert_eq!(seen[0].header("x-cmux-team-id").as_deref(), Some("team_1"));
}

#[test]
fn a_run_is_retired_and_sends_nothing_to_the_api() {
    let (origin, seen) = fake(|_| (200, r#"{"run":{"id":"r1"},"receipt":null}"#.into()));
    let daemon = Daemon::start("runs");
    let (code, _, _) = daemon
        .send(
            "cloud.runs.wait",
            params(&origin, "owner", json!({"id": "run_nope", "timeoutMs": 1})),
            None,
        )
        .unwrap_err();
    assert_eq!(code, "operation.failed");
    assert!(seen.lock().unwrap().is_empty(), "no Run call goes over HTTP");
}

#[test]
fn an_owner_read_sends_only_authorization_and_the_team() {
    let (origin, seen) = fake(|_| (200, r#"{"handoffs":[{"id":"h"}],"nextCursor":null}"#.into()));
    let daemon = Daemon::start("owner");
    let result = daemon.send("cloud.owner.handoffs", params(&origin, "owner", json!({})), None);
    assert_eq!(result, Ok(json!([{"id": "h"}])));
    let seen = seen.lock().unwrap();
    assert!(seen[0].line.starts_with("GET /v1/handoffs?limit=100 "));
    assert_eq!(seen[0].header("x-cmux-team").as_deref(), Some("team_1"));
    assert_eq!(seen[0].header("x-stack-refresh-token"), None);
}

/// The app's `CloudAccountAPI` through the daemon: the route under Cloud's mount, the session in
/// both of its headers, and a refusal answered as its status and body (the app reads it).
#[test]
fn an_account_route_answers_its_status_and_body_through_the_daemon() {
    let (origin, seen) = fake(|seen| {
        if seen.line.starts_with("PUT ") {
            (403, r#"{"error":{"code":"inference.team_admin_required","message":"no"}}"#.into())
        } else {
            (200, r#"{"state":"included"}"#.into())
        }
    });
    let daemon = Daemon::start("account");
    let api = format!("{origin}/v1/cloud/v2");
    let read = json!({"method": "GET", "path": "v1/model-route/inference"});
    let result = daemon.send("cloud.owner.account", params(&api, "owner", read), Some("acct-1"));
    assert_eq!(result.unwrap()["value"], json!({"status": 200, "body": r#"{"state":"included"}"#}));
    let write = json!({"method": "PUT", "path": "v1/model-route/retention",
        "body_json": r#"{"team_enabled":true}"#});
    let result = daemon.send("cloud.owner.account", params(&api, "owner", write), Some("acct-2"));
    let refused = r#"{"error":{"code":"inference.team_admin_required","message":"no"}}"#;
    assert_eq!(result.unwrap()["value"], json!({"status": 403, "body": refused}));
    let seen = seen.lock().unwrap();
    assert!(seen[0].line.starts_with("GET /v1/cloud/v2/v1/model-route/inference "));
    assert!(seen[1].line.starts_with("PUT /v1/cloud/v2/v1/model-route/retention "));
    assert_eq!(seen[1].body, br#"{"team_enabled":true}"#);
    for request in seen.iter() {
        assert_eq!(request.header("authorization").as_deref(), Some("Bearer secret-access"));
        assert_eq!(request.header("x-cmux-account-token").as_deref(), Some("secret-access"));
        assert_eq!(request.header("x-cmux-team").as_deref(), Some("team_1"));
        assert_eq!(request.header("x-stack-refresh-token"), None);
    }
}

/// The app reads its flags before sign-in: `cloud.owner.flags` alone takes an empty access token
/// and sends no Authorization; every other call still refuses one before any request.
#[test]
fn only_the_feature_flags_run_signed_out_and_send_no_authorization() {
    let (origin, seen) = fake(|_| (200, r#"{"env":"production","flags":{}}"#.into()));
    let daemon = Daemon::start("flags");
    let mut signed_out = params(
        &origin,
        "owner",
        json!({"route": "evaluate", "body_json": r#"{"installId":"i-1"}"#}),
    );
    signed_out["access_token"] = json!("");
    let result = daemon.send("cloud.owner.flags", signed_out.clone(), Some("flags-1"));
    assert_eq!(
        result.unwrap()["value"],
        json!({"status": 200, "body": r#"{"env":"production","flags":{}}"#})
    );
    let signed_in = params(&origin, "owner", json!({"route": "events", "body": {"events": []}}));
    daemon.send("cloud.owner.flags", signed_in, Some("flags-2")).unwrap();
    for operation in ["cloud.owner.account", "cloud.owner.handoffs", "cloud.owner.op"] {
        let mut empty = signed_out.clone();
        empty["args"] = json!({"method": "GET", "path": "v1/account/usage"});
        let (code, _, _) = daemon.send(operation, empty, Some("empty-1")).unwrap_err();
        assert_eq!(code, "validation.invalid", "{operation}");
    }
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2, "only the two flags calls reached the API");
    assert!(seen[0].line.starts_with("POST /v1/flags/evaluate "));
    assert_eq!(seen[0].header("authorization"), None);
    assert_eq!(seen[0].body, br#"{"installId":"i-1"}"#);
    assert!(seen[1].line.starts_with("POST /v1/flags/events "));
    assert_eq!(seen[1].header("authorization").as_deref(), Some("Bearer secret-access"));
    for request in seen.iter() {
        assert_eq!(request.header("x-cmux-team"), None);
        assert_eq!(request.header("x-stack-refresh-token"), None);
    }
}

#[test]
fn a_keyed_start_sends_the_decoded_key_as_the_body_only() {
    let (origin, seen) =
        fake(|_| (200, r#"{"ok":true,"value":{"personInstance":"run-2"}}"#.into()));
    let daemon = Daemon::start("keyed");
    let key = b"person-key-line\n";
    let mut request = params(&origin, "owner", json!({"machine": VM, "key_length": key.len()}));
    request["key_base64"] = json!(base64::engine::general_purpose::STANDARD.encode(key));
    let result = daemon.send("cloud.owner.acpmux_keyed_start", request, Some("keyed-1")).unwrap();
    assert_eq!(result["value"], json!({"personInstance": "run-2"}));
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].body, key);
    assert!(!seen[0].line.contains("person-key"));
}

#[test]
fn a_preview_refresh_goes_through_the_platform_client() {
    let catalog = r#"{"machine":"vm_abc","listening":[3000],"previews":[],"unavailable":[]}"#;
    let (origin, seen) = fake(move |_| (200, catalog.into()));
    let daemon = Daemon::start("previews");
    let result = daemon
        .send(
            "cloud.previews.refresh",
            params(&origin, "worker", json!({"machine": "vm_abc"})),
            Some("refresh-1"),
        )
        .unwrap();
    assert_eq!(result["value"]["listening"], json!([3000]));
    assert!(
        seen.lock().unwrap()[0]
            .line
            .starts_with("POST /v1/cloud/machines/vm_abc/previews/refresh ")
    );
}

#[test]
fn share_with_me_puts_the_grant_through_the_platform_client() {
    let access = r#"{"machineId":"vm_team","creator":"user_owner","chatStart":"granted","canShare":true,"grants":["user_me"]}"#;
    let (origin, seen) = fake(move |_| (200, access.into()));
    let daemon = Daemon::start("chat-grants");
    let result = daemon
        .send(
            "cloud.machine.share_chat",
            params(&origin, "worker", json!({"machine": "vm_team", "user": "user_me", "me": true})),
            Some("share-1"),
        )
        .unwrap();
    assert_eq!(result["value"]["chatStart"], "granted");
    assert!(
        seen.lock().unwrap()[0].line.starts_with("PUT /v1/machines/vm_team/chat-grants/user_me ")
    );
    let read = daemon
        .send(
            "cloud.machine.chat_access",
            params(&origin, "worker", json!({"machine": "vm_team"})),
            None,
        )
        .unwrap();
    assert_eq!(read["canShare"], true);
}

#[test]
fn an_artifacts_read_goes_through_the_daemon_with_the_bearer_only_to_the_platform() {
    let (origin, seen) = fake(|_| (200, r#"{"entries":[]}"#.into()));
    let daemon = Daemon::start("artifacts");
    let result = daemon
        .send(
            "cloud.artifacts.read",
            params(&origin, "worker", json!({"route": "tree", "ref": "main", "path": "a b"})),
            None,
        )
        .unwrap();
    let answer = if result.get("value").is_some() { &result["value"] } else { &result };
    assert_eq!(answer["status"], 200);
    assert_eq!(answer["content_type"], "application/json");
    let body = base64::engine::general_purpose::STANDARD
        .decode(answer["body_base64"].as_str().unwrap())
        .unwrap();
    assert_eq!(body, br#"{"entries":[]}"#);
    {
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert!(
            seen[0].line.starts_with("GET /v1/artifacts/tree?ref=main&path=a+b "),
            "{}",
            seen[0].line
        );
        assert_eq!(seen[0].header("authorization").as_deref(), Some("Bearer secret-access"));
        assert_eq!(seen[0].header("x-stack-refresh-token"), None);
        assert_eq!(seen[0].header("cookie"), None);
    }

    // Bad params are the caller's (400 artifacts.invalid_params), not a transport failure.
    let (code, _, details) = daemon
        .send(
            "cloud.artifacts.read",
            params(&origin, "worker", json!({"route": "history", "limit": 0})),
            None,
        )
        .unwrap_err();
    assert_eq!(code, "operation.failed");
    let failure = &details["extra"]["failure"];
    assert_eq!(failure["kind"], "http");
    assert_eq!(failure["status"], 400);
    assert_eq!(failure["code"], "artifacts.invalid_params");

    // Stack auth (classic Cloud) has no artifacts: 501, nothing sent.
    let (_, _, details) = daemon
        .send("cloud.artifacts.read", params(&origin, "stack", json!({"route": "tree"})), None)
        .unwrap_err();
    assert_eq!(details["extra"]["failure"]["status"], 501);

    // A plain-http origin that is not loopback never gets the bearer.
    let refused = daemon
        .send(
            "cloud.artifacts.read",
            params("http://example.com", "worker", json!({"route": "tree"})),
            None,
        )
        .unwrap_err();
    assert_eq!(refused.0, "operation.failed");
    let text = format!("{} {}", refused.1, refused.2);
    assert!(!text.contains("secret-access"), "{text}");
    assert_eq!(seen.lock().unwrap().len(), 1);
}

#[test]
fn a_classic_machine_exec_is_refused_before_any_request() {
    let (origin, seen) = fake(|_| (200, r#"{"exitCode":0,"stdout":"ok","stderr":""}"#.into()));
    let daemon = Daemon::start("machine");
    let (code, _, details) = daemon
        .send(
            "cloud.machine.io",
            params(
                &origin,
                "stack",
                json!({"op": "exec", "machine": "m1", "command": "true", "timeout_ms": 1000}),
            ),
            Some("exec-1"),
        )
        .unwrap_err();
    assert_eq!(code, "operation.failed");
    assert_eq!(details["extra"]["failure"]["status"], 501);
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn a_refusal_names_its_kind_and_never_carries_a_credential_back() {
    let (origin, _seen) = fake(|_| {
        let body =
            r#"{"error":{"code":"vm_busy","message":"echo secret-access and secret-refresh"}}"#;
        (409, body.into())
    });
    let daemon = Daemon::start("refusal");
    let (code, message, details) =
        daemon.send("cloud.owner.handoffs", params(&origin, "owner", json!({})), None).unwrap_err();
    assert_eq!(code, "operation.failed");
    assert_eq!(details["operation"], "cloud.owner.handoffs");
    assert_eq!(details["reason"], "http");
    let failure = &details["extra"]["failure"];
    assert_eq!(failure["kind"], "http");
    assert_eq!(failure["status"], 409);
    assert_eq!(failure["code"], "vm_busy");
    let text = format!("{message} {details}");
    assert!(!text.contains("secret-access") && !text.contains("secret-refresh"), "{text}");
    assert!(text.contains("[redacted]"), "{text}");
}

#[test]
fn a_request_that_is_not_a_call_runs_nothing_and_echoes_nothing() {
    let (origin, seen) = fake(|_| (200, "{}".into()));
    let daemon = Daemon::start("invalid");

    let mut no_token = params(&origin, "stack", json!({}));
    no_token["access_token"] = json!("   ");
    let (code, _, _) = daemon.send("cloud.owner.handoffs", no_token, None).unwrap_err();
    assert_eq!(code, "validation.invalid");

    let mut bad_key = params(&origin, "owner", json!({}));
    bad_key["key_base64"] = json!("%%%%");
    let (code, message, details) =
        daemon.send("cloud.owner.acpmux_keyed_start", bad_key, Some("bad-key")).unwrap_err();
    assert_eq!(code, "validation.invalid");
    assert!(!format!("{message} {details}").contains("%%%%"));

    let open = params(&origin, "owner", json!({"session": "s-1", "machine": VM}));
    let (code, _, _) = daemon.send("cloud.owner.handoff_open", open, None).unwrap_err();
    assert_eq!(code, "validation.invalid", "a mutation needs its idempotency key");
    assert!(seen.lock().unwrap().is_empty());

    // A param the operation does not name is dropped unread: the call runs and
    // the value is never sent on.
    let mut unknown = params(&origin, "owner", json!({}));
    unknown["extra_field"] = json!("secret-extra");
    let _ = daemon.send("cloud.owner.handoffs", unknown, None);
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 1, "the call ran once");
    let sent = seen
        .iter()
        .map(|s| format!("{} {} {}", s.line, s.headers, String::from_utf8_lossy(&s.body)))
        .collect::<String>();
    assert!(!sent.contains("secret-extra"), "{sent}");
}

/// Every file under `root`, read whole.
fn files(root: &std::path::Path) -> Vec<(PathBuf, Vec<u8>)> {
    let mut found = Vec::new();
    let mut dirs = vec![root.to_path_buf()];
    while let Some(dir) = dirs.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                dirs.push(path);
            } else if let Ok(bytes) = std::fs::read(&path) {
                found.push((path, bytes));
            }
        }
    }
    found
}

#[test]
fn no_record_or_log_of_the_daemon_holds_a_credential() {
    let (origin, seen) = fake(|seen| {
        if seen.line.starts_with("GET") {
            (200, r#"{"handoffs":[{"id":"h"}],"nextCursor":null}"#.into())
        } else {
            (409, r#"{"error":{"code":"vm_busy","message":"echo secret-access"}}"#.into())
        }
    });
    let daemon = Daemon::start("records");
    let handoffs = params(&origin, "owner", json!({}));
    assert!(daemon.send("cloud.owner.handoffs", handoffs, None).is_ok());
    let open = params(&origin, "owner", json!({"session": "s-1", "machine": VM}));
    assert!(daemon.send("cloud.owner.handoff_open", open, Some("records-1")).is_err());
    let mut keyed = params(&origin, "owner", json!({"machine": VM, "key_length": 10}));
    keyed["key_base64"] = json!(base64::engine::general_purpose::STANDARD.encode(b"secret-key"));
    let _ = daemon.send("cloud.owner.acpmux_keyed_start", keyed, Some("records-2"));
    assert_eq!(seen.lock().unwrap().len(), 3, "every call reached the API");
    let written = files(&daemon.state);
    assert!(!written.is_empty(), "the daemon keeps durable state");
    for (path, bytes) in written {
        let text = String::from_utf8_lossy(&bytes);
        for secret in ["secret-access", "secret-refresh", "secret-key", "c2VjcmV0LWtleQ"] {
            assert!(!text.contains(secret), "{} holds {secret}", path.display());
        }
    }
}

#[test]
fn many_in_flight_handoff_waits_do_not_hit_busy_or_block_short_owner_calls() {
    // Hold more concurrent long-polls than the old 32/64 thread caps on the shared async runtime,
    // and verify that a short owner call still completes immediately and every wait succeeds.
    // Several on each connection, as the app sends them: the daemon serves 64 connections at once.
    const CONCURRENT_WAITS: usize = 70;
    const CONNECTIONS: usize = 10;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let wait_origin = format!("http://{}", listener.local_addr().unwrap());
    let (entered_tx, entered_rx) = std::sync::mpsc::channel();
    let release = Arc::new((Mutex::new(false), std::sync::Condvar::new()));
    let server_release = Arc::clone(&release);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let entered_tx = entered_tx.clone();
            let release = Arc::clone(&server_release);
            std::thread::spawn(move || {
                let mut chunk = [0_u8; 4096];
                let _ = stream.read(&mut chunk);
                let _ = entered_tx.send(());
                let (lock, cvar) = &*release;
                let mut guard = lock.lock().unwrap();
                while !*guard {
                    let (g, timeout) = cvar.wait_timeout(guard, Duration::from_secs(10)).unwrap();
                    guard = g;
                    if timeout.timed_out() {
                        break;
                    }
                }
                let text = r#"{"handoff":{"id":"ho_0123456789abcdef0123","version":4}}"#;
                let _ = stream.write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{text}",
                        text.len()
                    )
                    .as_bytes(),
                );
            });
        }
    });

    let (short_origin, _) =
        fake(|_| (200, r#"{"handoffs":[{"id":"h"}],"nextCursor":null}"#.into()));
    let daemon = Daemon::start("async-runtime-no-cap");

    let mut connections = Vec::with_capacity(CONNECTIONS);
    for _ in 0..CONNECTIONS {
        let mut stream = std::os::unix::net::UnixStream::connect(&daemon.socket).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        for id in 0..CONCURRENT_WAITS / CONNECTIONS {
            let args = json!({"id": "ho_0123456789abcdef0123", "after": 0, "timeoutMs": 5000});
            let mut params = params(&wait_origin, "owner", args);
            params["machine"] = json!("current");
            params["session"] = json!("current");
            let request = json!({"protocol": "cmux.protocol/2", "type": "request",
                "id": id.to_string(), "operation": "cloud.owner.handoff_wait", "params": params});
            stream.write_all(format!("{request}\n").as_bytes()).unwrap();
        }
        connections.push(std::io::BufReader::new(stream));
    }

    for i in 0..CONCURRENT_WAITS {
        entered_rx
            .recv_timeout(Duration::from_secs(10))
            .unwrap_or_else(|e| panic!("wait {i}/{CONCURRENT_WAITS} did not reach fake API: {e}"));
    }

    let short =
        daemon.send("cloud.owner.handoffs", params(&short_origin, "owner", json!({})), None);
    assert_eq!(short, Ok(json!([{"id": "h"}])));

    {
        let (lock, cvar) = &*release;
        *lock.lock().unwrap() = true;
        cvar.notify_all();
    }
    for connection in connections {
        for line in connection.lines().take(CONCURRENT_WAITS / CONNECTIONS) {
            let reply: Value = serde_json::from_str(&line.unwrap()).unwrap();
            assert_eq!(reply["result"]["handoff"]["version"], 4, "{reply}");
        }
    }
}

#[test]
fn read_ops_keep_raw_body_for_default_and_non_vm_calls_even_with_backend_header() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let mut stream = stream;
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).unwrap_or(0);
            let raw = String::from_utf8_lossy(&buf[..n]);
            let line = raw.lines().next().unwrap_or_default();
            let body = if line.contains("/v1/handoffs") {
                r#"{"handoffs":[{"id":"h1"}],"nextCursor":null}"#
            } else {
                r#"{"team":"team_1","mesh":"mesh_1","ipv4_cidr":"10.0.0.0/24"}"#
            };
            let reply = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nx-cmux-resolved-cloud-backend: v3\r\nx-cmux-cloud-cohort-reason: header_override\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(reply.as_bytes());
        }
    });

    let daemon = Daemon::start("read-op-contract");
    let expected_net = json!([{
        "id": "team_1",
        "meshId": "mesh_1",
        "cidr": "10.0.0.0/24",
        "cidrV6": null,
        "scope": "team",
    }]);

    // 1) Non-VM read op (`cloud.owner.handoffs`) returns raw JSON array even when `cloud_backend`
    //    was passed AND upstream sets `X-Cmux-Resolved-Cloud-Backend: v3`.
    let mut non_vm_params = params(&origin, "owner", json!({}));
    non_vm_params["cloud_backend"] = json!("v3");
    let non_vm = daemon.send("cloud.owner.handoffs", non_vm_params, None);
    assert_eq!(non_vm, Ok(json!([{"id": "h1"}])));

    // 2) Default VM read op (`cloud.vm.networks` with no `cloud_backend` override) returns raw
    //    JSON body even when upstream sets `X-Cmux-Resolved-Cloud-Backend: v3`.
    let default_vm = daemon.send("cloud.vm.networks", params(&origin, "worker", json!({})), None);
    assert_eq!(default_vm, Ok(expected_net.clone()));

    // 3) Debug non-prod VM read op with explicit `cloud_backend: "v1"` wraps with diagnostics.
    // The stand-in names `v3` as the backend that answered, whatever was asked: this checks that
    // its answer is passed on, not which backend is right.
    let mut v1_vm_params = params(&origin, "worker", json!({}));
    v1_vm_params["cloud_backend"] = json!("v1");
    let v1_vm = daemon.send("cloud.vm.networks", v1_vm_params, None).unwrap();
    assert_eq!(v1_vm["__cmux_cloud_api_envelope"], json!(true));
    assert_eq!(v1_vm["value"], expected_net);
    assert_eq!(v1_vm["cloud_backend_diagnostics"]["resolved_backend"], json!("v3"));

    // 4) The same op with `cloud_backend: "v3"` has no route there: the caller is told so.
    let mut v3_vm_params = params(&origin, "worker", json!({}));
    v3_vm_params["cloud_backend"] = json!("v3");
    let refused = daemon.send("cloud.vm.networks", v3_vm_params, None).unwrap_err();
    assert!(refused.1.contains("not available on Cloud v3 yet"), "{refused:?}");
}

/// A client may write any `cloud_backend` beside any address: the daemon keeps it for a
/// development address only, and never for production.
#[test]
fn the_daemon_drops_a_backend_named_for_a_production_address() {
    let operation: ResourceOperation = serde_json::from_value(json!("cloud.vm.networks")).unwrap();
    let kept = |api: &str| {
        let mut fields = params(api, "worker", json!({}));
        fields["cloud_backend"] = json!("v1");
        calls::parse(operation, fields.as_object().unwrap()).unwrap().0.cloud_backend
    };
    for api in ["https://cloud-api.cmux.dev", " https://vm.cmux.dev. ", "https://api.cmux.com"] {
        assert_eq!(kept(api), None, "{api}");
    }
    assert_eq!(kept("https://vm-staging.cmux.dev").as_deref(), Some("v1"));
    // v3 has no route for this call: refused at every address, never sent on without the choice.
    for api in ["https://cloud-api.cmux.dev", "https://vm-staging.cmux.dev"] {
        let mut fields = params(api, "worker", json!({}));
        fields["cloud_backend"] = json!("v3");
        let refused = calls::parse(operation, fields.as_object().unwrap()).unwrap_err();
        assert!(refused.message.contains("not available on Cloud v3 yet"), "{api}");
    }
}
