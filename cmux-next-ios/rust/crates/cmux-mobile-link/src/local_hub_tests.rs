use super::*;
use crate::SignalingClient;
use crate::signaling::SignalPayload;

async fn hub(admit: Admit) -> LocalHub {
    LocalHub::bind("127.0.0.1:0".parse().unwrap(), "mac", admit).await.unwrap()
}

#[tokio::test]
async fn forwards_between_phone_and_mac_with_no_worker() {
    let hub = hub(Arc::new(|d: &str| d == "phone")).await;
    let mac = SignalingClient::connect_local(&hub.loopback_url(), hub.secret(), "mac").await.unwrap();
    let addr: SocketAddr = format!("127.0.0.1:{}", hub.port()).parse().unwrap();
    let phone = crate::local::connect_hub(&[addr], "phone").await.unwrap();
    assert!(phone.is_local() && mac.is_local());
    // A wg-init opens a session on the Mac's side (a bye alone would not).
    let init: SignalPayload = serde_json::from_value(json!(
        {"kind":"wg-init","publicKey":"k","endpoints":["192.168.1.4:5"],"overlayIP":"10.77.0.2"}))
    .unwrap();
    phone.send_signal("mac", "s1", init).unwrap();
    let session =
        tokio::time::timeout(std::time::Duration::from_secs(5), mac.next_session()).await.unwrap().unwrap();
    assert_eq!(session.first.from, "phone");
    assert_eq!(session.first.from_user_id.as_deref(), Some(LOCAL_USER));
}

#[tokio::test]
async fn refuses_strangers_and_a_mac_without_the_secret() {
    let hub = hub(Arc::new(|d: &str| d == "phone")).await;
    let addr: SocketAddr = format!("127.0.0.1:{}", hub.port()).parse().unwrap();
    assert!(crate::local::connect_hub(&[addr], "stranger").await.is_err());
    assert!(SignalingClient::connect_local(&hub.loopback_url(), "guess", "mac").await.is_err());
}

// Lockstep (P7 13f): old against new, both ways. "Old" is the wire as it
// was before a field existed: no `hubVersion` in a phone's URL or a hub's
// hello; "new" is this build.

use std::time::Duration;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

type Raw = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<TcpStream>>;

/// A raw socket to the hub, opened as a client of another build would.
async fn raw(hub: &LocalHub, token: &str, query: &str) -> Raw {
    let url = format!("{}/v1/teams/local/signal?{query}", hub.loopback_url());
    let mut request = url.into_client_request().unwrap();
    request.headers_mut().insert("authorization", format!("Bearer {token}").parse().unwrap());
    tokio_tungstenite::connect_async(request).await.unwrap().0
}

/// The next text frame, JSON or not.
async fn next_text(socket: &mut Raw) -> String {
    loop {
        let message =
            tokio::time::timeout(Duration::from_secs(5), socket.next()).await.unwrap().unwrap().unwrap();
        if let Message::Text(text) = message {
            return text.as_str().to_owned();
        }
    }
}

async fn next_json(socket: &mut Raw) -> Value {
    serde_json::from_str(&next_text(socket).await).unwrap()
}

fn wg_init() -> SignalPayload {
    serde_json::from_value(json!(
        {"kind":"wg-init","publicKey":"k","endpoints":["192.168.1.4:5"],"overlayIP":"10.77.0.2"}))
    .unwrap()
}

/// A phone from before `hubVersion` (no `&hubVersion=`, and a hello
/// parser that knows only `you` and `macs`) against this hub: admitted,
/// reads the hello, signals the Mac.
#[tokio::test]
async fn lockstep_old_phone_against_new_hub() {
    #[derive(serde::Deserialize)]
    #[serde(tag = "type", rename_all = "lowercase")]
    enum OldMessage {
        Hello {
            you: String,
            #[serde(default)]
            macs: Vec<crate::signaling::MacPresence>,
        },
    }
    let hub = hub(Arc::new(|d: &str| d == "phone")).await;
    let mut mac = raw(&hub, hub.secret(), "deviceId=mac&hubVersion=1").await;
    let mac_hello = next_json(&mut mac).await;
    assert_eq!(mac_hello[HUB_VERSION_PARAM], json!(HUB_VERSION));
    let mut phone = raw(&hub, "local", "deviceId=phone").await;
    let hello = next_json(&mut phone).await;
    assert_eq!(hello[HUB_VERSION_PARAM], json!(HUB_VERSION));
    let OldMessage::Hello { you, macs } = serde_json::from_value(hello).unwrap();
    assert_eq!((you.as_str(), macs[0].device_id.as_str(), macs[0].online), ("phone", "mac", true));
    let signal = json!({"type":"signal","to":"mac","from":"","sessionId":"s1",
        "payload":{"kind":"bye","reason":"r"}});
    phone.send(Message::Text(signal.to_string().into())).await.unwrap();
    let forwarded = next_json(&mut mac).await;
    assert_eq!((forwarded["from"].as_str(), forwarded["sessionId"].as_str()), (Some("phone"), Some("s1")));
}

/// This phone against a hub from before `hubVersion` (its hello has
/// none) and against this hub: both carry the dial; the phone reads 0
/// from the old one and [`HUB_VERSION`] from this one.
#[tokio::test]
async fn lockstep_new_phone_against_old_and_new_hub() {
    for version in [0, HUB_VERSION] {
        let hub = LocalHub::bind_speaking(
            "127.0.0.1:0".parse().unwrap(),
            "mac",
            Arc::new(|d: &str| d == "phone"),
            version,
        )
        .await
        .unwrap();
        let mac = SignalingClient::connect_local(&hub.loopback_url(), hub.secret(), "mac").await.unwrap();
        let addr: SocketAddr = format!("127.0.0.1:{}", hub.port()).parse().unwrap();
        let phone = crate::local::connect_hub(&[addr], "phone").await.unwrap();
        phone.send_signal("mac", "s1", wg_init()).unwrap();
        let wait = Duration::from_secs(5);
        let session = tokio::time::timeout(wait, mac.next_session()).await.unwrap().unwrap();
        assert_eq!(session.first.from, "phone", "hub version {version}");
        // The Mac's signal back arrives after the hello on the phone's socket.
        mac.send_signal("phone", "s2", wg_init()).unwrap();
        tokio::time::timeout(wait, phone.next_session()).await.unwrap().unwrap();
        assert_eq!(phone.hub_version(), version);
        assert_eq!(mac.hub_version(), version);
    }
}

/// This phone against a Mac with no hub (an older Mac, or the hub off):
/// the hub dial fails at once, well inside its wait, so the phone goes on
/// to the Worker; an older Mac also has no ad, so there is no address.
#[tokio::test]
async fn lockstep_new_phone_against_old_mac_with_no_hub() {
    let closed = {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.local_addr().unwrap()
    };
    let started = std::time::Instant::now();
    assert!(crate::local::connect_hub(&[closed], "phone").await.is_err());
    assert!(crate::local::connect_hub(&[], "phone").await.is_err());
    assert!(started.elapsed() < crate::local::HUB_CONNECT_WAIT / 3, "{:?}", started.elapsed());
}

/// The hub race on the braid carrier: a first address that takes the TCP connect and never
/// answers the upgrade (a black hole) does not hold the phone; the second address starts
/// [`crate::local::ATTEMPT_DELAY`] later and wins, well inside the hub's wait.
#[tokio::test]
async fn a_black_holed_first_address_loses_to_the_next_one() {
    let hub = hub(Arc::new(|d: &str| d == "phone")).await;
    let live: SocketAddr = format!("127.0.0.1:{}", hub.port()).parse().unwrap();
    // Bound and listening, never accepted: the kernel completes the handshake, nothing answers.
    let hole = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dark = hole.local_addr().unwrap();
    let started = std::time::Instant::now();
    let phone = crate::local::connect_hub(&[dark, live], "phone").await.unwrap();
    let took = started.elapsed();
    eprintln!("hub race: black-holed first address, second won in {took:?}");
    assert!(took >= crate::local::ATTEMPT_DELAY, "{took:?}");
    assert!(took < crate::local::HUB_CONNECT_WAIT / 3, "{took:?}");
    drop(phone);
    drop(hole);
}

/// A newer phone's or Mac's messages through this hub: a message type it
/// does not know is ignored (no error, the socket stays up); a `signal`
/// is forwarded with every field it does not know, `from` and
/// `fromUserId` stamped over whatever the sender wrote; and this build's
/// parser reads the forwarded signal.
#[tokio::test]
async fn lockstep_hub_forwards_unknown_fields_and_ignores_unknown_types() {
    let hub = hub(Arc::new(|d: &str| d == "phone")).await;
    let mut mac = raw(&hub, hub.secret(), "deviceId=mac&hubVersion=1").await;
    next_json(&mut mac).await;
    let mut phone = raw(&hub, "local", "deviceId=phone&hubVersion=99&future=1").await;
    next_json(&mut phone).await;
    for unknown in [
        json!({"type":"future","x":1}),
        json!({"type":"link_stat","path":"wifi"}),
        json!({"type":"mailbox_ack","results":[]}),
    ] {
        phone.send(Message::Text(unknown.to_string().into())).await.unwrap();
    }
    let signal = json!({"type":"signal","to":"mac","from":"forged","fromUserId":"forged","sessionId":"s1",
        "trace":"t1","payload":{"kind":"wg-init","publicKey":"k","endpoints":[],"overlayIP":"10.77.0.2",
        "version":9,"future":{"a":1}}});
    phone.send(Message::Text(signal.to_string().into())).await.unwrap();
    let forwarded = next_json(&mut mac).await;
    assert_eq!(forwarded["trace"], "t1");
    assert_eq!(forwarded["payload"]["future"], json!({"a":1}));
    assert_eq!(
        (forwarded["from"].as_str(), forwarded["fromUserId"].as_str()),
        (Some("phone"), Some(LOCAL_USER))
    );
    let parsed: crate::signaling::SignalMessage = serde_json::from_value(forwarded).unwrap();
    assert!(matches!(
        parsed,
        crate::signaling::SignalMessage::Signal(ref e)
            if matches!(e.payload, SignalPayload::WgInit { version: 9, .. })
    ));
    // Nothing came back for the unknown types: the next frame is the pong.
    phone.send(Message::Text(APP_PING.into())).await.unwrap();
    assert_eq!(next_text(&mut phone).await, APP_PONG);
}

/// A phone with no local support against a Mac that runs a hub: it never
/// browses and dials through the Worker as before; the Mac's hub socket
/// beside its Worker socket takes nothing from it. (A second hub stands
/// in for the Worker: it is the same wire.)
#[tokio::test]
async fn lockstep_old_phone_without_local_dials_a_new_mac_through_the_worker() {
    let worker = hub(Arc::new(|d: &str| d == "phone")).await;
    let local = hub(Arc::new(|d: &str| d == "phone")).await;
    let mac_worker =
        SignalingClient::connect(&worker.loopback_url(), worker.secret(), "local", "mac").await.unwrap();
    let mac_local =
        SignalingClient::connect_local(&local.loopback_url(), local.secret(), "mac").await.unwrap();
    assert!(!mac_worker.is_local() && mac_local.is_local());
    let phone = SignalingClient::connect(&worker.loopback_url(), "local", "local", "phone").await.unwrap();
    phone.send_signal("mac", "s1", wg_init()).unwrap();
    let session =
        tokio::time::timeout(Duration::from_secs(5), mac_worker.next_session()).await.unwrap().unwrap();
    assert_eq!(session.first.from, "phone");
    assert!(tokio::time::timeout(Duration::from_millis(300), mac_local.next_session()).await.is_err());
    assert_eq!(phone.hub_version(), HUB_VERSION, "the stand-in Worker is a hub");
}
