use super::*;

/// B7: a TURN server is a braid carrier. The dial's ranking and an open through the trait
/// reach the same allocation a dial makes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_turn_server_opens_as_a_braid_carrier() {
    let turn = crate::testing::TestTurn::start().await;
    let options =
        DialOptions { ice_servers: vec![turn.udp_only()], include_loopback: true, ..DialOptions::default() };
    let (udp, stream) = turn_servers(&options.ice_servers);
    let endpoint = udp.expect("the test server's UDP leg").endpoint();
    assert_eq!(stream, None);
    assert_eq!(endpoint.kind, CarrierKind::TurnUdp);
    assert!(TurnRung::new(CarrierKind::WssRelay, &options).is_none());
    let rung = TurnRung::new(CarrierKind::TurnUdp, &options).expect("a TURN kind");
    assert!(!rung.reliable());
    let carrier = rung.open(&endpoint).await.expect("an allocation through the trait");
    assert_eq!(carrier.transport, TurnTransport::Udp);
    let tls = Endpoint { kind: CarrierKind::TurnTls, ..endpoint.clone() };
    assert!(rung.open(&tls).await.is_err(), "a rung opens only its own kind");
}

/// lossy-3 lost 2 dials in 20 (lan_roundtrip, before): the server's
/// answer to the Allocate was lost, the client's retransmit met the
/// allocation that answer made, the server said 437, and the dial had
/// no relay. A fresh socket's allocation must come up instead.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_lost_allocate_answer_still_allocates() {
    let turn = crate::testing::TestTurn::start().await;
    turn.drop_allocate_successes(1);
    let options =
        DialOptions { ice_servers: vec![turn.udp_only()], include_loopback: true, ..DialOptions::default() };
    let started = tokio::time::Instant::now();
    let carrier = TurnCarrier::allocate(&options).await.expect("a TURN allocation despite the lost answer");
    assert_eq!(carrier.transport, TurnTransport::Udp);
    assert!(started.elapsed() < UDP_WAIT, "took {:?}", started.elapsed());
}

/// With UDP blocked and no stream server listed, the allocation gives
/// up at NO_STREAM_UDP_WAIT, not after the turn crate's 7 sends (7.8 s).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_blocked_udp_allocation_with_no_stream_server_gives_up_at_its_bound() {
    let turn = crate::testing::TestTurn::start().await;
    turn.set_udp_blocked(true);
    let options =
        DialOptions { ice_servers: vec![turn.udp_only()], include_loopback: true, ..DialOptions::default() };
    let started = tokio::time::Instant::now();
    assert!(TurnCarrier::allocate(&options).await.is_none());
    let elapsed = started.elapsed();
    assert!(elapsed >= NO_STREAM_UDP_WAIT - Duration::from_millis(50), "took {elapsed:?}");
    assert!(elapsed < NO_STREAM_UDP_WAIT + Duration::from_millis(500), "took {elapsed:?}");
}

/// cmux#53760's pair matrix, ios-mac relay failover (3/3 failed, idle and
/// under duress): with relay A gone and relay B listed, every redial of
/// the relay-only phone allocated on A again and failed with "no TURN
/// allocation, and plain UDP is off" until the 90 s bound. An allocation
/// must hand a dead first UDP server over to the next one, and the next
/// allocation must start on the one that answered.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_dead_first_udp_server_hands_over_to_the_next() {
    let first = crate::testing::TestTurn::start().await;
    let second = crate::testing::TestTurn::start().await;
    let options = DialOptions {
        ice_servers: vec![first.udp_only(), second.udp_only()],
        include_loopback: true,
        ..DialOptions::default()
    };
    drop(first);
    let carrier = TurnCarrier::allocate(&options).await.expect("an allocation on the second server");
    assert!(second.is_relayed(&carrier.relayed), "allocated on {}", carrier.relayed);
    drop(carrier);
    // The next dial, redial or TURN retry does not wait out the dead one first.
    let started = tokio::time::Instant::now();
    let carrier = TurnCarrier::allocate(&options).await.expect("a second allocation");
    assert!(second.is_relayed(&carrier.relayed), "allocated on {}", carrier.relayed);
    assert!(started.elapsed() < UDP_WAIT, "waited on the dead server: {:?}", started.elapsed());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_slow_working_turn_stream_can_win_after_a_backup_fails() {
    let turn = crate::testing::TestTurn::start().await;
    // This relay answers within STREAM_WAIT, after the backup gets its turn.
    turn.delay_streams(STREAM_WAIT / 2 + Duration::from_millis(400));
    let backup = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let backup_addr = backup.local_addr().unwrap();
    let mut ice = turn.ice.clone();
    ice.urls.retain(|url| url.starts_with("turns:"));
    ice.urls.push(format!("turns:{backup_addr}?transport=tcp"));
    let options = DialOptions {
        ice_servers: vec![ice],
        turn_tls_roots: Some(Arc::clone(&turn.roots)),
        ..DialOptions::default()
    };
    let reject = async {
        let (socket, _) = backup.accept().await.unwrap();
        drop(socket);
    };
    let (carrier, ()) = tokio::time::timeout(STREAM_WAIT + Duration::from_secs(1), async {
        tokio::join!(TurnCarrier::allocate(&options), reject)
    })
    .await
    .expect("the backup was attempted");
    assert!(turn.is_relayed(&carrier.expect("the preferred allocation was kept").relayed));
}

/// A UDP allocation never learned its server was gone (only a stream
/// does), so a relay-only session sat on it until the link's 45 s
/// keepalive timeout and a redial (cmux#53760's relay failover: 62 s
/// resume). The quiet path's server check must declare it dead within
/// its bound, and must not when the server answers.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_silent_udp_turn_server_is_declared_dead_within_its_bound() {
    let live = crate::testing::TestTurn::start().await;
    let gone = crate::testing::TestTurn::start().await;
    let carrier_on = |turn: &crate::testing::TestTurn| DialOptions {
        ice_servers: vec![turn.udp_only()],
        include_loopback: true,
        ..DialOptions::default()
    };
    let kept = TurnCarrier::allocate(&carrier_on(&live)).await.expect("an allocation");
    let lost = TurnCarrier::allocate(&carrier_on(&gone)).await.expect("an allocation");
    // The server goes silent now, not when a spawned close gets to run:
    // `drop` only spawns `Server::close`, so under load the dropped
    // server still answered the first Binding request and the check
    // (rightly) kept the allocation, a false red with 9 s of slack
    // (cmux job 141410318885).
    gone.set_udp_blocked(true);
    // The bound is the product's: dead no earlier than `bound` after the
    // check starts. The wait for it is wall clock on a runtime that
    // shares a pool host with a parallel test binary, so it gets seconds
    // of scheduling slack (the old 2x bound was a flaky false red,
    // cmux job 140297613671); a regression to the 45 s keepalive still
    // fails it. The bound itself is wide enough for the live server's
    // one-datagram answer to land under that load.
    let bound = Duration::from_millis(1000);
    let started = tokio::time::Instant::now();
    kept.check_server(bound);
    lost.check_server(bound);
    let mut dead = lost.dead();
    tokio::time::timeout(bound + Duration::from_secs(8), dead.wait_for(|dead| *dead))
        .await
        .expect("the silent server's allocation is declared dead")
        .expect("watch open");
    let at = started.elapsed();
    assert!(at >= bound - Duration::from_millis(20), "declared dead early: {at:?}");
    assert!(lost.is_dead());
    assert!(!kept.is_dead(), "a server that answers keeps its allocation");
    tokio::time::sleep(bound).await;
    assert!(!kept.is_dead(), "a server that answers keeps its allocation");
    drop(gone);
}

fn ice(urls: &[&str]) -> Vec<IceServer> {
    vec![IceServer {
        urls: urls.iter().map(|url| (*url).to_owned()).collect(),
        username: Some("u".into()),
        credential: Some("c".into()),
    }]
}

/// Cloudflare's `generate-ice-servers` list: UDP 3478 first, then TLS
/// on 443 over TLS on 5349 and plain TCP.
#[test]
fn picks_udp_then_tls_on_443() {
    let servers = ice(&[
        "stun:stun.cloudflare.com:3478",
        "turn:turn.cloudflare.com:3478?transport=udp",
        "turn:turn.cloudflare.com:3478?transport=tcp",
        "turn:turn.cloudflare.com:80?transport=tcp",
        "turns:turn.cloudflare.com:5349?transport=tcp",
        "turns:turn.cloudflare.com:443?transport=tcp",
    ]);
    let (udp, stream) = turn_servers(&servers);
    let udp = udp.unwrap();
    assert_eq!((udp.address.as_str(), udp.transport), ("turn.cloudflare.com:3478", TurnTransport::Udp));
    let stream = stream.unwrap();
    assert_eq!((stream.address.as_str(), stream.transport), ("turn.cloudflare.com:443", TurnTransport::Tls));
    assert_eq!(stream.host, "turn.cloudflare.com");
    assert_eq!((stream.username.as_str(), stream.credential.as_str()), ("u", "c"));
    // Only plain TCP: that is the stream.
    let (_, tcp) = turn_servers(&ice(&["turn:t.example:80?transport=tcp"]));
    assert_eq!(tcp.unwrap().transport, TurnTransport::Tcp);
    // Defaults and IPv6.
    let (udp, stream) = turn_servers(&ice(&["turn:[2001:db8::1]", "turns:t.example"]));
    assert_eq!(udp.unwrap().address, "[2001:db8::1]:3478");
    assert_eq!(stream.unwrap().address, "t.example:5349");
    // No credentials, no TURN.
    let bare = vec![IceServer { urls: vec!["turn:t.example".into()], username: None, credential: None }];
    assert_eq!(turn_servers(&bare), (None, None));
}

/// TURN over TLS alone (UDP blocked, and only the `turns:` listener, so a
/// refused TLS leg does not fall through to plain TCP), leaving this
/// device as `egress` says.
fn tls_only(turn: &crate::testing::TestTurn, egress: crate::egress::Egress) -> DialOptions {
    let urls = turn.ice.urls.iter().filter(|url| url.starts_with("turns:")).cloned().collect();
    DialOptions {
        ice_servers: vec![IceServer { urls, ..turn.ice.clone() }],
        block_udp: true,
        include_loopback: true,
        egress,
        ..DialOptions::default()
    }
}

/// A company network that inspects TLS re-signs the TURN server's
/// certificate with its own root, which an MDM profile installed and the
/// OS trusts. TURN over TLS takes it (the OS trust store), and still
/// refuses it where the OS does not trust that root.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn turn_over_tls_trusts_a_company_root_the_os_trusts() {
    use crate::egress::{Egress, TlsTrust};
    let ca = crate::testing::TestCa::new();
    let turn = crate::testing::TestTurn::start_signed_by(&ca).await;
    let trusted = Egress { trust: TlsTrust::SystemWith(ca.roots()), ..Egress::default() };
    let carrier = TurnCarrier::allocate(&tls_only(&turn, trusted))
        .await
        .expect("TURN over TLS through the company's TLS inspection, its root trusted by the OS");
    assert_eq!(carrier.transport, TurnTransport::Tls);
    drop(carrier);
    // The OS does not trust that root: refused.
    assert!(TurnCarrier::allocate(&tls_only(&turn, Egress::default())).await.is_none());
    // The web PKI bundled in the app alone refuses it even where the OS
    // trusts it: what the link did before.
    let bundled = Egress { trust: TlsTrust::Bundled, ..Egress::default() };
    assert!(TurnCarrier::allocate(&tls_only(&turn, bundled)).await.is_none());
    // The refused handshakes never finished on the server's side.
    assert_eq!(turn.stream_connections(), 1);
}

/// A network whose only way out is its proxy: TURN over TLS goes through
/// it, an HTTP proxy with `CONNECT` (with and without Basic sign-in) or a
/// SOCKS5 one, and never around it ("Proxy only").
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn turn_over_tls_goes_through_the_proxy() {
    use crate::egress::{Egress, Hop, ProxyConfig, ProxyServer};
    use crate::testing::{ProxyAuth, TestProxy, TestSocks5, TestTurn};
    let turn = TestTurn::start().await;
    for auth in [ProxyAuth::None, ProxyAuth::Basic("ann".into(), "s3cret".into())] {
        let proxy = TestProxy::start(auth.clone()).await;
        let egress = Egress { proxy: proxy.config(), require_proxy: true, ..Egress::default() };
        let options =
            DialOptions { turn_tls_roots: Some(Arc::clone(&turn.roots)), ..tls_only(&turn, egress) };
        let carrier = TurnCarrier::allocate(&options)
            .await
            .unwrap_or_else(|| panic!("no TURN over TLS through the proxy ({auth:?})"));
        assert_eq!(carrier.transport, TurnTransport::Tls);
        assert_eq!(proxy.tunnels(), vec![turn.tls_address()], "{auth:?}");
        assert_eq!(proxy.refused(), 0, "{auth:?}");
    }
    let socks = TestSocks5::start(Some(("ann", "s3cret"))).await;
    let server = ProxyServer::new("127.0.0.1", socks.port).with_credentials("ann", "s3cret");
    let egress = Egress {
        proxy: ProxyConfig::Fixed(vec![Hop::Socks5(server)]),
        require_proxy: true,
        ..Egress::default()
    };
    let options = DialOptions { turn_tls_roots: Some(Arc::clone(&turn.roots)), ..tls_only(&turn, egress) };
    let carrier = TurnCarrier::allocate(&options).await.expect("TURN over TLS through the SOCKS proxy");
    assert_eq!(carrier.transport, TurnTransport::Tls);
    assert_eq!(socks.tunnels(), vec![turn.tls_address()]);
}

#[test]
fn udp_blocked_and_relay_only_need_their_server() {
    let udp_only = DialOptions { ice_servers: ice(&["turn:t.example:3478"]), ..DialOptions::default() };
    assert!(missing_turn(&udp_only).is_none());
    assert!(missing_turn(&DialOptions { block_udp: true, ..udp_only.clone() }).is_some());
    assert!(missing_turn(&DialOptions { relay_only: true, ..udp_only }).is_none());
    let stun_only = DialOptions { ice_servers: ice(&["stun:s.example:3478"]), ..DialOptions::default() };
    assert!(missing_turn(&DialOptions { relay_only: true, ..stun_only }).is_some());
    let tls = DialOptions {
        ice_servers: ice(&["turns:t.example:443?transport=tcp"]),
        block_udp: true,
        ..DialOptions::default()
    };
    assert!(missing_turn(&tls).is_none());
}

/// STUN and padded ChannelData messages come out of a byte stream one
/// by one, however the bytes were split.
#[tokio::test]
async fn stream_framing_splits_stun_and_padded_channel_data() {
    let mut stun = vec![0x01, 0x01, 0x00, 0x08];
    stun.extend_from_slice(&[0x21, 0x12, 0xA4, 0x42]);
    stun.extend_from_slice(&[7; 12]);
    stun.extend_from_slice(&[9; 8]);
    // ChannelData 0x4000 with 5 bytes, padded with 3 zeros.
    let mut channel = vec![0x40, 0x00, 0x00, 0x05, 1, 2, 3, 4, 5, 0, 0, 0];
    let mut wire = stun.clone();
    wire.append(&mut channel);
    let (mut client, mut server) = tokio::io::duplex(8);
    let writer = tokio::spawn(async move {
        for chunk in wire.chunks(3) {
            server.write_all(chunk).await.unwrap();
        }
    });
    let mut buffer = vec![0u8; MAX_MESSAGE];
    let len = read_message(&mut client, &mut buffer).await.unwrap().unwrap();
    assert_eq!(&buffer[..len], &stun[..]);
    let len = read_message(&mut client, &mut buffer).await.unwrap().unwrap();
    assert_eq!(&buffer[..len], &[0x40, 0x00, 0x00, 0x05, 1, 2, 3, 4, 5]);
    writer.await.unwrap();
    assert_eq!(read_message(&mut client, &mut buffer).await.unwrap(), None);
    // Neither STUN nor ChannelData: the stream is unusable.
    let (mut client, mut server) = tokio::io::duplex(64);
    server.write_all(&[0xC0, 0, 0, 0]).await.unwrap();
    assert!(read_message(&mut client, &mut buffer).await.is_err());
}

/// A UDP relay in front of `target` that holds every datagram `delay`
/// each way (a phone far from its TURN server); returns its address.
async fn delaying_proxy(target: SocketAddr, delay: Duration) -> SocketAddr {
    let front = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
    let back = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
    let address = front.local_addr().unwrap();
    let client = Arc::new(std::sync::Mutex::new(None::<SocketAddr>));
    {
        let (front, back, client) = (Arc::clone(&front), Arc::clone(&back), Arc::clone(&client));
        tokio::spawn(async move {
            let mut buffer = vec![0u8; 65_536];
            while let Ok((len, from)) = front.recv_from(&mut buffer).await {
                *client.lock().unwrap() = Some(from);
                let (back, data) = (Arc::clone(&back), buffer[..len].to_vec());
                tokio::spawn(async move {
                    tokio::time::sleep(delay).await;
                    let _ = back.send_to(&data, target).await;
                });
            }
        });
    }
    tokio::spawn(async move {
        let mut buffer = vec![0u8; 65_536];
        while let Ok((len, _)) = back.recv_from(&mut buffer).await {
            let Some(to) = *client.lock().unwrap() else { continue };
            let (front, data) = (Arc::clone(&front), buffer[..len].to_vec());
            tokio::spawn(async move {
                tokio::time::sleep(delay).await;
                let _ = front.send_to(&data, to).await;
            });
        }
    });
    address
}

/// The first datagram to each of two peers, 100 ms from the TURN server
/// each way: the `turn` crate alone waits a round trip for each peer's
/// permission, one peer after the other (about 300 ms for the first
/// datagram, 500 ms for the second). With the permissions asked for at
/// once and the datagrams right behind them, both arrive in one way.
#[tokio::test]
async fn permissions_go_out_together_and_ahead_of_the_first_datagrams() {
    let turn = crate::testing::TestTurn::start().await;
    let udp_port: u16 = turn.udp_only().urls[0]
        .split(':')
        .nth(2)
        .and_then(|rest| rest.split('?').next())
        .and_then(|port| port.parse().ok())
        .expect("the TURN UDP port");
    let delay = Duration::from_millis(100);
    let proxy = delaying_proxy(SocketAddr::from(([127, 0, 0, 1], udp_port)), delay).await;
    let server = TurnServer {
        address: proxy.to_string(),
        host: "127.0.0.1".into(),
        transport: TurnTransport::Udp,
        username: "cmuxMobile".into(),
        credential: "secret".into(),
    };
    let carrier = TurnCarrier::allocate_inner(server, &DialOptions::default()).await.expect("allocation");
    let first = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let second = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let (first_addr, second_addr) = (first.local_addr().unwrap(), second.local_addr().unwrap());
    carrier.permit(&[first_addr, second_addr]);
    let started = tokio::time::Instant::now();
    // WireGuard datagrams: only those go as indications beside the crate.
    carrier.send(&wg_data(1), first_addr, SendClass::Control);
    carrier.send(&wg_data(2), second_addr, SendClass::Control);
    let mut buffer = [0u8; 64];
    let (len, _) = tokio::time::timeout(Duration::from_secs(3), first.recv_from(&mut buffer))
        .await
        .expect("first datagram")
        .unwrap();
    assert_eq!(&buffer[..len], &wg_data(1)[..]);
    let first_at = started.elapsed();
    let (len, _) = tokio::time::timeout(Duration::from_secs(3), second.recv_from(&mut buffer))
        .await
        .expect("second datagram")
        .unwrap();
    assert_eq!(&buffer[..len], &wg_data(2)[..]);
    let second_at = started.elapsed();
    let round_trip = delay * 2;
    assert!(first_at < round_trip, "the first datagram waited for its permission: {first_at:?}");
    assert!(second_at < round_trip, "the second datagram waited for its permission: {second_at:?}");
}

/// A carrier through a TURN server one way `delay` away, and a peer.
async fn delayed_carrier(delay: Duration) -> (TurnCarrier, tokio::net::UdpSocket, crate::testing::TestTurn) {
    let turn = crate::testing::TestTurn::start().await;
    let udp_port: u16 = turn.udp_only().urls[0]
        .split(':')
        .nth(2)
        .and_then(|rest| rest.split('?').next())
        .and_then(|port| port.parse().ok())
        .expect("the TURN UDP port");
    let proxy = delaying_proxy(SocketAddr::from(([127, 0, 0, 1], udp_port)), delay).await;
    let server = TurnServer {
        address: proxy.to_string(),
        host: "127.0.0.1".into(),
        transport: TurnTransport::Udp,
        username: "cmuxMobile".into(),
        credential: "secret".into(),
    };
    let carrier = TurnCarrier::allocate_inner(server, &DialOptions::default()).await.expect("allocation");
    let peer = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    (carrier, peer, turn)
}

/// A WireGuard transport data datagram with `counter`.
fn wg_data(counter: u64) -> Vec<u8> {
    let mut datagram = vec![0u8; 64];
    datagram[0] = 4;
    datagram[8..16].copy_from_slice(&counter.to_le_bytes());
    datagram
}

/// Sends `count` datagrams from `make`, one every 2 ms, and returns how
/// many times each arrived at `peer` (by its bytes) within `settle`.
async fn send_and_count(
    carrier: &TurnCarrier,
    peer: &tokio::net::UdpSocket,
    make: impl Fn(u64) -> Vec<u8>,
    range: std::ops::Range<u64>,
    settle: Duration,
) -> HashMap<Vec<u8>, u32> {
    let to = peer.local_addr().unwrap();
    for n in range {
        carrier.send(&make(n), to, SendClass::Control);
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    let mut arrived: HashMap<Vec<u8>, u32> = HashMap::new();
    let mut buffer = [0u8; 256];
    while let Ok(Ok((len, _))) = tokio::time::timeout(settle, peer.recv_from(&mut buffer)).await {
        *arrived.entry(buffer[..len].to_vec()).or_default() += 1;
    }
    arrived
}

// Several threads, as the app runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn datagrams_go_twice_only_until_the_crate_has_its_channel() {
    let delay = Duration::from_millis(50);
    let (carrier, peer, _turn) = delayed_carrier(delay).await;
    carrier.permit(&[peer.local_addr().unwrap()]);
    // The dial's first datagrams, while the crate makes its permission
    // and channel: every one arrives, and few go twice.
    let early = send_and_count(&carrier, &peer, wg_data, 0..60, delay * 6).await;
    for n in 0..60 {
        assert!(early.contains_key(&wg_data(n)), "datagram {n} never arrived");
    }
    let (twice, bytes) = carrier.duplicates();
    assert!((1..=3).contains(&twice), "{twice} datagrams went twice in the early window");
    assert!(bytes > 0);
    // After it: not one more duplicate, and each datagram arrives once.
    let later = send_and_count(&carrier, &peer, wg_data, 60..160, delay * 6).await;
    assert_eq!(carrier.duplicates().0, twice, "a datagram went twice after the channel was bound");
    for n in 60..160 {
        assert_eq!(later.get(&wg_data(n)), Some(&1), "datagram {n}");
    }
}

/// The close line names what the carrier carried, both ways: before,
/// it had only the duplicate count, 0 on a healthy carrier and on one
/// that never moved a byte alike.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_carrier_counts_what_it_carried_both_ways() {
    let (mut carrier, peer, _turn) = delayed_carrier(Duration::from_millis(5)).await;
    assert_eq!(carrier.carried(), Carried::default());
    carrier.permit(&[peer.local_addr().unwrap()]);
    let plain = |n: u64| format!("plain datagram {n}").into_bytes();
    let arrived = send_and_count(&carrier, &peer, plain, 0..20, Duration::from_millis(300)).await;
    assert_eq!(arrived.len(), 20);
    for n in 0..3 {
        peer.send_to(&plain(n), carrier.relayed).await.unwrap();
    }
    for _ in 0..3 {
        tokio::time::timeout(Duration::from_secs(3), carrier.inbound.recv()).await.unwrap().unwrap();
    }
    let carried = carrier.carried();
    assert_eq!((carried.sent, carried.failed, carried.skipped, carried.received), (20, 0, 0, 3));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn datagrams_that_are_not_wireguard_never_go_twice() {
    let delay = Duration::from_millis(50);
    let (carrier, peer, _turn) = delayed_carrier(delay).await;
    carrier.permit(&[peer.local_addr().unwrap()]);
    let plain = |n: u64| format!("plain datagram {n}").into_bytes();
    let arrived = send_and_count(&carrier, &peer, plain, 0..60, delay * 6).await;
    assert_eq!(carrier.duplicates(), (0, 0));
    for n in 0..60 {
        assert_eq!(arrived.get(&plain(n)), Some(&1), "datagram {n}");
    }
}

/// A Conn that records what it sends, and holds every send while `held`
/// is true (the turn crate's relay during a refresh).
struct Recorder {
    sent: std::sync::Mutex<Vec<(Vec<u8>, SocketAddr)>>,
    held: watch::Receiver<bool>,
}

#[async_trait::async_trait]
impl Conn for Recorder {
    async fn connect(&self, _addr: SocketAddr) -> webrtc::util::Result<()> {
        Ok(())
    }
    async fn recv(&self, _buf: &mut [u8]) -> webrtc::util::Result<usize> {
        std::future::pending().await
    }
    async fn recv_from(&self, _buf: &mut [u8]) -> webrtc::util::Result<(usize, SocketAddr)> {
        std::future::pending().await
    }
    async fn send(&self, _buf: &[u8]) -> webrtc::util::Result<usize> {
        Ok(0)
    }
    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> webrtc::util::Result<usize> {
        let _ = self.held.clone().wait_for(|held| !*held).await;
        self.sent.lock().unwrap().push((buf.to_vec(), target));
        Ok(buf.len())
    }
    fn local_addr(&self) -> webrtc::util::Result<SocketAddr> {
        Ok("127.0.0.1:1".parse().unwrap())
    }
    fn remote_addr(&self) -> Option<SocketAddr> {
        None
    }
    async fn close(&self) -> webrtc::util::Result<()> {
        Ok(())
    }
    fn as_any(&self) -> &(dyn std::any::Any + Send + Sync) {
        self
    }
}

/// Leo, 2026-11-24: "im also still noticing in intervals lag spikes when
/// just typing on phone". Long after the early window, the turn crate
/// holds every send for a round trip each time it refreshes its
/// permissions (every 120 s) or allocation. While it does, keys to an
/// address it is ready for go around it as Send indications at once;
/// the held one still goes through the crate when it is let go.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn keys_go_around_a_crate_held_by_a_refresh_as_send_indications() {
    let (hold, held) = watch::channel(false);
    let relay = Arc::new(Recorder { sent: Default::default(), held });
    let (_never, free) = watch::channel(false);
    let conn = Arc::new(Recorder { sent: Default::default(), held: free });
    let server: SocketAddr = "127.0.0.1:3478".parse().unwrap();
    let peer: SocketAddr = "127.0.0.1:5000".parse().unwrap();
    let early = EarlyPermits {
        conn: conn.clone(),
        server: Some(server),
        auth: Arc::default(),
        username: "u".into(),
        password: "p".into(),
    };
    let queue = Arc::new(ClassQueue::default());
    let (_permits, permit_requests) = mpsc::unbounded_channel();
    let duplicates = Arc::new(Duplicates::default());
    let task = tokio::spawn(sender_loop(
        relay.clone(),
        Arc::clone(&queue),
        early,
        permit_requests,
        Arc::clone(&duplicates),
    ));
    let key = |n: u64| Queued { datagram: Bytes::from(wg_data(n)), to: peer };
    let settle = || tokio::time::sleep(Duration::from_millis(50));

    // Three quick sends: the crate is ready for the peer.
    for n in 0..3 {
        queue.push(key(n), SendClass::Input);
        settle().await;
    }
    assert_eq!(relay.sent.lock().unwrap().len(), 3);
    assert!(conn.sent.lock().unwrap().is_empty(), "nothing goes around a crate that is not busy");

    hold.send_replace(true);
    let held_at = tokio::time::Instant::now();
    for n in 3..6 {
        queue.push(key(n), SendClass::Input);
    }
    settle().await;
    let around = conn.sent.lock().unwrap().clone();
    assert_eq!(around.len(), 3, "keys 3 to 5 went around the held crate");
    for ((raw, to), n) in around.iter().zip(3u64..) {
        assert_eq!(*to, server);
        let mut message = stun_message::Message::new();
        message.raw = raw.clone();
        message.decode().expect("a STUN message");
        assert_eq!(
            message.typ,
            stun_message::MessageType::new(stun_message::METHOD_SEND, stun_message::CLASS_INDICATION)
        );
        use webrtc::stun::message::Getter as _;
        let mut data = webrtc::turn::proto::data::Data::default();
        data.get_from(&message).expect("DATA");
        assert_eq!(data.0, wg_data(n));
        let mut to_peer = webrtc::turn::proto::peeraddr::PeerAddress::default();
        to_peer.get_from(&message).expect("XOR-PEER-ADDRESS");
        assert_eq!((to_peer.ip, to_peer.port), (peer.ip(), peer.port()));
    }
    assert!(held_at.elapsed() < Duration::from_millis(200));
    assert_eq!(relay.sent.lock().unwrap().len(), 3, "nothing passed the held crate");
    assert_eq!(duplicates.datagrams.load(Ordering::Relaxed), 1, "only the held key goes twice");

    hold.send_replace(false);
    settle().await;
    assert_eq!(relay.sent.lock().unwrap().len(), 4, "the held key went once let go");
    queue.push(key(6), SendClass::Input);
    settle().await;
    assert_eq!(relay.sent.lock().unwrap().len(), 5, "and the crate carries keys again");
    assert_eq!(conn.sent.lock().unwrap().len(), 3);
    task.abort();
}
