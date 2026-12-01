//! RFD 0164 B7 / CF3: our own relay (`cmux-relay --link-relay`) as a carrier rung beside the
//! Cloudflare LinkRelay. Cloudflare's relay is unreachable here (a black hole: it takes the
//! TCP connection and never answers), and the link still comes up through ours.
//!
//! Two measurements, each printed as an `own-relay-carrier` line:
//! - the relay rung alone: both ends join and a datagram crosses each way, n times;
//! - the whole phone link: a WireGuard dial forced onto the relay, n dials, each pinged.

use std::time::{Duration, Instant};

use cmux_mobile_link::class_queue::SendClass;
use cmux_mobile_link::dial::relay::{RelayEndpoint, RelayRung};
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};
use cmux_relay::{Relay, RelayConfig};

const RUNG_ROUNDS: usize = 20;
const DIALS: usize = 10;

/// Our relay, open (development admission), with the link join on.
async fn own_relay() -> (String, Relay) {
    let config = RelayConfig { allow_open: true, link_relay: true, ..RelayConfig::default() };
    let relay = Relay::new(config).expect("relay config");
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(relay.serve_on(listener));
    (format!("http://{address}"), relay)
}

/// Cloudflare's relay, unreachable: accepts TCP (the kernel's backlog) and never answers.
fn black_hole() -> (String, std::net::TcpListener) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    (format!("http://{}", listener.local_addr().unwrap()), listener)
}

fn endpoint(primary: &str, own: &str, device: &str) -> RelayEndpoint {
    let mut endpoint = RelayEndpoint::with_token(primary.to_owned(), None, device, "user:alice");
    endpoint.alternates = vec![own.to_owned()];
    endpoint
}

fn ms(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

fn pct(sorted: &[Duration], p: usize) -> f64 {
    ms(sorted[(sorted.len() * p / 100).min(sorted.len() - 1)])
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_relay_rung_comes_up_through_our_relay_when_cloudflare_is_unreachable() {
    let (own, _relay) = own_relay().await;
    let (cloudflare, _hole) = black_hole();
    let mut joins = Vec::with_capacity(RUNG_ROUNDS);
    let mut ok = 0;
    for _ in 0..RUNG_ROUNDS {
        let session = uuid::Uuid::new_v4().to_string();
        let (phone_id, mac_id) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
        let (phone, mac) = (endpoint(&cloudflare, &own, &phone_id), endpoint(&cloudflare, &own, &mac_id));
        let started = Instant::now();
        let phone_rung = RelayRung::new(&phone, &session, &mac_id, None);
        let mac_rung = RelayRung::new(&mac, &session, &phone_id, None);
        let (phone_join, mac_join) = tokio::join!(phone_rung.join_racing(), mac_rung.join_racing());
        let (Ok((mut phone_link, phone_won)), Ok((mut mac_link, mac_won))) = (phone_join, mac_join) else {
            eprintln!("round failed: a join failed");
            continue;
        };
        let joined = started.elapsed();
        assert_eq!((phone_won, mac_won), (1, 1), "both ends joined our relay, not the black hole");
        // Send once the relay seated both ends: a datagram sent to an empty seat is dropped
        // (the session's own sends repeat; this test sends once).
        let (mut phone_peer, mut mac_peer) = (phone_link.peer_online_watch(), mac_link.peer_online_watch());
        let seated = tokio::time::timeout(Duration::from_secs(5), async {
            let _ = phone_peer.wait_for(|online| *online).await;
            let _ = mac_peer.wait_for(|online| *online).await;
        })
        .await;
        if seated.is_err() {
            eprintln!("round failed: the relay never reported the peer");
            continue;
        }
        phone_link.send(b"from the phone", SendClass::Input);
        mac_link.send(b"from the mac", SendClass::Input);
        let crossed = tokio::time::timeout(Duration::from_secs(5), async {
            (mac_link.recv().await, phone_link.recv().await)
        })
        .await;
        if let Ok((Some(at_mac), Some(at_phone))) = crossed {
            assert_eq!((&at_mac[..], &at_phone[..]), (&b"from the phone"[..], &b"from the mac"[..]));
            ok += 1;
            joins.push(joined);
        } else {
            eprintln!("round failed: a datagram did not cross");
        }
    }
    joins.sort();
    eprintln!(
        "own-relay-carrier rung: cloudflare black-holed, {ok}/{RUNG_ROUNDS} up through cmux-relay, \
         join (both ends) p50 {:.1} ms p95 {:.1} ms max {:.1} ms",
        pct(&joins, 50),
        pct(&joins, 95),
        joins.last().map_or(0.0, |max| ms(*max)),
    );
    assert_eq!(ok, RUNG_ROUNDS, "every round came up through our relay");
}

fn options(primary: &str, own: &str, device: &str) -> DialOptions {
    DialOptions {
        include_loopback: true,
        timeout: Duration::from_secs(20),
        force_relay: true,
        relay: Some(endpoint(primary, own, device)),
        ..DialOptions::default()
    }
}

/// A Mac that answers with `options` and echoes every channel.
fn spawn_mac(mac: SignalingClient, options: DialOptions) {
    mac.accept_early_relay_cue(options.relay_first);
    tokio::spawn(async move {
        while let Some(session) = mac.next_session().await {
            let (backend, session_id) = (mac.events(), session.first.session_id.clone());
            let events = SessionEvents { backend, session_id, session: session.events }; // struct-literal-ok: live receivers
            let (mac, options) = (mac.clone(), options.clone());
            tokio::spawn(async move {
                let Ok(connected) =
                    dial::answer(&mac, session.first, events, &options, LinkConfig::default()).await
                else {
                    return;
                };
                while let Some(mut incoming) = connected.link.accept().await {
                    tokio::spawn(async move {
                        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                            if incoming.channel.send(bytes).await.is_err() {
                                return;
                            }
                        }
                    });
                }
                std::future::pending::<()>().await;
            });
        }
    });
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_phone_link_comes_up_through_our_relay_when_cloudflare_is_unreachable() {
    let (own, _relay) = own_relay().await;
    let (cloudflare, _hole) = black_hole();
    let home = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&home.base_url, "user:alice", "team", &mac_id).await.unwrap();
    spawn_mac(mac, options(&cloudflare, &own, &mac_id));
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&home.base_url, "user:alice", "team", &phone_id).await.unwrap();

    let mut dials = Vec::with_capacity(DIALS);
    let mut pings = Vec::with_capacity(DIALS);
    for _ in 0..DIALS {
        let started = Instant::now();
        let Ok(connected) = dial::connect(
            &phone,
            &mac_id,
            TransportKind::WireGuard,
            &options(&cloudflare, &own, &phone_id),
            LinkConfig::default(),
        )
        .await
        else {
            continue;
        };
        let dialed = started.elapsed();
        if let Ok(Ok(rtt)) = tokio::time::timeout(Duration::from_secs(5), connected.link.ping()).await {
            dials.push(dialed);
            pings.push(rtt);
        }
        connected.link.close("done");
    }
    let ok = dials.len();
    dials.sort();
    pings.sort();
    eprintln!(
        "own-relay-carrier link: cloudflare black-holed, {ok}/{DIALS} WireGuard links up through \
         cmux-relay, dial p50 {:.1} ms p95 {:.1} ms, ping p50 {:.2} ms",
        pct(&dials, 50),
        pct(&dials, 95),
        pct(&pings, 50),
    );
    assert_eq!(home.relay_joins(), 0, "nothing joined the service's relay");
    assert_eq!(ok, DIALS, "every dial came up through our relay");
}

/// RFD 0164 CF3 slice 2: only the phone cannot reach Cloudflare's relay; the Mac can. The phone
/// joins ours and names it in its `wg-relay` cue, so the Mac meets it there (it joins there, or
/// moves there off the service's). Without the URL the two ends would sit on different relays.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn both_ends_meet_on_our_relay_when_only_the_phone_cannot_reach_cloudflare() {
    let (own, _relay) = own_relay().await;
    let (cloudflare, _hole) = black_hole();
    let home = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&home.base_url, "user:alice", "team", &mac_id).await.unwrap();
    // The Mac reaches the service's relay (the fake service's own) and ours.
    spawn_mac(mac, options(&home.base_url, &own, &mac_id));
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&home.base_url, "user:alice", "team", &phone_id).await.unwrap();

    let mut dials = Vec::with_capacity(DIALS);
    let mut pings = Vec::with_capacity(DIALS);
    for _ in 0..DIALS {
        let started = Instant::now();
        let Ok(connected) = dial::connect(
            &phone,
            &mac_id,
            TransportKind::WireGuard,
            &options(&cloudflare, &own, &phone_id),
            LinkConfig::default(),
        )
        .await
        else {
            continue;
        };
        let dialed = started.elapsed();
        if let Ok(Ok(rtt)) = tokio::time::timeout(Duration::from_secs(5), connected.link.ping()).await {
            dials.push(dialed);
            pings.push(rtt);
        }
        connected.link.close("done");
    }
    let ok = dials.len();
    dials.sort();
    pings.sort();
    eprintln!(
        "own-relay-carrier cue: cloudflare black-holed for the phone only, {ok}/{DIALS} WireGuard \
         links up on one relay, dial p50 {:.1} ms p95 {:.1} ms max {:.1} ms, ping p50 {:.2} ms, \
         service relay joins {}",
        pct(&dials, 50),
        pct(&dials, 95),
        dials.last().map_or(0.0, |max| ms(*max)),
        pct(&pings, 50),
        home.relay_joins(),
    );
    assert_eq!(ok, DIALS, "every dial came up with both ends on our relay");
    // Without the cue's URL the Mac sits on the service's relay until a later rejoin finds
    // ours: p50 5771 ms on the run that measured it, against about 760 ms with it.
    assert!(pct(&dials, 50) < 2000.0, "the cue moves the Mac at once: p50 {:.1} ms", pct(&dials, 50));
}

/// A cue naming a relay this side was not configured with is ignored: the join never dials it.
/// One that is on the list is raced first and reported as the winner.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_named_relay_off_this_sides_list_is_never_dialed() {
    let (own, _relay) = own_relay().await;
    let (cloudflare, _hole) = black_hole();
    let (stranger, stranger_listener) = black_hole();
    stranger_listener.set_nonblocking(true).unwrap();
    let session = uuid::Uuid::new_v4().to_string();
    let (phone_id, mac_id) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
    let phone = endpoint(&cloudflare, &own, &phone_id);
    let rung = RelayRung::new(&phone, &session, &mac_id, None);
    let (_carrier, won) = rung.join_preferring(Some(&stranger)).await.expect("joins ours");
    assert_eq!(won.as_deref(), Some(own.as_str()));
    assert!(stranger_listener.accept().is_err(), "the unlisted relay was never dialed");
    let started = Instant::now();
    let (_carrier, won) = rung.join_preferring(Some(&own)).await.expect("joins ours");
    assert_eq!(won.as_deref(), Some(own.as_str()));
    // Raced first: no stagger behind the black-holed service relay.
    assert!(started.elapsed() < Duration::from_millis(200), "took {:?}", started.elapsed());
}
