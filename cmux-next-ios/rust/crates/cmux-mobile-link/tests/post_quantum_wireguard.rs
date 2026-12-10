//! The phone↔Mac WireGuard tunnel takes an ML-KEM-1024 preshared key (dial/wireguard_pq.rs,
//! PROTOCOL.md "Post-quantum key exchange"): the phone offers its key in `wg-init`, the Mac answers
//! with a ciphertext in `wg-resp`, and the link carries data with both sides' tunnels keyed by
//! X25519 and ML-KEM. An older phone or Mac still links, classically, as before; an answer stripped
//! or changed in flight never links.

use std::time::Duration;

use base64::Engine as _;
use bytes::Bytes;
use cmux_mobile_link::dial::{self, SessionEvents};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};

fn options() -> DialOptions {
    DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() }
}

/// A build from before the exchange: it offers no key and ignores a phone's.
fn older() -> DialOptions {
    DialOptions { wg_pq: false, ..options() }
}

fn spawn_echo_mac(mac: SignalingClient, mac_options: DialOptions) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(session) = mac.next_session().await {
            let first = session.first;
            // rustfmt would move the struct-literal-ok comment off the literal's opening line.
            #[rustfmt::skip]
            let events = SessionEvents { // struct-literal-ok: the answer's receivers, as hybrid.rs builds them
                backend: mac.events(),
                session_id: first.session_id.clone(),
                session: session.events,
            };
            let mac = mac.clone();
            let mac_options = mac_options.clone();
            tokio::spawn(async move {
                let Ok(connected) =
                    dial::answer(&mac, first, events, &mac_options, LinkConfig::default()).await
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
    })
}

/// Links, echoes 64 KiB through the link, and returns what signaling carried.
async fn link_and_echo(
    fake: FakeOptions,
    phone_options: DialOptions,
    mac_options: DialOptions,
) -> Vec<serde_json::Value> {
    let server = FakeSignaling::start(fake).await;
    let (phone_id, mac_id) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    spawn_echo_mac(mac, mac_options);
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let connected =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default())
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

/// Whether the phone's dial through `fake` fails (in 8 s) instead of linking.
async fn dial_fails(fake: FakeOptions) -> bool {
    let server = FakeSignaling::start(fake).await;
    let (phone_id, mac_id) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    spawn_echo_mac(mac, options());
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    let phone_options = DialOptions { timeout: Duration::from_secs(8), ..options() };
    let dialed =
        dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default()).await;
    assert!(payload(&server.signals(), "wg-init").get("pqKey").is_some());
    dialed.is_err()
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
    let signals = link_and_echo(FakeOptions::default(), options(), options()).await;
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
    let signals = link_and_echo(FakeOptions::default(), older(), options()).await;
    assert!(payload(&signals, "wg-init").get("pqKey").is_none());
    assert!(payload(&signals, "wg-resp").get("pqCiphertext").is_none(), "no ciphertext without a key");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_older_mac_that_ignores_the_key_still_links_classically() {
    let signals = link_and_echo(FakeOptions::default(), options(), older()).await;
    assert!(payload(&signals, "wg-init").get("pqKey").is_some(), "the phone still offers its key");
    assert!(payload(&signals, "wg-resp").get("pqCiphertext").is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_key_stripped_in_flight_links_classically() {
    // The Mac sees no key, as from an older phone: what an active attacker on signaling can still
    // do until the phone's proof covers the tunnel (PROTOCOL.md "Post-quantum key exchange", Scope).
    let fake = FakeOptions { strip_pq_key: true, ..FakeOptions::default() };
    let signals = link_and_echo(fake, options(), options()).await;
    assert!(payload(&signals, "wg-init").get("pqKey").is_none());
    assert!(payload(&signals, "wg-resp").get("pqCiphertext").is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_ciphertext_stripped_in_flight_never_links() {
    // The Mac keyed its tunnel with ML-KEM; a phone that got no ciphertext keys its tunnel without
    // it, so the handshake fails: stripping the answer cannot downgrade a new pair.
    assert!(dial_fails(FakeOptions { strip_pq_ciphertext: true, ..FakeOptions::default() }).await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_ciphertext_changed_in_flight_never_links() {
    // The two sides derive different preshared keys, so WireGuard's handshake fails.
    assert!(dial_fails(FakeOptions { tamper_pq_ciphertext: true, ..FakeOptions::default() }).await);
}

/// Links once with ML-KEM through one fake signaling server (both sides keep `pins`), then dials again
/// through a second server that strips `pqKey`: whether that second dial is refused.
async fn stripped_after_an_ml_kem_link(phone_pins: bool, mac_pins: bool) -> bool {
    use cmux_mobile_link::dial::pq_pins::PqPins;
    use std::sync::Arc;
    let (phone_id, mac_id) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
    let phone_record = Arc::new(PqPins::in_memory());
    let mac_record = Arc::new(PqPins::in_memory());
    let phone_options = DialOptions {
        pq_pins: phone_pins.then(|| Arc::clone(&phone_record)),
        timeout: Duration::from_secs(8),
        ..options()
    };
    let mac_options = DialOptions { pq_pins: mac_pins.then(|| Arc::clone(&mac_record)), ..options() };
    for (round, fake) in
        [FakeOptions::default(), FakeOptions { strip_pq_key: true, ..FakeOptions::default() }]
            .into_iter()
            .enumerate()
    {
        let server = FakeSignaling::start(fake).await;
        let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
        let echo = spawn_echo_mac(mac, mac_options.clone());
        let phone =
            SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
        let dialed =
            dial::connect(&phone, &mac_id, TransportKind::WireGuard, &phone_options, LinkConfig::default())
                .await;
        echo.abort();
        match (round, dialed) {
            (0, Ok(connected)) => {
                assert!(payload(&server.signals(), "wg-resp").get("pqCiphertext").is_some());
                connected.link.close("done");
            }
            (0, Err(error)) => panic!("the first, ML-KEM link failed: {error:?}"),
            (_, Ok(connected)) => {
                connected.link.close("done");
                return false;
            }
            (_, Err(_)) => return true,
        }
    }
    unreachable!()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_phone_that_linked_with_ml_kem_refuses_a_stripped_key_later() {
    // The Mac keeps no record (an older Mac build's store, say); the phone's record alone refuses.
    assert!(stripped_after_an_ml_kem_link(true, false).await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_mac_that_linked_with_ml_kem_refuses_a_stripped_key_later() {
    assert!(stripped_after_an_ml_kem_link(false, true).await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_a_record_a_stripped_key_still_links_classically() {
    // What PROTOCOL.md's Scope note describes for a pair with no record (a first link, or an older build).
    assert!(!stripped_after_an_ml_kem_link(false, false).await);
}
