use cmuxd::noise_server::NoiseServerConfig;
use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_net::{
    FrameTransport, NoiseTransport, PeerAuthStore, ResumeCursor, StaticKeypair,
    send_resume_subscribe,
};
use cmuxd_proto::{EventSeq, Request, StreamFrame};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::net::TcpStream;
use tokio::sync::watch;

fn temp_dir(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "cmuxd-noise-{label}-{}-{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn noise_rpc(
    noise: &mut NoiseTransport<TcpStream>,
    id: &str,
    method: &str,
    params: Value,
) -> Value {
    noise
        .send_frame(&StreamFrame::Request(Request::new(id, method, params)))
        .await
        .expect("send Noise RPC");
    match tokio::time::timeout(Duration::from_secs(5), noise.recv_frame())
        .await
        .expect("Noise RPC timeout")
        .expect("Noise RPC recv")
    {
        Some(StreamFrame::Response(resp)) => {
            assert!(resp.ok, "Noise RPC {method} failed: {:?}", resp.error);
            resp.result.unwrap_or(Value::Null)
        }
        other => panic!("expected Response frame for {method}, got {other:?}"),
    }
}

#[tokio::test]
async fn noise_xx_remote_terminal_acp_chat_untrusted_reject_and_resume_e2e() {
    let dir = temp_dir("e2e");
    let server_key = StaticKeypair::load_or_create(&dir.join("server.key")).unwrap();
    let client_key = StaticKeypair::load_or_create(&dir.join("client.key")).unwrap();
    let rogue_key = StaticKeypair::generate().unwrap();

    let mut server_auth = PeerAuthStore::new();
    server_auth.allow_peer(client_key.public.clone(), "trusted-client");

    let server = DaemonServer::bind(DaemonConfig {
        socket_path: dir.join("cmuxd.sock"),
        state_dir: Some(dir.join("state")),
        session_name: "noise-remote-test".into(),
        exit_with_pid: None,
        install_key: None,
        noise: Some(NoiseServerConfig {
            listen_addr: "127.0.0.1:0".into(),
            keypair: server_key.clone(),
            auth: server_auth,
        }),
    })
    .expect("bind cmuxd with Noise XX listener");

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let (addr_tx, addr_rx) = tokio::sync::oneshot::channel();
    let srv_handle = tokio::spawn(async move {
        // Bind noise listener via run_until_shutdown; capture bound addr by using a direct listener
        server
            .run_until_shutdown_with_noise_notify(shutdown_rx, Some(addr_tx))
            .await
    });
    let noise_addr = tokio::time::timeout(Duration::from_secs(5), addr_rx)
        .await
        .expect("noise listen addr timeout")
        .expect("noise listen addr recv");

    // 1. Untrusted rogue client MUST be rejected by Noise XX static key verification
    let mut client_auth = PeerAuthStore::new();
    client_auth.allow_peer(server_key.public.clone(), "cmuxd-server");
    let rogue_tcp = TcpStream::connect(noise_addr).await.unwrap();
    let mut rogue = NoiseTransport::connect_initiator(rogue_tcp, &rogue_key, &client_auth)
        .await
        .expect("initiator completes handshake before responder rejects");
    // Server drops untrusted peer immediately after verifying initiator static key
    let _ = rogue
        .send_frame(&StreamFrame::Request(Request::new("r1", "ping", json!({}))))
        .await;
    let rogue_res = tokio::time::timeout(Duration::from_secs(2), rogue.recv_frame()).await;
    match rogue_res {
        Ok(Ok(None)) | Ok(Err(_)) => {}
        other => panic!("untrusted peer must be disconnected, got {other:?}"),
    }

    // 2. Trusted client connects over encrypted Noise XX
    let tcp1 = TcpStream::connect(noise_addr).await.unwrap();
    let mut noise = NoiseTransport::connect_initiator(tcp1, &client_key, &client_auth)
        .await
        .expect("trusted Noise XX handshake");

    // Remote workspace + real remote PTY terminal over Noise XX
    let ws = noise_rpc(
        &mut noise,
        "w1",
        "workspace.create",
        json!({ "title": "Remote Linux WS", "cwd": "/tmp" }),
    )
    .await;
    let ws_id = ws["workspace_id"].as_str().unwrap().to_string();
    assert!(!ws_id.is_empty());

    let term = noise_rpc(
        &mut noise,
        "t1",
        "terminal.spawn",
        json!({ "program": "/bin/sh", "cwd": "/tmp", "cols": 80, "rows": 24 }),
    )
    .await;
    let tid = term["terminal_id"].as_str().unwrap().to_string();
    noise_rpc(
        &mut noise,
        "t2",
        "terminal.write",
        json!({ "terminal_id": tid, "data": "echo NOISE_REMOTE_TERM_PROOF\n" }),
    )
    .await;

    let mut saw_term = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        let snap = noise_rpc(
            &mut noise,
            "t3",
            "terminal.snapshot",
            json!({ "terminal_id": tid }),
        )
        .await;
        if snap["lines"]
            .as_array()
            .unwrap_or(&Vec::new())
            .iter()
            .filter_map(Value::as_str)
            .any(|l| l.contains("NOISE_REMOTE_TERM_PROOF"))
        {
            saw_term = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    assert!(
        saw_term,
        "remote Noise XX terminal did not echo expected marker"
    );

    // Real remote ACP stdio agent session over Noise XX
    let acp_script = r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m = msg.get("method")
    mid = msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
    elif m == "session/new":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"remote-acp-1"}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"remote-acp-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"REMOTE_NOISE_ACP_REPLY"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}), flush=True)
"#;
    let agt = noise_rpc(
        &mut noise,
        "a1",
        "agent.start",
        json!({
            "kind": "acp_stdio",
            "title": "Remote ACP Chat",
            "cwd": "/tmp",
            "command": "python3",
            "args": ["-u", "-c", acp_script],
        }),
    )
    .await;
    let sid = agt["session_id"].as_str().unwrap().to_string();
    noise_rpc(
        &mut noise,
        "a2",
        "agent.send",
        json!({ "session_id": sid, "prompt": "hello over Noise XX" }),
    )
    .await;

    let mut saw_acp = false;
    let acp_deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < acp_deadline {
        let tr = noise_rpc(
            &mut noise,
            "a3",
            "agent.transcript",
            json!({ "session_id": sid, "after_seq": 0 }),
        )
        .await;
        if tr["entries"]
            .as_array()
            .unwrap_or(&Vec::new())
            .iter()
            .any(|e| e.to_string().contains("REMOTE_NOISE_ACP_REPLY"))
        {
            saw_acp = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(saw_acp, "remote Noise XX ACP agent did not produce reply");

    // 3. Subscribe from EventSeq(0), drop TCP mid-stream, mutate daemon, reconnect with ResumeCursor
    let mut cursor = ResumeCursor::new(EventSeq(0));
    let head1 = send_resume_subscribe(&mut noise, &cursor)
        .await
        .expect("initial resume subscribe");
    assert!(head1.as_u64() >= 1);
    let mut received_seqs = Vec::new();
    while cursor.last_seen() < head1 {
        let frame = tokio::time::timeout(Duration::from_secs(3), noise.recv_frame())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        if let StreamFrame::Event(rec) = frame
            && let Some(acc) = cursor.accept(rec)
        {
            received_seqs.push(acc.seq.as_u64());
        }
    }
    let split_seq = cursor.last_seen();
    assert_eq!(split_seq, head1);

    // Drop the Noise TCP connection completely!
    drop(noise);

    // While first client is disconnected, another authorized client mutates daemon state
    let tcp_mut = TcpStream::connect(noise_addr).await.unwrap();
    let mut mutator = NoiseTransport::connect_initiator(tcp_mut, &client_key, &client_auth)
        .await
        .unwrap();
    noise_rpc(
        &mut mutator,
        "m1",
        "workspace.create",
        json!({ "title": "Created While Disconnected", "cwd": "/tmp" }),
    )
    .await;
    noise_rpc(
        &mut mutator,
        "m2",
        "tab.create",
        json!({ "title": "Tab While Disconnected", "kind": "terminal" }),
    )
    .await;
    drop(mutator);

    // Reconnect original client with its preserved ResumeCursor -> zero drops, zero dupes!
    let tcp2 = TcpStream::connect(noise_addr).await.unwrap();
    let mut noise2 = NoiseTransport::connect_initiator(tcp2, &client_key, &client_auth)
        .await
        .unwrap();
    let head2 = send_resume_subscribe(&mut noise2, &cursor)
        .await
        .expect("reconnect resume subscribe");
    assert!(head2 > split_seq, "expected new events after disconnect");
    while cursor.last_seen() < head2 {
        let frame = tokio::time::timeout(Duration::from_secs(3), noise2.recv_frame())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        if let StreamFrame::Event(rec) = frame {
            let acc = cursor
                .accept(rec)
                .expect("must not receive duplicate EventSeq on resume");
            received_seqs.push(acc.seq.as_u64());
        }
    }
    let expected: Vec<u64> = (1..=head2.as_u64()).collect();
    assert_eq!(
        received_seqs, expected,
        "EventSeq stream across Noise XX disconnect/reconnect must have zero gaps and zero duplicates"
    );

    let _ = shutdown_tx.send(true);
    drop(noise2);
    srv_handle.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}
