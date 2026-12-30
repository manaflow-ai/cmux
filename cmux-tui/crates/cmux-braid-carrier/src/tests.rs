use super::*;

fn at(kind: CarrierKind, address: &str) -> Endpoint {
    Endpoint { kind, address: address.to_owned(), host: "t.example".to_owned(), login: None }
}

#[test]
fn a_firewall_rules_out_what_it_drops() {
    let udp = at(CarrierKind::TurnUdp, "t.example:3478");
    let tls443 = at(CarrierKind::TurnTls, "t.example:443");
    let tls5349 = at(CarrierKind::TurnTls, "t.example:5349");
    let hub = at(CarrierKind::LocalHub, "192.168.1.4:50000");
    let relay = at(CarrierKind::WssRelay, "relay.example:443");
    let blocked = NetFacts { udp_blocked: true, ..NetFacts::default() };
    assert!(!usable(&udp, blocked) && usable(&tls5349, blocked));
    let proxy = NetFacts { proxy_only: true, udp_blocked: true, ..NetFacts::default() };
    assert!(usable(&tls443, proxy) && usable(&relay, proxy));
    assert!(!usable(&tls5349, proxy), "a CONNECT proxy lets 443 out");
    assert!(usable(&hub, proxy), "the hub is on the LAN, not behind the proxy");
    let offline = NetFacts { internet: false, ..NetFacts::default() };
    assert!(usable(&hub, offline) && !usable(&tls443, offline) && !usable(&relay, offline));
    let relay_only = NetFacts { relay_only: true, ..NetFacts::default() };
    assert!(!usable(&hub, relay_only) && usable(&udp, relay_only));
}

#[test]
fn tls_on_443_comes_before_other_tls_and_tcp() {
    let servers = [
        at(CarrierKind::TurnTcp, "t.example:80"),
        at(CarrierKind::TurnTls, "t.example:5349"),
        at(CarrierKind::TurnUdp, "t.example:3478"),
        at(CarrierKind::TurnTls, "t.example:443"),
    ];
    let stream = [CarrierKind::TurnTls, CarrierKind::TurnTcp];
    let best_stream = best(&servers, &stream, NetFacts::default()).map(|e| e.address.as_str());
    assert_eq!(best_stream, Some("t.example:443"));
    let only_tcp = &servers[..1];
    assert_eq!(
        best(only_tcp, &stream, NetFacts::default()).map(|e| e.kind),
        Some(CarrierKind::TurnTcp)
    );
    assert_eq!(best(&servers[..2], &[CarrierKind::TurnUdp], NetFacts::default()), None);
}

#[test]
fn a_ladder_staggers_rungs_and_skips_empty_ones() {
    let servers = [
        at(CarrierKind::WssRelay, "relay.example:443"),
        at(CarrierKind::TurnTls, "t.example:443"),
        at(CarrierKind::TurnUdp, "t.example:3478"),
    ];
    let stagger = Duration::from_millis(500);
    let open = ladder(&servers, NetFacts::default(), stagger);
    let plan: Vec<_> = open.iter().map(|s| (s.endpoint.kind, s.start_after.as_millis())).collect();
    assert_eq!(
        plan,
        [(CarrierKind::TurnUdp, 0), (CarrierKind::TurnTls, 500), (CarrierKind::WssRelay, 1000)]
    );
    let blocked = ladder(&servers, NetFacts { udp_blocked: true, ..NetFacts::default() }, stagger);
    let plan: Vec<_> =
        blocked.iter().map(|s| (s.endpoint.kind, s.start_after.as_millis())).collect();
    assert_eq!(plan, [(CarrierKind::TurnTls, 0), (CarrierKind::WssRelay, 500)]);
}

#[test]
fn kinds_say_what_they_are() {
    assert_eq!(CarrierKind::TurnTcp.path_name(), "turn-tls");
    assert!(CarrierKind::WssRelay.reliable() && !CarrierKind::TurnUdp.reliable());
    assert!(CarrierKind::TurnUdp.mtu() < CarrierKind::Udp.mtu());
    assert_eq!(CarrierKind::LocalHub.cost(), CostClass::Free);
    let login = Login { user: "u".into(), secret: "hunter2".into() };
    assert!(!format!("{login:?}").contains("hunter2"));
}

#[test]
fn port_and_on_443_match_std_parse_across_edge_cases() {
    let cases = [
        ("host:443", Some(443), true),
        ("host:0443", Some(443), true),
        ("host:000443", Some(443), true),
        ("host:+443", Some(443), true),
        ("[::1]:443", Some(443), true),
        ("host:8443", Some(8443), false),
        ("host:0", Some(0), false),
        ("host:65535", Some(65535), false),
        ("host:65536", None, false),
        ("host:", None, false),
        ("host443", None, false),
        ("host:abc", None, false),
        ("host:-443", None, false),
    ];
    for (addr, expected_port, expected_443) in cases {
        let ep = at(CarrierKind::TurnTls, addr);
        assert_eq!(ep.port(), expected_port, "port for {addr:?}");
        assert_eq!(ep.on_443(), expected_443, "on_443 for {addr:?}");
    }
}

#[test]
fn ladder_preserves_stable_tie_order_and_handles_over_inline_cap() {
    let mut candidates = Vec::new();
    for i in 0..40 {
        let (kind, port) = match i % 6 {
            0 => (CarrierKind::WssRelay, 443),
            1 => (CarrierKind::TurnTcp, 80),
            2 => (CarrierKind::TurnTls, 5349),
            3 => (CarrierKind::TurnTls, 443),
            4 => (CarrierKind::TurnUdp, 3478),
            _ => (CarrierKind::Udp, 50000 + i),
        };
        candidates.push(at(kind, &format!("s{i:02}.example:{port}")));
    }
    let stagger = Duration::from_millis(250);
    let steps = ladder(&candidates, NetFacts::default(), stagger);
    assert_eq!(steps.len(), candidates.len());

    // Compare against reference sort_by_key ladder
    let mut expected: Vec<&Endpoint> = candidates.iter().collect();
    expected.sort_by_key(|e| rank(e));
    for (got, exp) in steps.iter().zip(expected.iter()) {
        assert_eq!(&got.endpoint, *exp);
    }
    // Check tie order within each rung: earlier index stays earlier
    let tls443_addrs: Vec<&str> = steps
        .iter()
        .filter(|s| s.endpoint.kind == CarrierKind::TurnTls && s.endpoint.on_443())
        .map(|s| s.endpoint.address.as_str())
        .collect();
    assert_eq!(
        tls443_addrs,
        [
            "s03.example:443",
            "s09.example:443",
            "s15.example:443",
            "s21.example:443",
            "s27.example:443",
            "s33.example:443",
            "s39.example:443"
        ]
    );

    // Saturating stagger overflow does not panic
    let max_steps = ladder(&candidates[..6], NetFacts::default(), Duration::MAX);
    assert_eq!(max_steps.last().map(|s| s.start_after), Some(Duration::MAX));
}
