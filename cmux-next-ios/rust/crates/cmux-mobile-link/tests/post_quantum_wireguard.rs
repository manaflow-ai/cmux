//! The phone↔Mac WireGuard tunnel takes an ML-KEM-1024 preshared key (dial/wireguard_pq.rs,
//! PROTOCOL.md "Post-quantum key exchange"): the phone offers its key in `wg-init`, the Mac answers
//! with a ciphertext in `wg-resp`, and the link carries data with both sides' tunnels keyed by
//! X25519 and ML-KEM. An older phone (no `pqKey`) still links, classically, as before.

use std::time::Duration;

use base64::Engine as _;
use bytes::Bytes;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};

fn options() -> DialOptions {
    DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() }
}

fn spawn_echo_mac(mac: SignalingClient) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(session) = mac.next_session().await {
            let first = session.first;
            let events = SessionEvents {
                backend: mac.events(),
                session_id: first.session_id.clone(),
                session: session.events,
            };
            let mac = mac.clone();
            tokio::spawn(async move {
                let connected = dial::answer(&mac, first, events, &options(), LinkConfig::default())
                    .await
                    .expect("answer");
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
    })
}

/// Dials the Mac over WireGuard, echoes 64 KiB through the link, and returns what signaling carried.
async fn link_and_echo(fake: FakeOptions) -> Vec<serde_json::Value> {
    let server = FakeSignaling::start(fake).await;
    let (phone_id, mac_id) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    let _mac = spawn_echo_mac(mac);
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &options(), LinkConfig::default())
            .await
            .expect("dial");
    let mut channel = connected.link.open("echo", serde_json::json!({})).await.unwrap();
    let payload: Vec<u8> = (0..65_536u32).map(|i| (i % 251) as u8).collect();
    channel.send(Bytes::from(payload.clone())).await.unwrap();
    let mut echoed = Vec::new();
    while echoed.len() < payload.len() {
        match tokio::time::timeout(Duration::from_secs(20), channel.recv()).await.expect("echo in time") {
            Some(ChannelEvent::Data(bytes)) => echoed.extend_from_slice(&bytes),
            other => panic!("unexpected {other:?}"),
        }
    }
    assert_eq!(echoed, payload);
    connected.link.close("done");
    server.signals()
}

fn payload<'a>(signals: &'a [serde_json::Value], kind: &str) -> &'a serde_json::Value {
    signals.iter().find(|s| s["kind"] == kind).unwrap_or_else(|| panic!("no {kind} in {signals:?}"))
}

fn decoded_len(value: &serde_json::Value) -> usize {
    base64::engine::general_purpose::STANDARD
        .decode(value.as_str().expect("base64 text"))
        .expect("base64")
        .len()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_tunnel_is_keyed_by_ml_kem_1024_as_well_as_x25519() {
    let signals = link_and_echo(FakeOptions::default()).await;
    assert_eq!(
        decoded_len(&payload(&signals, "wg-init")["pqKey"]),
        1568,
        "the phone offers an ML-KEM-1024 key"
    );
    assert_eq!(
        decoded_len(&payload(&signals, "wg-resp")["pqCiphertext"]),
        1568,
        "the Mac answers a ciphertext"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_older_phone_without_an_ml_kem_key_still_links_classically() {
    let signals = link_and_echo(FakeOptions { strip_pq_key: true, ..FakeOptions::default() }).await;
    assert!(payload(&signals, "wg-init").get("pqKey").is_none());
    assert!(payload(&signals, "wg-resp").get("pqCiphertext").is_none(), "no ciphertext without a key");
}
