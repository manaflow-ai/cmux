//! RFD 0229 Next 3: one key-to-glass harness for every PR on the phone's typing path, run over
//! LAN direct and over a relay, printing one JSON line per path:
//!
//! `KEY_GLASS {"path":"direct","device":"loopback-rust","keys":200,"echo":{n,p50,p95,p99,max}}`
//!
//! Each key is a one-byte send on an echo channel, timed from its "tap" to its echo's bytes.
//! On this Rust leg the paint is the echo's arrival (no frame); `KEY_GLASS_DEVICE` names the
//! device a line came from.
//!
//! This is the probe ported to the 2026-11-22 link (#73277 put `cmux-mobile-link` back there):
//! that link has no HTTPS relay, `key_echo` or `key_paint`, so the relay leg rides its TURN
//! relay (`relay_only` through the crate's test TURN server, path `turn`) and the echo summary
//! is computed here. The line keeps its shape for the nightly workflow (two lines, `echo.n`).
//!
//! The test always runs (it asserts the probe works and the relay is the path it says); the
//! numbers are the output, not a gate, so a slow runner does not fail it.

use std::time::{Duration, Instant};

use bytes::Bytes;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling, TestTurn};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, LinkPath, SignalingClient, TransportKind};

/// Keys typed per path (`KEY_GLASS_KEYS` overrides).
const KEYS: usize = 200;
/// Between keys: a fast typist.
const KEY_GAP: Duration = Duration::from_millis(15);

fn options() -> DialOptions {
    DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() }
}

/// A Mac that echoes every channel, as the terminal echoes a typed key.
fn spawn_echo_mac(mac: SignalingClient) {
    tokio::spawn(async move {
        while let Some(session) = mac.next_session().await {
            let events = SessionEvents {
                backend: mac.events(),
                session_id: session.first.session_id.clone(),
                session: session.events,
            };
            let mac = mac.clone();
            tokio::spawn(async move {
                let Ok(connected) =
                    dial::answer(&mac, session.first, events, &options(), LinkConfig::default()).await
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

/// p50/p95/p99/max of the echo times, nearest rank.
fn summary(ms: &[u32]) -> serde_json::Value {
    let mut sorted = ms.to_vec();
    sorted.sort_unstable();
    let rank = |q: f64| -> u32 {
        if sorted.is_empty() {
            return 0;
        }
        let i = ((q * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len()) - 1;
        sorted[i]
    };
    serde_json::json!({
        "n": sorted.len(),
        "p50": rank(0.50),
        "p95": rank(0.95),
        "p99": rank(0.99),
        "max": sorted.last().copied().unwrap_or(0),
    })
}

/// Dial (through TURN only when asked), type `keys` keys, return the JSON line.
async fn probe(relay: bool, keys: usize) -> serde_json::Value {
    let turn = if relay { Some(TestTurn::start().await) } else { None };
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    spawn_echo_mac(mac);
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let dial_options = match &turn {
        Some(turn) => DialOptions {
            relay_only: true,
            ice_servers: vec![turn.ice.clone()],
            turn_tls_roots: Some(std::sync::Arc::clone(&turn.roots)),
            ..options()
        },
        None => options(),
    };
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &dial_options, LinkConfig::default())
            .await
            .expect("dial");
    let mut channel = connected.link.open("echo", serde_json::json!({})).await.unwrap();
    // One warm-up key: the first send opens the channel's stream.
    channel.send(Bytes::from_static(b"w")).await.unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(20), channel.recv()).await.expect("warm-up echo");
    let path = *connected.path.borrow();
    let want = if relay { LinkPath::Turn } else { LinkPath::Direct };

    let mut echo_ms = Vec::with_capacity(keys);
    for i in 0..keys {
        let tap = Instant::now();
        channel.send(Bytes::from(vec![b'a' + (i % 26) as u8])).await.unwrap();
        match tokio::time::timeout(Duration::from_secs(20), channel.recv()).await.expect("echo in time") {
            Some(ChannelEvent::Data(bytes)) => assert_eq!(bytes.len(), 1),
            other => panic!("unexpected {other:?}"),
        }
        echo_ms.push(u32::try_from(tap.elapsed().as_millis()).unwrap_or(u32::MAX));
        tokio::time::sleep(KEY_GAP).await;
    }
    let final_path = *connected.path.borrow();
    connected.link.close("done");
    assert_eq!(path, want, "the probe rides the path it names");
    assert_eq!(final_path, want, "and stays on it while typing");

    serde_json::json!({
        "path": path.as_str(),
        "device": std::env::var("KEY_GLASS_DEVICE").unwrap_or_else(|_| "loopback-rust".to_owned()),
        "keys": keys,
        "echo": summary(&echo_ms),
    })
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
