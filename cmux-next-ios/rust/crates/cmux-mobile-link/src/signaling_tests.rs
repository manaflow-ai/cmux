#[test]
fn a_keepalive_tick_sends_the_websocket_ping_and_the_application_ping() {
    use crate::send_queue::Signal;
    assert_eq!(super::keepalive_signals(), [Signal::Ping, Signal::Text("ping".to_owned())]);
    // The service's answer is not a signaling message; the reader ignores it.
    assert!(serde_json::from_str::<super::SignalMessage>("pong").is_err());
}

fn shared_for_test() -> (super::Shared, broadcast::Receiver<SignalingEvent>) {
    let (mailbox, _rx) = mpsc::unbounded_channel();
    let events = broadcast::channel(16).0;
    let rx = events.subscribe();
    let shared = super::Shared {
        device_id: "d".into(),
        ice_base: String::new(),
        token: String::new(),
        build_space: None,
        local: std::sync::atomic::AtomicBool::new(false),
        hub_version: std::sync::atomic::AtomicU32::new(0),
        inbound: tokio::sync::watch::channel(0).0,
        opened: std::time::Instant::now(),
        last_inbound: Mutex::new((std::time::Instant::now(), std::time::SystemTime::now())),
        ping: Mutex::new((None, None)),
        out: Arc::new(SendQueue::default()),
        sessions: Mutex::new(HashMap::new()),
        events,
        mailbox,
        closed: Mutex::new(None),
        pings_unanswered: std::sync::atomic::AtomicU32::new(0),
        link_stat_sent: Mutex::new(None),
        link_stat_refused: std::sync::atomic::AtomicBool::new(false),
        peer_relay_sent: Mutex::new(None),
        peer_relay_refused: std::sync::atomic::AtomicBool::new(false),
        peer_relays: Mutex::default(),
        early_relay_cue: std::sync::atomic::AtomicBool::new(false),
    };
    (shared, rx)
}

#[test]
fn an_older_workers_answer_to_the_application_ping_is_not_an_error_of_a_dial() {
    let (shared, mut events) = shared_for_test();
    let (incoming, _in_rx) = mpsc::unbounded_channel();
    let old_answer = r#"{"type":"error","code":"bad_request","message":"invalid JSON"}"#;
    // A ping is outstanding: its answer from an older Worker is swallowed, once.
    shared.pings_unanswered.store(1, std::sync::atomic::Ordering::Relaxed);
    shared.dispatch_text(old_answer, &incoming);
    assert!(events.try_recv().is_err());
    // No ping outstanding: the same frame is a real session-less error and reaches the dial.
    shared.dispatch_text(old_answer, &incoming);
    assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
    // An error that names a session is never taken for a ping's answer.
    shared.pings_unanswered.store(1, std::sync::atomic::Ordering::Relaxed);
    shared
        .dispatch_text(r#"{"type":"error","code":"bad_request","message":"x","sessionId":"s1"}"#, &incoming);
    assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: Some(_), .. })));
    // A 0.15.0 Worker's pong settles a ping and is dropped.
    shared.dispatch_text("pong", &incoming);
    assert_eq!(shared.pings_unanswered.load(std::sync::atomic::Ordering::Relaxed), 0);
    assert!(events.try_recv().is_err());
}

use super::*;

#[test]
fn an_older_workers_refusal_of_link_stat_stops_stats_and_fails_no_dial() {
    let (shared, mut events) = shared_for_test();
    let (incoming, _in_rx) = mpsc::unbounded_channel();
    let refusal = r#"{"type":"error","code":"bad_request","message":"unknown frame type"}"#;
    // No stat sent: the same frame is a real session-less error.
    shared.dispatch_text(refusal, &incoming);
    assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
    assert!(!shared.link_stat_refused.load(std::sync::atomic::Ordering::Relaxed));
    // A stat just went out: its refusal is swallowed and stops stats on this socket.
    *shared.link_stat_sent.lock().unwrap() = Some(std::time::Instant::now());
    // An outstanding app ping does not take the stat's refusal for its own answer.
    shared.pings_unanswered.store(1, std::sync::atomic::Ordering::Relaxed);
    shared.dispatch_text(refusal, &incoming);
    assert!(events.try_recv().is_err());
    assert!(shared.link_stat_refused.load(std::sync::atomic::Ordering::Relaxed));
    assert_eq!(shared.pings_unanswered.load(std::sync::atomic::Ordering::Relaxed), 1);
    // Another bad_request is not the stat's refusal.
    shared.pings_unanswered.store(0, std::sync::atomic::Ordering::Relaxed);
    shared.dispatch_text(
        r#"{"type":"error","code":"bad_request","message":"to must be a deviceId"}"#,
        &incoming,
    );
    assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: None, .. })));
    // A refusal that names a session is never the stat's.
    shared.dispatch_text(
        r#"{"type":"error","code":"bad_request","message":"unknown frame type","sessionId":"s1"}"#,
        &incoming,
    );
    assert!(matches!(events.try_recv(), Ok(SignalingEvent::Error { session_id: Some(_), .. })));
}

#[test]
fn mailbox_frames_match_the_contract() {
    let frame: SignalMessage = serde_json::from_str(
        r#"{"type":"mailbox","items":[{"id":"r1","from":"p","sealed":"AQ","at":5},{"id":"r2","from":"p","sealed":"AQ"},{"id":"r3","from":"p","sealed":"AQ","at":6,"seq":7}]}"#,
    )
    .unwrap();
    let SignalMessage::Mailbox { items } = frame else { panic!("{frame:?}") };
    assert_eq!(
        items[0],
        MailboxItem { id: "r1".into(), from: "p".into(), sealed: "AQ".into(), at: Some(5), seq: None }
    );
    assert_eq!(items[1].at, None);
    // A store-and-forward hub (API 0.18.0) adds each item's `seq`; an older one sends none.
    assert_eq!((items[1].seq, items[2].seq), (None, Some(7)));
    assert_eq!(
        serde_json::to_value(&items[2]).unwrap(),
        serde_json::json!({"id":"r3","from":"p","sealed":"AQ","at":6,"seq":7})
    );
    assert!(serde_json::to_value(&items[0]).unwrap().get("seq").is_none());
    let ack = SignalMessage::MailboxAck {
        results: vec![
            MailboxResult { id: "r1".into(), applied: true, reason: None, sig: Some("ab".into()) },
            MailboxResult { id: "r2".into(), applied: false, reason: Some("replayed".into()), sig: None },
        ],
    };
    assert_eq!(
        serde_json::to_value(&ack).unwrap(),
        serde_json::json!({"type":"mailbox_ack","results":[{"id":"r1","applied":true,"sig":"ab"},
            {"id":"r2","applied":false,"reason":"replayed"}]})
    );
}

/// Early relay ticket, both ways: an older phone's `wg-init` (no
/// `ticketEarly`) reads as not asking, a new one that does not ask writes
/// no field an older service or Mac could trip on, and only an asking one
/// writes `ticketEarly: true`. `wg-ticket` carries nothing but its kind.
#[test]
fn early_ticket_is_asked_only_by_a_new_dialer() {
    let old: SignalPayload = serde_json::from_value(serde_json::json!(
        {"kind":"wg-init","publicKey":"k","endpoints":[],"overlayIP":"10.77.0.2","relay":"now"}))
    .unwrap();
    assert!(matches!(old, SignalPayload::WgInit { ticket_early: false, .. }));
    let init = |ticket_early| SignalPayload::WgInit {
        public_key: "k".into(),
        endpoints: Vec::new(),
        overlay_ip: "10.77.0.2".into(),
        lanes: Vec::new(),
        relayed: Vec::new(),
        relayed_tls: Vec::new(),
        version: 0,
        relay: Some(RELAY_NOW.into()),
        ticket_early,
        hop: None,
    };
    let quiet = serde_json::to_value(init(false)).unwrap();
    assert!(quiet.get("ticketEarly").is_none(), "{quiet}");
    let asking = serde_json::to_value(init(true)).unwrap();
    assert_eq!(asking["ticketEarly"], serde_json::json!(true));
    let ticket: SignalEnvelope = serde_json::from_value(serde_json::json!(
        {"to":"phone","from":"mac","sessionId":"s","payload":{"kind":"wg-ticket"},"relayTicket":"t"}))
    .unwrap();
    assert!(matches!(ticket.payload, SignalPayload::WgTicket {}));
    assert_eq!(ticket.relay_ticket.as_deref(), Some("t"));
}

#[test]
fn wire_shapes_match_the_contract() {
    let offer = SignalMessage::Signal(Box::new(SignalEnvelope {
        to: "mac".into(),
        from: "phone".into(),
        session_id: "s".into(),
        payload: SignalPayload::WebrtcIce {
            candidate: "c".into(),
            sdp_mid: Some("0".into()),
            sdp_m_line_index: Some(0),
        },
        from_user_id: None,
        relay_ticket: None,
    }));
    let json: serde_json::Value = serde_json::to_value(&offer).unwrap();
    assert_eq!(
        json,
        serde_json::json!({"type":"signal","to":"mac","from":"phone","sessionId":"s",
            "payload":{"kind":"webrtc-ice","candidate":"c","sdpMid":"0","sdpMLineIndex":0}})
    );
    let init: SignalPayload = serde_json::from_value(serde_json::json!(
        {"kind":"wg-init","publicKey":"k","endpoints":["1.2.3.4:5"],"overlayIP":"10.77.0.2"}))
    .unwrap();
    assert!(matches!(init, SignalPayload::WgInit { .. }));
    let with_relayed: SignalPayload = serde_json::from_value(serde_json::json!(
        {"kind":"wg-init","publicKey":"k","endpoints":["1.2.3.4:5","9.9.9.9:7"],"overlayIP":"10.77.0.2",
         "relayed":["9.9.9.9:7"]}))
    .unwrap();
    assert!(matches!(with_relayed, SignalPayload::WgInit { ref relayed, .. } if relayed == &["9.9.9.9:7"]));
    let hello: SignalMessage = serde_json::from_str(
        r#"{"type":"hello","you":"p","macs":[{"deviceId":"m","name":"Mac","online":true,"lastSeenAt":1}]}"#,
    )
    .unwrap();
    assert!(matches!(hello, SignalMessage::Hello { .. }));
}

#[test]
fn wg_endpoints_mapped_label_old_and_new() {
    // A new Mac's announcement: the mapped address is a plain endpoint
    // plus the label, which an older phone (unknown fields) skips.
    let new = SignalPayload::WgEndpoints {
        generation: 5,
        endpoints: vec!["192.168.1.9:4000".into(), "203.0.113.7:4000".into()],
        relayed: Vec::new(),
        relayed_tls: Vec::new(),
        mapped: vec!["203.0.113.7:4000".into()],
        mapped_by: Some("upnp".into()),
        hop: None,
    };
    let value = serde_json::to_value(&new).unwrap();
    assert_eq!(value["mapped"], serde_json::json!(["203.0.113.7:4000"]));
    assert_eq!(value["mappedBy"], "upnp");
    assert_eq!(value["endpoints"][1], "203.0.113.7:4000");
    assert_eq!(serde_json::from_value::<SignalPayload>(value).unwrap(), new);
    // An older Mac's: nothing mapped, and nothing new written back.
    let old: SignalPayload = serde_json::from_value(serde_json::json!(
        {"kind":"wg-endpoints","generation":1,"endpoints":["203.0.113.7:4000"]}))
    .unwrap();
    assert!(matches!(&old, SignalPayload::WgEndpoints { mapped, mapped_by: None, .. } if mapped.is_empty()));
    let text = serde_json::to_string(&old).unwrap();
    assert!(!text.contains("mapped"), "{text}");
}

#[test]
fn wg_versions_and_tls_relayed_addresses() {
    let resp: SignalPayload = serde_json::from_value(serde_json::json!(
        {"kind":"wg-resp","publicKey":"k","endpoints":["9.9.9.9:7"],"overlayIP":"10.77.0.1",
         "relayed":["9.9.9.9:7"],"relayedTls":["9.9.9.9:7"],"version":2}))
    .unwrap();
    assert!(
        matches!(resp, SignalPayload::WgResp { version: 2, ref relayed_tls, .. } if relayed_tls == &["9.9.9.9:7"])
    );
    // An older Mac's wg-resp has neither: version 0.
    let old: SignalPayload = serde_json::from_value(serde_json::json!(
        {"kind":"wg-resp","publicKey":"k","endpoints":[],"overlayIP":"10.77.0.1"}))
    .unwrap();
    assert!(matches!(old, SignalPayload::WgResp { version: 0, .. }));
    let text = serde_json::to_string(&old).unwrap();
    assert!(!text.contains("version") && !text.contains("relayed"), "{text}");
}

/// Lockstep (P7 13f): the Worker's hello has no `hubVersion` (0) and
/// writes none back; a newer hub's hello, with fields this side does not
/// know yet, still parses.
#[test]
fn lockstep_hello_hub_version_both_ways() {
    let worker: SignalMessage = serde_json::from_str(r#"{"type":"hello","you":"p","macs":[]}"#).unwrap();
    assert!(matches!(worker, SignalMessage::Hello { hub_version: 0, .. }));
    assert!(!serde_json::to_string(&worker).unwrap().contains("hubVersion"));
    let newer: SignalMessage = serde_json::from_str(
        r#"{"type":"hello","you":"p","macs":[{"deviceId":"m","name":"","online":true,"future":1}],
                "hubVersion":9,"caps":["x"],"future":{"a":1}}"#,
    )
    .unwrap();
    assert!(matches!(newer, SignalMessage::Hello { hub_version: 9, ref macs, .. } if macs.len() == 1));
    let ours = SignalMessage::Hello { you: "p".into(), macs: vec![], hub_version: crate::local::HUB_VERSION };
    let text = serde_json::to_string(&ours).unwrap();
    assert!(text.contains(&format!("\"hubVersion\":{}", crate::local::HUB_VERSION)), "{text}");
}

#[test]
fn signal_url_shapes() {
    assert_eq!(
        signal_url("https://api.example.dev/", "team 1", "dev").unwrap(),
        "wss://api.example.dev/v1/teams/team%201/signal?deviceId=dev"
    );
    assert!(signal_url("ftp://x", "t", "d").is_err());
}
