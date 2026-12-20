use super::*;
use std::sync::Mutex;

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-hosted-{tag}-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn script(dir: &std::path::Path, body: &str) -> std::ffi::OsString {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join("cmux");
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path.into_os_string()
}

/// A `cmux` that mints `tok-1`, `tok-2`, ... (one per run) for the development API, and
/// refuses any other command line.
fn minting_cmux(dir: &std::path::Path) -> std::ffi::OsString {
    let count = dir.join("mints");
    script(
        dir,
        &format!(
            r#"[ "$*" = "--json auth token" ] || exit 9
n=$(cat '{c}' 2>/dev/null || echo 0); n=$((n+1)); echo $n > '{c}'
printf '{{"access_token":"tok-%s","token_type":"Bearer","team":"team_x","expires_in":540,"api_origin":"https://cmux-api-development.debussy.workers.dev"}}\n' "$n""#,
            c = count.display()
        ),
    )
}

fn mints(dir: &std::path::Path) -> u32 {
    std::fs::read_to_string(dir.join("mints")).map_or(0, |n| n.trim().parse().unwrap())
}

/// A loopback hosted MCP server that takes only `Bearer tok-2` (so the first token gets a 401),
/// answers `tools/list` as JSON and `tools/call` as an event stream, and records each request's
/// `authorization` header and method.
async fn hosted_server() -> (String, Arc<Mutex<Vec<(String, String)>>>) {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let log = Arc::clone(&seen);
    tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let log = Arc::clone(&log);
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 4096];
                loop {
                    let text = String::from_utf8_lossy(&buf).into_owned();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let head = text[..end].to_ascii_lowercase();
                        let len = head
                            .lines()
                            .find_map(|l| {
                                l.strip_prefix("content-length:")
                                    .map(|v| v.trim().parse().unwrap_or(0))
                            })
                            .unwrap_or(0usize);
                        if buf.len() >= end + 4 + len {
                            let body: Value = serde_json::from_slice(&buf[end + 4..end + 4 + len])
                                .unwrap_or(Value::Null);
                            buf.drain(..end + 4 + len);
                            let auth = head
                                .lines()
                                .find_map(|l| l.strip_prefix("authorization:"))
                                .unwrap_or("")
                                .trim()
                                .to_owned();
                            let method = body["method"].as_str().unwrap_or("").to_owned();
                            log.lock().unwrap().push((auth.clone(), method.clone()));
                            let out = if auth != "bearer tok-2" {
                                "HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n".to_owned()
                            } else if body.get("id").is_none() {
                                "HTTP/1.1 202 Accepted\r\ncontent-length: 0\r\n\r\n".to_owned()
                            } else if method == "tools/call" {
                                let reply = json!({"jsonrpc": "2.0", "id": body["id"], "result": {"content": [{"type": "text", "text": "2 open pull requests"}]}});
                                let b = format!(
                                    "event: message\ndata: {}\n\n",
                                    json!({"jsonrpc": "2.0", "method": "notifications/progress"})
                                ) + &format!("event: message\ndata: {reply}\n\n");
                                format!(
                                    "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {}\r\n\r\n{b}",
                                    b.len()
                                )
                            } else {
                                let result = if method == "initialize" {
                                    json!({"protocolVersion": "2025-06-18", "serverInfo": {"name": "cmux-platform"}})
                                } else {
                                    json!({"tools": [{"name": "list_repos", "inputSchema": {"type": "object"}}]})
                                };
                                let b =
                                    json!({"jsonrpc": "2.0", "id": body["id"], "result": result})
                                        .to_string();
                                format!(
                                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{b}",
                                    b.len()
                                )
                            };
                            if sock.write_all(out.as_bytes()).await.is_err() {
                                return;
                            }
                            continue;
                        }
                    }
                    match sock.read(&mut chunk).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => buf.extend_from_slice(&chunk[..n]),
                    }
                }
            });
        }
    });
    (origin, seen)
}

#[tokio::test]
async fn hosted_mcp_signs_each_request_with_the_persons_token_and_mints_again_after_a_401() {
    let dir = temp_dir("sign");
    let (origin, seen) = hosted_server().await;
    let mut bridge = Bridge::new(minting_cmux(&dir), Some(origin)).unwrap();

    // `initialize` is answered here: no token is minted for a chat that never lists.
    let init = json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}});
    let reply = bridge.handle(&init).await.unwrap();
    assert_eq!(reply["result"]["serverInfo"]["name"], SERVER_NAME);
    assert_eq!(mints(&dir), 0);
    assert_eq!(
        bridge.handle(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).await,
        None
    );

    let list = json!({"jsonrpc": "2.0", "id": "a-7", "method": "tools/list", "params": {}});
    let reply = bridge.handle(&list).await.unwrap();
    assert_eq!(reply["id"], "a-7", "{reply}");
    assert_eq!(reply["result"]["tools"][0]["name"], "list_repos", "{reply}");
    // tok-1 got a 401, so a second token was minted and the session started again with it.
    assert_eq!(mints(&dir), 2);
    let auths: Vec<String> = seen.lock().unwrap().iter().map(|(a, _)| a.clone()).collect();
    assert_eq!(auths.first().map(String::as_str), Some("bearer tok-1"));
    assert!(auths.iter().skip(1).all(|a| a == "bearer tok-2"), "{auths:?}");
    let methods: Vec<String> = seen.lock().unwrap().iter().map(|(_, m)| m.clone()).collect();
    assert_eq!(methods, ["initialize", "initialize", "notifications/initialized", "tools/list"]);

    let call = json!({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "list_repos", "arguments": {}}});
    let reply = bridge.handle(&call).await.unwrap();
    assert_eq!(reply["id"], 9);
    assert_eq!(reply["result"]["content"][0]["text"], "2 open pull requests", "{reply}");
    // The held token serves the next call: no new mint, no new initialize.
    assert_eq!(mints(&dir), 2);
    assert_eq!(seen.lock().unwrap().len(), 5);
    for reply in [bridge.handle(&list).await.unwrap(), reply] {
        assert!(!reply.to_string().contains("tok-"), "a token reached the agent: {reply}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn hosted_mcp_lists_nothing_and_says_why_when_the_person_is_not_signed_in() {
    let dir = temp_dir("signed-out");
    let (origin, seen) = hosted_server().await;
    let cmux = script(
        &dir,
        r#"echo '{"code":"not_signed_in","message":"Sign in to cmux first"}' >&2; exit 3"#,
    );
    let mut bridge = Bridge::new(cmux, Some(origin)).unwrap();
    let list = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"});
    let reply = bridge.handle(&list).await.unwrap();
    assert_eq!(reply["error"]["code"], -32002, "{reply}");
    assert!(reply["error"]["message"].as_str().unwrap().contains("Not signed in"), "{reply}");
    let call = json!({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "x"}});
    let reply = bridge.handle(&call).await.unwrap();
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    assert!(seen.lock().unwrap().is_empty(), "a request went out without a sign-in");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn hosted_mcp_token_goes_only_to_the_platform_of_its_issuer() {
    use cmux_cloud_client::backend::Backend;
    for b in [Backend::Development, Backend::Staging, Backend::Production] {
        assert_eq!(platform_for_issuer(b.owner_api()), Some(b.platform()));
        assert_eq!(platform_for_issuer(&format!("{}/", b.owner_api())), Some(b.platform()));
    }
    let production_api = Backend::Production.owner_api();
    for other in [
        "",
        "https://evil.example",
        "http://localhost:8787",
        "https://cmux-api-preview-3.debussy.workers.dev",
    ] {
        assert_eq!(platform_for_issuer(other), None, "{other}");
    }
    let now = Instant::now();
    let answer = |api: &str| {
        format!(r#"{{"access_token":"secret-tok","expires_in":540,"api_origin":"{api}"}}"#)
    };
    let minted = parse_minted(answer(production_api).as_bytes(), None, now).unwrap();
    assert_eq!(minted.mcp_url, format!("{}/mcp", Backend::Production.platform()));
    assert_eq!(minted.refresh_at, now + Duration::from_secs(480));
    assert!(!format!("{minted:?}").contains("secret-tok"));
    let refused = parse_minted(answer("https://evil.example").as_bytes(), None, now).unwrap_err();
    assert!(!refused.contains("secret-tok"));
    // The test override is loopback http only, so it can never send the token to a host.
    let local = parse_minted(answer("x").as_bytes(), Some("http://127.0.0.1:9"), now).unwrap();
    assert_eq!(local.mcp_url, "http://127.0.0.1:9/mcp");
    for origin in [
        "https://127.0.0.1:9",
        "http://example.com",
        "http://127.0.0.1:9/mcp",
        "http://user@127.0.0.1:9",
        "http://127.0.0.1.evil.example",
    ] {
        assert!(
            parse_minted(answer(production_api).as_bytes(), Some(origin), now).is_err(),
            "{origin}"
        );
    }
    for bad in [&b"{}"[..], &b"not json"[..], &br#"{"access_token":"a b"}"#[..]] {
        assert!(parse_minted(bad, None, now).is_err());
    }
}

#[test]
fn hosted_mcp_reads_a_reply_from_json_a_batch_or_an_event_stream() {
    let id = json!(3);
    let one = json!({"jsonrpc": "2.0", "id": 3, "result": {"ok": true}});
    assert_eq!(reply_for("application/json", &one.to_string(), &id), Some(one.clone()));
    let batch = json!([{"jsonrpc": "2.0", "id": 2, "result": {}}, one]).to_string();
    assert_eq!(
        reply_for("application/json; charset=utf-8", &batch, &id).unwrap()["result"]["ok"],
        true
    );
    let stream = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x\"}\r\n\r\ndata: {\"jsonrpc\":\"2.0\",\n\
                  data: \"id\":3,\"error\":{\"code\":-1,\"message\":\"no\"}}\n\n";
    assert_eq!(reply_for("text/event-stream", stream, &id).unwrap()["error"]["message"], "no");
    assert_eq!(reply_for("application/json", "<html>", &id), None);
    assert_eq!(reply_for("application/json", &one.to_string(), &json!("3")), None);
}

#[test]
fn hosted_mcp_refusals_name_what_the_person_does() {
    assert!(refusal_text(Some("not_signed_in")).contains("sign in"));
    assert!(refusal_text(Some("app.unreachable")).contains("not reachable"));
    let odd = refusal_text(Some("x\n\u{1b}[31mBearer abc def"));
    assert_eq!(odd, "cmux could not get a sign-in token (x31mBearerabcdef).");
}

#[tokio::test]
async fn hosted_mcp_asks_the_cli_once_while_a_refusal_is_held() {
    let dir = temp_dir("refusal-held");
    let count = dir.join("mints");
    let cmux = script(
        &dir,
        &format!(
            r#"n=$(cat '{c}' 2>/dev/null || echo 0); n=$((n+1)); echo $n > '{c}'
echo '{{"code":"not_signed_in","message":"Sign in to cmux first"}}' >&2; exit 3"#,
            c = count.display()
        ),
    );
    let mut bridge = Bridge::new(cmux, None).unwrap();
    let list = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"});
    for _ in 0..2 {
        let reply = bridge.handle(&list).await.unwrap();
        assert_eq!(reply["error"]["code"], -32002, "{reply}");
        assert!(reply["error"]["message"].as_str().unwrap().contains("Not signed in"), "{reply}");
    }
    assert_eq!(mints(&dir), 1, "the held refusal answered the second list");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn hosted_mcp_is_on_unless_the_env_or_the_setting_turns_it_off() {
    assert!(enabled_from(None, None));
    assert!(enabled_from(Some("1"), None));
    assert!(enabled_from(Some(""), Some(true)));
    assert!(!enabled_from(Some("0"), None));
    assert!(!enabled_from(Some(" 0\n"), Some(true)));
    assert!(!enabled_from(None, Some(false)));
    assert!(!enabled_from(Some("1"), Some(false)));
}

/// A fake Cloud machine agent on a socket under /tmp: answers each line with `answer` and records
/// the lines it read.
async fn cloud_agent(answer: Value) -> (std::path::PathBuf, Arc<Mutex<Vec<String>>>) {
    // A socket path holds at most ~104 bytes and TMPDIR plus a UUID can pass that: a short name.
    let short = uuid::Uuid::now_v7().simple().to_string();
    let path = std::path::PathBuf::from(format!("/tmp/ahm-{}.sock", &short[short.len() - 12..]));
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&seen);
    tokio::spawn(async move {
        while let Ok((sock, _)) = listener.accept().await {
            let (read, mut write) = sock.into_split();
            let mut line = String::new();
            BufReader::new(read).read_line(&mut line).await.unwrap();
            log.lock().unwrap().push(line);
            let mut text = answer.to_string();
            text.push('\n');
            write.write_all(text.as_bytes()).await.unwrap();
        }
    });
    (path, seen)
}

#[tokio::test]
async fn hosted_mcp_on_cloud_sends_each_message_over_the_agent_socket_with_no_token() {
    let dir = temp_dir("cloud");
    let answer = json!({"ok": true, "status": 200, "body": {"jsonrpc": "2.0", "id": 4,
        "result": {"tools": [{"name": "linear_search"}]}}});
    let (socket, seen) = cloud_agent(answer).await;
    let socket_path = socket.clone();
    let mut bridge = Bridge::cloud(socket).unwrap();
    let list = json!({"jsonrpc": "2.0", "id": 4, "method": "tools/list"});
    let reply = bridge.handle(&list).await.unwrap();
    assert_eq!(reply["result"]["tools"][0]["name"], "linear_search", "{reply}");
    let lines = seen.lock().unwrap().clone();
    assert_eq!(lines.len(), 1, "no upstream initialize on Cloud: {lines:?}");
    let line: Value = serde_json::from_str(&lines[0]).unwrap();
    assert_eq!(line, json!({"mcp.call": {"body": list}}));
    assert!(!lines[0].to_ascii_lowercase().contains("bearer"), "{}", lines[0]);
    let _ = std::fs::remove_file(&socket_path);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn hosted_mcp_on_cloud_says_why_a_call_failed() {
    let id = json!(9);
    let refused = |status: u64| json!({"ok": true, "status": status, "body": {}});
    assert!(cloud_reply(&refused(401), &id).unwrap_err().contains("refused this machine"));
    assert!(cloud_reply(&refused(403), &id).unwrap_err().contains("refused this machine"));
    assert!(cloud_reply(&refused(404), &id).unwrap_err().contains("no hosted MCP server yet"));
    assert!(cloud_reply(&refused(502), &id).unwrap_err().contains("HTTP 502"));
    let unbound = json!({"ok": false, "error": {"code": "vm.unbound",
        "message": "this machine is not bound to cmux Cloud yet"}});
    assert_eq!(
        cloud_reply(&unbound, &id).unwrap_err(),
        "this machine is not bound to cmux Cloud yet"
    );
    let other_id =
        json!({"ok": true, "status": 200, "body": {"jsonrpc": "2.0", "id": 8, "result": {}}});
    assert!(cloud_reply(&other_id, &id).is_err());
}

#[tokio::test]
async fn a_chief_gateway_mints_only_from_the_scoped_app() {
    let dir = temp_dir("owner-mint");
    let cmux = script(
        &dir,
        r#"[ "$*" = "--json auth token" ] || exit 9
[ "$CMUX_SOCKET_PATH" = "/owned/control.sock" ] || exit 10
[ "$CMUX_TUI_SOCKET" = "/owned/daemon.sock" ] || exit 11
[ -z "$UNRELATED_SECRET_FOR_TEST" ] || exit 12
printf '%s\n' '{"access_token":"fixture","token_type":"Bearer","team":"team_x","expires_in":540,"api_origin":"https://cmux-api-development.debussy.workers.dev"}'"#,
    );
    let env = std::collections::HashMap::from([
        ("CMUX_SOCKET_PATH".into(), "/owned/control.sock".into()),
        ("CMUX_TUI_SOCKET".into(), "/owned/daemon.sock".into()),
        ("UNRELATED_SECRET_FOR_TEST".into(), "do-not-export".into()),
    ]);
    let result = crate::tool_env::scope(env, mint(&cmux, None)).await;
    std::fs::remove_dir_all(dir).unwrap();
    assert!(result.is_ok(), "mint command did not receive the scoped sockets");
}

#[test]
fn a_chief_gateway_has_its_own_team_space_and_issuer() {
    check_gateway_scope("state/app.sock");
    check_gateway_scope("custom-control.sock");
}

fn check_gateway_scope(control: &str) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir_all(root.join("tui")).unwrap();
    let record = root.join("tui/build-space");
    let run = || {
        let env = std::collections::HashMap::from([
            ("CMUX_CHIEF_HOME".into(), root.display().to_string()),
            ("CMUX_SOCKET_PATH".into(), root.join(control).display().to_string()),
            (
                "CMUX_CHIEF_OWNER_SOCKET".into(),
                root.join("optchat/owner.sock").display().to_string(),
            ),
            (ORIGIN_ENV.into(), "http://localhost:9300".into()),
            ("CMUX_BUILD_SPACE".into(), "dev:launcher".into()),
        ]);
        crate::tool_env::sync_scope(env, Bridge::from_env)
    };
    std::fs::write(&record, "dev:desk").unwrap();
    let a = run().unwrap();
    std::fs::write(&record, "").unwrap();
    let b = run().unwrap();
    assert_eq!(a.space.as_ref().unwrap().as_str(), "dev:desk");
    assert!(a.cloud.is_none() && a.origin.is_none());
    assert!(b.space.is_none());
    std::fs::write(&record, "bad space").unwrap();
    assert!(run().is_err());
    std::fs::remove_file(&record).unwrap();
    assert!(run().is_err(), "missing record on an arbitrary home");
    #[cfg(unix)]
    {
        let other = root.join("other");
        std::fs::write(&other, "dev:other").unwrap();
        std::os::unix::fs::symlink(other, &record).unwrap();
        assert!(run().is_err());
    }
}

#[test]
fn a_chief_route_in_an_isolated_home_needs_its_space_record() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("isolated/desk");
    let get = |key: &str| match key {
        "CMUX_CHIEF_HOME" => Some(home.display().to_string()),
        "CMUX_SOCKET_PATH" => Some(home.join("state/app.sock").display().to_string()),
        "CMUX_CHIEF_OWNER_SOCKET" => Some(home.join("optchat/owner.sock").display().to_string()),
        _ => None,
    };
    let owner = crate::config::chief_builtins::cloud::App::from_env(get).unwrap();
    assert!(owner.space().is_err());
}

#[test]
fn a_chief_route_without_a_record_must_be_a_known_shared_home() {
    let dir = tempfile::tempdir().unwrap();
    for name in [
        "com.cmuxterm.app.debug.desk",
        "com.cmuxterm.app.debug.desk.lia",
        "com.cmuxterm.app.staging.probe",
        "isolated/desk",
        "arbitrary/shared",
    ] {
        let root = dir.path().join(".cmux/chief").join(name);
        std::fs::create_dir_all(root.join("tui")).unwrap();
        let get = |key: &str| match key {
            "CMUX_CHIEF_HOME" => Some(root.display().to_string()),
            "CMUX_SOCKET_PATH" => Some(root.join("state/app.sock").display().to_string()),
            "CMUX_CHIEF_OWNER_SOCKET" => {
                Some(root.join("optchat/owner.sock").display().to_string())
            }
            _ => None,
        };
        let app = crate::config::chief_builtins::cloud::App::from_env(get).unwrap();
        assert!(app.space().is_err(), "{name} must never inherit the unscoped Cloud");
        std::fs::write(root.join("tui/build-space"), "dev:verified").unwrap();
        assert_eq!(app.space().unwrap().unwrap().as_str(), "dev:verified");
    }
}

#[tokio::test]
async fn a_chief_gateway_rechecks_its_owner_before_returning_a_cached_token() {
    let root = tempfile::tempdir().unwrap();
    let record = root.path().join("tui/build-space");
    std::fs::create_dir(root.path().join("tui")).unwrap();
    std::fs::write(&record, "dev:desk").unwrap();
    let cli = script(
        root.path(),
        r#"printf '%s\n' '{"access_token":"fixture","token_type":"Bearer","team":"team_x","expires_in":540,"api_origin":"https://cmux-api-development.debussy.workers.dev"}'"#,
    );
    let env = std::collections::HashMap::from([
        ("CMUX_BIN".into(), cli.to_string_lossy().into_owned()),
        ("CMUX_CHIEF_HOME".into(), root.path().display().to_string()),
        ("CMUX_SOCKET_PATH".into(), "/owned/control.sock".into()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
    ]);
    crate::tool_env::scope(env, async {
        let mut bridge = Bridge::from_env().unwrap();
        bridge.token(false).await.unwrap();
        std::fs::write(&record, "dev:other").unwrap();
        assert!(bridge.token(false).await.is_err(), "old token across a handoff");
        assert!(bridge.token(true).await.is_err(), "mint crossed spaces");
    })
    .await;
}

#[tokio::test]
async fn a_standalone_chief_box_keeps_machine_mcp_without_minting_an_app_token() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let answer = json!({"ok": true, "status": 200, "body": {"jsonrpc": "2.0", "id": 6,
        "result": {"tools": [{"name": "linear_search"}]}}});
    let (socket, seen) = cloud_agent(answer).await;
    let owner = root.join("daemon.sock").display().to_string();
    let run = |control: &str, daemon: &str, machine: bool| {
        let env = std::collections::HashMap::from([
            ("CMUX_CHIEF_HOME".into(), root.display().to_string()),
            ("CMUX_CHIEF_OWNER_SOCKET".into(), owner.clone()),
            ("CMUX_SOCKET_PATH".into(), root.join(control).display().to_string()),
            ("CMUX_APP_DAEMON_SOCKET".into(), daemon.to_owned()),
            ("CMUX_TUI_SOCKET".into(), owner.clone()),
            ("CMUX_MUX_SOCKET".into(), owner.clone()),
            (ORIGIN_ENV.into(), "http://localhost:9300".into()),
        ]);
        crate::tool_env::sync_scope(env, || {
            Bridge::from_env_with_cloud(|| machine.then(|| socket.clone()))
        })
    };
    let absent = "optchat/no-app.sock";
    assert!(run(absent, &owner, false).is_err());
    assert!(run(absent, "/some/app.sock", true).is_err());
    assert!(run("state/app.sock", &owner, true).is_err());
    assert!(run("other/optchat/no-app.sock", &owner, true).is_err());
    let list = json!({"jsonrpc": "2.0", "id": 6, "method": "tools/list"});
    for control in [absent, "c/sub/optchat/no-app.sock"] {
        let mut bridge = run(control, &owner, true).unwrap();
        assert!(bridge.owner.is_none() && bridge.origin.is_none());
        let reply = bridge.handle(&list).await.unwrap();
        assert_eq!(reply["result"]["tools"][0]["name"], "linear_search");
    }
    let lines = seen.lock().unwrap().clone();
    assert_eq!(lines.len(), 2);
    for line in lines {
        let request: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(request, json!({"mcp.call": {"body": list}}));
    }
    let _ = std::fs::remove_file(socket);
}

#[tokio::test]
async fn a_standalone_chief_box_uses_the_machine_from_a_real_stdio_process() {
    const CHILD: &str = "ACPMUX_TEST_HEADLESS_STDIO";
    if std::env::var_os(CHILD).is_some() {
        assert!(cmux_build_space::process().is_err());
        let mut bridge = Bridge::from_env().unwrap();
        let list = json!({"jsonrpc":"2.0","id":7,"method":"tools/list"});
        let reply = bridge.handle(&list).await.unwrap();
        assert_eq!(reply["result"]["tools"][0]["name"], "linear_search");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let owner = root.join("daemon.sock");
    let (socket, seen) = cloud_agent(json!({"ok": true, "status": 200, "body":
        {"jsonrpc":"2.0","id":7,"result":{"tools":[{"name":"linear_search"}]}}}))
    .await;
    let result = tokio::process::Command::new(std::env::current_exe().unwrap())
        .args(["a_standalone_chief_box_uses_the_machine_from_a_real_stdio_process", "--nocapture"])
        .env_clear()
        .env(CHILD, "1")
        .env("HOME", root)
        .env("CMUX_CHIEF_HOME", root)
        .env("CMUX_CHIEF_OWNER_SOCKET", &owner)
        .env("CMUX_SOCKET_PATH", root.join("optchat/no-app.sock"))
        .env("CMUX_TUI_SOCKET", &owner)
        .env("CMUX_MUX_SOCKET", &owner)
        .env("CMUX_APP_DAEMON_SOCKET", &owner)
        .env("CMUX_BUILD_SPACE", "unavailable")
        .env(CLOUD_SOCKET_ENV, &socket)
        .output()
        .await
        .unwrap();
    assert!(result.status.success(), "{result:?}");
    assert_eq!(seen.lock().unwrap().len(), 1);
    let _ = std::fs::remove_file(socket);
}

#[test]
fn a_standalone_chief_box_diagnostic_relay_is_not_a_token_issuer() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let owner = root.join("daemon.sock").display().to_string();
    let relay = root.join("relay.sock").display().to_string();
    let run = |marker: &str| {
        let env = std::collections::HashMap::from([
            ("CMUX_CHIEF_HOME".into(), root.display().to_string()),
            ("CMUX_CHIEF_OWNER_SOCKET".into(), owner.clone()),
            ("CMUX_SOCKET_PATH".into(), relay.clone()),
            ("CMUX_CHIEF_APP_SOCKET".into(), marker.to_owned()),
            ("CMUX_APP_DAEMON_SOCKET".into(), owner.clone()),
            ("CMUX_TUI_SOCKET".into(), owner.clone()),
            ("CMUX_MUX_SOCKET".into(), owner.clone()),
        ]);
        crate::tool_env::sync_scope(env, || {
            Bridge::from_env_with_cloud(|| Some(root.join("agent.sock")))
        })
    };
    assert!(run("/other.sock").is_err());
    let bridge = run(&relay).unwrap();
    assert_eq!(bridge.cloud, Some(root.join("agent.sock")));
    assert!(bridge.owner.is_none() && bridge.space.is_none());
}
