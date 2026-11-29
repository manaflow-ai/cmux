use super::*;

/// A reliable link takes no input lane on either side: the Mac's
/// listener would take the phone's lane for a resumed carrier.
#[test]
fn a_reliable_link_takes_no_input_lane_on_either_side() {
    let on = DialOptions { reliable: true, input_lane: true, ..DialOptions::default() };
    let lanes = vec![crate::link::INPUT_LANE.to_owned(), crate::RELIABLE_LANE.to_owned()];
    let reliable = super::super::reliable_agreed(&on, &lanes);
    assert!(reliable);
    assert!(!tunnel_input_lane(&on, &lanes, reliable));
    let plain = DialOptions { reliable: false, ..on };
    let reliable = super::super::reliable_agreed(&plain, &lanes);
    assert!(tunnel_input_lane(&plain, &lanes, reliable), "a plain link keeps its lane");
}

/// Version 3 (cell beside Wi-Fi) against a version-2 peer: the peer
/// keeps the trickled answer and `reach` it had.
#[test]
fn a_version_2_peer_keeps_reach_and_trickle_beside_version_3() {
    const { assert!(WG_VERSION > WG_REACH_VERSION) };
    assert!(answer_trickles(&DialOptions::default(), 2));
    assert!(answer_trickles(&DialOptions::default(), WG_VERSION));
    assert!(!answer_trickles(&DialOptions::default(), 0));
}

/// "Join the relay now" is the braid carrier rule for plain UDP: a side
/// with a relay and no TURN allocation joins at once exactly when UDP
/// is off (relay only, UDP blocked, relay via cmux) or got no STUN answer.
#[test]
fn only_the_relay_is_the_carrier_rule_for_plain_udp() {
    let with_relay = |edit: fn(&mut DialOptions)| {
        let mut options = DialOptions {
            relay: Some(RelayEndpoint::with_token("https://relay.test", None, "dev", "t")),
            ..DialOptions::default()
        };
        edit(&mut options);
        options
    };
    let open = with_relay(|_| {});
    assert!(!only_the_relay(&open, false, None), "UDP may work: the relay waits its turn");
    assert!(only_the_relay(&open, true, None), "no STUN answer: relay now");
    for edit in [
        (|o: &mut DialOptions| o.block_udp = true) as fn(&mut DialOptions),
        |o| o.relay_only = true,
        |o| o.force_relay = true,
    ] {
        assert!(only_the_relay(&with_relay(edit), false, None));
    }
    assert!(!only_the_relay(&DialOptions { block_udp: true, ..DialOptions::default() }, true, None));
}

/// Ultra Mode is Auto by default, metered by the cellular flag.
#[test]
fn ultra_is_auto_by_default_and_metered_on_cellular() {
    assert_eq!(DialOptions::default().ultra, UltraSetting::Auto);
    let auto = UltraChoice::Auto { metered: Some(&CELLULAR_PATH) };
    assert_eq!(ultra_for_dial(UltraSetting::Auto), auto);
    assert_eq!(ultra_for_dial(UltraSetting::Off), UltraChoice::Off);
    assert_eq!(ultra_for_dial(UltraSetting::Always), UltraChoice::ALWAYS);
    assert_eq!(UltraSetting::parse("always"), UltraSetting::Always);
    assert_eq!(UltraSetting::parse("off"), UltraSetting::Off);
    assert_eq!(UltraSetting::parse(""), UltraSetting::Auto, "unset is Auto");
}

/// The app's last path report is what the next dial reads.
#[test]
fn the_cellular_path_is_the_last_one_reported() {
    set_cellular_path(true);
    assert!(cellular_path());
    set_cellular_path(false);
    assert!(!cellular_path());
}

/// The Mac reaches a relay-only phone by plain UDP to the phone's TURN
/// relayed address: that path is TURN (or TURN over TLS when the phone's
/// allocation rides TLS), not direct.
#[test]
fn udp_to_the_peers_relayed_address_is_a_turn_path() {
    let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
    let relayed_tls: SocketAddr = "203.0.113.8:50001".parse().unwrap();
    let lan: SocketAddr = "192.168.1.20:41000".parse().unwrap();
    let labels = Labels {
        peer_relayed: [relayed, relayed_tls].into_iter().collect(),
        peer_relayed_tls: [relayed_tls].into_iter().collect(),
    };
    let udp = |addr| Some(Route { carrier: Carrier::Udp, addr });
    let turn = Some(Route { carrier: Carrier::Turn, addr: lan });
    assert_eq!(path_of(udp(relayed), &labels, None), LinkPath::Turn);
    assert_eq!(path_of(udp(relayed_tls), &labels, None), LinkPath::TurnTls);
    assert_eq!(path_of(udp(lan), &labels, None), LinkPath::Direct);
    assert_eq!(path_of(turn, &labels, Some(TurnTransport::Udp)), LinkPath::Turn);
    assert_eq!(path_of(turn, &labels, Some(TurnTransport::Tls)), LinkPath::TurnTls);
    assert_eq!(path_of(turn, &labels, Some(TurnTransport::Tcp)), LinkPath::TurnTls);
    assert_eq!(path_of(None, &labels, None), LinkPath::NoPath);
    // An older phone lists no relayed addresses: the label stays as before.
    assert_eq!(path_of(udp(relayed), &Labels::default(), None), LinkPath::Direct);
}

/// What the tunnel's pacer knows decides the class, not the size: a
/// full-size segment of an interactive connection (terminal output) is
/// input, media is media, and handshakes and keepalives stay control.
#[test]
fn send_classes_follow_the_pacer() {
    use cmux_wg::Priority;
    let data = |len: usize| {
        let mut datagram = vec![0u8; len];
        datagram[0] = 4;
        datagram
    };
    assert_eq!(send_class_of(&data(1312), Priority::Interactive), SendClass::Input);
    assert_eq!(send_class_of(&data(1312), Priority::Screen), SendClass::Input);
    assert_eq!(send_class_of(&data(1312), Priority::Media), SendClass::Media);
    assert_eq!(send_class_of(&data(1312), Priority::Bulk), SendClass::Bulk);
    assert_eq!(send_class_of(&data(96), Priority::Bulk), SendClass::Bulk);
    assert_eq!(send_class_of(&data(32), Priority::Media), SendClass::Control, "keepalive");
    let mut initiation = vec![0u8; 148];
    initiation[0] = 1;
    assert_eq!(send_class_of(&initiation, Priority::Bulk), SendClass::Control);
    let mut parity = vec![0u8; 400];
    parity[0] = 0xCF;
    assert!(cmux_wg::is_ultra_parity(&parity));
    assert_eq!(send_class_of(&parity, Priority::Bulk), SendClass::Bulk, "parity is not control");
    assert_eq!(send_class_of(&parity, Priority::Interactive), SendClass::Input);
}

/// The phone roams from one TURN allocation to another and announces its
/// new relayed address. The Mac's route to the old one is dead, not a
/// direct route: the phone's first datagram from the new relay takes the
/// route at once, not after the 1 s guard that keeps relayed copies off a
/// direct route that still delivers. (Holding the dead route stalled the
/// Mac's output about 1 s on such a roam: the CI flake of
/// `wireguard_roam_with_udp_blocked_takes_a_fresh_turn_tls_allocation`.)
#[tokio::test]
async fn a_route_to_the_peers_retired_relayed_address_gives_way_to_its_new_one() {
    let old: SocketAddr = "203.0.113.7:50000".parse().unwrap();
    let new: SocketAddr = "203.0.113.9:50002".parse().unwrap();
    let lan = "192.168.1.20:41000".to_owned();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[old.to_string(), lan.clone()],
            peer_relayed: &[old.to_string()],
            peer_relayed_tls: &[old.to_string()],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
    underlay.authenticated(udp_from(old));
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: old }));
    underlay.apply(Control::PeerEndpoints {
        hop: None,
        endpoints: vec![new.to_string(), lan],
        relayed: vec![new.to_string()],
        relayed_tls: vec![new.to_string()],
    });
    underlay.authenticated(udp_from(new));
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: new }));
}

/// The phone moves networks: its old socket, bound to every interface,
/// sends a few datagrams from the new network's address before the phone
/// notices and opens a new socket, so the old socket's address there is
/// learned and answers a probe. The phone's announcement (a new first
/// endpoint) must drop it: a selector holding it sends into a closed
/// socket until the silence watch gives up (the wificell tail).
#[tokio::test]
async fn a_moved_peer_announcement_forgets_the_old_sockets_learned_address() {
    let relayed_old: SocketAddr = "203.0.113.7:50000".parse().unwrap();
    let relayed_new: SocketAddr = "203.0.113.7:50001".parse().unwrap();
    let wifi_old: SocketAddr = "192.168.1.20:41000".parse().unwrap();
    let cell_old: SocketAddr = "10.97.0.11:41000".parse().unwrap();
    let cell_new: SocketAddr = "10.97.0.11:42000".parse().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[wifi_old.to_string(), relayed_old.to_string()],
            peer_relayed: &[relayed_old.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    let answer_all = |underlay: &mut HybridUnderlay, now: Instant| {
        for (path, probe) in underlay.poll_probes(now).pings {
            underlay.on_pong(path, probe, now + Duration::from_millis(5));
        }
    };
    let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
    let now = Instant::now();
    underlay.authenticated(udp_from(wifi_old));
    answer_all(&mut underlay, now);
    // The swap: the old socket's datagrams now arrive from cell.
    underlay.authenticated(udp_from(cell_old));
    answer_all(&mut underlay, now + Duration::from_millis(10));
    assert!(underlay.learned.contains(&cell_old), "the old socket's cell address is learned");
    // The phone's new socket announces itself.
    underlay.apply(Control::PeerEndpoints {
        hop: None,
        endpoints: vec![cell_new.to_string(), relayed_new.to_string()],
        relayed: vec![relayed_new.to_string()],
        relayed_tls: vec![],
    });
    let stale = |route: Option<Route>| route.is_some_and(|r| r.addr == cell_old || r.addr == wifi_old);
    assert!(!underlay.learned.contains(&cell_old), "the old socket's learned address is gone");
    assert!(
        !stale(underlay.paths.current()),
        "the selector holds no old-socket path: {:?}",
        underlay.paths.current()
    );
    assert!(!stale(underlay.direct), "the route is not the old socket: {:?}", underlay.direct);
    // The new socket's first datagram takes the route.
    underlay.authenticated(udp_from(cell_new));
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: cell_new }));
}

/// A repeated announcement (same first endpoint: the peer did not move)
/// keeps what was learned from its datagrams: a NAT-mapped address no
/// announcement names must stay a path.
#[tokio::test]
async fn an_unmoved_peer_announcement_keeps_learned_addresses() {
    let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
    let mapped: SocketAddr = "198.51.100.20:41000".parse().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[relayed.to_string()],
            peer_relayed: &[relayed.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
    assert!(underlay.learned.contains(&mapped));
    underlay.apply(Control::PeerEndpoints {
        hop: None,
        endpoints: vec![relayed.to_string(), "198.51.100.30:9".to_string()],
        relayed: vec![relayed.to_string()],
        relayed_tls: vec![],
    });
    assert!(underlay.learned.contains(&mapped), "an unmoved peer's learned address stays");
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: mapped }));
}

/// The peer's datagrams come from a direct address no announcement named
/// (a NAT whose mapping differs from the STUN answer). Once the selector
/// holds the relay, only a learned path lets that address win: it is
/// probed, it answers, and the selector moves direct.
#[tokio::test]
async fn a_direct_address_learned_from_arrivals_wins_over_the_held_relay() {
    let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
    let mapped: SocketAddr = "198.51.100.20:41000".parse().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[relayed.to_string()],
            peer_relayed: &[relayed.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    let answer_all = |underlay: &mut HybridUnderlay, now: Instant| {
        for (path, probe) in underlay.poll_probes(now).pings {
            underlay.on_pong(path, probe, now + Duration::from_millis(5));
        }
    };
    let now = Instant::now();
    answer_all(&mut underlay, now);
    let relay = Route { carrier: Carrier::Udp, addr: relayed };
    assert_eq!(underlay.paths.current(), Some(relay), "the selector holds the relay");
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
    answer_all(&mut underlay, now + Duration::from_millis(10));
    assert_eq!(underlay.paths.current(), Some(Route { carrier: Carrier::Udp, addr: mapped }));
}

/// The selector holds a learned (peer-reflexive) address and it turns
/// suspect: datagrams go on every route, the learned one among them, so
/// a working route that missed one probe still carries the stream.
#[tokio::test]
async fn a_suspect_learned_route_still_gets_the_spray() {
    let relayed: SocketAddr = "203.0.113.7:50000".parse().unwrap();
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mapped = peer.local_addr().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[relayed.to_string()],
            peer_relayed: &[relayed.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    let start = Instant::now();
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
    for (path, probe) in underlay.poll_probes(start).pings {
        underlay.on_pong(path, probe, start + Duration::from_millis(1));
    }
    let learned = Route { carrier: Carrier::Udp, addr: mapped };
    assert_eq!(underlay.paths.current(), Some(learned));
    // Sent on, nothing back, the probe unanswered: suspect.
    underlay.paths.sent(learned, start);
    let mut at = start;
    while !underlay.paths.suspect() && at < start + Duration::from_secs(2) {
        at += Duration::from_millis(20);
        let _ = underlay.poll_probes(at);
    }
    assert!(underlay.paths.suspect(), "the learned route turns suspect");
    // A new socket's sends would block until the reactor saw it writable.
    underlay.socket.writable().await.unwrap();
    underlay.transmit(b"stream datagram", SendClass::Bulk);
    let mut buffer = [0u8; 64];
    let (len, _) = tokio::time::timeout(Duration::from_secs(1), peer.recv_from(&mut buffer))
        .await
        .expect("the spray reaches the learned address")
        .unwrap();
    assert_eq!(&buffer[..len], b"stream datagram");
}

/// Leo's Mac and phone (2026-11-25, "so between mac and ios connections
/// something broke"): the path flipped between Direct and TURN every 2
/// to 5 s and WireGuard died with REKEY_TIMEOUT. The selector holds a
/// direct path its probes proved, the peer's handshake initiation
/// arrives through TURN (the direct path just dropped), and the answer
/// went on the direct route alone. The initiator's repeats carry the
/// same timestamp, which boringtun refuses, so that lost answer cost a
/// 5 s REKEY_TIMEOUT per try. The answer also goes through the relays.
#[tokio::test]
async fn a_handshake_response_on_a_direct_route_also_goes_through_the_relays() {
    let direct = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    direct.set_nonblocking(true).unwrap();
    relay.set_nonblocking(true).unwrap();
    let (direct_addr, relay_addr) = (direct.local_addr().unwrap(), relay.local_addr().unwrap());
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[direct_addr.to_string(), relay_addr.to_string()],
            peer_relayed: &[relay_addr.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    underlay.socket.writable().await.unwrap();
    let start = Instant::now();
    for (path, probe) in underlay.poll_probes(start).pings {
        underlay.on_pong(path, probe, start + Duration::from_millis(1));
    }
    let direct_route = Route { carrier: Carrier::Udp, addr: direct_addr };
    assert_eq!(underlay.paths.current(), Some(direct_route), "the selector holds the direct path");
    underlay.transmit(b"settle", SendClass::Bulk);
    assert_eq!(underlay.direct, Some(direct_route));
    let response = {
        let mut response = vec![0u8; cmux_transport::classify::WG_RESPONSE_LEN];
        response[0] = 2;
        response
    };
    let got = |socket: &std::net::UdpSocket| {
        let mut buffer = [0u8; 2048];
        std::iter::from_fn(|| socket.recv(&mut buffer).ok().map(|len| buffer[..len].to_vec()))
            .filter(|datagram| *datagram == response)
            .count()
    };
    let _ = (got(&direct), got(&relay));
    // The initiation came through the peer's TURN relay; boringtun answers it.
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relay_addr) });
    underlay.send(&response);
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(got(&direct), 1, "the selected direct route carries the answer");
    assert!(got(&relay) >= 1, "the answer went on the direct route alone; a flap loses it");
    // Data keeps to the selected route: no relay copy.
    underlay.send(&[4, 0, 0, 0, 9, 9, 9, 9]);
    tokio::time::sleep(Duration::from_millis(50)).await;
    let mut buffer = [0u8; 2048];
    assert!(relay.recv(&mut buffer).is_err(), "data went through the relay too");
}

/// RFD 0229 Next 2, one harness for before and after: the selector holds
/// a direct path and the peer's TURN relayed address is a second live
/// path. For 20 s a person types 50 keys a second; the direct path loses
/// 20% of them (a seeded pattern). Each lost key waits a TCP retransmit
/// (200 ms or more) unless a copy rides the second path.
async fn keystrokes_under_primary_loss(copy: bool) -> (usize, usize, u64) {
    let direct = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    direct.set_nonblocking(true).unwrap();
    relay.set_nonblocking(true).unwrap();
    let (direct_addr, relay_addr) = (direct.local_addr().unwrap(), relay.local_addr().unwrap());
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[direct_addr.to_string(), relay_addr.to_string()],
            peer_relayed: &[relay_addr.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    underlay.input_copy.enabled = copy;
    underlay.socket.writable().await.unwrap();
    let direct_route = Route { carrier: Carrier::Udp, addr: direct_addr };
    let keys = 1000u32;
    let mut seen = HashSet::new();
    let mut lost_on_direct = 0usize;
    let mut buffer = [0u8; 2048];
    let mut seed = 0x2229_u32;
    for key in 0..keys {
        let now = Instant::now();
        for (path, probe) in underlay.poll_probes(now).pings {
            let on_direct = underlay.paths.route_of(path) == Some(direct_route);
            let rtt = if on_direct { 5 } else { 40 };
            underlay.on_pong(path, probe, now + Duration::from_millis(rtt));
        }
        // The Mac's echo arrives on the direct path: it is not quiet.
        underlay.paths.heard(direct_route, now);
        let mut keystroke = vec![0u8; 64];
        keystroke[0] = 4;
        keystroke[8..12].copy_from_slice(&key.to_le_bytes());
        underlay.send(&keystroke);
        seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12_345);
        let dropped = (seed >> 16) % 100 < 20;
        while let Ok(len) = direct.recv(&mut buffer) {
            if len == 64 && buffer[0] == 4 {
                if dropped {
                    lost_on_direct += 1;
                } else {
                    seen.insert(u32::from_le_bytes(buffer[8..12].try_into().unwrap()));
                }
            }
        }
        while let Ok(len) = relay.recv(&mut buffer) {
            if len == 64 && buffer[0] == 4 {
                seen.insert(u32::from_le_bytes(buffer[8..12].try_into().unwrap()));
            }
        }
        tokio::time::advance(Duration::from_millis(20)).await;
    }
    assert_eq!(underlay.paths.current(), Some(direct_route), "the direct path stays the selected one");
    (keys as usize - seen.len(), lost_on_direct, underlay.input_copy.copies)
}

#[tokio::test(start_paused = true)]
async fn a_keystroke_lost_on_the_direct_path_arrives_on_the_second_live_path() {
    let (missing_before, lost_before, copies_before) = keystrokes_under_primary_loss(false).await;
    let (missing_after, lost_after, copies_after) = keystrokes_under_primary_loss(true).await;
    eprintln!(
        "KEYSTROKE_SECOND_PATH primary_loss=20% keys=1000 missing_before={missing_before} (lost on direct {lost_before}, copies {copies_before}) missing_after={missing_after} (lost on direct {lost_after}, copies {copies_after})"
    );
    assert!(missing_before >= 150, "the harness drops about 20% on the direct path: {missing_before}");
    assert_eq!(missing_after, 0, "{missing_after} keystrokes reached the peer on no path");
    // Every keystroke, plus the odd Input-sized liveness ping the link sends.
    assert!(
        (1000..1010).contains(&copies_after),
        "every keystroke rode the second path once: {copies_after}"
    );
}

/// A bulk download's ACKs are small too: the copy budget keeps them to
/// [`INPUT_COPY_PER_SECOND`] a second on the second path.
#[tokio::test(start_paused = true)]
async fn input_copies_are_capped_each_second() {
    let mut copy = InputCopy { enabled: true, window: None, in_window: 0, copies: 0 };
    let start = Instant::now();
    let taken = (0..1000).filter(|_| copy.take(start)).count();
    assert_eq!(taken, INPUT_COPY_PER_SECOND as usize);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert!(copy.take(Instant::now()), "a new second has a new budget");
    copy.enabled = false;
    assert!(!copy.take(Instant::now()), "CMUX_LINK_INPUT_COPY=off copies nothing");
}

/// The flap itself, in paused time: for two minutes the direct path
/// answers for 1 s and drops everything for the next 1.5 s, the relay
/// carries every datagram, and the session sends data every 10 ms. A
/// handshake initiation arrives through the relay every 1.7 s (a rekey
/// lands anywhere in the flap). Each answer that reaches the peer on no
/// route is a handshake the initiator restarts after REKEY_TIMEOUT
/// (5 s), since its repeats are refused as replays. None may be lost.
#[tokio::test(start_paused = true)]
async fn a_flapping_direct_path_loses_no_handshake_response() {
    let direct = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let relay = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    direct.set_nonblocking(true).unwrap();
    relay.set_nonblocking(true).unwrap();
    let (direct_addr, relay_addr) = (direct.local_addr().unwrap(), relay.local_addr().unwrap());
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[direct_addr.to_string(), relay_addr.to_string()],
            peer_relayed: &[relay_addr.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    underlay.socket.writable().await.unwrap();
    let mut response = vec![0u8; cmux_transport::classify::WG_RESPONSE_LEN];
    response[0] = 2;
    let delivered = |socket: &std::net::UdpSocket, up: bool| {
        let mut buffer = [0u8; 2048];
        let mut count = 0;
        while let Ok(len) = socket.recv(&mut buffer) {
            count += usize::from(up && buffer[..len] == response[..]);
        }
        count
    };
    let step = Duration::from_millis(10);
    let start = Instant::now();
    let (mut handshakes, mut lost, mut direct_held_at_loss) = (0, 0, 0);
    let mut next_handshake = start + Duration::from_millis(3000);
    while Instant::now() < start + Duration::from_secs(120) {
        let now = Instant::now();
        let up = (now - start).as_millis() % 2500 < 1000;
        let due = underlay.poll_probes(now).pings;
        for (path, probe) in due {
            let on_direct = underlay.paths.route_of(path).is_some_and(|route| route.addr == direct_addr);
            if up || !on_direct {
                underlay.on_pong(path, probe, now + Duration::from_millis(300));
            }
        }
        underlay.send(&[4, 0, 0, 0, 1, 2, 3, 4]);
        let _ = (delivered(&direct, false), delivered(&relay, false));
        if now >= next_handshake {
            next_handshake = now + Duration::from_millis(370);
            handshakes += 1;
            let held = underlay.direct;
            underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relay_addr) });
            underlay.send(&response);
            if delivered(&direct, up) + delivered(&relay, true) == 0 {
                lost += 1;
                direct_held_at_loss += usize::from(held.is_some_and(|route| route.addr == direct_addr));
            }
        }
        tokio::time::advance(step).await;
    }
    eprintln!(
        "flap: {handshakes} handshakes, {lost} answers lost ({direct_held_at_loss} on the held direct route)"
    );
    assert!(handshakes >= 60);
    assert_eq!(lost, 0, "{lost} of {handshakes} handshake answers lost: each a 5 s REKEY_TIMEOUT restart");
}

/// A liveness pong expects nothing back, so the quiet after it does not
/// make the route suspect; a ping, like data, does.
#[tokio::test]
async fn a_liveness_answer_arms_no_silence_watch() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mapped = peer.local_addr().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[mapped.to_string()],
            peer_relayed: &[],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    let start = Instant::now();
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(mapped) });
    for (path, probe) in underlay.poll_probes(start).pings {
        underlay.on_pong(path, probe, start + Duration::from_millis(1));
    }
    assert_eq!(underlay.paths.current(), Some(Route { carrier: Carrier::Udp, addr: mapped }));
    // Settle the route: every probe answered, so its next one is an
    // interval away.
    let mut at = start;
    for _ in 0..40 {
        at += Duration::from_millis(100);
        for (path, probe) in underlay.poll_probes(at).pings {
            underlay.on_pong(path, probe, at + Duration::from_millis(1));
        }
    }
    underlay.socket.writable().await.unwrap();
    underlay.send_liveness(b"pong", true);
    let due = underlay.poll_probes(at + Duration::from_millis(300)).pings;
    assert!(due.is_empty(), "a pong starts no silence watch: {due:?}");
    underlay.send_liveness(b"ping", false);
    let due = underlay.poll_probes(at + Duration::from_millis(600)).pings;
    assert!(!due.is_empty(), "the quiet after a ping probes the route at once");
}

/// A Mac on Ethernet and Wi-Fi with Tailscale (the user's laptop: en7
/// 172.20.21.166 primary, en0 10.88.184.154, utun 100.89.49.105) offered
/// only its primary address, so a phone on the Wi-Fi or on Tailscale had
/// no direct route, while WebRTC's host candidates cover every interface.
/// Every usable IPv4 address is offered, the primary one first.
#[test]
fn host_endpoints_cover_every_interface_primary_first() {
    let ip = |text: &str| text.parse::<IpAddr>().unwrap();
    let interfaces = [
        ip("127.0.0.1"),
        ip("10.88.184.154"),
        ip("172.20.21.166"),
        ip("169.254.12.3"),
        ip("100.89.49.105"),
        ip("fe80::1"),
        ip("2001:db8::7"),
        ip("10.88.184.154"),
    ];
    let options = DialOptions::default();
    assert_eq!(
        host_ips(Some(ip("172.20.21.166")), &interfaces, &options),
        vec![ip("172.20.21.166"), ip("10.88.184.154"), ip("100.89.49.105")],
    );
    // Tailscale addresses stay out when CGNAT is excluded; no primary
    // (no default route) still offers the others.
    let no_cgnat = DialOptions { exclude_cgnat: true, ..DialOptions::default() };
    assert_eq!(host_ips(None, &interfaces, &no_cgnat), vec![ip("10.88.184.154"), ip("172.20.21.166")]);
}

/// The answering Mac's first handshake initiation goes out when its tunnel
/// starts, before the phone has a TURN permission for the Mac (the phone
/// has not seen `wg-resp` yet), so the phone's TURN server drops it. Behind
/// a NAT whose mapping depends on the destination (the office NAT: one
/// port toward the STUN server, another toward the relay), the phone's
/// own initiation goes to the Mac's announced reflexive address and is
/// dropped too. Nothing then reaches either side until boringtun's next
/// initiation 5 s later: every TURN link came up in 5.1 to 6.1 s, right
/// after the Mac logged `HANDSHAKE(REKEY_TIMEOUT)`. An unanswered
/// initiation is sent again within the first seconds, until the peer
/// answers.
#[tokio::test(start_paused = true)]
async fn an_unanswered_handshake_initiation_is_repeated_until_the_peer_answers() {
    // A plain socket: its reads see what loopback delivered at once
    // (a tokio socket's `try_recv` waits for the reactor to see it).
    let peer = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    peer.set_nonblocking(true).unwrap();
    let relayed = peer.local_addr().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[relayed.to_string()],
            peer_relayed: &[relayed.to_string()],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    let mut initiation = vec![0u8; cmux_transport::classify::WG_INITIATION_LEN];
    initiation[0] = 1;
    let copies = |peer: &std::net::UdpSocket| {
        let mut buffer = [0u8; 256];
        std::iter::from_fn(|| peer.recv(&mut buffer).ok()).count()
    };
    underlay.send(&initiation);
    // Short of boringtun's own retry (REKEY_TIMEOUT, 5 s).
    drive(&mut underlay, Duration::from_millis(4500)).await;
    assert!(copies(&peer) >= 3, "the initiation went out once and was never repeated");
    // Answered: no more copies.
    underlay.send(&initiation);
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(relayed) });
    let _ = copies(&peer);
    drive(&mut underlay, Duration::from_millis(4500)).await;
    assert_eq!(copies(&peer), 0, "an answered initiation was repeated");
}

/// Poll the underlay's receive side (which runs its timers) for `wait`.
async fn drive(underlay: &mut HybridUnderlay, wait: Duration) {
    let mut buffer = vec![0u8; 2048];
    let receive = std::future::poll_fn(|cx| underlay.poll_recv(cx, &mut buffer));
    let _ = tokio::time::timeout(wait, receive).await;
}

/// The phone roams to a new TURN allocation, and the Mac replays only
/// the newest of what it sent recently that fits [`REPLAY_BYTES`],
/// oldest first. What went into the dead route is the newest, and a
/// whole replay overflowed the TURN server's relay socket (8 to 18 of
/// its datagrams dropped in every round; Linux caps buffers at
/// `rmem_max`, about 208 KB), which drops what arrives last: the
/// datagram TCP inside the tunnel was missing, so it waited out its 1 s
/// retransmission (the `stalled 1.0s` flake of
/// `wireguard_roam_with_udp_blocked_takes_a_fresh_turn_tls_allocation`).
/// Newest first instead would lose the newest in the TURN carrier's
/// queue, which drops from the front.
#[tokio::test]
async fn a_roam_replays_the_newest_datagrams_that_fit_oldest_first() {
    let old_relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let new_relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let (old, new) = (old_relay.local_addr().unwrap(), new_relay.local_addr().unwrap());
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[old.to_string()],
            peer_relayed: &[old.to_string()],
            peer_relayed_tls: &[old.to_string()],
            peer_version: WG_VERSION,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &DialOptions::default(),
    );
    // A socket the runtime has not seen writable yet refuses `try_send_to`.
    underlay.socket.writable().await.unwrap();
    let udp_from = |addr| Origin { path: UDP_PATH, addr: Some(addr) };
    underlay.authenticated(udp_from(old));
    // Recent WireGuard data, each datagram distinct (its fifth byte),
    // more than a replay sends.
    const SIZE: usize = 1200;
    const SENT: u8 = 100;
    for n in 0..SENT {
        let mut datagram = vec![n; SIZE];
        datagram[..4].copy_from_slice(&[4, 0, 0, 0]);
        underlay.send(&datagram);
    }
    // The roam: the phone's network changed, its first datagram comes
    // from the new relay, then it announces that relay.
    underlay.apply(Control::PeerEndpoints {
        hop: None,
        endpoints: Vec::new(),
        relayed: Vec::new(),
        relayed_tls: Vec::new(),
    });
    underlay.authenticated(udp_from(new));
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: new }));
    underlay.apply(Control::PeerEndpoints {
        hop: None,
        endpoints: vec![new.to_string()],
        relayed: vec![new.to_string()],
        relayed_tls: vec![new.to_string()],
    });
    let mut order = Vec::new();
    let mut buffer = [0u8; 2048];
    while let Ok(Ok((len, _))) =
        tokio::time::timeout(Duration::from_millis(200), new_relay.recv_from(&mut buffer)).await
    {
        if len == SIZE {
            order.push(buffer[4]);
        }
    }
    // The first replay on the new route (the route change's).
    let Some(&first) = order.first() else { panic!("nothing reached the new route") };
    let replay: Vec<u8> = order.iter().copied().take_while(|&n| n != SENT - 1).chain([SENT - 1]).collect();
    assert_eq!(replay, (first..SENT).collect::<Vec<_>>(), "the newest, oldest first: {order:?}");
    assert!(replay.len() * SIZE <= REPLAY_BYTES, "{} bytes replayed at once", replay.len() * SIZE);
    assert!(replay.len() * SIZE + SIZE > REPLAY_BYTES, "as many as fit: {replay:?}");
}

#[test]
fn hop_endpoint_requires_an_offered_relay_and_udp() {
    let addr = "192.0.2.10:8421";
    let offer = vec![addr.to_owned()];
    let mut options = DialOptions { relay_only: true, ..Default::default() };
    assert_eq!(hop_address(Some(addr), &offer, &offer, &options), Some(addr.parse().unwrap()));
    assert_eq!(hop_address(None, &offer, &offer, &options), None);
    assert_eq!(hop_address(Some(addr), &[], &offer, &options), None);
    assert_eq!(hop_address(Some(addr), &offer, &[], &options), None);
    options.block_udp = true;
    assert_eq!(hop_address(Some(addr), &offer, &offer, &options), None);
}

#[tokio::test]
async fn ready_turn_can_start_the_session_while_hop_bind_is_pending() {
    let server = crate::testing::TestTurn::start().await;
    let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let options = DialOptions {
        ice_servers: vec![
            server.udp_only(),
            crate::api::IceServer::hop(format!("hop://{}", silent.local_addr().unwrap()), "test"),
        ],
        relay_only: true,
        ..DialOptions::default()
    };
    // The PoP never answers. TURN must finish the gather independently.
    let (_, turn, hop, pending) = gather_dial(&bind_udp().unwrap(), &options, None).await;
    assert!(turn.carrier.is_some());
    assert!(hop.is_none());
    assert_eq!(pending.len(), 1);
}

/// The roam's new TURN allocation can get the old one's relayed address
/// (the server handed the port out again). A `reach` naming it then
/// confirms the route: it is not one sent before the change. Ignored,
/// the phone stayed unconfirmed for the rest of the roam (the flake's
/// `no roam_turn`, about 1 round in 100 with the test server's 100 relay
/// ports).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_new_allocation_on_the_old_relayed_address_is_confirmed() {
    let turn = crate::testing::TestTurn::start().await;
    let options = DialOptions {
        ice_servers: vec![turn.ice.clone()],
        turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
        include_loopback: true,
        ..DialOptions::default()
    };
    let first = TurnCarrier::allocate(&options).await.expect("a TURN allocation");
    let relayed = first.relayed;
    let mut second = TurnCarrier::allocate(&options).await.expect("a second TURN allocation");
    second.relayed = relayed;
    let mac: SocketAddr = "127.0.0.1:9".parse().unwrap();
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    let mut underlay = HybridUnderlay::new(
        UnderlaySpec {
            socket: UdpSocket::bind("127.0.0.1:0").await.unwrap(),
            peer_endpoints: &[mac.to_string()],
            peer_relayed: &[],
            peer_relayed_tls: &[],
            peer_version: WG_VERSION,
            turn: Some(first),
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        &options,
    );
    underlay.authenticated(Origin { path: TURN_PATH, addr: Some(mac) });
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Turn, addr: mac }));
    underlay.apply(Control::Turn(second));
    assert!(!underlay.confirmed);
    underlay.apply(Control::Reached { from: Some(relayed), via_turn: false });
    assert!(underlay.confirmed, "a reach naming the new allocation confirms the route");
}

/// A local STUN server that answers every binding request with the
/// sender's address.
async fn answering_stun() -> SocketAddr {
    let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        let mut buffer = [0u8; 1500];
        while let Ok((len, from)) = server.recv_from(&mut buffer).await {
            if len < 20 {
                continue;
            }
            let mut transaction = [0u8; 12];
            transaction.copy_from_slice(&buffer[8..20]);
            let reply = cmux_transport::stun::binding_success(transaction, from);
            let _ = server.send_to(&reply, from).await;
        }
    });
    addr
}

/// Cloudflare lists STUN on 3478 and on 53, and many cellular networks
/// answer port 53 themselves (their DNS) or drop it. One silent server
/// must not hold every dial and every roam for the whole STUN wait: once
/// one answered, the others get a short grace.
#[tokio::test]
async fn a_silent_stun_server_does_not_hold_the_gather() {
    let answering = answering_stun().await;
    // Nothing listens there: no answer ever comes.
    let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let silent_addr = silent.local_addr().unwrap();
    let options = DialOptions {
        include_loopback: true,
        ice_servers: vec![crate::api::IceServer {
            urls: vec![format!("stun:{answering}"), format!("stun:{silent_addr}")],
            username: None,
            credential: None,
        }],
        ..DialOptions::default()
    };
    let socket = bind_udp().unwrap();
    let started = Instant::now();
    let gathered = gather_endpoints(&socket, &options, None).await;
    let took = started.elapsed();
    assert_eq!(gathered.answered, 1, "{gathered:?}");
    assert!(took < Duration::from_millis(600), "gathering waited {took:?} for a silent STUN server");
    drop(silent);
}

/// The gather and the TURN allocation a dial (or a Mac's answer) runs
/// side by side, as the dialers do.
async fn gather_beside_turn(options: &DialOptions, eager: bool) -> (Gathered, Option<TurnCarrier>, Duration) {
    let socket = bind_udp().unwrap();
    let (stun_side, turn_side) = stun_turn_link();
    let started = Instant::now();
    let (gathered, turn) = tokio::join!(
        gather_endpoints(&socket, options, Some(stun_side)),
        turn_beside(options, eager, turn_side)
    );
    (gathered, turn.carrier, started.elapsed())
}

/// A network that drops UDP (a hotel, a guest network): STUN never
/// answers and UDP to the TURN server goes nowhere. The dial must not
/// wait out the STUN wait (1.5 s) nor the TLS stagger and UDP's grace
/// before TURN over TLS carries it: it used to take about 1.5 s more
/// than on a network that passes UDP.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_network_that_drops_udp_reaches_turn_over_tls_without_waiting_out_udp() {
    let turn = crate::testing::TestTurn::start().await;
    turn.set_udp_blocked(true);
    // Nothing listens there: no STUN answer ever comes.
    let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mut ice = turn.ice.clone();
    ice.urls.push(format!("stun:{}", silent.local_addr().unwrap()));
    let options = DialOptions {
        ice_servers: vec![ice],
        turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
        include_loopback: true,
        ..DialOptions::default()
    };
    for eager in [true, false] {
        let (gathered, carrier, took) = gather_beside_turn(&options, eager).await;
        let carrier = carrier.expect("a TURN allocation over TLS");
        assert!(carrier.transport.is_stream(), "eager {eager}: {:?}", carrier.transport);
        assert!(gathered.udp_looks_blocked(), "eager {eager}: {gathered:?}");
        // STUN_SILENT plus a loopback TLS allocation; the old order took
        // STUN_WAIT (1.5 s) at least.
        assert!(took < Duration::from_millis(900), "eager {eager}: UDP held the dial {took:?}");
    }
    drop(silent);
}

/// Relay first: the dial's TLS attempt starts with the gather, not once
/// STUN has been silent for STUN_SILENT, so on a network that drops UDP
/// the TLS connection and the silence overlap instead of adding up
/// (the hotel row of the connectivity lab, about 506 ms before). A Mac
/// answering still waits for the silence.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_dial_opens_its_tls_attempt_before_stun_goes_silent() {
    let turn = crate::testing::TestTurn::start().await;
    turn.set_udp_blocked(true);
    let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mut ice = turn.ice.clone();
    ice.urls.push(format!("stun:{}", silent.local_addr().unwrap()));
    let options = DialOptions {
        ice_servers: vec![ice],
        turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
        include_loopback: true,
        ..DialOptions::default()
    };
    for (eager, want) in [(false, 0), (true, 1)] {
        let before = turn.stream_connections();
        let options = options.clone();
        let gather = tokio::spawn(async move { gather_beside_turn(&options, eager).await });
        tokio::time::sleep(STUN_SILENT / 2).await;
        let opened = turn.stream_connections() - before;
        assert_eq!(opened, want, "eager {eager}: {opened} TLS connections before STUN went silent");
        let (_, carrier, took) = gather.await.unwrap();
        assert!(carrier.expect("a TURN allocation over TLS").transport.is_stream(), "eager {eager}");
        assert!(took >= STUN_SILENT, "eager {eager}: the gather ended before STUN went silent ({took:?})");
    }
    drop(silent);
}

/// Where STUN answers, the allocation stays on UDP. The dial (eager)
/// opens its TLS attempt beside UDP from the start (relay first) and
/// drops it when UDP wins; a Mac (not eager) takes no allocation and
/// opens no TLS connection.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_network_that_answers_stun_opens_no_tls_connection() {
    let turn = crate::testing::TestTurn::start().await;
    let answering = answering_stun().await;
    let mut ice = turn.ice.clone();
    ice.urls.push(format!("stun:{answering}"));
    let options = DialOptions {
        ice_servers: vec![ice],
        turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
        include_loopback: true,
        ..DialOptions::default()
    };
    let (gathered, carrier, _) = gather_beside_turn(&options, false).await;
    assert_eq!(gathered.answered, 1, "{gathered:?}");
    assert!(carrier.is_none(), "a Mac whose STUN answered took an allocation");
    assert_eq!(turn.stream_connections(), 0, "a Mac on a network that passes UDP opened a TLS connection");
    let (gathered, carrier, _) = gather_beside_turn(&options, true).await;
    assert_eq!(gathered.answered, 1, "{gathered:?}");
    let carrier = carrier.expect("a TURN allocation over UDP");
    assert!(!carrier.transport.is_stream(), "{:?}", carrier.transport);
    assert!(turn.stream_connections() <= 1, "a dial opened {} TLS connections", turn.stream_connections());
}

#[test]
fn no_stun_answer_means_udp_looks_blocked() {
    let stun: SocketAddr = "198.51.100.1:3478".parse().unwrap();
    let blocked = Gathered { endpoints: vec!["192.168.1.2:4000".into()], stun: vec![stun], answered: 0 };
    assert!(blocked.udp_looks_blocked());
    assert!(!Gathered { answered: 1, ..blocked }.udp_looks_blocked());
    // No STUN server asked (tests, LAN only): no evidence either way.
    assert!(!Gathered { endpoints: Vec::new(), stun: Vec::new(), answered: 0 }.udp_looks_blocked());
}
