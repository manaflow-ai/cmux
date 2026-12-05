use super::*;

#[test]
fn candidates_are_lan_v4_global_v6_and_the_mapping_never_tailscale_or_link_local() {
    let ok = ["192.168.1.20", "10.0.0.4", "203.0.113.9", "2001:db8::5", "fd12:3456::1"];
    let no = [
        "127.0.0.1",
        "169.254.10.1",
        "100.101.102.103",
        "fd7a:115c:a1e0::1",
        "fe80::1",
        "::1",
        "0.0.0.0",
        "224.0.0.251",
        "::ffff:192.168.1.20",
    ];
    for ip in ok {
        assert!(candidate_ip(ip.parse().unwrap()), "{ip}");
    }
    for ip in no {
        assert!(!candidate_ip(ip.parse().unwrap()), "{ip}");
    }
    let mapped: SocketAddr = "198.51.100.4:41000".parse().unwrap();
    let addresses: Vec<IpAddr> =
        ["192.168.1.20", "fe80::1", "2001:db8::5", "100.64.0.1", "192.168.1.20"]
            .iter()
            .map(|ip| ip.parse().unwrap())
            .collect();
    let candidates = local_candidates(40000, addresses, Some(mapped));
    let want: Vec<SocketAddr> = ["198.51.100.4:41000", "[2001:db8::5]:40000", "192.168.1.20:40000"]
        .iter()
        .map(|a| a.parse().unwrap())
        .collect();
    assert_eq!(candidates, want, "the mapping first, then IPv6, then LAN IPv4, once each");
}

#[test]
fn the_off_switch_reads_zero_false_off_and_no() {
    assert!(enabled_by(None));
    assert!(enabled_by(Some("1")));
    for off in ["0", "false", "off", "no", " 0 "] {
        assert!(!enabled_by(Some(off)), "{off}");
    }
}

#[test]
fn an_offer_is_one_json_line() {
    let offer = Offer { candidates: vec!["192.168.1.20:40000".parse().unwrap()], claim: None };
    let line = serde_json::to_string(&offer).unwrap();
    assert_eq!(
        line, r#"{"candidates":["192.168.1.20:40000"]}"#,
        "as a machine before claims reads it"
    );
    assert_eq!(serde_json::from_str::<Offer>(&line).unwrap(), offer);
    let claimed = Offer { claim: Some(7), ..offer };
    let line = serde_json::to_string(&claimed).unwrap();
    assert_eq!(line, r#"{"candidates":["192.168.1.20:40000"],"claim":7}"#);
    assert_eq!(serde_json::from_str::<Offer>(&line).unwrap(), claimed);
}

#[tokio::test]
async fn both_sides_opening_toward_each_other_connect_from_their_listening_ports() {
    let a = punch_listener(0).unwrap();
    let b = punch_listener(0).unwrap();
    let (pa, pb) = (a.local_addr().unwrap().port(), b.local_addr().unwrap().port());
    let to_b: SocketAddr = format!("127.0.0.1:{pb}").parse().unwrap();
    let to_a: SocketAddr = format!("127.0.0.1:{pa}").parse().unwrap();
    let (to_b, to_a) = ([to_b], [to_a]);
    let (from_a, from_b) = tokio::join!(
        open_toward(pa, &to_b, PUNCH_WINDOW, None),
        open_toward(pb, &to_a, PUNCH_WINDOW, None)
    );
    // One connection opens. Where both listen (loopback, an open NAT) the first connect meets
    // the other's listener, which accepts it (`serve_direct` in the daemon), and the other
    // side's own connect then names the same pair of addresses; a simultaneous open gives both
    // sides that one connection instead.
    let (tcp, at, listener, from_port) = match (from_a, from_b) {
        (Some((tcp, at)), _) => (tcp, at, &b, pa),
        (None, Some((tcp, at))) => (tcp, at, &a, pb),
        (None, None) => panic!("neither side connected"),
    };
    assert_eq!(tcp.local_addr().unwrap().port(), from_port, "from the listening port");
    assert_eq!(at.port(), listener.local_addr().unwrap().port());
    let accepted = tokio::time::timeout(Duration::from_secs(2), listener.accept()).await;
    let (_, peer) = accepted.expect("the other side's listener accepts").unwrap();
    assert_eq!(peer.port(), from_port, "the accepted connection came from the listening port");
}

#[tokio::test]
async fn a_candidate_nobody_answers_ends_with_the_window() {
    let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let to = closed.local_addr().unwrap();
    drop(closed);
    let listener = punch_listener(0).unwrap();
    let started = Instant::now();
    let found =
        open_toward(listener.local_addr().unwrap().port(), &[to], Duration::from_millis(600), None)
            .await;
    assert!(found.is_none());
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn a_preamble_is_the_magic_and_the_nonce_and_nothing_else_reads_as_one() {
    let p = claim_preamble(0x0102_0304_0506_0708);
    assert_eq!(p[..4], CLAIM_MAGIC);
    assert_eq!(claim_nonce(&p), Some(0x0102_0304_0506_0708));
    assert_eq!(claim_nonce(&p[..11]), None, "short");
    // A legacy circuit's first bytes: a frame length no larger than MAX_FRAME_BYTES.
    let mut legacy = [0u8; CLAIM_LEN];
    legacy[..4].copy_from_slice(&(MAX_FRAME_BYTES as u32).to_be_bytes());
    assert_eq!(claim_nonce(&legacy), None);
    legacy[..2].copy_from_slice(&(MAX_FRAME_BYTES as u16 - 1).to_be_bytes());
    assert_eq!(claim_nonce(&legacy), None);
}

#[test]
fn an_unanswered_offer_holds_once_and_does_not_grow_the_hold() {
    let punches = Punches::default();
    let now = Instant::now();
    let first = punches.pause_at("mac", now, 0.5);
    assert_eq!(first.misses, 0);
    assert_eq!(first.until, now + hold_for(1, 0.5));
    let again = punches.pause_at("mac", now + Duration::from_secs(1), 0.5);
    assert_eq!(again.misses, 0, "a relay hiccup is not a network that refuses the punch");
    let missed = punches.miss_at("mac", now, 0.5);
    assert_eq!(missed.misses, 1);
    let longer = punches.miss_at("mac", now, 0.5);
    let paused = punches.pause_at("mac", now, 0.5);
    assert_eq!(paused.misses, 2, "a pause keeps the count");
    assert_eq!(paused.until, longer.until, "and never shortens a longer hold");
}

/// The listener's half of a claimed punch, as `serve_direct` runs it: a dial's nonce goes to
/// its punch, an answer's stays the responder's, any other closes.
fn serve_claims(
    listener: tokio::net::TcpListener,
    punches: Arc<Punches>,
) -> tokio::task::JoinHandle<Vec<&'static str>> {
    tokio::spawn(async move {
        let mut seen = Vec::new();
        while let Ok(Ok((mut tcp, from))) =
            tokio::time::timeout(Duration::from_secs(5), listener.accept()).await
        {
            let Some(nonce) = preamble_accepted(&tcp).await else {
                seen.push("legacy");
                continue;
            };
            let Some(claimed) = punches.claimed(nonce) else {
                seen.push("unknown");
                continue;
            };
            tcp.write_all(&claim_preamble(nonce)).await.unwrap();
            match claimed {
                Claimed::Dial(tx) => {
                    seen.push("dial");
                    let _ = tx.send((tcp, from));
                    return seen;
                }
                Claimed::Answer => {
                    seen.push("answer");
                    return seen;
                }
            }
        }
        seen
    })
}

#[tokio::test]
async fn where_only_the_dialer_takes_connections_the_answerers_connect_becomes_the_dialers_punch() {
    // A public dialer and a NATed answerer: the dialer's SYNs never reach the answerer (a
    // closed port here); the answerer's reach the dialer's listener. Before claims both sides
    // took that one connection as the responder and the dialer's own connect, on the same
    // addresses, failed with EADDRNOTAVAIL: "no candidate of 1 connected in 3s".
    let dialer = punch_listener(0).unwrap();
    let answerer = punch_listener(0).unwrap();
    let (pd, pa) = (dialer.local_addr().unwrap().port(), answerer.local_addr().unwrap().port());
    let unreachable = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let nowhere = unreachable.local_addr().unwrap();
    drop(unreachable);
    let to_dialer: SocketAddr = format!("127.0.0.1:{pd}").parse().unwrap();
    let punches = Arc::new(Punches::default());
    let nonce = 0x5eed;
    let (tx, rx) = tokio::sync::oneshot::channel();
    let _claim = punches.claim_nonce(nonce, Claim::Dial(tx));
    let listening = serve_claims(dialer, punches.clone());
    let (dial_to, answer_to) = ([nowhere], [to_dialer]);
    let (dialed, answered) = tokio::join!(
        open_toward(pd, &dial_to, Duration::from_millis(800), Some(nonce)),
        open_toward(pa, &answer_to, Duration::from_millis(800), Some(nonce)),
    );
    assert!(dialed.is_none(), "the dialer's own SYNs reach nothing");
    let (mut answer_side, at) = answered.expect("the answerer's connect reached the dialer");
    assert_eq!(at, to_dialer);
    assert_eq!(listening.await.unwrap(), vec!["dial"]);
    let (mut dial_side, from) = rx.await.expect("the listener handed it to the dialer's punch");
    assert_eq!(from.port(), pa, "from the answerer's punch port");
    // The two ends are one connection, preambles read off both: the dialer speaks first.
    use tokio::io::AsyncReadExt;
    dial_side.write_all(b"noise").await.unwrap();
    let mut got = [0u8; 5];
    answer_side.read_exact(&mut got).await.unwrap();
    assert_eq!(&got, b"noise");
    drop(answerer);
}

#[tokio::test]
async fn a_dialers_connect_reaching_the_answerer_is_the_responders_and_a_stranger_closes() {
    let answerer = punch_listener(0).unwrap();
    let pa = answerer.local_addr().unwrap().port();
    let punches = Arc::new(Punches::default());
    let _claim = punches.claim_nonce(9, Claim::Answer);
    let listening = serve_claims(answerer, punches.clone());
    let dialer = punch_listener(0).unwrap();
    let to: SocketAddr = format!("127.0.0.1:{pa}").parse().unwrap();
    let pd = dialer.local_addr().unwrap().port();
    // A stranger's nonce first: closed, so its preamble is never answered.
    let mut stranger = tokio::net::TcpStream::connect(to).await.unwrap();
    assert!(
        tokio::time::timeout(Duration::from_secs(3), preamble_connected(&mut stranger, 4))
            .await
            .unwrap()
            .is_err()
    );
    let found = open_toward(pd, &[to], Duration::from_millis(800), Some(9)).await;
    assert!(found.is_some(), "the answerer's listener answered its preamble");
    assert_eq!(listening.await.unwrap(), vec!["unknown", "answer"]);
}

#[tokio::test]
async fn a_legacy_connection_reads_as_legacy_with_its_bytes_left_in_place() {
    let listener = punch_listener(0).unwrap();
    let to: SocketAddr =
        format!("127.0.0.1:{}", listener.local_addr().unwrap().port()).parse().unwrap();
    let mut client = tokio::net::TcpStream::connect(to).await.unwrap();
    client.write_all(&[0, 0, 0, 32, 1, 2, 3]).await.unwrap();
    let (tcp, _) = listener.accept().await.unwrap();
    assert_eq!(preamble_accepted(&tcp).await, None);
    let mut buf = [0u8; 7];
    use tokio::io::AsyncReadExt;
    let mut tcp = tcp;
    tcp.read_exact(&mut buf).await.unwrap();
    assert_eq!(buf, [0, 0, 0, 32, 1, 2, 3], "nothing consumed");
}

// ---- The NAT model: how often two machines on different networks get a direct path ----

#[derive(Clone, Copy, Debug, PartialEq)]
enum V4 {
    /// Endpoint-independent mapping and filtering (a full cone).
    EimEif,
    /// Endpoint-independent mapping, address-dependent filtering (most home routers).
    EimAdf,
    /// Address-and-port-dependent mapping (symmetric; CGNAT, many carriers).
    Symmetric,
}

#[derive(Clone, Copy, Debug)]
struct Site {
    name: &'static str,
    #[allow(dead_code, reason = "the matrix names each site's IPv4 mapping; its Debug prints it")]
    v4: V4,
    /// The router grants a PCP or NAT-PMP mapping of the punch port.
    portmap: bool,
    /// A global IPv6 address behind a stateful firewall (inbound only from an address this
    /// side already sent to).
    v6: bool,
}

const PORT: u16 = 40000;

impl Site {
    fn lan(self, n: u8) -> IpAddr {
        IpAddr::V4(Ipv4Addr::new(192, 168, n, 20))
    }
    fn public(self, n: u8) -> IpAddr {
        IpAddr::V4(Ipv4Addr::new(198, 51, 100, n))
    }
    fn global(self, n: u8) -> IpAddr {
        format!("2001:db8:{n}::20").parse().unwrap()
    }
    /// The candidates this site offers, through the real candidate code.
    fn offer(self, n: u8) -> Vec<SocketAddr> {
        let mut addresses = vec![self.lan(n), IpAddr::V4(Ipv4Addr::new(169, 254, 1, n))];
        if self.v6 {
            addresses.push(self.global(n));
            addresses.push("fe80::20".parse().unwrap());
        }
        let mapped = self.portmap.then(|| SocketAddr::new(self.public(n), 41000 + u16::from(n)));
        local_candidates(PORT, addresses, mapped)
    }
}

/// Whether a SYN from `from` (site `n`) to `to`, one of site `m`'s candidates, opens a
/// connection, given whether `m` also sent toward `from`'s candidate of the same family (the
/// punch) before it arrived.
fn reaches(to: SocketAddr, (m, site): (u8, Site), answered: bool) -> bool {
    match to.ip() {
        // A LAN address on another network goes nowhere.
        ip if ip == site.lan(m) => false,
        // The router's explicit mapping lets anyone in, whatever its filtering.
        ip if ip == site.public(m) => site.portmap,
        // The firewall in front of a global IPv6 address: only from an address it sent to.
        ip if ip == site.global(m) => site.v6 && answered,
        _ => false,
    }
}

/// Whether two sites get a direct connection: each opens toward the other's offer (or only
/// the dialer does, `both` false, as a listen-only accepting side would).
fn direct(a: Site, b: Site, both: bool) -> bool {
    let (oa, ob) = (a.offer(1), b.offer(2));
    let family = |list: &[SocketAddr], v6: bool| list.iter().any(|c| c.is_ipv6() == v6);
    let a_to_b = usable_toward(&ob).into_iter().any(|to| {
        let answered = both && family(&usable_toward(&oa), to.is_ipv6());
        reaches(to, (2, b), answered)
    });
    let b_to_a = both
        && usable_toward(&oa)
            .into_iter()
            .any(|to| reaches(to, (1, a), family(&usable_toward(&ob), to.is_ipv6())));
    a_to_b || b_to_a
}

/// Before: the direct path was a dial by name to a private address only, so two machines on
/// different networks never got one.
fn direct_before(_: Site, _: Site) -> bool {
    false
}

fn sites() -> Vec<Site> {
    vec![
        Site { name: "home, full cone", v4: V4::EimEif, portmap: false, v6: false },
        Site { name: "home, address-filtering", v4: V4::EimAdf, portmap: false, v6: false },
        Site { name: "symmetric / CGNAT", v4: V4::Symmetric, portmap: false, v6: false },
        Site { name: "home, PCP or NAT-PMP", v4: V4::EimAdf, portmap: true, v6: false },
        Site { name: "home, dual stack", v4: V4::EimAdf, portmap: false, v6: true },
        Site { name: "mobile, CGNAT + IPv6", v4: V4::Symmetric, portmap: false, v6: true },
    ]
}

#[test]
fn the_nat_matrix_before_and_after_punching() {
    let sites = sites();
    let (mut before, mut after, mut listen_only, mut pairs) = (0, 0, 0, 0);
    let mut rows = Vec::new();
    for a in &sites {
        for b in &sites {
            pairs += 1;
            before += usize::from(direct_before(*a, *b));
            let punched = direct(*a, *b, true);
            after += usize::from(punched);
            listen_only += usize::from(direct(*a, *b, false));
            rows.push(format!(
                "{:>26} -> {:<26} {}",
                a.name,
                b.name,
                if punched { "direct" } else { "relay" }
            ));
        }
    }
    eprintln!("{}", rows.join("\n"));
    eprintln!(
        "direct: before {before}/{pairs}, listen-only accept {listen_only}/{pairs}, \
         punched {after}/{pairs}"
    );
    assert_eq!(before, 0);
    // Either side's router mapping (11 of 36 ordered pairs), or IPv6 on both (4 more).
    assert_eq!(after, 15, "{}", rows.join("\n"));
    // A side that only listens loses IPv6 behind a stateful firewall: the mapping alone.
    assert_eq!(listen_only, 6, "only pairs whose accepting side maps its port");
    // A symmetric NAT on both sides with no mapping and no IPv6 rides the relay.
    let symmetric = sites[2];
    assert!(!direct(symmetric, symmetric, true));
    // Address-dependent filtering on both sides, no mapping, IPv4 only: the relay (no
    // reflexive candidate yet).
    assert!(!direct(sites[1], sites[1], true));
    // Dual stack on both sides: direct over IPv6 only because both open.
    assert!(direct(sites[4], sites[5], true));
    assert!(!direct(sites[4], sites[5], false));
}

#[test]
fn a_far_candidate_that_is_this_machines_own_address_is_never_opened_toward() {
    // gcp-agent-lane-12, 2026-11-25 22:37:57Z: a far machine offered its docker0 172.17.0.1;
    // lane-12 has the same address, connected to its own listener on 47791 in under a
    // millisecond, and the dial then failed its handshake (`daemon key mismatch: ... got` its
    // own key) and held the machine on the relay.
    let far: Vec<SocketAddr> = ["172.17.0.1:47791", "10.138.0.105:47791", "[2001:db8::5]:47791"]
        .iter()
        .map(|a| a.parse().unwrap())
        .collect();
    let own = |ip: IpAddr| ip == "172.17.0.1".parse::<IpAddr>().unwrap();
    let toward = usable_toward_from(&far, own);
    assert_eq!(toward, far[1..].to_vec());
    // Loopback stays (two carriers on one machine in tests).
    let local: SocketAddr = "127.0.0.1:47791".parse().unwrap();
    assert_eq!(usable_toward_from(&[local], |_| true), vec![local]);
}

#[test]
fn own_address_is_any_address_a_socket_binds_to() {
    assert!(own_address("127.0.0.1".parse().unwrap()));
    // TEST-NET-1 is never assigned to a host.
    assert!(!own_address("192.0.2.77".parse().unwrap()));
    if let Some((_, ip)) =
        cmux_netwatch::usable().unwrap_or_default().into_iter().find(|(_, ip)| ip.is_ipv4())
    {
        assert!(own_address(ip), "{ip} is on an interface here");
    }
}

#[test]
fn container_and_vm_bridges_are_never_offered() {
    for name in ["docker0", "br-3f2a9c1b", "veth12ab", "virbr0", "lxdbr0", "podman0", "cni0"] {
        assert!(host_bridge(name), "{name}");
    }
    for name in ["eth0", "ens3", "en0", "wlan0", "wlp2s0", "tailscale0", "bridge0"] {
        assert!(!host_bridge(name), "{name}");
    }
}

#[test]
fn a_miss_in_a_row_doubles_the_hold_up_to_the_cap() {
    assert_eq!(hold_for(1, 0.5), PUNCH_HOLD);
    assert_eq!(hold_for(2, 0.5), PUNCH_HOLD * 2);
    assert_eq!(hold_for(3, 0.5), PUNCH_HOLD * 4);
    assert_eq!(hold_for(40, 0.5), PUNCH_HOLD_MAX);
    assert_eq!(hold_for(40, 1.0), PUNCH_HOLD_MAX, "jitter never takes it past the cap");
    assert_eq!(hold_for(1, 0.0), PUNCH_HOLD.mul_f64(0.75));
}

/// Punches started toward one machine whose every punch fails, asked for once a second for
/// `hours`, with the hold this file applies.
fn punches_toward_a_failing_peer(hours: u64) -> u32 {
    let punches = Punches::default();
    let start = Instant::now();
    let mut started = 0;
    for second in 0..hours * 3600 {
        let now = start + Duration::from_secs(second);
        if punches.held_off_at("far", now) || !punches.may_start("far", CircuitLane::Cheap, now) {
            continue;
        }
        started += 1;
        punches.miss_at("far", now, 0.5);
    }
    started
}

/// cosmic-gray, 2026-11-27: 18.5k punch attempts across about 200 peers. Before: a flat
/// 120 s hold, 30 punches an hour per failing peer (6,000 an hour at 200 peers). After: 6 in
/// the first hour, then one an hour.
#[test]
fn a_peer_whose_every_punch_fails_is_punched_a_few_times_an_hour_not_every_two_minutes() {
    let first_hour = punches_toward_a_failing_peer(1);
    assert!(first_hour <= 6, "{first_hour} punches in the first hour");
    let day = punches_toward_a_failing_peer(24);
    assert!(day <= 6 + 23, "{day} punches in a day");
}

#[test]
fn a_punch_asked_for_again_soon_after_one_connected_is_churn_and_holds_off() {
    let punches = Punches::default();
    let t0 = Instant::now();
    punches.connected_at("far", CircuitLane::Cheap, t0);
    // Its link dropped a minute later and a dial asks again: churn, not a new punch.
    let t1 = t0 + Duration::from_secs(60);
    assert!(!punches.may_start("far", CircuitLane::Cheap, t1));
    assert!(punches.held_off_at("far", t1));
    assert_eq!(punches.hold("far").map(|h| h.misses), Some(1));
    // Each churned link in a row holds longer.
    let t2 = punches.hold("far").unwrap().until + Duration::from_secs(1);
    assert!(punches.may_start("far", CircuitLane::Cheap, t2));
    punches.connected_at("far", CircuitLane::Cheap, t2);
    let t3 = t2 + Duration::from_secs(30);
    assert!(!punches.may_start("far", CircuitLane::Cheap, t3));
    assert_eq!(punches.hold("far").map(|h| h.misses), Some(2));
    assert!(punches.hold("far").unwrap().until >= t3 + PUNCH_HOLD * 2 - Duration::from_secs(60));
    // A punched link that lasted `PUNCH_STABLE` forgets the misses.
    let t4 = punches.hold("far").unwrap().until + Duration::from_secs(1);
    assert!(punches.may_start("far", CircuitLane::Cheap, t4));
    punches.connected_at("far", CircuitLane::Cheap, t4);
    let t5 = t4 + PUNCH_STABLE + Duration::from_secs(1);
    assert!(punches.may_start("far", CircuitLane::Cheap, t5));
    assert!(punches.hold("far").is_none());
}

#[test]
fn at_most_a_few_punches_run_at_once_across_every_peer() {
    let punches = Punches::default();
    for n in 0..MAX_PUNCHES_AT_ONCE {
        assert!(punches.claim(&format!("peer-{n}"), CircuitLane::Cheap));
    }
    assert!(
        !punches.claim("one-more", CircuitLane::Cheap),
        "past the cap the dial rides the relay"
    );
    assert!(!punches.claim("peer-0", CircuitLane::Cheap), "one at a time per machine and lane");
    punches.release("peer-0", CircuitLane::Cheap);
    assert!(punches.claim("one-more", CircuitLane::Cheap));
    assert_eq!(punches.stats.capped.load(std::sync::atomic::Ordering::Relaxed), 1);
}

#[test]
fn at_most_a_few_offers_are_answered_at_once() {
    let punches = Punches::default();
    let slots: Vec<_> = (0..MAX_ANSWERS_AT_ONCE).map(|_| punches.answer_slot()).collect();
    assert!(slots.iter().all(Option::is_some));
    assert!(punches.answer_slot().is_none());
    drop(slots);
    assert!(punches.answer_slot().is_some(), "a slot frees when its answer ends");
}

#[test]
fn the_public_address_rides_beside_the_mapping_before_ipv6_and_the_lan() {
    let reflexive: SocketAddr = "34.118.2.9:40000".parse().unwrap();
    let addresses: Vec<IpAddr> =
        ["10.128.0.7", "2001:db8::5"].iter().map(|ip| ip.parse().unwrap()).collect();
    let candidates =
        local_candidates(40000, addresses, None::<SocketAddr>.into_iter().chain(Some(reflexive)));
    let want: Vec<SocketAddr> = ["34.118.2.9:40000", "[2001:db8::5]:40000", "10.128.0.7:40000"]
        .iter()
        .map(|a| a.parse().unwrap())
        .collect();
    assert_eq!(candidates, want, "a cloud VM offers its public address, not only 10.x");
    // A public IP already on the interface (hetzner-1) is offered once.
    let on_interface: Vec<IpAddr> = vec!["34.118.2.9".parse().unwrap()];
    assert_eq!(local_candidates(40000, on_interface, Some(reflexive)), vec![reflexive]);
}

#[test]
fn a_public_address_is_routable_ipv4_only() {
    for ip in ["34.118.2.9", "203.0.114.1"] {
        assert!(reflexive::reflexive_ok(ip.parse().unwrap()), "{ip}");
    }
    for ip in [
        "10.0.0.1",
        "192.168.1.2",
        "172.16.0.9",
        "100.64.0.1",
        "127.0.0.1",
        "203.0.113.9",
        "2001:db8::1",
    ] {
        assert!(!reflexive::reflexive_ok(ip.parse().unwrap()), "{ip}");
    }
}

/// A STUN-over-TCP server on loopback that answers each binding request with `seen`, or with the
/// connection's own peer address when `seen` is None.
async fn tcp_stun_server(seen: Option<SocketAddr>) -> SocketAddr {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut tcp, from)) = listener.accept().await {
            tokio::spawn(async move {
                let mut request = [0u8; 20];
                if tcp.read_exact(&mut request).await.is_err() {
                    return;
                }
                let mut id = [0u8; 12];
                id.copy_from_slice(&request[8..20]);
                let answer = cmux_transport::stun::binding_success(id, seen.unwrap_or(from));
                let _ = tcp.write_all(&answer).await;
            });
        }
    });
    at
}

#[tokio::test]
async fn the_tcp_answer_names_the_punch_ports_own_mapping() {
    let server = tcp_stun_server(None).await;
    let listener = punch_listener(0).unwrap();
    let port = listener.local_addr().unwrap().port();
    let seen = reflexive::ask_tcp(port, &server.to_string()).await.expect("an answer");
    assert_eq!(seen.port(), port, "asked from the punch port, beside its listener");
}

#[tokio::test]
async fn learn_takes_the_tcp_mapping_and_skips_a_server_that_does_not_answer() {
    let mapped: SocketAddr = "34.118.2.9:61000".parse().unwrap();
    let server = tcp_stun_server(Some(mapped)).await;
    let dead = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_at = dead.local_addr().unwrap();
    drop(dead);
    let listener = punch_listener(0).unwrap();
    let port = listener.local_addr().unwrap().port();
    let found = reflexive::learn(port, &[dead_at.to_string(), server.to_string()], &[]).await;
    assert_eq!(found, Some((mapped, reflexive::Learned::Tcp)));
    // A server that says a private address is not believed.
    let private = tcp_stun_server(Some("10.0.0.4:61000".parse().unwrap())).await;
    assert_eq!(reflexive::learn(port, &[private.to_string()], &[]).await, None);
}

#[tokio::test]
async fn a_udp_answer_gives_the_public_ip_on_the_punch_port() {
    let server = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let at = server.local_addr().unwrap();
    tokio::spawn(async move {
        let mut buf = [0u8; 548];
        while let Ok((n, from)) = server.recv_from(&mut buf).await {
            if n < 20 {
                continue;
            }
            let mut id = [0u8; 12];
            id.copy_from_slice(&buf[8..20]);
            let answer =
                cmux_transport::stun::binding_success(id, "34.118.2.9:5555".parse().unwrap());
            let _ = server.send_to(&answer, from).await;
        }
    });
    let found = reflexive::learn(40000, &[], &[at.to_string()]).await;
    assert_eq!(found, Some(("34.118.2.9:40000".parse().unwrap(), reflexive::Learned::UdpIp)));
}

/// One side of a punch pair across real networks (the netns testbed, two hosts): run by hand,
/// one process per side, with `PUNCH_PAIR="ROLE BASE RUNS T0 PEERS MODE"` (ROLE dial or
/// answer, PEERS comma-separated IPs tried on BASE+run, T0 the unix second both start, MODE
/// claim or legacy). Prints one JSON line per run: whether a Noise-initiator end and a
/// responder end met on one connection. `legacy` is the pre-claim rule (every accepted
/// connection is the responder's), so one harness reads before and after.
#[tokio::test]
#[ignore = "a measurement run by hand across two network namespaces or hosts"]
async fn punch_pair_side() {
    use tokio::io::AsyncReadExt;
    let spec = std::env::var("PUNCH_PAIR").expect("PUNCH_PAIR");
    let f: Vec<&str> = spec.split_whitespace().collect();
    let [role, base, runs, t0, peers, mode] = f.as_slice() else { panic!("PUNCH_PAIR fields") };
    let (dial, claim) = (*role == "dial", *mode == "claim");
    let (base, runs, t0): (u16, u16, f64) =
        (base.parse().unwrap(), runs.parse().unwrap(), t0.parse().unwrap());
    for run in 0..runs {
        let port = base + run;
        let toward: Vec<SocketAddr> =
            peers.split(',').map(|ip| SocketAddr::new(ip.parse().unwrap(), port)).collect();
        let nonce = claim.then_some(0x1000 + u64::from(run));
        // 10 s apart: a side takes up to ~7.3 s per punch (window, late handover, read), so 6 s let
        // the two sides drift out of step from run to run.
        let start = t0 + f64::from(run) * 10.0;
        let listener = punch_listener(port).unwrap();
        let punches = Arc::new(Punches::default());
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        let _guard = nonce
            .map(|n| punches.claim_nonce(n, if dial { Claim::Dial(tx) } else { Claim::Answer }));
        // The listener: claimed, a dial's connection goes to its punch and an answer's is the
        // responder's; legacy, every accepted connection is the responder's. As the carrier's
        // listener hands each to Incoming, it keeps accepting: every responder end goes to `ends`.
        let (ends_tx, mut ends) =
            tokio::sync::mpsc::unbounded_channel::<(TcpStream, &'static str)>();
        {
            let (punches, ends_tx) = (punches.clone(), ends_tx.clone());
            // Open from now until the punch is over: the side may wait up to a run's spacing for
            // its start, and a listener bounded from now (5 s, as before) was gone by then.
            let epoch = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_secs_f64();
            let until = tokio::time::Instant::now()
                + Duration::from_secs_f64((start - epoch).max(0.0))
                + PUNCH_WINDOW
                + Duration::from_secs(4);
            tokio::spawn(async move {
                while let Ok(Ok((mut tcp, _))) =
                    tokio::time::timeout_at(until, listener.accept()).await
                {
                    let Some(n) = nonce else {
                        let _ = ends_tx.send((tcp, "accepted"));
                        continue;
                    };
                    if preamble_accepted(&tcp).await != Some(n) {
                        continue;
                    }
                    let Some(claimed) = punches.claimed(n) else { continue };
                    if tcp.write_all(&claim_preamble(n)).await.is_err() {
                        continue;
                    }
                    match claimed {
                        Claimed::Dial(tx) => {
                            let _ = tx.send((tcp, toward_any()));
                        }
                        Claimed::Answer => {
                            let _ = ends_tx.send((tcp, "accepted"));
                        }
                    }
                }
            });
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs_f64();
        tokio::time::sleep(Duration::from_secs_f64((start - now).max(0.0))).await;
        let opened = open_toward(port, &toward, PUNCH_WINDOW, nonce);
        // Dial: the initiator's end is its own connect or, claimed, the far side's handed over,
        // as `punch` picks it. Answer: as serve_offer and the listener do, every end it gets
        // (its own connect and each accepted one) is a responder; the punch met when the
        // initiator's end is one of them.
        let (met, how) = if dial {
            drop(ends_tx);
            let (end, how) = tokio::select! {
                o = opened => (o.map(|(t, _)| t), "connect"),
                h = &mut rx, if claim => (h.ok().map(|(t, _)| t), "handed"),
            };
            let (end, how) = match end {
                None if claim && how == "connect" => {
                    let late = tokio::time::timeout(Duration::from_secs(1), &mut rx).await;
                    (late.ok().and_then(|h| h.ok()).map(|(t, _)| t), "handed")
                }
                end => (end, how),
            };
            let met = match end {
                Some(mut t) => {
                    let _ = t.write_all(b"init").await;
                    let mut b = [0u8; 4];
                    matches!(
                        tokio::time::timeout(Duration::from_secs(3), t.read_exact(&mut b)).await,
                        Ok(Ok(_))
                    ) && &b == b"resp"
                }
                None => false,
            };
            (met, how)
        } else {
            drop(opened);
            let toward = toward.clone();
            tokio::spawn(async move {
                if let Some((t, _)) = open_toward(port, &toward, PUNCH_WINDOW, nonce).await {
                    let _ = ends_tx.send((t, "connect"));
                }
            });
            let mut responders = tokio::task::JoinSet::new();
            let until = tokio::time::Instant::now() + PUNCH_WINDOW + Duration::from_secs(4);
            let respond = |mut t: TcpStream, how: &'static str| async move {
                let mut b = [0u8; 4];
                let ok =
                    matches!(tokio::time::timeout_at(until, t.read_exact(&mut b)).await, Ok(Ok(_)))
                        && &b == b"init";
                if ok {
                    let _ = t.write_all(b"resp").await;
                }
                ok.then_some(how)
            };
            let mut met = None;
            loop {
                tokio::select! {
                    e = ends.recv() => match e {
                        Some((t, how)) => { responders.spawn(respond(t, how)); }
                        None => break,
                    },
                    Some(Ok(Some(how))) = responders.join_next() => { met = Some(how); break; }
                    _ = tokio::time::sleep_until(until) => break,
                }
            }
            while met.is_none() {
                match responders.join_next().await {
                    Some(Ok(Some(how))) => met = Some(how),
                    Some(_) => {}
                    None => break,
                }
            }
            (met.is_some(), met.unwrap_or("none"))
        };
        println!(
            "{{\"role\":\"{role}\",\"mode\":\"{mode}\",\"run\":{run},\"how\":\"{how}\",\"met\":{met}}}"
        );
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
}

fn toward_any() -> SocketAddr {
    SocketAddr::from(([0, 0, 0, 0], 0))
}

#[test]
fn pop_stun_is_off_unless_named_on() {
    for off in [None, Some(""), Some("0"), Some("off"), Some("nope")] {
        assert!(!reflexive::pop_stun_enabled_by(off), "{off:?}");
    }
    for on in ["1", "true", " on ", "yes"] {
        assert!(reflexive::pop_stun_enabled_by(Some(on)), "{on}");
    }
}

#[test]
fn pop_stun_keeps_valid_host_ports_without_repeats_up_to_the_cap() {
    let named: Vec<String> = [
        "pop-fsn.relay.cmux.dev:443",
        "stun:POP-ASH.relay.cmux.dev:443",
        "pop-fsn.relay.cmux.dev:443",
        "no-port",
        "bad host:3478",
        "-dash.example:3478",
        "zero.example:0",
        "big.example:70000",
        "203.0.113.7:3478",
        "a.example:1",
        "b.example:2",
    ]
    .iter()
    .map(|s| (*s).to_owned())
    .collect();
    assert_eq!(
        reflexive::valid_pop_stun(&named),
        vec![
            "pop-fsn.relay.cmux.dev:443",
            "pop-ash.relay.cmux.dev:443",
            "203.0.113.7:3478",
            "a.example:1",
        ]
    );
}

#[test]
fn pops_go_first_only_when_on_and_the_public_servers_stay_after() {
    let udp: Vec<String> = reflexive::UDP_SERVERS.iter().map(|s| (*s).to_owned()).collect();
    let pops = vec!["pop-fsn.relay.cmux.dev:443".to_owned(), "stun.cloudflare.com:3478".to_owned()];
    assert_eq!(reflexive::pop_first(false, &pops, &udp), udp);
    assert_eq!(reflexive::pop_first(true, &[], &udp), udp);
    assert_eq!(
        reflexive::pop_first(true, &pops, &udp),
        vec![
            "pop-fsn.relay.cmux.dev:443",
            "stun.cloudflare.com:3478",
            "stun.l.google.com:19302",
            "stun1.l.google.com:19302",
        ]
    );
}

#[test]
fn an_answer_names_its_pop_stun_servers_and_an_old_one_names_none() {
    let base = serde_json::json!({"relay": "wss://r.example", "slot": "s", "ticket": "t", "expires_at": 1});
    let old: crate::hub_carrier::CarrierAnswer = serde_json::from_value(base.clone()).unwrap();
    assert!(old.stun.is_empty());
    let mut named = base;
    named["stun"] = serde_json::json!(["pop-fsn.relay.cmux.dev:443"]);
    let new: crate::hub_carrier::CarrierAnswer = serde_json::from_value(named).unwrap();
    assert_eq!(new.stun, vec!["pop-fsn.relay.cmux.dev:443"]);
}
