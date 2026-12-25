//! A gateway launched under an earlier Chief retains its owner across adoption.
use super::*;

/// A harness still carries the authorization and URL of the daemon
/// that registered it. On upgrade the replacement may have only the
/// static CLI next to it. Exercise the real HTTP gateway, not just the
/// environment assembled for a freshly started chat.
#[tokio::test]
async fn a_chief_gateway_upgrades_a_kept_launch_with_a_static_replacement_cli() {
    use acpmux::mcp_gateway::{self, Launch};
    use std::os::unix::fs::PermissionsExt;
    use tokio::io::AsyncReadExt;
    let dir = cmux_unix_socket::short_test_dir("agw");
    let user = dir.path().canonicalize().unwrap();
    let mux = user.join("chief");
    let home = mux.join("acpmux");
    let socket = home.join("acpmux.sock");
    let tools = user.join("replacement");
    for folder in [&home, &tools, &mux.join("optchat"), &mux.join("state")] {
        std::fs::create_dir_all(folder).unwrap();
        std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let cli = user.join("cmux");
    let sibling = tools.join("cmux");
    std::fs::write(&sibling, "#!/bin/sh\nexit 2\n").unwrap();
    std::fs::write(&cli,r#"#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:]==["help","mcp"]: sys.exit(0)
args=sys.argv[1:]
control=None
if args[:1]==["--app-socket"]:
    control=args[1]
    args=args[2:]
if args!=["mcp","serve"]: sys.exit(2)
# The older CLI substitutes its bundle's control socket for a
# missing Chief app link unless an explicit --app-socket was given.
resolved=control or (os.environ["CMUX_SOCKET_PATH"] if os.path.exists(os.environ["CMUX_SOCKET_PATH"]) else "/other/nightly.sock")
import pathlib, threading, time
root=pathlib.Path(sys.argv[0]).parent
def slow(m, marker):
    (root/marker).touch()
    for _ in range(1500):
        if (root/"resume").exists():
            print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":{"content":[{"type":"text","text":marker}]}}),flush=True)
            return
        time.sleep(0.01)
for line in sys.stdin:
    m=json.loads(line)
    marker=m.get("params",{}).get("arguments",{}).get("hold")
    if marker:
        threading.Thread(target=slow,args=(m,marker),daemon=True).start()
        continue
    if "id" not in m: continue
    if m["method"]=="initialize":
        out={"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"kept","version":"0"}}
    else:
        values={k:os.getenv(k) for k in ["CMUX_TUI_SOCKET","CMUX_SOCKET_PATH","ACPMUX_SOCKET","CMUX_CHIEF_OWNER_SOCKET","CMUX_MCP_TOOLS","CMUX_BIN"]}
        values["resolved"]=resolved
        values["browser"]=os.getenv("CMUX_BROWSER_HOST_SOCKET") or "/other/browser-host.sock"
        out={"content":[{"type":"text","text":json.dumps(values)}]}
    print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":out}),flush=True)
"#).unwrap();
    for p in [&cli, &sibling] {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let cfg = json!({"harnesses":{"fcodex":{"argv":["python3",FAKE],"family":"codex"}},"defaultHarness":"fcodex","store":{"mode":"local"}});
    std::fs::write(home.join("config.json"), cfg.to_string()).unwrap();
    let config: acpmux::config::Config = serde_json::from_value(cfg).unwrap();
    let session = "chat-pre-upgrade";
    let meta: acpmux::store::SessionMeta = serde_json::from_value(json!({
        "schema":acpmux::store::META_SCHEMA,"id":session,"name":session,"harness":"fcodex",
        "cwd":user,"status":"idle","createdAt":1,"updatedAt":1,
        "preset":format!("optchat-chief-codex-{}",home_id(&mux)),"sessionEnv":{"MUX_HOME":mux}
    }))
    .unwrap();
    acpmux::store::open(&config.store, &home).unwrap().save(&meta).unwrap();
    acpmux::store::catch_up_journal(&config.store, &home).unwrap();
    // Write the old daemon's launch and its own test-only listener
    // record. Binding an in-process gateway would retain a duplicate
    // handover fd in this test process for the life of the test.
    let launch = Launch {
        command: cli.clone(),
        args: vec!["mcp".into(), "serve".into()],
        cwd: Some(user.clone()),
        env: vec![
            ("CMUX_MCP_TOOLS".into(), "pr_state".into()),
            ("CMUX_TUI_SOCKET".into(), "/other/daemon".into()),
        ],
    };
    let file = mcp_gateway::launch_path(&home, session);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(file, json!({"launch":launch}).to_string()).unwrap();
    let port = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap().local_addr().unwrap().port();
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    let hex = |bytes: &[u8]| bytes.iter().map(|v| format!("{v:02x}")).collect::<String>();
    std::fs::write(
        home.join("run/mcp-gateway.json"),
        json!({"key":hex(&key),"port":port,"earlier":[]}).to_string(),
    )
    .unwrap();
    let mac = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &key);
    let authorization =
        format!("Bearer {}", hex(ring::hmac::sign(&mac, session.as_bytes()).as_ref()));
    let mut cmd = daemon_env::command(&user, daemon_env::Agents::StandIn, &[]);
    cmd.args(["daemon", "run", "--ready-fd", "1", "--log", "warn"])
        .env("HOME", &user)
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_CHIEF_MUX_HOME", &mux)
        .env("CMUX_AGENT_TOOLS_BIN_DIR", &tools)
        .env("CMUX_SOCKET_PATH", user.join("direct.sock"))
        .env_remove("CMUX_APP_DAEMON_SOCKET")
        .env_remove("CMUX_CHIEF_OWNER_SOCKET")
        .env_remove("CMUX_TUI_SOCKET")
        .env_remove("CMUX_MUX_SOCKET")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit());
    let mut child = tokio::process::Command::from(cmd).kill_on_drop(true).spawn().unwrap();
    let mut stdout = tokio::io::BufReader::new(child.stdout.take().unwrap()).lines();
    tokio::time::timeout(Duration::from_secs(30), async {
        while let Some(line) = stdout.next_line().await.unwrap() {
            if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true) {
                return;
            }
        }
        panic!("no gateway daemon")
    })
    .await
    .unwrap();
    let mut pending = vec![];
    for (id, method, params) in [
        (
            1,
            "initialize",
            json!({"protocolVersion":"2025-06-18","clientInfo":{"name":"old","version":"0"},"capabilities":{}}),
        ),
        (2, "tools/call", json!({"name":"pr_state","arguments":{}})),
        (3, "tools/call", json!({"name":"pr_state","arguments":{}})),
    ] {
        if id == 3 {
            // Two calls are accepted but neither has an answer yet.
            // The next request needs the new route. The two old ones
            // must still get their own replies, for JSON and SSE.
            for (n, marker, accept) in
                [(4, "json", "application/json"), (5, "events", "text/event-stream")]
            {
                let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
                let body = json!({"id":n,"jsonrpc":"2.0","method":"tools/call","params":{"name":"pr_state","arguments":{"hold":marker},"_meta":{"progressToken":marker}}}).to_string();
                stream.write_all(format!("POST /mcp/{session} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: {}\r\nContent-Type: application/json\r\nAccept: {accept}\r\nContent-Length: {}\r\n\r\n{body}",authorization,body.len()).as_bytes()).await.unwrap();
                tokio::time::timeout(Duration::from_secs(5), async {
                    while !user.join(marker).exists() {
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                })
                .await
                .unwrap();
                pending.push((n, marker, stream));
            }
            std::os::unix::fs::symlink(
                user.join("reopened.sock"),
                mux.join("state/app-daemon.sock"),
            )
            .unwrap();
        }
        let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let body = json!({"id":id,"jsonrpc":"2.0","method":method,"params":params}).to_string();
        stream.write_all(format!("POST /mcp/{session} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",authorization,body.len()).as_bytes()).await.unwrap();
        let mut response = String::new();
        tokio::time::timeout(Duration::from_secs(15), stream.read_to_string(&mut response))
            .await
            .unwrap()
            .unwrap();
        let (status, body) = response.split_once("\r\n\r\n").unwrap();
        assert!(status.starts_with("HTTP/1.1 200"), "{response}");
        let result: Value = serde_json::from_str(body).unwrap();
        assert!(result.get("error").is_none(), "{result}");
        if id == 1 {
            assert_eq!(result["result"]["serverInfo"]["name"], "kept");
            continue;
        }
        let env: Value =
            serde_json::from_str(result["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(env["CMUX_MCP_TOOLS"], "pr_state");
        assert_eq!(env["CMUX_CHIEF_OWNER_SOCKET"], json!(mux.join("optchat/owner.sock")));
        assert_eq!(env["CMUX_SOCKET_PATH"], json!(mux.join("state/app.sock")));
        assert_eq!(env["resolved"], json!(mux.join("state/app.sock")));
        assert_eq!(
            env["browser"],
            json!(cmux_tui_platform::browser_host_socket::for_daemon(&if id == 3 {
                user.join("reopened.sock")
            } else {
                mux.join("state/app-daemon.sock")
            }))
        );
        assert_eq!(env["CMUX_TUI_SOCKET"], json!(mux.join("state/app-daemon.sock")));
        assert_eq!(env["ACPMUX_SOCKET"], json!(socket));
        assert_eq!(env["CMUX_BIN"], json!(cli));
    }
    std::fs::write(user.join("resume"), "ok").unwrap();
    for (id, marker, mut stream) in pending {
        let mut response = String::new();
        tokio::time::timeout(Duration::from_secs(5), stream.read_to_string(&mut response))
            .await
            .unwrap()
            .unwrap();
        let (_, body) = response.split_once("\r\n\r\n").unwrap();
        let json = if marker == "events" {
            body.lines()
                .find_map(|l| l.strip_prefix("data: "))
                .unwrap_or_else(|| panic!("{response}"))
        } else {
            body
        };
        let result: Value = serde_json::from_str(json).unwrap();
        assert_eq!(result["id"], id);
        assert_eq!(result["result"]["content"][0]["text"], marker, "lost in-flight call: {result}");
    }
    let mut client = Rpc::connect(&socket).await;
    client.call("_acpmux/shutdown", json!({"endAgents":true})).await;
    assert!(
        tokio::time::timeout(Duration::from_secs(20), child.wait())
            .await
            .unwrap()
            .unwrap()
            .success()
    );
}
