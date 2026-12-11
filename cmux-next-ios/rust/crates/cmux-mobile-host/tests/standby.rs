//! The standby helper against a stand-in service (PROTOCOL.md "Starting cmux from a phone"): it opens
//! the standby socket signed with the standby key and no Stack token, starts the app for a paired
//! phone's signed wake, and refuses a forged one without starting anything.
#![allow(clippy::result_large_err)] // tungstenite's handshake callback signature

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use cmux_mobile_host::standby::{StandbyConfig, StandbyKey, StandbyPhone, standby_message, wake_message};
use cmux_mobile_host::standby_helper::Launcher;
use futures_util::{SinkExt, StreamExt};
use ring::signature::KeyPair;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};

const MAC: &str = "11111111-2222-3333-4444-555555555555";
const PHONE: &str = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn key_pair() -> ring::signature::EcdsaKeyPair {
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = ring::signature::EcdsaKeyPair::generate_pkcs8(
        &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
        &rng,
    )
    .unwrap();
    ring::signature::EcdsaKeyPair::from_pkcs8(
        &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
        pkcs8.as_ref(),
        &rng,
    )
    .unwrap()
}

fn now_ms() -> i64 {
    i64::try_from(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis())
        .unwrap()
}

/// A wake for `PHONE`, signed by `signer` (the phone's own key, or anyone else's).
fn wake(signer: &ring::signature::EcdsaKeyPair, nonce: &str) -> serde_json::Value {
    let issued = now_ms();
    let signature =
        signer.sign(&ring::rand::SystemRandom::new(), &wake_message(MAC, PHONE, issued, nonce)).unwrap();
    serde_json::json!({ "phoneDeviceId": PHONE, "issuedAtMs": issued, "nonce": nonce, "signature": hex(signature.as_ref()) })
}

#[derive(Default)]
struct CountingLauncher {
    opens: AtomicUsize,
}

impl Launcher for CountingLauncher {
    fn running(&self, _app: &Path) -> bool {
        false
    }

    fn open(&self, _app: &Path) -> Result<(), String> {
        self.opens.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

/// What the stand-in service saw on the upgrade.
#[derive(Debug)]
struct Upgrade {
    path: String,
    standby: Option<String>,
    authorization: Option<String>,
}

#[tokio::test]
async fn the_helper_starts_the_app_for_a_paired_phone_and_refuses_a_forged_wake() {
    let folder = tempfile::tempdir().unwrap();
    let dir = folder.path().join("cmux-mobile-standby/com.example.app");
    let app = folder.path().join("Example.app");
    std::fs::create_dir_all(app.join("Contents")).unwrap();
    std::fs::write(app.join("Contents/Info.plist"), "<plist/>").unwrap();
    let standby = StandbyKey::load_or_create(&dir).unwrap();
    let phone = key_pair();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    StandbyConfig {
        version: 1,
        base_url: base_url.clone(),
        build_space: None,
        device_id: MAC.into(),
        app: app.to_string_lossy().into_owned(),
        phones: vec![StandbyPhone {
            id: PHONE.into(),
            name: "Test iPhone".into(),
            identity_key: hex(phone.public_key().as_ref()),
        }],
    }
    .write(&dir)
    .unwrap();

    let (upgrades_tx, mut upgrades) = tokio::sync::mpsc::unbounded_channel::<Upgrade>();
    let (results_tx, mut results) = tokio::sync::mpsc::unbounded_channel::<serde_json::Value>();
    let forger = key_pair();
    let good = wake(&phone, &format!("{:032x}", 1));
    let forged = wake(&forger, &format!("{:032x}", 2));
    tokio::spawn(async move {
        let Ok((stream, _)) = listener.accept().await else { return };
        let check = move |request: &Request, response: Response| -> Result<Response, ErrorResponse> {
            let header =
                |name: &str| request.headers().get(name).and_then(|v| v.to_str().ok()).map(str::to_owned);
            upgrades_tx
                .send(Upgrade {
                    path: request.uri().to_string(),
                    standby: header("x-cmux-standby"),
                    authorization: header("authorization"),
                })
                .unwrap();
            Ok(response)
        };
        let socket = tokio_tungstenite::accept_hdr_async(stream, check).await.unwrap();
        let (mut sink, mut source) = socket.split();
        sink.send(Message::Text(r#"{"type":"standby_hello"}"#.into())).await.unwrap();
        for (id, request) in [("w1", good), ("w2", forged)] {
            let frame = serde_json::json!({ "type": "wake", "id": id, "request": request });
            sink.send(Message::Text(frame.to_string().into())).await.unwrap();
            loop {
                let Some(Ok(message)) = source.next().await else { return };
                let Message::Text(text) = message else { continue };
                if text.as_str() == "ping" {
                    continue;
                }
                results_tx.send(serde_json::from_str(text.as_str()).unwrap()).unwrap();
                break;
            }
        }
        // Hold the socket until the test ends.
        while source.next().await.is_some() {}
    });

    let launcher = Arc::new(CountingLauncher::default());
    let helper = tokio::spawn(cmux_mobile_host::standby_helper::run(dir.clone(), launcher.clone()));

    let upgrade = tokio::time::timeout(Duration::from_secs(10), upgrades.recv()).await.unwrap().unwrap();
    assert_eq!(upgrade.path, format!("/v1/standby?deviceId={MAC}"));
    assert_eq!(upgrade.authorization, None, "the helper holds no Stack token and sends none");
    let header = upgrade.standby.expect("the standby header");
    let mut parts = header.split(' ');
    assert_eq!(parts.next(), Some("v1"));
    let issued: i64 = parts.next().unwrap().parse().unwrap();
    let signature = parts.next().unwrap();
    assert!((now_ms() - issued).abs() < 10_000, "a fresh issuedAtMs");
    assert!(
        cmux_mobile_host::pairing::verify(
            &standby.public_hex(),
            &standby_message(MAC, "", issued),
            signature
        ),
        "the header is signed with the standby key over the documented bytes"
    );

    let first = tokio::time::timeout(Duration::from_secs(10), results.recv()).await.unwrap().unwrap();
    assert_eq!(
        first,
        serde_json::json!({ "type": "wake_result", "id": "w1", "result": "starting", "reason": null })
    );
    assert_eq!(launcher.opens.load(Ordering::SeqCst), 1, "a paired phone's wake starts the app");

    let second = tokio::time::timeout(Duration::from_secs(10), results.recv()).await.unwrap().unwrap();
    assert_eq!(
        second,
        serde_json::json!({ "type": "wake_result", "id": "w2", "result": "refused", "reason": "bad_signature" })
    );
    assert_eq!(launcher.opens.load(Ordering::SeqCst), 1, "a forged wake starts nothing");

    let log = std::fs::read_to_string(dir.join("wakes.jsonl")).unwrap();
    let lines: Vec<serde_json::Value> = log.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["result"], "starting");
    assert_eq!(lines[0]["name"], "Test iPhone");
    assert_eq!(lines[1]["reason"], "bad_signature");
    helper.abort();
}

#[tokio::test]
async fn the_helper_stays_off_the_network_while_the_setting_is_off() {
    let folder = tempfile::tempdir().unwrap();
    let dir = folder.path().join("cmux-mobile-standby/com.example.app");
    // A key with no standby.json (the setting was turned off, or never on): the helper never dials.
    StandbyKey::load_or_create(&dir).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let launcher = Arc::new(CountingLauncher::default());
    let helper = tokio::spawn(cmux_mobile_host::standby_helper::run(dir.clone(), launcher));
    let accepted = tokio::time::timeout(Duration::from_millis(1500), listener.accept()).await;
    assert!(accepted.is_err(), "no socket while standby.json is absent");
    helper.abort();
}
