use cmuxd_net::{
    FrameTransport, NetError, NoiseTransport, PeerAuthStore, PeerIdentity, ResumeCursor,
    StaticKeypair, handle_resume_subscribe, send_resume_subscribe,
};
#[cfg(unix)]
use cmuxd_net::{UnixFrameTransport, UnixSocketServer};
use cmuxd_proto::{EventRecord, EventSeq, KernelEvent, PaneId, ScreenId, StreamFrame, WorkspaceId};
#[cfg(unix)]
use cmuxd_proto::{Request, Response};
#[cfg(unix)]
use serde_json::json;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::sync::{Arc, Mutex};
use tokio::net::{TcpListener, TcpStream};

fn sample_event(seq: u64) -> EventRecord {
    EventRecord {
        seq: EventSeq(seq),
        ts_ms: 1_000 + seq,
        event: KernelEvent::WorkspaceFocused {
            workspace_id: WorkspaceId::from_counter(seq),
        },
    }
}

#[cfg(unix)]
#[tokio::test]
async fn unix_socket_permissions_stale_recovery_and_live_guard() {
    let sock_path = std::env::temp_dir().join(format!(
        "cmuxd_net_unix_{}_{}.sock",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));

    // Create a stale socket file on disk (simulated dead process)
    std::fs::write(&sock_path, b"stale").unwrap();

    // Server detects stale path, unlinks, binds, and applies 0600 permissions
    let server = UnixSocketServer::bind(&sock_path).expect("bind recovering stale socket");
    let mode = std::fs::metadata(&sock_path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600, "unix socket must be 0600");

    // Second bind while first server is live MUST refuse with SocketInUse
    let dup = UnixSocketServer::bind(&sock_path);
    assert!(matches!(dup, Err(NetError::SocketInUse(_))));

    let accept_task = tokio::spawn(async move {
        // Skip the empty connection queued by the live-guard stale-socket probe above.
        loop {
            let mut srv = server.accept_framed().await.unwrap();
            let Some(req) = srv.recv_frame().await.unwrap() else {
                continue;
            };
            assert!(matches!(req, StreamFrame::Request(_)));
            srv.send_frame(&StreamFrame::Response(Response::ok(
                "1",
                json!({ "pong": true }),
            )))
            .await
            .unwrap();
            srv.close().await.unwrap();
            break;
        }
    });

    let mut client = UnixFrameTransport::connect(&sock_path).await.unwrap();
    assert!(matches!(
        client.peer_identity(),
        PeerIdentity::LocalUnix { .. }
    ));
    client
        .send_frame(&StreamFrame::Request(Request::new("1", "ping", json!({}))))
        .await
        .unwrap();
    let resp = client.recv_frame().await.unwrap().unwrap();
    assert!(matches!(resp, StreamFrame::Response(r) if r.ok));
    client.close().await.unwrap();
    accept_task.await.unwrap();
}

#[tokio::test]
async fn noise_xx_loopback_handshake_chunking_and_untrusted_rejection() {
    let server_kp = StaticKeypair::generate().unwrap();
    let client_kp = StaticKeypair::generate().unwrap();
    let rogue_kp = StaticKeypair::generate().unwrap();

    let mut server_auth = PeerAuthStore::new();
    server_auth.allow_peer(client_kp.public.clone(), "trusted-client");

    let mut client_auth = PeerAuthStore::new();
    client_auth.allow_peer(server_kp.public.clone(), "trusted-server");

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    // 1. Valid mutually authenticated Noise XX handshake + >70 KiB chunked payload
    let srv_kp_clone = server_kp.clone();
    let srv_auth_clone = server_auth.clone();
    let srv_task = tokio::spawn(async move {
        let (sock, _) = listener.accept().await.unwrap();
        let mut t = NoiseTransport::accept_responder(sock, &srv_kp_clone, &srv_auth_clone)
            .await
            .unwrap();
        assert!(matches!(
            t.peer_identity(),
            PeerIdentity::NoisePeer { label: Some(ref l), .. } if l == "trusted-client"
        ));
        let frame = t.recv_frame().await.unwrap().unwrap();
        t.send_frame(&frame).await.unwrap();
        t.close().await.unwrap();

        // Second connection from rogue client must be rejected!
        let (sock2, _) = listener.accept().await.unwrap();
        let err = NoiseTransport::accept_responder(sock2, &srv_kp_clone, &srv_auth_clone).await;
        assert!(matches!(err, Err(NetError::UntrustedPeer { .. })));
    });

    let sock = TcpStream::connect(addr).await.unwrap();
    let mut client = NoiseTransport::connect_initiator(sock, &client_kp, &client_auth)
        .await
        .unwrap();

    let big_title = "x".repeat(72 * 1024);
    let big_frame = StreamFrame::Event(EventRecord {
        seq: EventSeq(99),
        ts_ms: 1234,
        event: KernelEvent::WorkspaceCreated {
            workspace_id: WorkspaceId::from_counter(1),
            screen_id: ScreenId::from_counter(1),
            pane_id: PaneId::from_counter(1),
            title: big_title.clone(),
            cwd: "/big".into(),
        },
    });
    client.send_frame(&big_frame).await.unwrap();
    let echoed = client.recv_frame().await.unwrap().unwrap();
    assert_eq!(echoed, big_frame);
    client.close().await.unwrap();

    // 2. Rogue client attempts connection -> server rejects untrusted static key
    let rogue_sock = TcpStream::connect(addr).await.unwrap();
    let _ = NoiseTransport::connect_initiator(rogue_sock, &rogue_kp, &client_auth).await;
    srv_task.await.unwrap();
}

#[tokio::test]
async fn noise_xx_reconnect_cursor_replay_zero_drops_zero_dupes() {
    let server_kp = StaticKeypair::generate().unwrap();
    let client_kp = StaticKeypair::generate().unwrap();

    let mut server_auth = PeerAuthStore::new();
    server_auth.allow_peer(client_kp.public.clone(), "laptop");
    let mut client_auth = PeerAuthStore::new();
    client_auth.allow_peer(server_kp.public.clone(), "mac-studio");

    let events = Arc::new(Mutex::new((1..=10).map(sample_event).collect::<Vec<_>>()));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    let srv_events = Arc::clone(&events);
    let srv_kp = server_kp.clone();
    let srv_auth = server_auth.clone();
    let server_task = tokio::spawn(async move {
        // Session 1: replay events 1..=10, then drop connection
        let (s1, _) = listener.accept().await.unwrap();
        let mut t1 = NoiseTransport::accept_responder(s1, &srv_kp, &srv_auth)
            .await
            .unwrap();
        handle_resume_subscribe(&mut t1, |after| {
            let guard = srv_events.lock().unwrap();
            let head = guard.last().map(|e| e.seq).unwrap_or(EventSeq::ZERO);
            let slice = guard.iter().filter(|e| e.seq > after).cloned().collect();
            (slice, head)
        })
        .await
        .unwrap();
        drop(t1);

        // Session 2: replay missed events 11..=20 after reconnect
        let (s2, _) = listener.accept().await.unwrap();
        let mut t2 = NoiseTransport::accept_responder(s2, &srv_kp, &srv_auth)
            .await
            .unwrap();
        handle_resume_subscribe(&mut t2, |after| {
            let guard = srv_events.lock().unwrap();
            let head = guard.last().map(|e| e.seq).unwrap_or(EventSeq::ZERO);
            let slice = guard.iter().filter(|e| e.seq > after).cloned().collect();
            (slice, head)
        })
        .await
        .unwrap();
        t2.close().await.unwrap();
    });

    let mut cursor = ResumeCursor::default();
    let mut received_seqs = Vec::new();

    // First connection: receives 1..=10 then hits EOF
    {
        let sock = TcpStream::connect(addr).await.unwrap();
        let mut client = NoiseTransport::connect_initiator(sock, &client_kp, &client_auth)
            .await
            .unwrap();
        let head = send_resume_subscribe(&mut client, &cursor).await.unwrap();
        assert_eq!(head, EventSeq(10));
        while let Some(frame) = client.recv_frame().await.unwrap() {
            if let StreamFrame::Event(rec) = frame
                && let Some(accepted) = cursor.accept(rec)
            {
                received_seqs.push(accepted.seq.as_u64());
            }
        }
    }
    assert_eq!(cursor.last_seen(), EventSeq(10));

    // Produce events 11..=20 while client is disconnected
    {
        let mut guard = events.lock().unwrap();
        for seq in 11..=20 {
            guard.push(sample_event(seq));
        }
    }

    // Reconnect over fresh Noise XX tunnel & resume from EventSeq(10)
    {
        let sock = TcpStream::connect(addr).await.unwrap();
        let mut client = NoiseTransport::connect_initiator(sock, &client_kp, &client_auth)
            .await
            .unwrap();
        let head = send_resume_subscribe(&mut client, &cursor).await.unwrap();
        assert_eq!(head, EventSeq(20));
        while let Some(frame) = client.recv_frame().await.unwrap() {
            if let StreamFrame::Event(rec) = frame
                && let Some(accepted) = cursor.accept(rec)
            {
                received_seqs.push(accepted.seq.as_u64());
            }
        }
    }

    server_task.await.unwrap();
    let expected: Vec<u64> = (1..=20).collect();
    assert_eq!(
        received_seqs, expected,
        "must receive contiguous 1..=20 with 0 drops/0 dupes"
    );
}
