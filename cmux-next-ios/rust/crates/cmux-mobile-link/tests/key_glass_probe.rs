//! RFD 0229 Next 3: one key-to-glass harness for every PR on the phone's typing path, run over
//! LAN direct and over cmux's relay, printing one JSON line per path:
//!
//! `KEY_GLASS {"path":"direct","device":"loopback-rust","keys":200,"echo":{p50,p95,p99,max},"paint":{...}}`
//!
//! Each key is a one-byte send on an echo channel, timed from its "tap" to its echo's bytes
//! (what `key_echo` records), then fed to `key_paint`'s meter tagged with the route, so the
//! same p50/p95 and buckets a phone's debug read prints come out here. On this Rust leg the
//! paint is the echo's arrival (no frame). The real-iPhone leg (the frame on glass) is the next
//! PR; `KEY_GLASS_DEVICE` names the device a line came from.
//!
//! The test always runs (it asserts the probe works and the relay is the path it says); the
//! numbers are the output, not a gate, so a slow runner does not fail it.

use std::time::{Duration, Instant};

use bytes::Bytes;
use cmux_mobile_link::dial::relay::RelayEndpoint;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::key_echo::Summary;
use cmux_mobile_link::key_paint::Meter;
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, LinkPath, SignalingClient, TransportKind};

/// Keys typed per path (`KEY_GLASS_KEYS` overrides).
const KEYS: usize = 200;
/// Between keys: a fast typist.
const KEY_GAP: Duration = Duration::from_millis(15);

fn options() -> DialOptions {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_test_writer()
        .try_init();
    DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() }
}

fn relay(server: &FakeSignaling, device: &str) -> Option<RelayEndpoint> {
    Some(RelayEndpoint::with_token(server.base_url.clone(), None, device, "user:alice"))
}

/// A Mac that echoes every channel, as the terminal echoes a typed key.
fn spawn_echo_mac(server: &FakeSignaling, mac: SignalingClient, mac_id: &str) {
    let endpoint = relay(server, mac_id);
    let mac_options = options();
    mac.accept_early_relay_cue(mac_options.relay_first);
    tokio::spawn(async move {
        while let Some(session) = mac.next_session().await {
            let events = SessionEvents {
                backend: mac.events(),
                session_id: session.first.session_id.clone(),
                session: session.events,
            };
            let mac = mac.clone();
            let options = DialOptions { relay: endpoint.clone(), ..mac_options.clone() };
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
            });
        }
    });
}

/// Dial (forcing the relay when asked), type `keys` keys, return the JSON line.
async fn probe(force_relay: bool, keys: usize) -> serde_json::Value {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    spawn_echo_mac(&server, mac, &mac_id);
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let dial_options = DialOptions {
        force_relay,
        relay: relay(&server, &phone_id),
        relay_first: !force_relay && options().relay_first,
        ..options()
    };
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &dial_options, LinkConfig::default())
            .await
            .expect("dial");
    let path = *connected.path.borrow();
    let want = if force_relay { LinkPath::HttpsRelay } else { LinkPath::Direct };
    let mut channel = connected.link.open("echo", serde_json::json!({})).await.unwrap();
    // One warm-up key: the first send opens the channel's stream.
    channel.send(Bytes::from_static(b"w")).await.unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(20), channel.recv()).await.expect("warm-up echo");

    let tag = path_tag(path);
    let mut echo_ms = Vec::with_capacity(keys);
    let mut meter = Meter::default();
    let start = Instant::now();
    for i in 0..keys {
        let tap = Instant::now();
        channel.send(Bytes::from(vec![b'a' + (i % 26) as u8])).await.unwrap();
        match tokio::time::timeout(Duration::from_secs(20), channel.recv()).await.expect("echo in time") {
            Some(ChannelEvent::Data(bytes)) => assert_eq!(bytes.len(), 1),
            other => panic!("unexpected {other:?}"),
        }
        let ms = u32::try_from(tap.elapsed().as_millis()).unwrap_or(u32::MAX);
        echo_ms.push(ms);
        meter.record(ms, "loopback", tag, start.elapsed());
        tokio::time::sleep(KEY_GAP).await;
    }
    let final_path = *connected.path.borrow();
    connected.link.close("done");
    assert_eq!(path, want, "the probe rides the path it names");
    assert_eq!(final_path, want, "and stays on it while typing");

    let snapshot = meter.snapshot();
    let paint = snapshot.tags.first().map(|tag| serde_json::to_value(tag).unwrap());
    serde_json::json!({
        "path": tag,
        "device": std::env::var("KEY_GLASS_DEVICE").unwrap_or_else(|_| "loopback-rust".to_owned()),
        "keys": keys,
        "echo": Summary::of(&echo_ms),
        "paint": paint,
        "spikes": snapshot.spike_count,
    })
}

fn path_tag(path: LinkPath) -> &'static str {
    match path {
        LinkPath::Direct => "direct",
        LinkPath::HttpsRelay => "https-relay",
        _ => "other",
    }
}

fn keys() -> usize {
    std::env::var("KEY_GLASS_KEYS").ok().and_then(|v| v.parse().ok()).unwrap_or(KEYS)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn key_to_glass_lan_direct() {
    let line = probe(false, keys()).await;
    println!("KEY_GLASS {line}");
    assert_eq!(line["echo"]["n"], keys());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn key_to_glass_relay() {
    let line = probe(true, keys()).await;
    println!("KEY_GLASS {line}");
    assert_eq!(line["echo"]["n"], keys());
}
