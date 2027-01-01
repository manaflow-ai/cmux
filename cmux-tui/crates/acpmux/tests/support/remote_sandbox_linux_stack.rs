//! Full Linux production spawn; every RPC/readiness wait has a 45-second deadline.
//! The daemon is killed on scope exit, closing its direct agents' input streams.
//! Fixture/assertion loops consume finite lists; final reaping has a five-second deadline.
use super::*;
use futures_util::{SinkExt, StreamExt};
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, tungstenite::Message as WsMessage};

type Ws = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

/// Stops when the matching reply arrives, the connection closes, or the deadline expires.
async fn call(ws: &mut Ws, id: i64, method: &str, params: Value) -> Value {
    tokio::time::timeout(Duration::from_secs(45), async {
        ws.send(WsMessage::Text(Message::request(id, method, params).to_line().into()))
            .await
            .unwrap();
        while let Some(frame) = ws.next().await {
            if let WsMessage::Text(text) = frame.unwrap() {
                let value: Value = serde_json::from_str(&text).unwrap();
                if value["id"] == id {
                    return value;
                }
            }
        }
        panic!("connection ended before {method} replied");
    })
    .await
    .expect("RPC deadline")
}

#[tokio::test]
async fn linux_remote_chain_uses_the_production_sandbox_without_a_switch() {
    let _env = super::enter().await;
    production_spawn("linux-production", false).await;
}

/// config.json's `vmHost: true` is guest state (the agent can write the file):
/// the remote chain still runs in bwrap after the canary, as with `false`.
#[tokio::test]
async fn linux_remote_chain_with_vm_host_true_still_runs_in_the_production_sandbox() {
    let _env = super::enter().await;
    production_spawn("linux-vm-host", true).await;
}

/// A daemon with `vmHost` as given spawns a Web session's Claude Code: the
/// canary passed, the agent's probe is denied outside its folders, and it
/// inherits none of the daemon's own secrets.
async fn production_spawn(tag: &str, vm_host: bool) {
    if let Err(error) = Hub::linux_sandbox_probe_for_tests() {
        assert!(std::env::var_os("ACPMUX_REQUIRE_BWRAP").is_none(), "{error}");
        eprintln!("remote_sandbox: skipped ({error})");
        return;
    }
    let d = dir(tag);
    let profile_env = json!({"ANTHROPIC_AUTH_TOKEN": "synthetic-profile-token", "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB": "1"});
    let (mut daemon, mut ws) = start_daemon(&d, vm_host, profile_env).await;
    let reply =
        call(&mut ws, 1, "session/new", json!({"cwd": d.join("work"), "mcpServers": []})).await;
    assert!(reply.get("error").is_none(), "production Linux spawn refused: {reply}");
    let session = reply["result"]["sessionId"].as_str().unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let outside = d.join("outside");
    let prompt = format!(
        "linux-sandbox-probe {} {}",
        outside.display(),
        listener.local_addr().unwrap().port()
    );
    let reply = call(
        &mut ws,
        2,
        "session/prompt",
        json!({
            "sessionId": session, "prompt": [{"type": "text", "text": prompt}]
        }),
    )
    .await;
    assert!(reply.get("error").is_none(), "production Linux prompt refused: {reply}");
    let events =
        call(&mut ws, 3, "_acpmux/events", json!({"sessionId": session, "limit": 1000})).await;
    let text: String = events["result"]["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| {
            e.pointer("/msg/params/update/sessionUpdate") == Some(&json!("agent_message_chunk"))
        })
        .filter_map(|e| e.pointer("/msg/params/update/content/text").and_then(Value::as_str))
        .collect();
    let seen: Value = serde_json::from_str(&text).expect("agent answered sandbox probe");
    for key in ["outside", "git", "claude", "loopback"] {
        assert_eq!(seen[key], "denied", "{seen}");
    }
    assert_eq!(seen["cwd"], "allowed", "{seen}");
    assert!(
        seen["proxy"].as_str().unwrap().contains("403"),
        "proxy did not enforce policy: {seen}"
    );
    for path in [outside, d.join("work/.git/hooks/x"), d.join("work/CLAUDE.md")] {
        assert!(
            matches!(std::fs::symlink_metadata(&path), Err(e) if e.kind() == std::io::ErrorKind::NotFound),
            "forbidden file landed: {}",
            path.display()
        );
    }
    assert!(listener.accept().is_err(), "host loopback connection arrived");
    assert_eq!(std::fs::read_to_string(d.join("work/ok")).unwrap(), "x");
    let sandbox: Vec<&Value> = events["result"]["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "remote_sandbox")
        .map(|e| &e["msg"])
        .collect();
    assert!(sandbox.iter().any(|m| m["canary"] == "passed"), "no canary: {sandbox:?}");
    assert!(sandbox.iter().all(|m| m.get("vmHost").is_none()), "{sandbox:?}");

    let names = "ANTHROPIC_AUTH_TOKEN,CMUX_REMOTE_TEST_SECRET,UNRELATED_TOKEN,HOME,PATH,CLAUDE_CODE_SUBPROCESS_ENV_SCRUB";
    let prompt = json!({
        "sessionId": session, "prompt": [{"type": "text", "text": format!("envs: {names}")}]
    });
    let reply = call(&mut ws, 4, "session/prompt", prompt).await;
    assert!(reply.get("error").is_none(), "production Linux prompt refused: {reply}");
    let events =
        call(&mut ws, 5, "_acpmux/events", json!({"sessionId": session, "limit": 1000})).await;
    let env: Value = events["result"]["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| {
            e.pointer("/msg/params/update/sessionUpdate") == Some(&json!("agent_message_chunk"))
        })
        .filter_map(|e| e.pointer("/msg/params/update/content/text").and_then(Value::as_str))
        .filter_map(|text| serde_json::from_str::<Value>(text).ok())
        .find(|v| v.get("UNRELATED_TOKEN").is_some())
        .expect("agent answered envs");
    assert_eq!(env["ANTHROPIC_AUTH_TOKEN"], "synthetic-profile-token", "{env}");
    // Claude Code's scrub starts its own bwrap for every Bash call, which cannot start inside
    // this sandbox: on, every Bash call is refused (`hub/remote_sandbox.rs` module doc).
    assert_eq!(env["CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"], "0", "{env}");
    for dropped in ["CMUX_REMOTE_TEST_SECRET", "UNRELATED_TOKEN"] {
        assert_eq!(env[dropped], "", "remote child inherited {dropped}: {env}");
    }
    assert!(env["HOME"].as_str().is_some_and(|v| !v.is_empty()), "{env}");
    assert!(env["PATH"].as_str().is_some_and(|v| !v.is_empty()), "{env}");
    drop(ws);
    tokio::time::timeout(Duration::from_secs(5), daemon.kill()).await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(d);
}

/// A daemon in `d` (`ACPMUX_HOME`, socket `d/s.sock`) whose `fakeclaude` profile has
/// `profile_env`, and a WebSocket to its listener: every session it starts is a remote chain.
async fn start_daemon(d: &Path, vm_host: bool, profile_env: Value) -> (tokio::process::Child, Ws) {
    use std::os::unix::fs::DirBuilderExt;
    for path in [d.join("home"), d.join("runtime"), d.join("work/.git/hooks")] {
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path).unwrap();
    }
    std::fs::write(
        d.join("config.json"),
        json!({
            "harnesses": {"fakeclaude": {
                "argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": profile_env
            }},
            "defaultHarness": "fakeclaude", "permissionPolicy": "ask",
            "webRoots": [d.join("work")], "vmHost": vm_host,
            "pool": {"debounceMs": 0}
        })
        .to_string(),
    )
    .unwrap();
    // Match the daemon's HOME=d/home and ACPMUX_HOME=d, without bypassing its gate.
    let trust = acpmux::trust::Paths {
        claude_json: d.join("home/.claude.json"),
        codex_config: d.join("home/.codex/config.toml"),
        record: d.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    acpmux::trust::set(&trust, &d.join("work").to_string_lossy(), "trusted").unwrap();
    let mut command = daemon_env::tokio_command(&d, daemon_env::Agents::StandIn);
    let mut daemon = command
        .args([
            "daemon",
            "run",
            "--memory",
            "--listen",
            "127.0.0.1:0",
            "--ready-fd",
            "1",
            "--log",
            "warn",
        ])
        .env("ACPMUX_HOME", &d)
        .env("ACPMUX_SOCKET", d.join("s.sock"))
        .env("ACPMUX_LOGIN_ENV", "0")
        .env("XDG_RUNTIME_DIR", d.join("runtime"))
        .env("CMUX_REMOTE_TEST_SECRET", "synthetic-cmux-secret")
        .env("UNRELATED_TOKEN", "synthetic-unrelated-token")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut ready = String::new();
    tokio::time::timeout(
        Duration::from_secs(45),
        BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut ready),
    )
    .await
    .unwrap()
    .unwrap();
    let ready: Value = serde_json::from_str(&ready).unwrap();
    // The listener takes its token only from a header, never the URL (`server/ws_auth.rs`).
    let (base, token) = ready["webUrl"].as_str().unwrap().split_once("#token=").unwrap();
    let mut url = tokio_tungstenite::tungstenite::client::IntoClientRequest::into_client_request(
        base.replace("http://", "ws://"),
    )
    .unwrap();
    url.headers_mut().insert("authorization", format!("Bearer {token}").parse().unwrap());
    let (mut ws, _) =
        tokio::time::timeout(Duration::from_secs(45), tokio_tungstenite::connect_async(url))
            .await
            .unwrap()
            .unwrap();
    (daemon, ws)
}

/// A fake hub: answers each request with its request line and the route header it got, then
/// closes. Stops when the test ends (its runtime drops the task).
async fn fake_hub() -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut got = Vec::new();
                let mut buf = [0u8; 4096];
                let head_end = loop {
                    let Ok(Ok(n)) =
                        tokio::time::timeout(Duration::from_secs(10), stream.read(&mut buf)).await
                    else {
                        return;
                    };
                    if n == 0 {
                        return;
                    }
                    got.extend_from_slice(&buf[..n]);
                    if let Some(at) = got.windows(4).position(|w| w == b"\r\n\r\n") {
                        break at;
                    }
                };
                let head = String::from_utf8_lossy(&got[..head_end]).into_owned();
                let line = head.lines().next().unwrap_or_default().to_owned();
                let route = head
                    .lines()
                    .find_map(|l| l.strip_prefix("x-cmux-inference-authorization: "))
                    .unwrap_or("none")
                    .to_owned();
                let body = format!("hub-saw {line} route={route}");
                let reply = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(reply.as_bytes()).await;
            });
        }
    });
    origin
}

/// The joined route for a sandboxed remote chain (`joined_forward.rs`): the chain's
/// `ANTHROPIC_BASE_URL` names the forwarder on loopback, the production sandbox (bwrap,
/// `--unshare-net`, unchanged) carries that one port out, and the forwarder takes a model call to
/// its one fixed destination. Every other way out stays shut: another loopback port, the daemon's
/// own socket, and the forwarder itself asked for another port (absolute form) or another path.
#[tokio::test]
async fn linux_remote_chain_reaches_the_joined_forwarder_and_no_other_loopback_port() {
    if let Err(error) = Hub::linux_sandbox_probe_for_tests() {
        assert!(std::env::var_os("ACPMUX_REQUIRE_BWRAP").is_none(), "{error}");
        eprintln!("remote_sandbox: skipped ({error})");
        return;
    }
    let hub = fake_hub().await;
    let forwarder = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let forward_port = forwarder.local_addr().unwrap().port();
    tokio::spawn(acpmux::joined_forward::serve_for_tests(forwarder, hub));
    let d = dir("linux-joined-forward");
    let profile_env = json!({
        "ANTHROPIC_BASE_URL": format!("http://127.0.0.1:{forward_port}"),
        "ANTHROPIC_API_KEY": "cmux-placeholder",
    });
    let (mut daemon, mut ws) = start_daemon(&d, false, profile_env).await;
    let reply =
        call(&mut ws, 1, "session/new", json!({"cwd": d.join("work"), "mcpServers": []})).await;
    assert!(reply.get("error").is_none(), "production Linux spawn refused: {reply}");
    let session = reply["result"]["sessionId"].as_str().unwrap();
    let other = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    other.set_nonblocking(true).unwrap();
    let other_port = other.local_addr().unwrap().port();
    let socket = d.join("s.sock");
    assert!(socket.exists(), "the daemon's socket is at {}", socket.display());
    let prompt = format!("forward-probe {forward_port} {other_port} {}", socket.display());
    let reply = call(
        &mut ws,
        2,
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": prompt}]}),
    )
    .await;
    assert!(reply.get("error").is_none(), "production Linux prompt refused: {reply}");
    let events =
        call(&mut ws, 3, "_acpmux/events", json!({"sessionId": session, "limit": 1000})).await;
    let text: String = events["result"]["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| {
            e.pointer("/msg/params/update/sessionUpdate") == Some(&json!("agent_message_chunk"))
        })
        .filter_map(|e| e.pointer("/msg/params/update/content/text").and_then(Value::as_str))
        .collect();
    let seen: Value = serde_json::from_str(&text).expect("agent answered forward probe");
    let forwarded = seen["forward"].as_str().unwrap_or_default();
    assert!(forwarded.starts_with("HTTP/1.1 200"), "the forwarder did not carry the call: {seen}");
    assert!(
        forwarded.contains("hub-saw POST /v1/messages?beta=true HTTP/1.1"),
        "the call did not reach the fixed destination: {seen}"
    );
    assert!(
        forwarded.contains("route=Bearer cmux-secret://CMUX_MACHINE_CREDENTIAL"),
        "the forwarder did not set the route's placeholder header: {seen}"
    );
    assert!(!forwarded.contains("agent-made-up"), "{seen}");
    assert_eq!(seen["loopback"], "denied", "another loopback port is reachable: {seen}");
    assert_eq!(seen["socket"], "denied", "the daemon's socket is reachable: {seen}");
    assert!(
        seen["absolute"].as_str().unwrap_or_default().starts_with("HTTP/1.1 400"),
        "the forwarder took an absolute-form request: {seen}"
    );
    assert!(
        seen["other_path"].as_str().unwrap_or_default().starts_with("HTTP/1.1 404"),
        "the forwarder carried a path that is not a model call: {seen}"
    );
    assert!(other.accept().is_err(), "a host loopback connection arrived");
    drop(ws);
    tokio::time::timeout(Duration::from_secs(5), daemon.kill()).await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(d);
}
