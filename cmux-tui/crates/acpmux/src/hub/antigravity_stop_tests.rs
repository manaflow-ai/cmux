use super::*;

/// The first lines of a real `agy acp` log (agy 1.5.27).
const LOG: &str = "I1209 23:45:39.975952       1 serve.go:30] Starting ACP server (pid 5328, worker=false, isJetski=false)\n\
I1209 23:45:40.012945      20 server.go:1478] Language server listening on random port at 60092 for HTTPS (gRPC)\n\
I1209 23:45:40.013460      20 server.go:1486] Language server listening on random port at 60093 for HTTP\n";

#[test]
fn the_http_port_is_the_one_agy_logged_for_http() {
    assert_eq!(port_in_log(LOG), Some(60093));
    assert_eq!(port_in_log("I1209 serve.go:30] Starting ACP server (pid 5328)\n"), None);
}

#[test]
fn the_log_is_the_newest_one_of_that_process() {
    let dir = tempfile::tempdir().unwrap();
    let write = |name: &str, port: u16| {
        let text = format!("x] Language server listening on random port at {port} for HTTP\n");
        std::fs::write(dir.path().join(name), text).unwrap();
    };
    write("acp-server-20261201_100000-5328.log", 1111);
    write("acp-server-20261209_234539-5328.log", 60093);
    write("acp-server-20261209_234539-15328.log", 2222);
    write("cli-20261209_234539.log", 3333);
    assert_eq!(http_port(dir.path(), 5328), Some(60093));
    assert_eq!(http_port(dir.path(), 15328), Some(2222));
    assert_eq!(http_port(dir.path(), 77), None);
}

#[test]
fn only_a_200_status_line_took_it() {
    assert!(answered_ok(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"));
    assert!(!answered_ok(
        b"HTTP/1.0 400 Bad Request\r\n\r\nClient sent an HTTP request to an HTTPS server."
    ));
    assert!(!answered_ok(b"\x15\x03\x01\x00\x02\x02"));
    assert!(!answered_ok(b""));
}

/// A loopback server that answers like agy's language server: the main-only cancel reaches it
/// with the conversation id and `killBackgroundTasks: false`.
#[tokio::test]
async fn the_cancel_names_one_conversation_and_spares_background_work() {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let served = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut got = Vec::new();
        let mut buf = [0u8; 1024];
        while !String::from_utf8_lossy(&got).contains("killBackgroundTasks") {
            let n = socket.read(&mut buf).await.unwrap();
            if n == 0 {
                break;
            }
            got.extend_from_slice(&buf[..n]);
        }
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}").await.unwrap();
        String::from_utf8_lossy(&got).into_owned()
    });
    let dir = tempfile::tempdir().unwrap();
    let log = format!("x] Language server listening on random port at {port} for HTTP\n");
    std::fs::write(dir.path().join("acp-server-20261210_000000-4242.log"), log).unwrap();
    assert_eq!(
        cancel_one(vec![dir.path().to_path_buf()], 4242, "c-1").await,
        Ok(MainOnlyOutcome::Stopped(port))
    );
    let request = served.await.unwrap();
    assert!(request.starts_with(&format!("POST {CANCEL_ONE} HTTP/1.1\r\n")));
    assert!(request.contains("\"cascadeId\":\"c-1\""));
    assert!(request.contains("\"killBackgroundTasks\":false"));
}

#[test]
fn already_canceling_reply_is_recognized_and_refusals_keep_detail() {
    let already = b"HTTP/1.1 412 Precondition Failed\r\nContent-Type: application/json\r\n\r\n        {\"code\":\"failed_precondition\",\"message\":\"executor is already canceling\"}";
    assert_eq!(parse_reply(already), CancelReply::AlreadyCanceling);

    let british = b"HTTP/1.1 409 Conflict\r\n\r\nexecutor is already cancelling";
    assert_eq!(parse_reply(british), CancelReply::AlreadyCanceling);

    let refused = b"HTTP/1.1 400 Bad Request\r\n\r\ninvalid cascade id";
    assert_eq!(
        parse_reply(refused),
        CancelReply::Refused("HTTP 400: invalid cascade id".to_owned())
    );
}

/// Real `agy` answers a second `CancelCascadeInvocation` with a Connect precondition error
/// ("executor is already canceling") over HTTP/1.1 without necessarily closing the socket first.
#[tokio::test]
async fn already_canceling_response_over_keepalive_counts_as_main_only() {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (done_tx, done_rx) = tokio::sync::oneshot::channel::<()>();
    let served = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut got = Vec::new();
        let mut buf = [0u8; 1024];
        while !String::from_utf8_lossy(&got).contains("killBackgroundTasks") {
            let n = socket.read(&mut buf).await.unwrap();
            if n == 0 {
                break;
            }
            got.extend_from_slice(&buf[..n]);
        }
        let body = r#"{"code":"failed_precondition","message":"executor is already canceling"}"#;
        let reply = format!(
            "HTTP/1.1 412 Precondition Failed\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        socket.write_all(reply.as_bytes()).await.unwrap();
        // Hold the socket open until the client finishes reading via Content-Length.
        let _ = done_rx.await;
    });
    let dir = tempfile::tempdir().unwrap();
    let log = format!("x] Language server listening on random port at {port} for HTTP\n");
    std::fs::write(dir.path().join("acp-server-20261213_000000-4243.log"), log).unwrap();
    let outcome = tokio::time::timeout(
        Duration::from_secs(2),
        cancel_one(vec![dir.path().to_path_buf()], 4243, "c-1"),
    )
    .await
    .expect("must not wait for EOF once Content-Length body arrived");
    assert_eq!(outcome, Ok(MainOnlyOutcome::AlreadyCanceling(port)));
    let _ = done_tx.send(());
    served.await.unwrap();
}

#[test]
fn parse_reply_rejects_already_canceling_on_non_precondition_statuses() {
    for raw in [
        b"HTTP/1.1 500 Internal Server Error\r\n\r\nexecutor is already canceling".as_slice(),
        b"HTTP/1.1 404 Not Found\r\n\r\nexecutor is already canceling".as_slice(),
        b"HTTP/1.1 401 Unauthorized\r\n\r\nexecutor is already canceling".as_slice(),
        b"HTTP/1.1 403 Forbidden\r\n\r\nexecutor is already canceling".as_slice(),
        b"NOT-HTTP\r\n\r\nexecutor is already canceling".as_slice(),
    ] {
        assert!(
            matches!(parse_reply(raw), CancelReply::Refused(_)),
            "must refuse non-precondition reply: {:?}",
            String::from_utf8_lossy(raw)
        );
    }
    assert!(response_complete(
        b"HTTP/1.1 412 Precondition Failed\r\nTransfer-Encoding: chunked\r\n\r\n1c\r\nexecutor is already canceling\r\n0\r\n\r\n"
    ));
    assert!(!response_complete(
        b"HTTP/1.1 412 Precondition Failed\r\nTransfer-Encoding: chunked\r\n\r\n1c\r\nexecutor is already canceling\r\n"
    ));
}

#[tokio::test]
async fn chunked_already_canceling_response_completes_over_keepalive() {
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (done_tx, done_rx) = tokio::sync::oneshot::channel::<()>();
    let served = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut got = Vec::new();
        let mut buf = [0u8; 1024];
        while !String::from_utf8_lossy(&got).contains("killBackgroundTasks") {
            let n = socket.read(&mut buf).await.unwrap();
            if n == 0 {
                break;
            }
            got.extend_from_slice(&buf[..n]);
        }
        let body = r#"{"code":"failed_precondition","message":"executor is already canceling"}"#;
        let reply = format!(
            "HTTP/1.1 412 Precondition Failed\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{body}\r\n0\r\n\r\n",
            body.len()
        );
        socket.write_all(reply.as_bytes()).await.unwrap();
        let _ = done_rx.await;
    });
    let dir = tempfile::tempdir().unwrap();
    let log = format!("x] Language server listening on random port at {port} for HTTP\n");
    std::fs::write(dir.path().join("acp-server-20261213_000000-4244.log"), log).unwrap();
    let outcome = tokio::time::timeout(
        Duration::from_secs(2),
        cancel_one(vec![dir.path().to_path_buf()], 4244, "c-1"),
    )
    .await
    .expect("must not wait for EOF once chunked body terminated");
    assert_eq!(outcome, Ok(MainOnlyOutcome::AlreadyCanceling(port)));
    let _ = done_tx.send(());
    served.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn sleep_grace_until_extends_once_when_stall_event_occurred() {
    let grace = Duration::from_secs(5);
    let started = tokio::time::Instant::now();
    super::super::sleep_grace_until_with(started, started + grace, grace, |_| false).await;
    assert_eq!(started.elapsed(), grace);

    let started = tokio::time::Instant::now();
    super::super::sleep_grace_until_with(started, started + grace, grace, |_| true).await;
    assert_eq!(started.elapsed(), grace * 2);
}

#[test]
fn http_port_in_dirs_searches_isolated_home_before_default_store() {
    let isolated_logs = tempfile::tempdir().unwrap();
    let default_logs = tempfile::tempdir().unwrap();
    let write = |dir: &Path, name: &str, port: u16| {
        let text = format!("x] Language server listening on random port at {port} for HTTP\n");
        std::fs::write(dir.join(name), text).unwrap();
    };
    write(isolated_logs.path(), "acp-server-20261218_000001-9001.log", 51001);
    write(default_logs.path(), "acp-server-20261218_000001-9002.log", 52002);
    write(default_logs.path(), "acp-server-20261218_000002-9001.log", 59999);

    let dirs = vec![isolated_logs.path().to_path_buf(), default_logs.path().to_path_buf()];
    assert_eq!(
        http_port_in_dirs(&dirs, 9001),
        Some(51001),
        "isolated HOME log folder must take precedence over default store"
    );
    assert_eq!(
        http_port_in_dirs(&dirs, 9002),
        Some(52002),
        "falls back to default store when pid log is not in isolated folder"
    );
    assert_eq!(http_port_in_dirs(&dirs, 9003), None);
}

#[tokio::test]
async fn agy_log_dirs_resolves_isolated_home_from_session_profile_before_default() {
    let isolated = tempfile::tempdir().unwrap();
    let default_store = tempfile::tempdir().unwrap();
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {
            "antigravity": {
                "kind": "acp",
                "argv": ["agy", "acp"],
                "env": {"HOME": isolated.path()}
            }
        },
        "defaultHarness": "antigravity",
        "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = Box::new(crate::store::MemoryStore::default());
    let hub = Hub::new(cfg, store);
    let mut homes = hub.harness_homes();
    homes.antigravity = default_store.path().to_path_buf();
    hub.set_harness_homes(homes);

    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "agy-isolated-stop",
        "name": "agy-isolated-stop",
        "harness": "antigravity",
        "family": "antigravity",
        "cwd": isolated.path(),
        "status": "ready",
        "createdAt": 1,
        "updatedAt": 1
    }))
    .unwrap();
    let session = hub.make_session(meta);
    let log_dirs = hub.agy_log_dirs(&session).await;
    assert_eq!(
        log_dirs.first(),
        Some(&isolated.path().join(".gemini/antigravity-cli/log")),
        "expected isolated HOME log dir first: {log_dirs:?}"
    );
    assert_eq!(
        log_dirs.get(1),
        Some(&default_store.path().join("log")),
        "expected default store log dir second: {log_dirs:?}"
    );
}
