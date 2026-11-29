use super::*;

#[test]
fn a_route_is_lan_wan_or_relay_by_its_path_and_peer_address() {
    let ip = |text: &str| Some(text.parse::<std::net::IpAddr>().unwrap());
    // A Mac on ethernet and a phone on the same home wifi.
    assert_eq!(route_name(LinkPath::Direct, ip("192.168.1.23")), "direct-lan");
    assert_eq!(route_name(LinkPath::Direct, ip("10.0.0.5")), "direct-lan");
    assert_eq!(route_name(LinkPath::Direct, ip("169.254.3.4")), "direct-lan");
    assert_eq!(route_name(LinkPath::Direct, ip("fe80::1")), "direct-lan");
    assert_eq!(route_name(LinkPath::Direct, ip("fd12:3456::1")), "direct-lan");
    assert_eq!(route_name(LinkPath::Direct, ip("::ffff:192.168.1.23")), "direct-lan");
    // A hole-punched public address, a carrier's CGNAT, a tailnet: routed.
    assert_eq!(route_name(LinkPath::Direct, ip("203.0.113.9")), "direct-wan");
    assert_eq!(route_name(LinkPath::Direct, ip("100.101.102.103")), "direct-wan");
    assert_eq!(route_name(LinkPath::Direct, ip("fd7a:115c:a1e0::1")), "direct-wan");
    assert_eq!(route_name(LinkPath::Direct, ip("2001:db8::1")), "direct-wan");
    assert_eq!(route_name(LinkPath::Direct, None), "direct");
    assert_eq!(route_name(LinkPath::Turn, ip("192.168.1.23")), "relay");
    assert_eq!(route_name(LinkPath::TurnTls, None), "relay");
    assert_eq!(route_name(LinkPath::Hop, None), "relay");
    assert_eq!(route_name(LinkPath::NoPath, None), "none");
}

/// The phone and the Mac decide the input lane from the same two offers,
/// for every mix of input lane and reliable link: a lane one side opens
/// and the other does not take is read as a resumed link on WireGuard.
#[test]
fn both_sides_agree_on_the_input_lane() {
    for phone_lane in [false, true] {
        for mac_lane in [false, true] {
            for phone_reliable in [false, true] {
                for mac_reliable in [false, true] {
                    let phone = DialOptions {
                        input_lane: phone_lane,
                        reliable: phone_reliable,
                        ..DialOptions::default()
                    };
                    let mac = DialOptions {
                        input_lane: mac_lane,
                        reliable: mac_reliable,
                        ..DialOptions::default()
                    };
                    let phone_says = input_lane_agreed(&phone, &offered_lanes(&mac, false, false));
                    let mac_says = input_lane_agreed(&mac, &offered_lanes(&phone, false, false));
                    let case = (phone_lane, mac_lane, phone_reliable, mac_reliable);
                    assert_eq!(phone_says, mac_says, "{case:?}");
                    let reliable = phone_reliable && mac_reliable;
                    assert_eq!(phone_says, phone_lane && mac_lane && !reliable, "{case:?}");
                }
            }
        }
    }
}

#[test]
fn the_reliable_link_is_off_unless_both_sides_offer_it() {
    let off = DialOptions::default();
    assert!(!off.reliable);
    assert!(!offered_lanes(&off, true, true).iter().any(|lane| lane == crate::RELIABLE_LANE));
    let on = DialOptions { reliable: true, ..DialOptions::default() };
    let offered = offered_lanes(&on, false, false);
    assert!(offered.iter().any(|lane| lane == crate::RELIABLE_LANE));
    assert!(reliable_agreed(&on, &offered));
    assert!(!reliable_agreed(&on, &offered_lanes(&off, true, true)), "the peer did not offer it");
    assert!(!reliable_agreed(&off, &offered), "this side did not offer it");

    let today = LinkConfig::default();
    assert!(reliable_config(today.clone(), false, None).reliable.is_none());
    let registry = std::sync::Arc::new(crate::ResumeRegistry::default());
    let agreed = reliable_config(today, true, Some(&registry)).reliable.expect("on when agreed");
    assert!(agreed.registry.is_some_and(|r| std::sync::Arc::ptr_eq(&r, &registry)));
}

/// Frames one way between a phone and a Mac, with each one's type
/// noted: what the other end's reader would see.
fn tap(
    from: tokio::io::DuplexStream,
    to: tokio::io::DuplexStream,
    seen: std::sync::Arc<std::sync::Mutex<Vec<crate::frame::FrameType>>>,
) -> (tokio::task::JoinHandle<()>, tokio::task::JoinHandle<()>) {
    use futures_util::{SinkExt, StreamExt};
    use tokio_util::codec::{FramedRead, FramedWrite};
    let one_way = |read, write, seen: std::sync::Arc<std::sync::Mutex<Vec<_>>>| {
        tokio::spawn(async move {
            let mut source = FramedRead::new(read, crate::frame::FrameCodec);
            let mut sink = FramedWrite::new(write, crate::frame::FrameCodec);
            while let Some(Ok(frame)) = source.next().await {
                seen.lock().unwrap().push(frame.kind);
                if sink.send(frame).await.is_err() {
                    return;
                }
            }
            // The end closed its side: the other end reads that too.
            let _ = sink.close().await;
        })
    };
    let (from_read, from_write) = tokio::io::split(from);
    let (to_read, to_write) = tokio::io::split(to);
    (one_way(from_read, to_write, seen.clone()), one_way(to_read, from_write, seen))
}

/// A mixed pair, both ways round: an end that never offers `reliable`
/// (and so knows no frame type above 5) links with one that does, by the
/// dial's own negotiation, and the link runs without the sequenced mode:
/// no seq, ack, hello or bye frame crosses the wire in either direction.
#[tokio::test]
async fn a_mixed_pair_links_without_the_reliable_frames_either_way() {
    use crate::frame::FrameType;
    use crate::link::ChannelEvent;
    use bytes::Bytes;
    for (phone_new, mac_new) in [(false, true), (true, false)] {
        let label = if phone_new { "new phone, old Mac" } else { "old phone, new Mac" };
        let phone_options = DialOptions { reliable: phone_new, ..DialOptions::default() };
        let mac_options = DialOptions { reliable: mac_new, ..DialOptions::default() };
        let phone_lanes = offered_lanes(&phone_options, false, false);
        let mac_lanes = offered_lanes(&mac_options, false, false);
        let phone_agreed = reliable_agreed(&phone_options, &mac_lanes);
        let mac_agreed = reliable_agreed(&mac_options, &phone_lanes);
        assert!(!phone_agreed && !mac_agreed, "{label}: only one side offered it");
        let quick =
            LinkConfig { keepalive: Some(std::time::Duration::from_millis(20)), ..LinkConfig::default() };
        let registry = std::sync::Arc::new(crate::ResumeRegistry::default());
        let phone_config = reliable_config(quick.clone(), phone_agreed, None);
        let mac_config = reliable_config(quick, mac_agreed, Some(&registry));

        let (phone_end, phone_tap) = tokio::io::duplex(64 * 1024);
        let (mac_tap, mac_end) = tokio::io::duplex(64 * 1024);
        let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let (up, down) = tap(phone_tap, mac_tap, seen.clone());
        let phone = Link::new(phone_end, Role::Phone, phone_config, None);
        // As `answer` builds it when the dial did not agree on it.
        let mac = Link::new(mac_end, Role::Mac, mac_config, None);
        assert!(phone.reliable_stats().is_none() && mac.reliable_stats().is_none(), "{label}");

        let server = mac.clone();
        let echo = tokio::spawn(async move {
            let mut incoming = server.accept().await.expect("incoming");
            while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                incoming.channel.send(bytes).await.unwrap();
            }
        });
        let mut channel = phone.open("echo", serde_json::json!({})).await.unwrap();
        for round in 0..3u8 {
            channel.send(Bytes::from(vec![round; 1000])).await.unwrap();
            match tokio::time::timeout(std::time::Duration::from_secs(5), channel.recv()).await {
                Ok(Some(ChannelEvent::Data(bytes))) => {
                    assert_eq!(&bytes[..], &[round; 1000][..], "{label}");
                }
                other => panic!("{label}: unexpected {other:?}"),
            }
        }
        phone.ping().await.expect("a round trip");
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        channel.close("done", "").await;
        phone.close("done");
        mac.closed().await;
        let _ = echo.await;
        up.abort();
        down.abort();
        let seen = seen.lock().unwrap().clone();
        assert!(seen.contains(&FrameType::Ping) && seen.contains(&FrameType::Data), "{label}: {seen:?}");
        let reliable_frames: Vec<_> = seen
            .iter()
            .filter(|kind| {
                matches!(kind, FrameType::Seq | FrameType::Ack | FrameType::Hello | FrameType::Bye)
            })
            .collect();
        assert!(reliable_frames.is_empty(), "{label}: reliable frames on the wire {reliable_frames:?}");
        assert!(seen.iter().all(|kind| (*kind as u8) <= 5), "{label}: {seen:?}");
    }
}

#[test]
fn a_peer_is_on_this_network_a_tailnet_or_the_internet() {
    let ip = |text: &str| Some(text.parse::<std::net::IpAddr>().unwrap());
    // A Mac on the phone's own wifi or ethernet.
    assert_eq!(peer_scope(ip("192.168.1.23")), "lan");
    assert_eq!(peer_scope(ip("10.0.0.5")), "lan");
    assert_eq!(peer_scope(ip("fe80::1")), "lan");
    assert_eq!(peer_scope(ip("::ffff:192.168.1.23")), "lan");
    // Tailscale (and a carrier's CGNAT), IPv4, IPv4-mapped and IPv6: never the LAN.
    assert_eq!(peer_scope(ip("100.101.102.103")), "tailnet");
    assert_eq!(peer_scope(ip("100.64.0.1")), "tailnet");
    assert_eq!(peer_scope(ip("::ffff:100.101.102.103")), "tailnet");
    assert_eq!(peer_scope(ip("fd7a:115c:a1e0::1")), "tailnet");
    // A hole-punched public address.
    assert_eq!(peer_scope(ip("203.0.113.9")), "wan");
    assert_eq!(peer_scope(ip("100.128.0.1")), "wan");
    assert_eq!(peer_scope(ip("2001:db8::1")), "wan");
    // A relayed path, or no route yet.
    assert_eq!(peer_scope(None), "");
}

/// A Mac on `signaling` that answers every session (`answer`), or
/// takes them and never answers.
async fn mac(signaling: &crate::testing::FakeSignaling, answer: bool) -> (String, SignalingClient) {
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&signaling.base_url, "user:alice", "team", &mac_id)
        .await
        .expect("Mac signaling");
    let serving = mac.clone();
    tokio::spawn(async move {
        let mut held = Vec::new();
        while let Some(session) = serving.next_session().await {
            if !answer {
                held.push(session);
                continue;
            }
            let events = SessionEvents {
                backend: serving.events(),
                session_id: session.first.session_id.clone(),
                session: session.events,
            };
            let (mac, options) =
                (serving.clone(), DialOptions { include_loopback: true, ..DialOptions::default() });
            tokio::spawn(async move {
                if let Ok(connected) = answer_on(&mac, session.first, events, &options).await {
                    // Held for the rest of the test.
                    std::mem::forget(connected);
                }
            });
        }
    });
    (mac_id, mac)
}

async fn answer_on(
    mac: &SignalingClient,
    first: SignalEnvelope,
    events: SessionEvents,
    options: &DialOptions,
) -> Result<Connected, DialError> {
    super::answer(mac, first, events, options, LinkConfig::default()).await
}

fn relayed(turn: &crate::testing::TestTurn) -> DialOptions {
    DialOptions {
        include_loopback: true,
        relay_only: true,
        ice_servers: vec![turn.udp_only()],
        timeout: Duration::from_secs(10),
        ..DialOptions::default()
    }
}

/// Waits up to 5 s for the TURN server to hold `count` allocations.
async fn held(turn: &crate::testing::TestTurn, count: usize) -> bool {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while turn.allocations() != count {
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    true
}

/// A redial's TURN allocation is made while signaling reconnects (the
/// reconnect here finishes only once the server holds it), and the dial
/// rides that allocation: no second one.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_redial_allocates_turn_while_signaling_reconnects() {
    let signaling = crate::testing::FakeSignaling::start(crate::testing::FakeOptions::default()).await;
    let turn = crate::testing::TestTurn::start().await;
    let (mac_id, _mac) = mac(&signaling, true).await;
    let options = relayed(&turn);
    assert_eq!(turn.allocations(), 0, "nothing is held before the redial");
    let reconnect = async {
        if !held(&turn, 1).await {
            return Err("no TURN allocation while signaling reconnected");
        }
        // The server counts the allocation before its answer reaches the
        // phone, which marks it then: wait for the phone's mark too.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while options.timeline.get("turn_early_allocated").is_none() {
            if tokio::time::Instant::now() >= deadline {
                return Err("the phone never had its early allocation");
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        SignalingClient::connect(&signaling.base_url, "user:alice", "team", "phone")
            .await
            .map_err(|_| "signaling")
    };
    let (_phone, connected) =
        connect_after(reconnect, &mac_id, TransportKind::WireGuard, &options, LinkConfig::default())
            .await
            .expect("the redial connects");
    assert_eq!(*connected.path.borrow(), LinkPath::Turn);
    let at = |name: &str| options.timeline.get(name).unwrap_or_else(|| panic!("no {name} mark"));
    assert!(at("turn_early_allocated") <= at("signaling_connected"));
    assert!(at("signaling_connected") <= at("dial_start"));
    assert!(at("dial_start") <= at("turn_allocated"));
    assert_eq!(turn.allocations(), 1, "the dial took the early allocation");
}

/// An early allocation whose signaling reconnect fails is released.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_redial_whose_signaling_fails_releases_its_turn_allocation() {
    let turn = crate::testing::TestTurn::start().await;
    let options = relayed(&turn);
    let reconnect = async {
        let allocated = held(&turn, 1).await;
        Err::<SignalingClient, _>(if allocated { "signaling down" } else { "not allocated" })
    };
    let result =
        connect_after(reconnect, "mac", TransportKind::WireGuard, &options, LinkConfig::default()).await;
    assert!(
        matches!(&result, Err(DialError::Signaling(reason)) if reason == "signaling down"),
        "{:?}",
        result.err()
    );
    assert!(held(&turn, 0).await, "{} allocations still held", turn.allocations());
}

/// A redial dropped mid-dial (the Mac never answers), and one dropped
/// while signaling still reconnects, hold no allocation afterwards.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_abandoned_redial_releases_its_turn_allocation() {
    let signaling = crate::testing::FakeSignaling::start(crate::testing::FakeOptions::default()).await;
    let turn = crate::testing::TestTurn::start().await;
    let (mac_id, _mac) = mac(&signaling, false).await;
    let options = relayed(&turn);
    let reconnect = SignalingClient::connect(&signaling.base_url, "user:alice", "team", "phone");
    let mut redial = Box::pin(connect_after(
        reconnect,
        &mac_id,
        TransportKind::WireGuard,
        &options,
        LinkConfig::default(),
    ));
    let waited = tokio::select! {
        result = &mut redial => panic!("an unanswered dial ended: {:?}", result.err()),
        waited = async {
            let allocated = held(&turn, 1).await;
            // The dial took it and waits for the Mac's answer.
            while options.timeline.get("wg_init_sent").is_none() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            allocated
        } => waited,
    };
    assert!(waited, "the redial allocated");
    drop(redial);
    assert!(held(&turn, 0).await, "{} allocations held after the abandoned dial", turn.allocations());

    let options = relayed(&turn);
    let reconnect = std::future::pending::<Result<SignalingClient, &str>>();
    let mut redial = Box::pin(connect_after(
        reconnect,
        &mac_id,
        TransportKind::WireGuard,
        &options,
        LinkConfig::default(),
    ));
    let allocated = tokio::select! {
        _ = &mut redial => unreachable!("the reconnect never ends"),
        allocated = held(&turn, 1) => allocated,
    };
    assert!(allocated, "the redial allocated while signaling reconnects");
    drop(redial);
    assert!(held(&turn, 0).await, "{} allocations held after the abandoned reconnect", turn.allocations());
}

fn error(session_id: Option<&str>) -> SignalingEvent {
    SignalingEvent::Error {
        code: "offline".into(),
        message: "device is offline".into(),
        session_id: session_id.map(str::to_owned),
    }
}

/// An older peer's relay frame of an ended (or any) tunnel is answered
/// `relay_retired` with that tunnel's session id; a new dial on the same
/// socket must not fail on it.
#[tokio::test]
async fn another_sessions_error_does_not_fail_this_session() {
    let (session_tx, session) = mpsc::unbounded_channel();
    let (backend_tx, backend) = tokio::sync::broadcast::channel(8);
    let mut events = SessionEvents { session, backend, session_id: "new".into() };
    backend_tx.send(error(Some("old"))).unwrap();
    tokio::task::yield_now().await;
    let bye = SignalEnvelope {
        to: "mac".into(),
        from: "phone".into(),
        session_id: "new".into(),
        payload: SignalPayload::Bye { reason: "test".into() },
        from_user_id: None,
        relay_ticket: None,
    };
    session_tx.send(SessionEvent::Signal(bye)).unwrap();
    assert!(matches!(events.next().await, Ok(SessionEvent::Signal(_))));

    backend_tx.send(error(Some("new"))).unwrap();
    assert!(matches!(events.next().await, Err(DialError::Refused { .. })));
    backend_tx.send(error(None)).unwrap();
    assert!(matches!(events.next().await, Err(DialError::Refused { .. })));
}
