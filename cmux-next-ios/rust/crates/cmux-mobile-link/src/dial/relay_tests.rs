use super::*;

#[test]
fn the_relay_url_is_the_signaling_host_with_the_session_and_device() {
    let session = "6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11";
    let device = "0a6b7c8d-1111-4222-8333-944455566677";
    assert_eq!(
        relay_url("https://mobile-api.cmux.dev/", session, device).as_deref(),
        Some(
            "wss://mobile-api.cmux.dev/v1/relay/6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11?deviceId=0a6b7c8d-1111-4222-8333-944455566677"
        )
    );
    assert_eq!(
        relay_url("http://127.0.0.1:9000", session, device).as_deref(),
        Some(&*format!("ws://127.0.0.1:9000/v1/relay/{session}?deviceId={device}"))
    );
    assert_eq!(relay_url("ftp://x", session, device), None);
    // Ids go into the path and query as they are: nothing but hex and dashes.
    assert_eq!(relay_url("https://x", "../../v1/ice", device), None);
    assert_eq!(relay_url("https://x", session, "a&b=c"), None);
}

#[test]
fn a_join_url_carries_netcheck_only_when_there_is_one() {
    let session = "6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11";
    let device = "0a6b7c8d-1111-4222-8333-944455566677";
    let plain = relay_url("https://mobile-api.cmux.dev", session, device);
    assert_eq!(join_url("https://mobile-api.cmux.dev", session, device, None), plain);
    assert_eq!(
        join_url("https://mobile-api.cmux.dev", session, device, Some("wnam:31,enam:72")),
        plain.map(|url| url + "&netcheck=wnam:31,enam:72")
    );
    assert_eq!(join_url("ftp://x", session, device, Some("wnam:31")), None);
}

/// Wire lockstep, new client to old relay: a relay that reads only
/// `deviceId` (every relay before netcheck, and the test relay) takes a
/// join that reports `netcheck=` and carries frames as before.
#[tokio::test]
async fn a_join_with_netcheck_works_against_a_relay_that_ignores_it() {
    use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let session = "6f1c2a8e-1b7d-4c2e-9a51-3b9f0d2e7c11";
    let device = "0a6b7c8d-1111-4222-8333-944455566677";
    let peer_device = "1b7c8d9e-2222-4333-8444-a55566677788";
    let peer = PeerId(*uuid::Uuid::parse_str(peer_device).unwrap().as_bytes());
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut seen = String::new();
        // tungstenite's handshake callback returns its own large `ErrorResponse`; this test never builds one.
        #[allow(clippy::result_large_err)]
        let callback = |request: &Request, mut response: Response| {
            seen = request.uri().to_string();
            response.headers_mut().insert("sec-websocket-protocol", SUBPROTOCOL.parse().unwrap());
            Ok(response)
        };
        let mut socket = tokio_tungstenite::accept_hdr_async(stream, callback).await.unwrap();
        // The old relay's read of the query: `deviceId` and nothing else.
        let (_, query) = seen.split_once('?').unwrap();
        let joined = query.split('&').find_map(|kv| kv.strip_prefix("deviceId=")).unwrap().to_owned();
        let frame = RelayFrame::datagrams(peer, &[b"hello"]).unwrap().encode().unwrap();
        socket.send(Message::Binary(frame.into())).await.unwrap();
        let Some(Ok(Message::Binary(bytes))) = socket.next().await else { panic!("no frame") };
        let echoed = RelayFrame::decode(&bytes).unwrap();
        (seen, joined, echoed.split_datagrams().unwrap().into_iter().map(<[u8]>::to_vec).collect::<Vec<_>>())
    });
    let endpoint = RelayEndpoint::with_token(format!("http://{addr}"), None, device, "user:u");
    let mut carrier = RelayCarrier::join_with(&endpoint, session, peer_device, None, Some("wnam:31,enam:72"))
        .await
        .unwrap();
    assert_eq!(&carrier.inbound.recv().await.unwrap()[..], b"hello");
    carrier.send(b"back", SendClass::Control);
    let (seen, joined, echoed) = server.await.unwrap();
    assert_eq!(seen, format!("/v1/relay/{session}?deviceId={device}&netcheck=wnam:31,enam:72"));
    assert_eq!(joined, device);
    assert_eq!(echoed, vec![b"back".to_vec()]);
}

#[test]
fn the_endpoint_names_its_host_and_hides_its_token() {
    let endpoint = RelayEndpoint::with_token("https://mobile-api.cmux.dev/x", None, "dev", "secret-token");
    assert_eq!(endpoint.host(), "mobile-api.cmux.dev");
    assert!(!format!("{endpoint:?}").contains("secret-token"));
}

#[test]
fn the_relay_is_a_braid_carrier_on_the_last_rung() {
    let endpoint = |base: &str| RelayEndpoint::with_token(base, None, "dev", "t").carrier_endpoint();
    let wss = endpoint("https://mobile-api.cmux.dev/");
    assert_eq!(wss.kind, CarrierKind::WssRelay);
    assert_eq!(wss.address, "mobile-api.cmux.dev:443");
    assert_eq!(wss.host, "mobile-api.cmux.dev");
    assert!(wss.on_443() && wss.login.is_none());
    assert_eq!(endpoint("http://127.0.0.1:9000").address, "127.0.0.1:9000");
    assert_eq!(endpoint("http://relay.test").address, "relay.test:80");
    assert_eq!(endpoint("https://[::1]").address, "[::1]:443");
    assert_eq!(endpoint("https://[::1]:8443").address, "[::1]:8443");
    assert_eq!(cmux_braid_carrier::rank(&wss).0, cmux_braid_carrier::Rung::LastResort);
    // A network whose only way out is a proxy keeps the relay on 443, and drops it elsewhere.
    let proxy = cmux_braid_carrier::NetFacts { proxy_only: true, ..Default::default() };
    assert!(cmux_braid_carrier::usable(&wss, proxy));
    assert!(!cmux_braid_carrier::usable(&endpoint("https://relay.test:8443"), proxy));
    let rung = RelayRung {
        endpoint: &RelayEndpoint::with_token("https://x", None, "dev", "t"),
        session_id: "s",
        peer_device: "p",
        ticket: None,
    };
    assert_eq!(rung.kind(), CarrierKind::WssRelay);
    assert!(rung.reliable());
}

#[test]
fn a_relay_failure_survives_the_carrier_error() {
    let refused = RelayFailure::Refused { status: 503, code: "relay_off".into() };
    let back = RelayFailure::from_io(std::io::Error::other(refused.clone()));
    assert_eq!(back, refused);
    assert!(back.is_final(), "a refusal stays final through the carrier");
    let other = RelayFailure::from_io(std::io::Error::other("no route"));
    assert_eq!(other, RelayFailure::Unreachable { detail: "no route".into() });
}

/// Opening another carrier's endpoint is refused before any join.
#[tokio::test]
async fn the_relay_rung_opens_only_relay_endpoints() {
    let relay = RelayEndpoint::with_token("https://x", None, "dev", "t");
    let rung = RelayRung { endpoint: &relay, session_id: "s", peer_device: "p", ticket: None };
    let turn = Endpoint {
        kind: CarrierKind::TurnTls,
        address: "t.example:443".into(),
        host: "t.example".into(),
        login: None,
    };
    let error = rung.open(&turn).await.expect_err("refused");
    assert!(error.to_string().contains("another carrier"));
}

#[test]
fn a_refusal_that_retrying_cannot_change_is_final() {
    let refused = |status, code: &str| RelayFailure::Refused { status, code: code.into() };
    assert!(refused(503, "relay_off").is_final());
    assert!(refused(404, "not_found").is_final());
    assert!(refused(403, "not_in_session").is_final());
    assert!(!refused(401, "unauthorized").is_final());
    assert!(!refused(502, "").is_final());
    assert!(!RelayFailure::Timeout.is_final());
    // A proxy's policy can change with the network: the join is tried again.
    assert!(!RelayFailure::ProxyRefused { detail: "proxy said 403".into() }.is_final());
    assert_eq!(refused(503, "relay_off").describe(), "refused (503 relay_off)");
}

/// The writer packs what is queued into frames of at most 16 KiB, by
/// class, and the reader takes only frames from the expected peer.
#[tokio::test]
async fn datagrams_cross_in_packed_frames_and_only_from_the_peer() {
    let (client, server) = tokio::io::duplex(1 << 20);
    let (client, server) = tokio::join!(
        tokio_tungstenite::client_async("ws://relay.test/x", client),
        tokio_tungstenite::accept_async(server)
    );
    let (client, _) = client.unwrap();
    let mut server = server.unwrap();
    let peer = PeerId([7; 16]);
    let mut carrier = RelayCarrier::run(client, Some(peer));
    // Enough full-size datagrams to need two frames.
    for i in 0..20u8 {
        carrier.send(&[i; 1200], SendClass::Bulk);
    }
    carrier.send(&[0xaa; 32], SendClass::Control);
    let mut received = Vec::new();
    let mut frames = 0;
    while received.len() < 21 {
        let Some(Ok(Message::Binary(bytes))) = server.next().await else { panic!("no frame") };
        let frame = RelayFrame::decode(&bytes).unwrap();
        assert!(frame.payload.len() <= RELAY_FRAME_MAX_PAYLOAD);
        frames += 1;
        received.extend(frame.split_datagrams().unwrap().into_iter().map(<[u8]>::to_vec));
    }
    assert!((2..=4).contains(&frames), "{frames} frames");
    assert_eq!(received.iter().map(Vec::len).sum::<usize>(), 20 * 1200 + 32);
    // A frame from someone else is dropped; the peer's arrives.
    let stranger = RelayFrame::datagrams(PeerId([9; 16]), &[b"no"]).unwrap().encode().unwrap();
    let from_peer = RelayFrame::datagrams(peer, &[b"yes", b"too"]).unwrap().encode().unwrap();
    server.send(Message::Binary(stranger.into())).await.unwrap();
    server.send(Message::Text(r#"{"type":"peer","online":true}"#.into())).await.unwrap();
    server.send(Message::Binary(from_peer.into())).await.unwrap();
    assert_eq!(&carrier.inbound.recv().await.unwrap()[..], b"yes");
    assert_eq!(&carrier.inbound.recv().await.unwrap()[..], b"too");
    assert!(carrier.peer_online());
    assert!(!carrier.is_dead());
    // The service closes the socket: the carrier is dead.
    server.close(None).await.unwrap();
    let mut dead = carrier.dead();
    tokio::time::timeout(Duration::from_secs(5), dead.wait_for(|dead| *dead)).await.unwrap().unwrap();
}
