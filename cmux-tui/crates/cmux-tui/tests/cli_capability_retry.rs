//! The public client's capability hello is before its resource command. A
//! dropped hello must heal the connection without declaring the unsent command
//! outcome unknown.
#![cfg(unix)]
use cmux_tui_core::platform::transport;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::process::Command;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[test]
fn newtab_agent_identity_retries_a_dropped_capability_hello() {
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("cmux-hello-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("mux.sock");
    let listener = transport::listen(&socket).unwrap();
    let worker = std::thread::spawn(move || {
        let mut seen = Vec::new();
        for attempt in 0..2 {
            let mut stream = listener.accept().unwrap();
            // The cleanup connection may already be closed before it is accepted.
            if stream.set_read_timeout(Some(Duration::from_secs(5))).is_err() {
                return seen;
            }
            let mut reader = BufReader::new(stream.try_clone_box().unwrap());
            let mut line = String::new();
            // A cleanup connection unblocks accept if the unfixed client exits.
            if reader.read_line(&mut line).unwrap() == 0 {
                return seen;
            }
            let hello: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(hello["cmd"], "set-client-info", "{hello}");
            seen.push(hello.clone());
            if attempt == 0 {
                continue;
            }
            writeln!(stream, "{}", json!({"id":hello["id"],"ok":true,"data":{}})).unwrap();
            stream.flush().unwrap();
            line.clear();
            reader.read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            seen.push(request.clone());
            writeln!(
                stream,
                "{}",
                json!({"protocol":"cmux.protocol/2","type":"response",
                "id":request["id"],"ok":true,"result":[]})
            )
            .unwrap();
            stream.flush().unwrap();
        }
        seen
    });
    let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .args(["--json", "--socket"])
        .arg(&socket)
        .args(["tab", "list"])
        .env("CMUX_TEST_RETRY_BACKOFF_MS", "1")
        .env_remove("CMUX_CLI_NO_RETRY")
        .env_remove("CMUX_TUI_SOCKET")
        .output()
        .unwrap();
    drop(transport::connect(&socket));
    let seen = worker.join().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
    assert!(
        output.status.success(),
        "dropped hello was not retried: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(seen.len(), 3, "two hellos and one resource command: {seen:?}");
    assert_eq!(seen[2]["operation"], "tab.list");
    assert_eq!(serde_json::from_slice::<Value>(&output.stdout).unwrap(), json!([]));
}

#[test]
fn refused_capability_hello_keeps_transport_exit_code() {
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir =
        std::env::temp_dir().join(format!("cmux-refused-hello-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("mux.sock");
    let listener = transport::listen(&socket).unwrap();
    let worker = std::thread::spawn(move || {
        let mut stream = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone_box().unwrap());
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        let hello: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(hello["cmd"], "set-client-info", "{hello}");
        writeln!(stream, "{}", json!({"type":"refused","reason":"connection limit"})).unwrap();
        stream.flush().unwrap();
    });
    let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .args(["--json", "--socket"])
        .arg(&socket)
        .args(["tab", "list"])
        .env("CMUX_CLI_NO_RETRY", "1")
        .env_remove("CMUX_TUI_SOCKET")
        .output()
        .unwrap();
    worker.join().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
    assert_eq!(output.status.code(), Some(3), "{}", String::from_utf8_lossy(&output.stderr));
    assert!(output.stdout.is_empty());
    let error: Value = serde_json::from_slice(&output.stderr).unwrap();
    assert_eq!(error["code"], "session.busy", "{error}");
}

#[test]
fn newtab_agent_identity_keeps_old_daemon_reads_after_hello_rejection() {
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("cmux-old-hello-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("mux.sock");
    let listener = transport::listen(&socket).unwrap();
    let worker = std::thread::spawn(move || {
        let mut stream = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader = BufReader::new(stream.try_clone_box().unwrap());
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        let hello: Value = serde_json::from_str(&line).unwrap();
        writeln!(stream, "{}", json!({"id":hello["id"],"ok":false,"error":"unknown command"}))
            .unwrap();
        stream.flush().unwrap();
        line.clear();
        if reader.read_line(&mut line).unwrap() == 0 {
            return;
        }
        let request: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(request["operation"], "tab.list");
        writeln!(
            stream,
            "{}",
            json!({"protocol":"cmux.protocol/2","type":"response",
            "id":request["id"],"ok":true,"result":[]})
        )
        .unwrap();
        stream.flush().unwrap();
    });
    let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .args(["--json", "--socket"])
        .arg(&socket)
        .args(["tab", "list"])
        .env_remove("CMUX_TUI_SOCKET")
        .output()
        .unwrap();
    worker.join().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
    assert!(
        output.status.success(),
        "optional hello blocked old daemon: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(serde_json::from_slice::<Value>(&output.stdout).unwrap(), json!([]));
}

/// From a cmux terminal (`CMUX_WORKSPACE_ID` set), `workspace create` and
/// `agents workspace create` (the MCP `agents_workspace_create` grammar)
/// against a daemon without `workspace-created-by-v1` send no `created_by`,
/// which that daemon would refuse as an unknown field.
#[test]
fn workspace_create_drops_created_by_for_an_old_daemon() {
    use std::sync::{Arc, Mutex};
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir =
        std::env::temp_dir().join(format!("cmux-old-created-by-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("mux.sock");
    let listener = transport::listen(&socket).unwrap();
    let creates = Arc::new(Mutex::new(Vec::<Value>::new()));
    let seen = Arc::clone(&creates);
    std::thread::spawn(move || {
        while let Ok(mut stream) = listener.accept() {
            let seen = Arc::clone(&seen);
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone_box().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).is_ok_and(|read| read > 0) {
                    let request: Value = serde_json::from_str(&line).unwrap();
                    line.clear();
                    let reply = match request["cmd"].as_str() {
                        // An older daemon: no `identify` capability list.
                        Some("identify") => {
                            json!({"id": request["id"], "ok": false, "error": "unknown command"})
                        }
                        Some(_) => json!({"id": request["id"], "ok": true, "data": {}}),
                        None => {
                            let result = if request["operation"] == "workspace.create" {
                                seen.lock().unwrap().push(request["params"].clone());
                                json!({"workspace_id": "ws_0123456789abcdef0123456789abcdef"})
                            } else {
                                json!([])
                            };
                            json!({"protocol": "cmux.protocol/2", "type": "response",
                                "id": request["id"], "ok": true, "result": result})
                        }
                    };
                    if writeln!(stream, "{reply}").and_then(|()| stream.flush()).is_err() {
                        return;
                    }
                }
            });
        }
    });
    let creator = "0123456789ABCDEF0123456789ABCDEF";
    for words in [
        &["workspace", "create", "--empty", "--name", "old"][..],
        &["agents", "workspace", "create", "--empty", "--name", "old"][..],
    ] {
        let before = creates.lock().unwrap().len();
        let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
            .args(["--json", "--socket"])
            .arg(&socket)
            .args(words)
            .env("CMUX_WORKSPACE_ID", creator)
            .env("CMUX_CLI_NO_RETRY", "1")
            .env_remove("CMUX_TUI_SOCKET")
            .output()
            .unwrap();
        let sent = creates.lock().unwrap()[before..].to_vec();
        assert_eq!(
            sent.len(),
            1,
            "{words:?} sent no workspace.create: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(sent[0].get("created_by").is_none(), "{words:?} sent created_by: {}", sent[0]);
    }
    std::fs::remove_dir_all(dir).unwrap();
}

/// All four paths report the same status and envelope for a broken reply.
#[test]
fn malformed_replies_have_consistent_status_and_retryability() {
    for (stage, args, expected_request) in [
        (
            "required-capability",
            &["session", "current", "journal", "producer", "list"][..],
            "identify",
        ),
        ("optional-capability", &["tab", "list"][..], "set-client-info"),
        ("operation", &["tab", "list"][..], "tab.list"),
        ("selector", &["workspace", "group", "list", "--room", "Work"][..], "room.list"),
    ] {
        for (reply, code, retryable) in [
            ("not JSON\n", "protocol.invalid", false),
            (
                "{\"protocol\":\"cmux.protocol/2\",\"type\":\"response\"}\n",
                "protocol.invalid",
                false,
            ),
            ("{\"partial\":", "transport.closed", true),
            ("", "transport.closed", true),
        ] {
            for format in ["--json", "--jsonl"] {
                let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
                let dir =
                    std::env::temp_dir().join(format!("cmux-reply-{}-{stamp}", std::process::id()));
                std::fs::create_dir_all(&dir).unwrap();
                let socket = dir.join("mux.sock");
                let listener = transport::listen(&socket).unwrap();
                let worker = std::thread::spawn(move || {
                    let mut stream = listener.accept().unwrap();
                    stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                    let mut reader = BufReader::new(stream.try_clone_box().unwrap());
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap() == 0 {
                        return false;
                    }
                    let mut request: Value = serde_json::from_str(&line).unwrap();
                    if matches!(stage, "operation" | "selector") {
                        assert_eq!(request["cmd"], "set-client-info");
                        writeln!(stream, "{}", json!({"id":request["id"],"ok":true,"data":{}}))
                            .unwrap();
                        stream.flush().unwrap();
                        line.clear();
                        reader.read_line(&mut line).unwrap();
                        request = serde_json::from_str(&line).unwrap();
                        assert_eq!(request["operation"], expected_request);
                    } else {
                        assert_eq!(request["cmd"], expected_request);
                    }
                    stream.write_all(reply.as_bytes()).unwrap();
                    stream.flush().unwrap();
                    true
                });
                let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
                    .args([format, "--socket"])
                    .arg(&socket)
                    .args(args)
                    .env("CMUX_CLI_NO_RETRY", "1")
                    .env_remove("CMUX_TUI_SOCKET")
                    .output()
                    .unwrap();
                // Unblock a listener if command parsing regressed before connecting.
                drop(transport::connect(&socket));
                let saw_request = worker.join().unwrap();
                std::fs::remove_dir_all(dir).unwrap();
                let stderr = String::from_utf8_lossy(&output.stderr);
                assert!(saw_request, "{stage} {format}: no request: {stderr}");
                assert_eq!(output.status.code(), Some(3), "{stage} {format}: {stderr}");
                assert!(output.stdout.is_empty(), "{stage} {format}: false success");
                let error: Value = serde_json::from_slice(&output.stderr).unwrap();
                assert_eq!(error["code"], code, "{stage} {format}: {error}");
                assert_eq!(error["retryable"], retryable, "{stage} {format}: {error}");
                assert!(error["details"].is_object(), "{stage} {format}: {error}");
                assert!(error["message"].is_string(), "{stage} {format}: {error}");
            }
        }
    }
}


/// The last JSON receipt keeps the initial failure and the original replay key,
/// including when the subsequent connection cannot be opened.
#[test]
fn unknown_mutation_receipt_preserves_failure_cause() {
    for (reply, reconnect, expected, retryable) in [
        ("invalid JSON\n", false, "protocol.invalid", false),
        ("{\"protocol\":\"cmux.protocol/2\",\"type\":\"response\"}\n", false, "protocol.invalid", false),
        ("{\"partial\":", false, "transport.closed", true),
        ("", false, "transport.closed", true),
        ("", true, "socket.unreachable", false),
    ] {
        for format in ["--json", "--jsonl"] {
            let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
            let dir = std::env::temp_dir().join(format!("cmux-receipt-{}-{stamp}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let socket = dir.join("mux.sock");
            let server_socket = socket.clone();
            let listener = transport::listen(&socket).unwrap();
            let worker = std::thread::spawn(move || {
                let mut stream = listener.accept().unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut reader = BufReader::new(stream.try_clone_box().unwrap());
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap() == 0 {
                    return false;
                }
                let hello: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(hello["cmd"], "set-client-info");
                writeln!(stream, "{}", json!({"id":hello["id"],"ok":true,"data":{}})).unwrap();
                stream.flush().unwrap();
                line.clear();
                reader.read_line(&mut line).unwrap();
                let request: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(request["operation"], "room.create", "{request}");
                assert_eq!(request["idempotency_key"], "receipt-fixture");
                if reconnect {
                    std::fs::remove_file(server_socket).unwrap();
                }
                stream.write_all(reply.as_bytes()).unwrap();
                stream.flush().unwrap();
                true
            });
            let mut command = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
            command.args([format, "--socket"]).arg(&socket)
                .args(["--idempotency-key", "receipt-fixture", "room", "create", "--name", "Test"])
                .env_remove("CMUX_TUI_SOCKET")
                .env_remove("CMUX_MUX_SOCKET")
                .env_remove("ACPMUX_SESSION_ID")
                .env_remove("CMUX_AGENT_SESSION");
            if reconnect {
                command.env_remove("CMUX_CLI_NO_RETRY").env("CMUX_TEST_RETRY_BACKOFF_MS", "1");
            } else {
                command.env("CMUX_CLI_NO_RETRY", "1");
            }
            let output = command.output().unwrap();
            drop(transport::connect(&socket));
            let saw_request = worker.join().unwrap();
            std::fs::remove_dir_all(dir).unwrap();
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert!(saw_request, "{format}: {stderr}");
            assert_eq!(output.status.code(), Some(3), "{format}: {stderr}");
            assert!(output.stdout.is_empty(), "{format}: false success");
            let records: Vec<Value> = stderr.lines()
                .map(|line| serde_json::from_str(line).unwrap()).collect();
            assert_eq!(records.len(), 2, "{format}: {stderr}");
            let primary = records.first().unwrap();
            let receipt = records.last().unwrap();
            assert_eq!(primary["code"], expected, "{format}: {stderr}");
            assert_eq!(primary["retryable"], retryable, "{format}: {stderr}");
            assert_eq!(receipt["code"], "mutation.outcome_unknown");
            assert_eq!(receipt["details"]["idempotency_key"], "receipt-fixture");
            assert_eq!(&receipt["details"]["cause"], primary);
        }
    }
}
