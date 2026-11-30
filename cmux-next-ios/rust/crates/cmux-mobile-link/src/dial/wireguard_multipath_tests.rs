use super::super::{Control, DialOptions, LinkPath, UnderlaySpec, WG_VERSION};
use super::*;
use cmux_wg::Underlay;
use std::sync::Arc;
use tokio::sync::watch;

/// A WireGuard data datagram of `len` bytes (Input up to 400, then Bulk).
fn data(len: usize, tag: u8) -> Vec<u8> {
    let mut datagram = vec![tag; len];
    datagram[..4].copy_from_slice(&[4, 0, 0, 0]);
    datagram
}

fn underlay(peer_endpoints: &[String], socket: UdpSocket, peer_version: u32) -> HybridUnderlay {
    underlay_with(peer_endpoints, socket, peer_version, &DialOptions::default())
}

fn underlay_with(
    peer_endpoints: &[String],
    socket: UdpSocket,
    peer_version: u32,
    options: &DialOptions,
) -> HybridUnderlay {
    let (reach_out, _reaches) = mpsc::unbounded_channel();
    let (_control, control) = mpsc::unbounded_channel();
    HybridUnderlay::new(
        UnderlaySpec {
            socket,
            peer_endpoints,
            peer_relayed: &[],
            peer_relayed_tls: &[],
            peer_version,
            turn: None,
            reach_out,
            path: watch::channel(LinkPath::NoPath).0,
            route_to: Arc::new(watch::channel(None).0),
            control,
            relay_shared: Default::default(),
        },
        options,
    )
}

/// The selector holds `peer` (a probe on it was answered).
fn drive(underlay: &mut HybridUnderlay, peer: SocketAddr, now: Instant) {
    underlay.authenticated(Origin { path: UDP_PATH, addr: Some(peer) });
    for (path, probe) in underlay.poll_probes(now).pings {
        underlay.on_pong(path, probe, now + Duration::from_millis(1));
    }
    assert_eq!(underlay.paths.current(), Some(Route { carrier: Carrier::Udp, addr: peer }));
    assert!(underlay.primary_alive());
}

/// A socket standing in for the cellular one, attached to `underlay`.
async fn attach(underlay: &mut HybridUnderlay) -> SocketAddr {
    let socket = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    socket.set_nonblocking(true).unwrap();
    let local = socket.local_addr().unwrap();
    let (reflexive, _answers) = mpsc::unbounded_channel();
    underlay.apply(Control::Secondary(Some(SecondarySocket {
        socket,
        interface: "pdp_ip0".into(),
        stun: Vec::new(),
        reflexive,
    })));
    underlay.assist.secondary.as_ref().unwrap().socket.writable().await.unwrap();
    local
}

/// Every datagram `peer` receives within `wait`, with where it came from.
async fn drain(peer: &UdpSocket, wait: Duration) -> Vec<(Vec<u8>, SocketAddr)> {
    let mut got = Vec::new();
    let mut buffer = [0u8; 2048];
    while let Ok(Ok((len, from))) = tokio::time::timeout(wait, peer.recv_from(&mut buffer)).await {
        got.push((buffer[..len].to_vec(), from));
    }
    got
}

/// Wi-Fi works: a keystroke leaves on both interfaces, a stream only on
/// Wi-Fi. Wi-Fi goes dark: everything rides cell from the first
/// unanswered probe, and a promotion moves the session onto the warm
/// socket, which a roam right after keeps.
#[tokio::test]
async fn keystrokes_ride_both_interfaces_and_the_session_moves_when_wifi_dies() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let primary = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let primary_addr = primary.local_addr().unwrap();
    let mut underlay = underlay(&[peer_addr.to_string()], primary, WG_VERSION);
    let start = Instant::now();
    drive(&mut underlay, peer_addr, start);
    underlay.socket.writable().await.unwrap();
    let cell = attach(&mut underlay).await;
    // The peer answered on cell once (a probe's answer, or a copy).
    assert!(underlay.assist_heard(Origin { path: SECONDARY_PATH, addr: Some(peer_addr) }, Instant::now()));
    assert_eq!(underlay.direct, Some(Route { carrier: Carrier::Udp, addr: peer_addr }));

    underlay.send(&data(120, 1));
    let got = drain(&peer, Duration::from_millis(200)).await;
    let mut from: Vec<SocketAddr> = got.iter().map(|(_, from)| *from).collect();
    from.sort();
    let mut both = vec![primary_addr, cell];
    both.sort();
    assert_eq!(from, both, "a keystroke goes on Wi-Fi and on cell");

    underlay.send(&data(1200, 2));
    let got = drain(&peer, Duration::from_millis(200)).await;
    assert_eq!(
        got.iter().map(|(_, from)| *from).collect::<Vec<_>>(),
        vec![primary_addr],
        "a stream stays on Wi-Fi"
    );

    // Wi-Fi dies: nothing it sends leaves.
    underlay.apply(Control::Dark(true));
    let route = Route { carrier: Carrier::Udp, addr: peer_addr };
    underlay.paths.sent(route, start);
    let mut at = start;
    while !underlay.paths.suspect() && at < start + Duration::from_secs(2) {
        at += Duration::from_millis(20);
        let _ = underlay.poll_probes(at);
    }
    assert!(underlay.paths.suspect());
    underlay.send(&data(1200, 3));
    let got = drain(&peer, Duration::from_millis(200)).await;
    assert!(
        got.iter().any(|(datagram, from)| *from == cell && datagram[4] == 3),
        "with Wi-Fi quiet, a stream rides cell: {got:?}"
    );

    // The phone's OS says cell is primary now: the warm socket carries it.
    underlay.apply(Control::Promote);
    assert_eq!(underlay.socket.local_addr().unwrap(), cell);
    assert!(underlay.assist.secondary.is_none());
    assert_eq!(underlay.direct, Some(route));
    underlay.socket.writable().await.unwrap();
    let _ = drain(&peer, Duration::from_millis(100)).await;
    underlay.send(&data(120, 4));
    let got = drain(&peer, Duration::from_millis(200)).await;
    assert!(got.iter().any(|(datagram, from)| *from == cell && datagram[4] == 4), "{got:?}");

    // The network change the OS reports after it keeps the warm socket.
    let (reflexive, _answers) = mpsc::unbounded_channel();
    let fresh = super::super::bind_udp().unwrap();
    underlay.apply(Control::Rebind {
        socket: fresh,
        stun: Vec::new(),
        reflexive,
        timeline: crate::timing::Timeline::new(),
        new_hop_port: tokio::sync::oneshot::channel().0,
    });
    assert_eq!(
        underlay.socket.local_addr().unwrap(),
        cell,
        "a roam right after a promotion keeps the warm socket"
    );
    assert_eq!(underlay.direct, Some(route));
}

/// A Wi-Fi to Wi-Fi roam (no promotion) takes the fresh socket as before
/// and keeps the second one.
#[tokio::test]
async fn a_roam_without_promotion_takes_the_new_socket_and_keeps_cell() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let mut underlay =
        underlay(&[peer_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), WG_VERSION);
    drive(&mut underlay, peer_addr, Instant::now());
    attach(&mut underlay).await;
    let fresh = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let fresh_addr = fresh.local_addr().unwrap();
    let (reflexive, _answers) = mpsc::unbounded_channel();
    underlay.apply(Control::Rebind {
        socket: fresh,
        stun: Vec::new(),
        reflexive,
        timeline: crate::timing::Timeline::new(),
        new_hop_port: tokio::sync::oneshot::channel().0,
    });
    assert_eq!(underlay.socket.local_addr().unwrap(), fresh_addr);
    assert!(underlay.assist.secondary.is_some());
}

/// The first STUN request on cell is lost: the second socket asks again
/// until it is answered, and then announces the address as metered.
#[tokio::test]
async fn a_lost_stun_request_is_asked_again_until_answered() {
    let stun = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let stun_addr = stun.local_addr().unwrap();
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let mut underlay =
        underlay(&[peer_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), WG_VERSION);
    drive(&mut underlay, peer_addr, Instant::now());
    let socket = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    socket.set_nonblocking(true).unwrap();
    let (reflexive, mut answers) = mpsc::unbounded_channel();
    underlay.apply(Control::Secondary(Some(SecondarySocket {
        socket,
        interface: "pdp_ip0".into(),
        stun: vec![stun_addr],
        reflexive,
    })));
    // The first request (sent at once, or on the first send after a
    // refused one) arrives and is dropped: lost on the carrier link.
    underlay.assist.secondary.as_ref().unwrap().socket.writable().await.unwrap();
    underlay.assist_send(&data(64, 0), SendClass::Input);
    let mut buffer = [0u8; 1500];
    tokio::time::timeout(Duration::from_secs(1), stun.recv_from(&mut buffer)).await.unwrap().unwrap();
    // Before the retry is due, a keystroke sends no request.
    underlay.assist_send(&data(64, 1), SendClass::Input);
    assert!(tokio::time::timeout(Duration::from_millis(50), stun.recv_from(&mut buffer)).await.is_err());
    tokio::time::sleep(STUN_RETRY_FIRST).await;
    underlay.assist_send(&data(64, 2), SendClass::Bulk);
    let (len, from) =
        tokio::time::timeout(Duration::from_secs(1), stun.recv_from(&mut buffer)).await.unwrap().unwrap();
    let transaction: [u8; 12] = buffer[8..20].try_into().unwrap();
    assert_eq!(&buffer[..len], cmux_transport::stun::binding_request(transaction).as_slice());
    let reflexive_addr: SocketAddr = "198.18.0.43:40000".parse().unwrap();
    stun.send_to(&cmux_transport::stun::binding_success(transaction, reflexive_addr), from).await.unwrap();
    let answered = tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            std::future::poll_fn(|cx| {
                let _ = underlay.poll_secondary(cx, &mut buffer);
                Poll::Ready(())
            })
            .await;
            if let Ok(answer) = answers.try_recv() {
                return answer;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(answered, Some(reflexive_addr));
    let secondary = underlay.assist.secondary.as_ref().unwrap();
    assert!(secondary.stun.is_empty() && secondary.announced.is_some());
}

/// Nothing heard on cell yet and its address not yet told to the peer:
/// no copy goes (the peer would take it for an ordinary path).
#[tokio::test]
async fn no_copy_before_the_peer_knows_the_address_is_metered() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let primary = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let primary_addr = primary.local_addr().unwrap();
    let mut underlay = underlay(&[peer_addr.to_string()], primary, WG_VERSION);
    drive(&mut underlay, peer_addr, Instant::now());
    underlay.socket.writable().await.unwrap();
    attach(&mut underlay).await;
    underlay.send(&data(120, 1));
    let got = drain(&peer, Duration::from_millis(200)).await;
    assert_eq!(got.iter().map(|(_, from)| *from).collect::<Vec<_>>(), vec![primary_addr]);
    // Announced a while ago: copies go to the peer's addresses.
    underlay.assist.secondary.as_mut().unwrap().announced = Some(Instant::now() - ANNOUNCE_GRACE);
    underlay.send(&data(120, 2));
    assert_eq!(drain(&peer, Duration::from_millis(200)).await.len(), 2);
}

/// The Mac: the phone's cellular address never enters its selector or
/// moves its route while Wi-Fi lives, and gets a copy of its echo.
#[tokio::test]
async fn the_mac_copies_echo_to_the_phones_metered_address_and_keeps_its_route() {
    let wifi = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let wifi_addr = wifi.local_addr().unwrap();
    let cell = UdpSocket::bind("127.0.0.2:0").await.unwrap();
    let cell_addr = cell.local_addr().unwrap();
    let mut mac =
        underlay(&[wifi_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), WG_VERSION);
    drive(&mut mac, wifi_addr, Instant::now());
    mac.socket.writable().await.unwrap();
    mac.apply(Control::PeerMetered(vec![cell_addr.to_string()]));
    mac.authenticated(Origin { path: UDP_PATH, addr: Some(cell_addr) });
    assert_eq!(mac.direct, Some(Route { carrier: Carrier::Udp, addr: wifi_addr }));
    assert!(mac.learned.is_empty(), "a metered address is no path");
    mac.send(&data(120, 1));
    assert_eq!(drain(&wifi, Duration::from_millis(150)).await.len(), 1);
    assert_eq!(drain(&cell, Duration::from_millis(150)).await.len(), 1, "echo goes on cell too");
    mac.send(&data(1200, 2));
    assert_eq!(drain(&wifi, Duration::from_millis(150)).await.len(), 1);
    assert!(drain(&cell, Duration::from_millis(150)).await.is_empty(), "no stream on cell while Wi-Fi lives");
}

/// Review F1: a cellular route the Mac took before the phone's
/// `metered` announcement arrived stops being the route once it does.
#[tokio::test]
async fn a_route_that_turns_out_metered_is_demoted() {
    let wifi = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let wifi_addr = wifi.local_addr().unwrap();
    let cell = UdpSocket::bind("127.0.0.2:0").await.unwrap();
    let cell_addr = cell.local_addr().unwrap();
    let mut mac =
        underlay(&[wifi_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), WG_VERSION);
    mac.direct = Some(Route { carrier: Carrier::Udp, addr: cell_addr });
    mac.apply(Control::PeerMetered(vec![wifi_addr.to_string()]));
    assert_eq!(mac.direct, Some(Route { carrier: Carrier::Udp, addr: cell_addr }), "not metered: kept");
    mac.apply(Control::PeerMetered(vec![cell_addr.to_string()]));
    assert_eq!(mac.direct, None, "a metered route is no longer the route");
}

/// Review F2: `restrict_inbound_udp` holds on the second socket too.
#[tokio::test]
async fn the_second_socket_drops_strangers_when_inbound_is_restricted() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let stranger = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let options = DialOptions { restrict_inbound_udp: true, ..DialOptions::default() };
    let mut underlay = underlay_with(
        &[peer_addr.to_string()],
        UdpSocket::bind("127.0.0.1:0").await.unwrap(),
        WG_VERSION,
        &options,
    );
    let cell = attach(&mut underlay).await;
    stranger.send_to(&data(120, 1), cell).await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    let mut buffer = [0u8; 2048];
    let got = std::future::poll_fn(|cx| Poll::Ready(underlay.poll_secondary(cx, &mut buffer))).await;
    assert!(got.is_none(), "a datagram from an address never sent to is dropped");
    underlay.sent_to.insert(peer_addr);
    peer.send_to(&data(120, 2), cell).await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    let got = std::future::poll_fn(|cx| Poll::Ready(underlay.poll_secondary(cx, &mut buffer))).await;
    assert_eq!(got.map(|received| received.origin.addr), Some(Some(peer_addr)));
}

/// Review F3: a busy primary socket does not starve the second one.
#[tokio::test]
async fn a_busy_primary_socket_does_not_starve_the_second() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let primary = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let primary_addr = primary.local_addr().unwrap();
    let mut underlay = underlay(&[peer_addr.to_string()], primary, WG_VERSION);
    let cell = attach(&mut underlay).await;
    for tag in 0..64u8 {
        peer.send_to(&data(120, tag), primary_addr).await.unwrap();
    }
    peer.send_to(&data(120, 0xEE), cell).await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    let mut buffer = [0u8; 2048];
    let mut position = None;
    for index in 0..(PRIMARY_BURST + 2) {
        let received = std::future::poll_fn(|cx| underlay.poll_recv(cx, &mut buffer)).await.unwrap();
        if received.origin.path == SECONDARY_PATH {
            position = Some(index);
            break;
        }
    }
    assert!(position.is_some(), "the cell datagram waited behind more than {PRIMARY_BURST} Wi-Fi ones");
}

/// Old against new, both ways: a side without a second interface sends
/// what it always did (one copy), and a peer that never names metered
/// addresses leaves the route rules as they were.
#[tokio::test]
async fn without_a_second_interface_nothing_changes() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let mut old = underlay(&[peer_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), 2);
    drive(&mut old, peer_addr, Instant::now());
    old.socket.writable().await.unwrap();
    old.send(&data(120, 1));
    assert_eq!(drain(&peer, Duration::from_millis(150)).await.len(), 1);
    assert_eq!(old.assist.copies, 0);
}

/// The next datagram the underlay hands to WireGuard, if one is there.
async fn next(underlay: &mut HybridUnderlay) -> Option<Received> {
    let mut buffer = [0u8; 2048];
    tokio::time::timeout(
        Duration::from_millis(200),
        std::future::poll_fn(|cx| underlay.poll_recv(cx, &mut buffer)),
    )
    .await
    .ok()
    .map(|received| received.unwrap())
}

/// Review P2 (follow-up 1): a datagram from the phone's metered IP that
/// never authenticated (another subscriber behind the carrier NAT, a
/// spoofer) does not move the Mac's copies; a byte-for-byte copy of one
/// that authenticated (the losing copy, which WireGuard's replay check
/// drops unread) does, from any port.
#[tokio::test]
async fn only_an_authenticated_copy_moves_the_macs_copies() {
    let wifi = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let wifi_addr = wifi.local_addr().unwrap();
    let cell = UdpSocket::bind("127.0.0.2:0").await.unwrap();
    let cell_addr = cell.local_addr().unwrap();
    let stranger = UdpSocket::bind("127.0.0.2:0").await.unwrap();
    let mut mac =
        underlay(&[wifi_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), WG_VERSION);
    let mac_addr = mac.socket.local_addr().unwrap();
    drive(&mut mac, wifi_addr, Instant::now());
    mac.apply(Control::PeerMetered(vec![cell_addr.to_string()]));

    // Wi-Fi's copy wins and authenticates.
    let keystroke = data(120, 7);
    wifi.send_to(&keystroke, mac_addr).await.unwrap();
    let received = next(&mut mac).await.unwrap();
    assert_eq!(received.origin.addr, Some(wifi_addr));
    mac.authenticated(received.origin);

    // Junk from the metered IP on another port: WireGuard drops it.
    let mut forged = data(120, 9);
    forged[4..16].copy_from_slice(&keystroke[4..16]);
    stranger.send_to(&forged, mac_addr).await.unwrap();
    stranger.send_to(&data(120, 8), mac_addr).await.unwrap();
    assert!(next(&mut mac).await.is_some());
    assert!(next(&mut mac).await.is_some());
    assert_eq!(mac.assist.metered_from, None, "an unauthenticated datagram moved the copies");

    // The losing copy of the authenticated keystroke, from the carrier
    // NAT's other port: copies go there.
    cell.send_to(&keystroke, mac_addr).await.unwrap();
    assert!(next(&mut mac).await.is_some());
    assert_eq!(mac.assist.metered_from.map(|(addr, _)| addr), Some(cell_addr));
}

/// Review P2 (follow-up 2): a second socket that returned only datagrams
/// it skips asks to be polled again (no waker is registered on Ready).
#[tokio::test]
async fn a_second_socket_full_of_skipped_datagrams_asks_to_be_polled_again() {
    struct Count(std::sync::atomic::AtomicUsize);
    impl std::task::Wake for Count {
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let stranger = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let options = DialOptions { restrict_inbound_udp: true, ..DialOptions::default() };
    let mut underlay = underlay_with(
        &[peer.local_addr().unwrap().to_string()],
        UdpSocket::bind("127.0.0.1:0").await.unwrap(),
        WG_VERSION,
        &options,
    );
    let cell = attach(&mut underlay).await;
    for tag in 0..(MAX_ERRORS + 2) as u8 {
        stranger.send_to(&data(120, tag), cell).await.unwrap();
    }
    tokio::time::sleep(Duration::from_millis(50)).await;
    let count = Arc::new(Count(std::sync::atomic::AtomicUsize::new(0)));
    let waker = std::task::Waker::from(count.clone());
    let mut cx = Context::from_waker(&waker);
    let mut buffer = [0u8; 2048];
    assert!(underlay.poll_secondary(&mut cx, &mut buffer).is_none());
    assert_eq!(count.0.load(Ordering::SeqCst), 1, "datagrams are left on the socket with no wake");
}

/// Review P3 (follow-up 4): a datagram on the second socket costs no
/// allocation.
#[tokio::test]
async fn the_second_socket_receives_without_allocating() {
    let peer = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let peer_addr = peer.local_addr().unwrap();
    let mut underlay =
        underlay(&[peer_addr.to_string()], UdpSocket::bind("127.0.0.1:0").await.unwrap(), WG_VERSION);
    let cell = attach(&mut underlay).await;
    peer.send_to(&data(120, 1), cell).await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    let mut buffer = [0u8; 2048];
    let waker = std::task::Waker::noop();
    let mut cx = Context::from_waker(waker);
    let (received, allocations) = counting::allocations(|| underlay.poll_secondary(&mut cx, &mut buffer));
    assert_eq!(received.map(|received| received.origin.addr), Some(Some(peer_addr)));
    assert_eq!(allocations, 0);
}

/// mac-host-route-choice (phone link, 11-27): a Mac with two addresses on
/// one subnet (Wi-Fi and USB Ethernet) answered the phone from the default
/// route's address, not the one the phone dialed, and the tunnel flapped
/// between them. Linux's loopback holds all of 127/8, which stands in for
/// the two interfaces: a datagram to 127.0.0.2 is answered from 127.0.0.2
/// (before: from 127.0.0.1, the route's source).
#[cfg(target_os = "linux")]
#[tokio::test]
async fn replies_leave_from_the_address_the_peer_dialed() {
    let socket = TunnelSocket::new(super::super::bind_udp().unwrap());
    let port = socket.local_addr().unwrap().port();
    let phone = UdpSocket::bind("127.0.0.5:0").await.unwrap();
    let phone_addr = phone.local_addr().unwrap();
    let mut buffer = [0u8; 64];
    // One phone probing both addresses: each answer comes from the one probed.
    for dialed in [Ipv4Addr::new(127, 0, 0, 2), Ipv4Addr::new(127, 0, 0, 3), Ipv4Addr::new(127, 0, 0, 2)] {
        phone.send_to(b"hello", (dialed, port)).await.unwrap();
        let source = tokio::time::timeout(
            Duration::from_secs(1),
            std::future::poll_fn(|cx| socket.poll_recv_from(cx, &mut ReadBuf::new(&mut buffer))),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(source, phone_addr);
        socket.writable().await.unwrap();
        socket.try_send_to(b"reply", phone_addr).unwrap();
        let (len, from) = tokio::time::timeout(Duration::from_secs(1), phone.recv_from(&mut buffer))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&buffer[..len], b"reply");
        assert_eq!(
            from,
            SocketAddr::from((dialed, port)),
            "the reply came from an address the phone never dialed"
        );
    }
    // A peer never heard from is sent to as before (the OS picks the source).
    let cold = UdpSocket::bind("127.0.0.6:0").await.unwrap();
    socket.try_send_to(b"cold", cold.local_addr().unwrap()).unwrap();
    let phone = cold;
    let (len, _) =
        tokio::time::timeout(Duration::from_secs(1), phone.recv_from(&mut buffer)).await.unwrap().unwrap();
    assert_eq!(&buffer[..len], b"cold");
}

/// Review P2 (follow-up 3): the second socket is dual-stack. It reaches
/// an IPv4 peer and an IPv6 one, and an IPv4 peer's datagrams come back
/// from its plain IPv4 address (not `::ffff:`), so they match the
/// peer's candidates.
#[tokio::test]
async fn the_second_socket_is_dual_stack() {
    let socket = bind_dual_stack(None).unwrap();
    assert!(socket.local_addr().unwrap().is_ipv6());
    let socket = TunnelSocket::new(UdpSocket::from_std(socket).unwrap());
    let port = socket.local_addr().unwrap().port();
    let v4 = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let v4_addr = v4.local_addr().unwrap();
    socket.writable().await.unwrap();
    socket.try_send_to(b"to v4", v4_addr).unwrap();
    let mut buffer = [0u8; 64];
    let (len, from) =
        tokio::time::timeout(Duration::from_secs(1), v4.recv_from(&mut buffer)).await.unwrap().unwrap();
    assert_eq!((&buffer[..len], from.port()), (&b"to v4"[..], port));
    v4.send_to(b"back", SocketAddr::from((Ipv4Addr::LOCALHOST, port))).await.unwrap();
    let source = tokio::time::timeout(
        Duration::from_secs(1),
        std::future::poll_fn(|cx| socket.poll_recv_from(cx, &mut ReadBuf::new(&mut buffer))),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(source, v4_addr, "an IPv4 source compares as IPv4");
    if let Ok(v6) = UdpSocket::bind("[::1]:0").await {
        let v6_addr = v6.local_addr().unwrap();
        socket.try_send_to(b"to v6", v6_addr).unwrap();
        let (len, _) =
            tokio::time::timeout(Duration::from_secs(1), v6.recv_from(&mut buffer)).await.unwrap().unwrap();
        assert_eq!(&buffer[..len], b"to v6");
    }
    // Bound to an interface: dual-stack where the system allows it.
    if let Ok(bound) = bind_udp_on("lo") {
        assert!(bound.local_addr().unwrap().is_ipv6(), "the bound socket fell back to IPv4");
    }
}

fn up(name: &str, kind: InterfaceKind, primary: bool) -> NetInterface {
    NetInterface {
        name: name.into(),
        kind,
        expensive: kind == InterfaceKind::Cellular,
        constrained: false,
        primary,
    }
}

#[test]
fn cell_beside_wifi_is_the_second_interface() {
    let both = [up("en0", InterfaceKind::Wifi, true), up("pdp_ip0", InterfaceKind::Cellular, false)];
    assert_eq!(secondary_interface(&both, true, false).map(|i| i.name), Some("pdp_ip0".into()));
}

#[test]
fn no_second_interface_when_off_backgrounded_constrained_or_on_cell() {
    let both = [up("en0", InterfaceKind::Wifi, true), up("pdp_ip0", InterfaceKind::Cellular, false)];
    assert_eq!(secondary_interface(&both, false, false), None);
    assert_eq!(secondary_interface(&both, true, true), None);
    let mut low_data = both;
    low_data[0].constrained = true;
    assert_eq!(secondary_interface(&low_data, true, false), None);
    let cell_only = [up("pdp_ip0", InterfaceKind::Cellular, true)];
    assert_eq!(secondary_interface(&cell_only, true, false), None);
    let wifi_only = [up("en0", InterfaceKind::Wifi, true)];
    assert_eq!(secondary_interface(&wifi_only, true, false), None);
}
