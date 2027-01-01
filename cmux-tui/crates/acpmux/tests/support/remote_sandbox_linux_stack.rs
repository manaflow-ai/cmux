//! Full Linux production spawn; every RPC/readiness wait has a 45-second deadline.
//! The daemon is killed on scope exit, closing its direct agents' input streams.
//! Fixture/assertion loops consume finite lists; final reaping has a five-second deadline.
use super::*;
use futures_util::{SinkExt, StreamExt};
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, BufReader};
use tokio_tungstenite::{WebSocketStream, tungstenite::Message as WsMessage};

/// Stops when the matching reply arrives, the connection closes, or the deadline expires.
async fn call<S>(ws: &mut WebSocketStream<S>, id: i64, method: &str, params: Value) -> Value
where
    S: AsyncRead + AsyncWrite + Unpin,
{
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
    use std::os::unix::fs::DirBuilderExt;
    for path in [d.join("home"), d.join("runtime"), d.join("work/.git/hooks")] {
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path).unwrap();
    }
    std::fs::write(
        d.join("config.json"),
        json!({
            "harnesses": {"fakeclaude": {
                "argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio",
                "env": {"ANTHROPIC_AUTH_TOKEN": "synthetic-profile-token", "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB": "1"}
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
    let ready = ready(&mut daemon).await;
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

/// Another device's chat on a Cloud machine, over the route it takes there: the machine's session
/// host bridges the person's link to the daemon's carrier socket as the owner, and the person's
/// own daemon marks what it forwards for a paired machine `via: device` and for a phone or
/// browser `via: web` (`remote_guard.rs` `mark_forwarded`). Such a chat is a remote chain, so its
/// Claude Code runs in the sandbox. It starts, answers, and after its agent and the daemon ended
/// (a machine's reboot) the same chat takes a second message, in the sandbox again.
///
/// Red with a sandbox profile this machine cannot read (`[^/]` refused, cmux#88864): every such
/// start was then `remote.sandbox_refused`, while a chat started on the machine went on.
#[tokio::test]
async fn a_chat_from_another_device_starts_and_goes_on_after_a_restart() {
    if let Err(error) = Hub::linux_sandbox_probe_for_tests() {
        assert!(std::env::var_os("ACPMUX_REQUIRE_BWRAP").is_none(), "{error}");
        eprintln!("remote_sandbox: skipped ({error})");
        return;
    }
    let d = dir("device-chat");
    use std::os::unix::fs::DirBuilderExt;
    for path in [d.join("home"), d.join("runtime")] {
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path).unwrap();
    }
    let config = json!({
        "harnesses": {"fakeclaude": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio"}},
        "defaultHarness": "fakeclaude", "permissionPolicy": "ask",
        "webRoots": [d.join("work")], "pool": {"debounceMs": 0}
    });
    std::fs::write(d.join("config.json"), config.to_string()).unwrap();
    let trust = acpmux::trust::Paths {
        claude_json: d.join("home/.claude.json"),
        codex_config: d.join("home/.codex/config.toml"),
        record: d.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    acpmux::trust::set(&trust, &d.join("work").to_string_lossy(), "trusted").unwrap();

    let mut daemon = machine_daemon(&d).await;
    let mut chats = Vec::new();
    for (via, cwd) in [("device", None), ("web", Some(d.join("work")))] {
        let mut ws = carrier(&d).await;
        let mut start = json!({"mcpServers": [], "_meta": {"acpmux": {"via": via}}});
        if let Some(cwd) = cwd {
            start["cwd"] = json!(cwd);
        }
        let reply = call(&mut ws, 1, "session/new", start).await;
        assert!(reply.get("error").is_none(), "a start via {via} was refused: {reply}");
        let session = reply["result"]["sessionId"].as_str().unwrap().to_owned();
        answers(&mut ws, &session, via, "first").await;
        chats.push((via, session));
    }
    tokio::time::timeout(Duration::from_secs(5), daemon.kill()).await.unwrap().unwrap();
    // The next daemon would take over an agent that still runs. A rebooted machine has none.
    let agents = acpmux::agent_host::sweep::running_hosts(&d.join("hosts"));
    let clock = acpmux::clock::TokioClock::new();
    let left = acpmux::agent_host::sweep::end_hosts(&*clock, agents, Duration::from_secs(5)).await;
    assert!(left.is_empty(), "agents still run: {left:?}");

    let mut daemon = machine_daemon(&d).await;
    for (via, session) in &chats {
        let mut ws = carrier(&d).await;
        // The stand-in keeps no conversation, so acpmux puts the old one before this message.
        let prompt = json!({
            "sessionId": session, "prompt": [{"type": "text", "text": "go on"}],
            "_meta": {"acpmux": {"via": via}}
        });
        let reply = call(&mut ws, 9, "session/prompt", prompt).await;
        assert_eq!(reply["result"]["stopReason"], "end_turn", "after the reboot, {via}: {reply}");
        answers(&mut ws, session, via, "second").await;
    }
    tokio::time::timeout(Duration::from_secs(5), daemon.kill()).await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(d);
}

/// A daemon that keeps its chats on disk and serves the carrier socket, as on a Cloud machine.
/// Returns once it is ready, within 45 seconds.
async fn machine_daemon(d: &Path) -> tokio::process::Child {
    let mut daemon = daemon_env::tokio_command(d, daemon_env::Agents::StandIn)
        .args(["daemon", "run", "--listen", "127.0.0.1:0", "--ready-fd", "1", "--log", "warn"])
        .env("ACPMUX_HOME", d)
        .env("ACPMUX_SOCKET", d.join("s.sock"))
        .env(acpmux::server::carrier::ENV, "1")
        .env("ACPMUX_LOGIN_ENV", "0")
        .env("XDG_RUNTIME_DIR", d.join("runtime"))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    ready(&mut daemon).await;
    daemon
}

/// The daemon's ready line, within 45 seconds: the first JSON line, as its log shares this stdout.
async fn ready(daemon: &mut tokio::process::Child) -> Value {
    let mut out = BufReader::new(daemon.stdout.take().unwrap()).lines();
    let ready = tokio::time::timeout(Duration::from_secs(45), async {
        while let Some(line) = out.next_line().await.unwrap() {
            if line.starts_with('{') {
                return serde_json::from_str(&line).unwrap();
            }
        }
        panic!("the daemon ended before it was ready");
    })
    .await
    .expect("daemon ready");
    // Read on, so a later log line never meets a closed pipe. Ends with the daemon.
    tokio::spawn(async move { while let Ok(Some(_)) = out.next_line().await {} });
    ready
}

/// A connection as the machine's session host opens one for its owner.
async fn carrier(d: &Path) -> WebSocketStream<tokio::net::UnixStream> {
    let mut request =
        tokio_tungstenite::tungstenite::client::IntoClientRequest::into_client_request(
            "ws://localhost/",
        )
        .unwrap();
    let owner = json!({"vmk": "owner", "sub": "u_test", "team": "t_test"}).to_string();
    request.headers_mut().insert(acpmux::server::carrier::HEADER, owner.parse().unwrap());
    tokio::time::timeout(Duration::from_secs(45), async {
        // Bound: the deadline around this loop.
        let socket = loop {
            match tokio::net::UnixStream::connect(acpmux::server::carrier::socket_path(d)).await {
                Ok(socket) => break socket,
                Err(_) => tokio::time::sleep(Duration::from_millis(50)).await,
            }
        };
        tokio_tungstenite::client_async(request, socket).await.unwrap().0
    })
    .await
    .expect("carrier socket")
}

/// One message `via` a device, answered from inside the sandbox: the agent cannot write beside
/// its folder, and the chat's record says the sandbox was checked before the agent ran.
async fn answers<S>(ws: &mut WebSocketStream<S>, session: &str, via: &str, which: &str)
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let outside = std::env::temp_dir().join(format!("ars-outside-{}-{which}", std::process::id()));
    let text = format!("linux-sandbox-probe {} 9", outside.display());
    let prompt = json!({
        "sessionId": session, "prompt": [{"type": "text", "text": text}],
        "_meta": {"acpmux": {"via": via}}
    });
    let reply = call(ws, 10, "session/prompt", prompt).await;
    assert_eq!(reply["result"]["stopReason"], "end_turn", "{which} message via {via}: {reply}");
    let events = call(ws, 11, "_acpmux/events", json!({"sessionId": session, "limit": 1000})).await;
    let events = events["result"]["events"].as_array().unwrap();
    let answer: Value = events
        .iter()
        .filter(|e| {
            e.pointer("/msg/params/update/sessionUpdate") == Some(&json!("agent_message_chunk"))
        })
        .filter_map(|e| e.pointer("/msg/params/update/content/text").and_then(Value::as_str))
        .filter_map(|text| serde_json::from_str(text).ok())
        .next_back()
        .expect("the agent answered the probe");
    assert_eq!(answer["outside"], "denied", "{which} message via {via}: {answer}");
    assert_eq!(answer["cwd"], "allowed", "{which} message via {via}: {answer}");
    assert!(!outside.exists(), "a file landed outside the chat's folder");
    let checked = events
        .iter()
        .filter(|e| e["kind"] == "remote_sandbox" && e["msg"]["canary"] == "passed")
        .count();
    let starts = if which == "first" { 1 } else { 2 };
    assert!(checked >= starts, "{which} message via {via}: {checked} sandbox checks");
}
