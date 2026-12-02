use super::*;

/// An answer-side session with `endpoints`, no tunnel (`net` none), and
/// its announcements collected.
async fn offering(
    signaling: &crate::testing::FakeSignaling,
    endpoints: &[&str],
) -> (Arc<Session>, mpsc::UnboundedReceiver<Announcement>) {
    let client =
        SignalingClient::connect(&signaling.base_url, "user:alice", "team", "mac").await.expect("signaling");
    let session = Session::register(SessionParts {
        session_id: uuid::Uuid::new_v4().to_string(),
        peer: "phone".into(),
        dialer: false,
        peer_ip: Ipv4Addr::new(10, 64, 0, 2),
        signaling: Arc::new(Mutex::new(client)),
        net: Arc::new(Mutex::new(None)),
        control: mpsc::unbounded_channel().0,
        reach: mpsc::unbounded_channel().1,
        options: DialOptions::default(),
        stun: Vec::new(),
        endpoints: endpoints.iter().map(|e| (*e).to_owned()).collect(),
        relayed: (Vec::new(), Vec::new()),
        keeps_turn: false,
        turn_dead: None,
        route_to: Arc::new(watch::channel(None).0),
        peer_version: super::super::WG_VERSION,
        relay: None,
        relay_shared: Arc::new(RelayShared::default()),
        own_hop: None,
        hop_sender: Arc::new(Mutex::new(None)),
    });
    let (tx, rx) = mpsc::unbounded_channel();
    *lock(&session.announce) = Some(tx);
    (session, rx)
}

fn sent(rx: &mut mpsc::UnboundedReceiver<Announcement>) -> (Vec<String>, Vec<String>, Option<String>) {
    let a = rx.try_recv().expect("an announcement");
    (a.endpoints, a.mapped, a.mapped_by)
}

fn strings(all: &[&str]) -> Vec<String> {
    all.iter().map(|e| (*e).to_owned()).collect()
}

/// The mapped endpoint's lifecycle on the answer side: offered labeled,
/// replaced when the router's address changes, withdrawn when the
/// mapping lapses, kept when STUN found it too, and dropped by a roam,
/// after which the old socket's mapping can no longer offer anything.
#[tokio::test]
async fn the_mapped_endpoint_is_offered_replaced_withdrawn_and_dropped_on_roam() {
    let signaling = crate::testing::FakeSignaling::start(crate::testing::FakeOptions::default()).await;
    let lan = "192.168.1.20:51000";
    let (session, mut rx) = offering(&signaling, &[lan]).await;
    let mapped: SocketAddr = "203.0.113.7:40000".parse().unwrap();
    let moved: SocketAddr = "203.0.113.7:40001".parse().unwrap();

    assert!(session.offer_mapped(0, Some((mapped, "pcp"))).await);
    assert_eq!(
        sent(&mut rx),
        (strings(&[lan, "203.0.113.7:40000"]), strings(&["203.0.113.7:40000"]), Some("pcp".into()))
    );
    // The same address again: nothing new to say.
    assert!(session.offer_mapped(0, Some((mapped, "pcp"))).await);
    assert!(rx.try_recv().is_err());
    // The router renewed it on another port: the old one goes.
    assert!(session.offer_mapped(0, Some((moved, "pcp"))).await);
    assert_eq!(
        sent(&mut rx),
        (strings(&[lan, "203.0.113.7:40001"]), strings(&["203.0.113.7:40001"]), Some("pcp".into()))
    );
    // It lapsed: withdrawn, unlabeled.
    assert!(session.offer_mapped(0, None).await);
    assert_eq!(sent(&mut rx), (strings(&[lan]), Vec::new(), None));

    // STUN found the same address: labeled while mapped, kept after.
    let stun = "203.0.113.9:51000";
    lock(&session.endpoints).push(stun.to_owned());
    assert!(session.offer_mapped(0, Some((stun.parse().unwrap(), "nat-pmp"))).await);
    assert_eq!(sent(&mut rx), (strings(&[lan, stun]), strings(&[stun]), Some("nat-pmp".into())));
    assert!(session.offer_mapped(0, None).await);
    assert_eq!(sent(&mut rx), (strings(&[lan, stun]), Vec::new(), None));

    // A roam drops a mapping-only endpoint (and keeps a STUN one), and
    // the old socket's mapping, from before the roam, offers nothing.
    assert!(session.offer_mapped(0, Some((mapped, "upnp"))).await);
    let _ = sent(&mut rx);
    let _ = session.roam().await;
    assert_eq!(*lock(&session.endpoints), strings(&[lan, stun]));
    assert!(lock(&session.own_mapped).is_none());
    assert!(!*lock(&session.mapped_was_offered));
    assert!(!session.offer_mapped(0, Some((moved, "upnp"))).await, "a stale mapping is not offered");
    assert!(rx.try_recv().is_err());
    // The new socket's mapping (after the roam) is.
    assert!(session.offer_mapped(1, Some((moved, "upnp"))).await);
    assert_eq!(sent(&mut rx).1, strings(&["203.0.113.7:40001"]));
    // A roam while the mapped endpoint is the one STUN found keeps it.
    assert!(session.offer_mapped(1, Some((stun.parse().unwrap(), "pcp"))).await);
    let _ = sent(&mut rx);
    let _ = session.roam().await;
    assert!(lock(&session.endpoints).contains(&stun.to_owned()), "the STUN endpoint stays");
    assert!(!lock(&session.endpoints).contains(&"203.0.113.7:40001".to_owned()));
    session.close();
}

#[test]
fn roam_messages_are_small_json() {
    let message = RoamMessage::Endpoints {
        generation: 3,
        hop: None,
        endpoints: vec!["203.0.113.7:40000".into()],
        relayed: Vec::new(),
        relayed_tls: Vec::new(),
        mapped: Vec::new(),
        mapped_by: None,
    };
    let text = serde_json::to_string(&message).unwrap();
    assert_eq!(text, r#"{"t":"endpoints","generation":3,"endpoints":["203.0.113.7:40000"]}"#);
    assert_eq!(serde_json::from_str::<RoamMessage>(&text).unwrap(), message);
    let many = RoamMessage::Endpoints {
        generation: u64::MAX,
        hop: Some("[2001:db8::1234:5678:9abc:def0]:65535".into()),
        endpoints: vec!["[2001:db8::1234:5678:9abc:def0]:65535".into(); MAX_ENDPOINTS],
        relayed: vec!["[2001:db8::1234:5678:9abc:def0]:65535".into(); MAX_RELAYED],
        relayed_tls: vec!["[2001:db8::1234:5678:9abc:def0]:65535".into(); MAX_RELAYED],
        mapped: vec!["[2001:db8::1234:5678:9abc:def0]:65535".into(); MAX_MAPPED],
        mapped_by: Some("nat-pmp".into()),
    };
    // Fits one datagram of the 1280-byte tunnel.
    assert!(serde_json::to_vec(&many).unwrap().len() <= 1232);
    assert_eq!(
        serde_json::to_string(&RoamMessage::Ack { generation: 9 }).unwrap(),
        r#"{"t":"ack","generation":9}"#
    );
    let reach = RoamMessage::Reach { from: Some("203.0.113.7:4000".into()), via: Some("turn".into()) };
    let text = serde_json::to_string(&reach).unwrap();
    assert_eq!(text, r#"{"t":"reach","from":"203.0.113.7:4000","via":"turn"}"#);
    assert_eq!(serde_json::from_str::<RoamMessage>(&text).unwrap(), reach);
    // A bare `reach` names no route.
    assert_eq!(
        serde_json::from_str::<RoamMessage>(r#"{"t":"reach"}"#).unwrap(),
        RoamMessage::Reach { from: None, via: None }
    );
}

/// Protocol version 3's `metered` message, old against new both ways: a
/// version-2 peer's messages all still parse, a `metered` one is new
/// JSON a version-2 peer reads as unreadable and skips (its loop logs
/// it and goes on), and only a version-3 peer gets a second socket.
#[test]
fn metered_messages_old_and_new() {
    let metered = RoamMessage::Metered { addresses: vec!["198.51.100.4:61000".into()] };
    let text = serde_json::to_string(&metered).unwrap();
    assert_eq!(text, r#"{"t":"metered","addresses":["198.51.100.4:61000"]}"#);
    assert_eq!(serde_json::from_str::<RoamMessage>(&text).unwrap(), metered);
    assert_eq!(
        serde_json::from_str::<RoamMessage>(r#"{"t":"metered"}"#).unwrap(),
        RoamMessage::Metered { addresses: Vec::new() }
    );
    // What a version-2 side sends parses the same here.
    let old = r#"{"t":"endpoints","generation":3,"endpoints":["203.0.113.7:40000"]}"#;
    assert!(matches!(serde_json::from_str::<RoamMessage>(old).unwrap(), RoamMessage::Endpoints { .. }));
    // A version-2 side's enum, which lacks `metered`, refuses it (and
    // `run_control` there only logs an unreadable message).
    #[derive(Debug, Deserialize)]
    #[serde(tag = "t", rename_all = "kebab-case")]
    #[allow(dead_code)]
    enum V2 {
        Endpoints { generation: u64, endpoints: Vec<String> },
        Ack { generation: u64 },
        Reach { from: Option<String>, via: Option<String> },
    }
    assert!(serde_json::from_str::<V2>(&text).is_err());
    assert!(serde_json::from_str::<V2>(old).is_ok());
    let many =
        RoamMessage::Metered { addresses: vec!["[2001:db8::1234:5678:9abc:def0]:65535".into(); MAX_METERED] };
    assert!(serde_json::to_vec(&many).unwrap().len() <= 1232);
    const {
        assert!(super::super::WG_VERSION >= super::super::multipath::MULTIPATH_VERSION);
        assert!(2 < super::super::multipath::MULTIPATH_VERSION, "a version-2 peer gets no second socket");
    };
}

/// PROTOCOL.md "Mapped endpoints": a mapped endpoint is a plain endpoint
/// plus a label, so a phone that predates it still dials it, and a new
/// phone reads an old Mac's announcement as "nothing mapped".
#[test]
fn mapped_label_is_backward_compatible_both_ways() {
    // New Mac -> old phone: the old message type (no `mapped` fields)
    // still decodes and keeps the mapped address among its endpoints.
    #[derive(serde::Deserialize, Debug)]
    #[serde(tag = "t", rename_all = "kebab-case")]
    enum OldRoam {
        Endpoints {
            generation: u64,
            endpoints: Vec<String>,
            #[serde(default)]
            relayed: Vec<String>,
        },
    }
    let new = RoamMessage::Endpoints {
        generation: 4,
        endpoints: vec!["192.168.1.9:40000".into(), "203.0.113.7:41000".into()],
        relayed: Vec::new(),
        relayed_tls: Vec::new(),
        mapped: vec!["203.0.113.7:41000".into()],
        mapped_by: Some("pcp".into()),
        hop: None,
    };
    let text = serde_json::to_string(&new).unwrap();
    assert!(text.contains(r#""mapped":["203.0.113.7:41000"],"mappedBy":"pcp""#), "{text}");
    let OldRoam::Endpoints { generation, endpoints, relayed } = serde_json::from_str(&text).unwrap();
    assert_eq!((generation, relayed.len()), (4, 0));
    assert!(endpoints.contains(&"203.0.113.7:41000".to_owned()));
    // Old Mac -> new phone: no label, nothing mapped.
    let old = r#"{"t":"endpoints","generation":2,"endpoints":["203.0.113.7:40000"]}"#;
    let RoamMessage::Endpoints { endpoints, mapped, mapped_by, .. } = serde_json::from_str(old).unwrap()
    else {
        panic!("not endpoints")
    };
    assert!(mapped.is_empty() && mapped_by.is_none());
    assert_eq!(peer_mapped_of(&endpoints, &mapped, mapped_by.as_deref()), portmap::PeerMapped::default());
    // A label naming no endpoint, or a protocol this build does not know.
    let peer = peer_mapped_of(
        &["203.0.113.7:41000".to_owned()],
        &["203.0.113.7:41000".to_owned(), "198.51.100.1:1".to_owned()],
        Some("future-proto"),
    );
    assert_eq!(peer.addresses, vec!["203.0.113.7:41000".parse::<SocketAddr>().unwrap()]);
    assert_eq!(peer.protocol, None);
}

/// A relay clock whose tunnel started `ago`, with nothing heard.
fn started(ago: Duration) -> Arc<RelayShared> {
    let shared = Arc::new(RelayShared::default());
    lock(&shared.state).since = Instant::now().checked_sub(ago).expect("clock");
    shared
}

/// While this side takes a TURN allocation (a trickled answer's, a
/// roam's), the relay waits for it: neither its own clock nor the
/// peer's ask makes it join. One that came to nothing leaves the relay
/// due at once.
#[test]
fn the_relay_waits_for_a_turn_allocation_under_way() {
    let shared = started(RELAY_AFTER * 2);
    assert_eq!(shared.due(true), Some("nothing reached the peer"));
    let gather = shared.gathering_turn();
    assert_eq!(shared.due(true), None, "the relay waits for the allocation");
    shared.ask();
    assert_eq!(shared.due(false), None, "the ask waits for it too");
    drop(gather);
    assert_eq!(shared.due(false), Some("the peer joined the relay"), "no allocation: join at once");
    let shared = started(RELAY_AFTER * 2);
    drop(shared.gathering_turn());
    assert_eq!(shared.due(true), Some("nothing reached the peer"));
}

/// An allocation that worked gets the relay's own window to carry the
/// session, as a new tunnel does; a relay socket that died is joined
/// again at once all the same.
#[test]
fn a_new_turn_allocation_gets_the_relays_window() {
    let shared = started(RELAY_AFTER * 2);
    let mut gather = shared.gathering_turn();
    gather.allocated();
    drop(gather);
    shared.ask();
    assert_eq!(shared.due(true), None, "the new allocation gets its window");
    lock(&shared.state).allocated =
        Some(Instant::now().checked_sub(RELAY_AFTER + Duration::from_millis(1)).expect("clock"));
    assert_eq!(shared.due(true), Some("the peer joined the relay"), "its window passed");
    let shared = started(RELAY_AFTER * 2);
    let _gather = shared.gathering_turn();
    shared.lost();
    assert_eq!(shared.due(true), Some("the relay socket closed"));
}
