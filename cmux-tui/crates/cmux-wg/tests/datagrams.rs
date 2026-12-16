//! The datagram service, its priority classes and path events
//! (transport.md 12a). Paused clock: durations are simulated.

use std::net::SocketAddr;
use std::time::Duration;

use cmux_transport::{PathKind, ProbeOutcome, SelectorConfig};
use cmux_wg::testing::sim::{LinkProfile, SimNet, SimSocket, SocketProfile};
use cmux_wg::testing::{ConfigPair, config_pair};
use cmux_wg::{DatagramDrops, Multipath, Priority, SocketPath, WgError, WgNet};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::watch;
use tokio::time::{Instant, timeout};

const CLIENT: &str = "192.0.2.110:51820";
const SERVER: &str = "192.0.2.111:51820";
const MEDIA_PORT: u16 = 4103;
const ONE_WAY: Duration = Duration::from_millis(10);

fn addr(text: &str) -> SocketAddr {
    text.parse().expect("literal address")
}

fn pair(sim: &SimNet, client_socket: SimSocket) -> (WgNet, WgNet, ConfigPair) {
    let configs = config_pair(addr(SERVER));
    let client_path = SocketPath::new(client_socket, Some(addr(SERVER)));
    let server_path = SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None);
    let client = WgNet::start_with_underlay(configs.client.clone(), client_path).unwrap();
    let server = WgNet::start_with_underlay(configs.server.clone(), server_path).unwrap();
    (client, server, configs)
}

fn plain_link(sim: &SimNet) {
    sim.set_link(
        addr(CLIENT),
        addr(SERVER),
        LinkProfile { latency: ONE_WAY, ..LinkProfile::default() },
    );
}

#[tokio::test(start_paused = true)]
async fn a_datagram_round_trips_and_misdirected_ones_are_refused_or_dropped() {
    let sim = SimNet::new();
    plain_link(&sim);
    let (client, server, configs) = pair(&sim, sim.bind(addr(CLIENT)).unwrap());
    let mut ours = client.bind_datagram(MEDIA_PORT).await.unwrap();
    let mut theirs = server.bind_datagram(MEDIA_PORT).await.unwrap();
    assert!(matches!(client.bind_datagram(MEDIA_PORT).await, Err(WgError::ListenerBusy(_))));
    assert!(matches!(client.bind_datagram(4102).await, Err(WgError::ListenerBusy(_))), "probes");
    assert_eq!(client.max_datagram(), 1200 - 48);

    let peer = SocketAddr::new(configs.server_v6, MEDIA_PORT);
    let too_big = vec![0u8; client.max_datagram() + 1];
    let refused = ours.send_to(&too_big, peer, Priority::Media).await;
    assert!(matches!(refused, Err(WgError::DatagramTooLarge { .. })), "{refused:?}");

    // To a port nobody bound: dropped, and nothing else is disturbed.
    let nowhere = SocketAddr::new(configs.server_v6, 4199);
    ours.send_to(b"lost", nowhere, Priority::Media).await.unwrap();
    let largest = vec![7u8; client.max_datagram()];
    ours.send_to(&largest, peer, Priority::Media).await.unwrap();
    let (payload, from) =
        timeout(Duration::from_secs(5), theirs.recv_from()).await.unwrap().unwrap();
    assert_eq!(payload, largest, "the largest datagram arrives whole; the misdirected one never");
    assert_eq!(from, SocketAddr::new(configs.client_v6, MEDIA_PORT));

    theirs.send_to(b"ack", from, Priority::Interactive).await.unwrap();
    let (payload, from) = timeout(Duration::from_secs(5), ours.recv_from()).await.unwrap().unwrap();
    assert_eq!((payload.as_slice(), from), (&b"ack"[..], peer));
    client.shutdown().await;
    server.shutdown().await;
}

/// A bulk upload fills a 20,000 datagram/s bottleneck. Media datagrams
/// leave before the upload's queued segments, so they wait only for what
/// is already in the bottleneck's queue, not behind the upload's window.
/// They start once the upload is past slow start (2 MiB in).
///
/// The 64-packet queue holds 3.2 ms, under the delay window's target, so
/// the upload overflows it again and again, and the queue drops whatever
/// arrives while it is full, a datagram of ours included. That loss is the
/// link's, not the tunnel's, and not what this measures: a frame the
/// bottleneck dropped is sent again and the frame that arrives is timed.
/// The tunnel itself may drop none ([`WgNet::datagram_drops`]), and a frame
/// may only be missing if the bottleneck dropped something meanwhile.
#[tokio::test(start_paused = true)]
async fn a_media_datagram_overtakes_a_bulk_upload() {
    let sim = SimNet::new();
    let bottleneck =
        LinkProfile { latency: ONE_WAY, rate_pps: 20_000, queue: 64, ..LinkProfile::default() };
    sim.set_link(addr(CLIENT), addr(SERVER), bottleneck);
    let (client, server, configs) = pair(&sim, sim.bind(addr(CLIENT)).unwrap());
    let ours = client.bind_datagram(MEDIA_PORT).await.unwrap();
    let mut theirs = server.bind_datagram(MEDIA_PORT).await.unwrap();

    let mut listener = server.listen(4100).await.unwrap();
    let mut upload = client.connect(SocketAddr::new(configs.server_v4, 4100)).await.unwrap();
    let mut accepted = listener.accept().await.unwrap();
    let (progress_tx, mut progress) = watch::channel(0usize);
    // The upload runs until the test ends, however long the frames take.
    let uploading = tokio::spawn(async move {
        let chunk = vec![1u8; 64 * 1024];
        while upload.write_all(&chunk).await.is_ok() {}
    });
    tokio::spawn(async move {
        let mut buffer = vec![0u8; 64 * 1024];
        let mut total = 0;
        while let Ok(count @ 1..) = accepted.read(&mut buffer).await {
            total += count;
            progress_tx.send_replace(total);
        }
    });
    progress.wait_for(|total| *total >= 2 * 1024 * 1024).await.unwrap();
    let uploaded_before = *progress.borrow();

    let peer = SocketAddr::new(configs.server_v6, MEDIA_PORT);
    let mut worst = Duration::ZERO;
    let mut lost_to_the_bottleneck = 0;
    for class in [Priority::Media, Priority::Bulk] {
        let mut slowest = Duration::ZERO;
        for frame in 0..10u8 {
            let took = loop {
                let dropped_before = sim.dropped();
                let sent = Instant::now();
                ours.send_to(&[frame], peer, class).await.unwrap();
                match timeout(Duration::from_secs(1), theirs.recv_from()).await {
                    Ok(received) => {
                        let (payload, _) = received.unwrap();
                        assert_eq!(payload, [frame]);
                        break sent.elapsed();
                    }
                    Err(_) => {
                        assert!(
                            sim.dropped() > dropped_before,
                            "{class:?} frame {frame} is missing, yet the bottleneck dropped nothing"
                        );
                        lost_to_the_bottleneck += 1;
                        assert!(
                            lost_to_the_bottleneck <= 10,
                            "the bottleneck dropped {lost_to_the_bottleneck} of our frames"
                        );
                    }
                }
            };
            slowest = slowest.max(took);
        }
        eprintln!(
            "{class:?} datagram during the upload: slowest {slowest:?} (one way {ONE_WAY:?})"
        );
        if class == Priority::Media {
            worst = slowest;
        }
    }
    eprintln!("frames the bottleneck dropped and the test sent again: {lost_to_the_bottleneck}");
    assert!(!uploading.is_finished(), "the upload was still running");
    assert!(*progress.borrow() > uploaded_before, "and still moving data");
    for (end, drops) in [("client", client.datagram_drops()), ("server", server.datagram_drops())] {
        assert_eq!(drops, DatagramDrops::default(), "the {end}'s tunnel dropped a datagram");
    }
    // One way, plus what the bottleneck already queued (at most 64 packets
    // of 50 us), plus one packet time.
    assert!(worst <= ONE_WAY + Duration::from_millis(5), "media waited {worst:?}");
    client.shutdown().await;
    server.shutdown().await;
}

/// The client's socket drains 1,000 datagrams/s. A burst of 100 media
/// datagrams cannot all leave within 50 ms: the stale ones are dropped,
/// oldest first, and a datagram sent later still gets through.
#[tokio::test(start_paused = true)]
async fn stale_media_is_dropped_oldest_first() {
    let sim = SimNet::new();
    plain_link(&sim);
    let slow = SocketProfile { send_buffer: 4, rate_pps: 1_000 };
    let (client, server, configs) = pair(&sim, sim.bind_with(addr(CLIENT), slow).unwrap());
    client.wait_for_handshake(Duration::from_secs(5)).await.unwrap();
    let ours = client.bind_datagram(MEDIA_PORT).await.unwrap();
    let mut theirs = server.bind_datagram(MEDIA_PORT).await.unwrap();
    let peer = SocketAddr::new(configs.server_v6, MEDIA_PORT);

    for frame in 0..100u32 {
        ours.send_to(&frame.to_be_bytes(), peer, Priority::Media).await.unwrap();
    }
    tokio::time::sleep(Duration::from_millis(30)).await;
    ours.send_to(&1000u32.to_be_bytes(), peer, Priority::Media).await.unwrap();

    let mut received = Vec::new();
    while let Ok(Some((payload, _))) = timeout(Duration::from_millis(500), theirs.recv_from()).await
    {
        received.push(u32::from_be_bytes(payload.try_into().unwrap()));
    }
    eprintln!("stale media: {} of 101 delivered, last {:?}", received.len(), received.last());
    assert!(received.windows(2).all(|pair| pair[0] < pair[1]), "in order: {received:?}");
    assert_eq!(received.first(), Some(&0));
    assert!(received.len() < 101 && received.len() >= 30, "{} delivered", received.len());
    assert_eq!(received.last(), Some(&1000), "the fresh datagram is not starved by stale ones");
    let drops = client.datagram_drops();
    assert_eq!(drops.media_stale as usize, 101 - received.len(), "every lost one is counted");
    assert_eq!((drops.media_full, drops.interactive_full, drops.bulk_full), (0, 0, 0));
    client.shutdown().await;
    server.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn a_path_switch_sends_a_path_event() {
    let sim = SimNet::new();
    let configs = config_pair(addr(SERVER));
    let (underlay, control) = Multipath::new(SelectorConfig::default());
    let relay_socket = sim.bind(addr("198.51.100.10:40000")).unwrap();
    let relay =
        control.add_path(PathKind::DoRelay, SocketPath::new(relay_socket, Some(addr(SERVER))));
    let direct_socket = sim.bind(addr("192.168.9.1:51820")).unwrap();
    let direct =
        control.add_path(PathKind::DirectLan, SocketPath::new(direct_socket, Some(addr(SERVER))));
    let client = WgNet::start_with_underlay(configs.client, underlay).unwrap();
    let mut events = control.path_events();

    control.on_probe(relay, ProbeOutcome::Answered { rtt_us: 16_000 }).unwrap();
    let event = events.recv().await.unwrap();
    assert_eq!((event.path, event.kind), (Some(relay), Some(PathKind::DoRelay)));
    assert_eq!((event.rtt_ms, event.max_datagram), (16.0, 1152));

    control.on_probe(direct, ProbeOutcome::Answered { rtt_us: 2_000 }).unwrap();
    let event = events.recv().await.unwrap();
    assert_eq!(
        (event.path, event.kind, event.rtt_ms),
        (Some(direct), Some(PathKind::DirectLan), 2.0)
    );

    for _ in 0..3 {
        control.on_probe(direct, ProbeOutcome::Lost).unwrap();
    }
    // The first loss makes the direct path suspect: datagrams go on every
    // path at once, so the fallback carries them before the path is dead.
    let event = events.recv().await.unwrap();
    assert_eq!((event.path, event.kind), (None, Some(PathKind::DirectLan)), "every path");
    let event = events.recv().await.unwrap();
    assert_eq!(event.path, Some(relay), "the event follows the fallback");
    client.shutdown().await;
}

/// Path events go out every 5 s while the session carries traffic, and stop
/// when it idles.
#[tokio::test(start_paused = true)]
async fn path_events_tick_every_five_seconds_only_while_active() {
    let sim = SimNet::new();
    plain_link(&sim);
    let configs = config_pair(addr(SERVER));
    let (underlay, control) = Multipath::new(SelectorConfig::default());
    let socket = sim.bind(addr(CLIENT)).unwrap();
    let path = control.add_path(PathKind::DirectLan, SocketPath::new(socket, Some(addr(SERVER))));
    control.on_probe(path, ProbeOutcome::Answered { rtt_us: 20_000 }).unwrap();
    let mut events = control.path_events();
    let client = WgNet::start_with_underlay(configs.client.clone(), underlay).unwrap();
    let server_path = SocketPath::new(sim.bind(addr(SERVER)).unwrap(), None);
    let server = WgNet::start_with_underlay(configs.server.clone(), server_path).unwrap();
    let ours = client.bind_datagram(MEDIA_PORT).await.unwrap();
    let _theirs = server.bind_datagram(MEDIA_PORT).await.unwrap();
    let peer = SocketAddr::new(configs.server_v6, MEDIA_PORT);

    // Twelve seconds of traffic: an event at the start and every 5 s.
    for _ in 0..12 {
        ours.send_to(b"frame", peer, Priority::Media).await.unwrap();
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    let mut active = 0;
    while let Ok(event) = events.try_recv() {
        assert_eq!(event.path, Some(path));
        active += 1;
    }
    assert!((2..=4).contains(&active), "{active} events in 12 s of traffic");

    // Idle: after the active window (20 s) no more events.
    tokio::time::sleep(Duration::from_secs(30)).await;
    while events.try_recv().is_ok() {}
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert!(events.try_recv().is_err(), "no path events while idle");
    client.shutdown().await;
    server.shutdown().await;
}
