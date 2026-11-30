//! RFD 0142 T-d: a dial joins the relay the host chose. With
//! `CMUX_MOBILE_PEER_RELAY` off, a `RelayChoice::Peer` changes nothing (both
//! ends join the service's relay, as before); on, both ends join the peer's
//! relay and none joins the service's. Each case echoes data under duress
//! (bulk echo on a second channel while pings run) and prints a
//! `peer-relay-dial` line with the dial time and the ping p50/p95.
//!
//! One test: the switch is process-wide, so off and on run in order.

use std::time::{Duration, Instant};

use bytes::Bytes;
use cmux_mobile_link::dial::relay::RelayEndpoint;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::peer_relay::{self, RelayChoice};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};

const PINGS: usize = 30;

fn endpoint(base: &str, device: &str) -> Option<RelayEndpoint> {
    Some(RelayEndpoint::with_token(base.to_owned(), None, device, "user:alice"))
}

fn options(base: &str, device: &str, choice: &RelayChoice) -> DialOptions {
    DialOptions {
        include_loopback: true,
        timeout: Duration::from_secs(20),
        force_relay: true,
        relay: endpoint(base, device),
        relay_choice: choice.clone(),
        ..DialOptions::default()
    }
}

/// A Mac that answers with `options` and echoes every channel.
fn spawn_mac(mac: SignalingClient, options: DialOptions) {
    mac.accept_early_relay_cue(options.relay_first);
    tokio::spawn(async move {
        while let Some(session) = mac.next_session().await {
            // struct-literal-ok: SessionEvents holds live receivers with no default (as https_relay.rs builds it)
            let events = SessionEvents {
                backend: mac.events(),
                session_id: session.first.session_id.clone(),
                session: session.events,
            };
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

fn pct(sorted: &[Duration], p: usize) -> f64 {
    sorted[(sorted.len() * p / 100).min(sorted.len() - 1)].as_secs_f64() * 1000.0
}

/// One dial with `choice`; returns (service joins, peer joins).
async fn run(label: &str, choice_for: impl Fn(&FakeSignaling) -> RelayChoice) -> (u64, u64) {
    let home = FakeSignaling::start(FakeOptions::default()).await;
    let peer = FakeSignaling::start_peer_relay_of(&home, FakeOptions::default()).await;
    let choice = choice_for(&peer);
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&home.base_url, "user:alice", "team", &mac_id).await.unwrap();
    spawn_mac(mac, options(&home.base_url, &mac_id, &choice));
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&home.base_url, "user:alice", "team", &phone_id).await.unwrap();

    let started = Instant::now();
    let connected = dial::connect(
        &phone,
        &mac_id,
        TransportKind::WireGuard,
        &options(&home.base_url, &phone_id, &choice),
        LinkConfig::default(),
    )
    .await
    .expect("dial through the chosen relay");
    let dial_ms = started.elapsed().as_secs_f64() * 1000.0;

    // Duress: a bulk echo of 64 KB rounds on its own channel while the pings run.
    let mut bulk = connected.link.open("echo", serde_json::json!({})).await.unwrap();
    let load = tokio::spawn(async move {
        for round in 0u8.. {
            if bulk.send(Bytes::from(vec![round; 64 * 1024])).await.is_err() {
                return;
            }
            let mut got = 0;
            while got < 64 * 1024 {
                match bulk.recv().await {
                    Some(ChannelEvent::Data(bytes)) => got += bytes.len(),
                    _ => return,
                }
            }
        }
    });
    let mut rtts = Vec::with_capacity(PINGS);
    for _ in 0..PINGS {
        rtts.push(connected.link.ping().await.expect("ping"));
    }
    load.abort();
    rtts.sort();
    eprintln!(
        "peer-relay-dial {label}: dial {dial_ms:.1} ms, ping under bulk p50 {:.2} ms p95 {:.2} ms, \
         joins service={} peer={}",
        pct(&rtts, 50),
        pct(&rtts, 95),
        home.relay_joins(),
        peer.relay_joins()
    );
    connected.link.close("done");
    (home.relay_joins(), peer.relay_joins())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_dial_joins_the_chosen_peer_relay_only_while_the_switch_is_on() {
    let pick =
        |peer: &FakeSignaling| RelayChoice::Peer { device_id: "vm".into(), url: peer.base_url.clone() };

    peer_relay::set_enabled(Some(false));
    let (service, on_peer) = run("off, peer chosen", pick).await;
    assert_eq!((service, on_peer), (2, 0), "switch off: both ends join the service's relay, as before");

    peer_relay::set_enabled(Some(true));
    let (service, on_peer) = run("on, pop chosen", |_| RelayChoice::Pop).await;
    assert_eq!((service, on_peer), (2, 0), "a Pop choice joins the service's relay");

    let (service, on_peer) = run("on, peer chosen", pick).await;
    assert_eq!((service, on_peer), (0, 2), "both ends join the peer's relay and none the service's");

    peer_relay::set_enabled(None);
}
