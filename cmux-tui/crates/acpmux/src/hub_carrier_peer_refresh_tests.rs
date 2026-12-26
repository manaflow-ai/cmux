#![cfg(acpmux_tests_rest)]
//! A machine that joined after this one's Register answer was minted is admitted at once: its
//! circuit asks the platform for the peers again instead of being refused until this machine
//! re-registers (own-machine parity r11b: every port call refused "not one of this person's
//! machines" for the whole run). A key the platform still does not list stays refused.

use std::sync::atomic::{AtomicU64, Ordering};

use super::peers::Dialer;
use super::*;

/// A Register source whose peers are whatever the test puts in, counting its asks.
struct Peers {
    peers: Mutex<Vec<String>>,
    web_peers: Vec<String>,
    asks: AtomicU64,
}

impl Peers {
    fn answer(&self) -> CarrierAnswer {
        let peers = self.peers.lock().unwrap().clone();
        serde_json::from_value(serde_json::json!({
            "relay": "relay+do://relay.example", "slot": "s", "ticket": "t", "peers": peers,
            "web_peers": self.web_peers,
        }))
        .unwrap()
    }
}

#[async_trait]
impl Tickets for Peers {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        self.asks.fetch_add(1, Ordering::SeqCst);
        Ok(self.answer())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("no connect here".into())
    }
}

fn b64(key: &[u8; 32]) -> String {
    base64::engine::general_purpose::STANDARD.encode(key)
}

fn carrier(first: &[[u8; 32]]) -> (Arc<HubCarrier>, Arc<Peers>) {
    carrier_with(first, &[])
}

fn carrier_with(first: &[[u8; 32]], web: &[[u8; 32]]) -> (Arc<HubCarrier>, Arc<Peers>) {
    let web_peers = web.iter().map(b64).collect();
    let peers = Mutex::new(first.iter().map(b64).collect());
    let source = Arc::new(Peers { peers, web_peers, asks: AtomicU64::new(0) });
    let carrier = HubCarrier::new(source.clone(), [7u8; 32], Timings::default());
    set_allowed(&carrier.allowed, &source.answer(), Instant::now());
    (carrier, source)
}

#[tokio::test]
async fn a_machine_that_joined_after_the_register_answer_is_admitted() {
    let (early, late) = ([1u8; 32], [2u8; 32]);
    let (carrier, source) = carrier(&[early]);
    assert!(carrier.admits(&early).await);
    assert_eq!(source.asks.load(Ordering::SeqCst), 0, "a listed key asked the platform");

    // The late machine registers: the platform lists it now, this carrier's answer does not.
    source.peers.lock().unwrap().push(b64(&late));
    assert!(carrier.admits(&late).await, "a machine the platform lists now was refused");
    assert_eq!(source.asks.load(Ordering::SeqCst), 1);
    assert_eq!(carrier.registered_peers().len(), 2);
    // Admitted from the refreshed set from then on, with no further ask.
    assert!(carrier.admits(&late).await);
    assert_eq!(source.asks.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_key_the_platform_never_lists_is_refused_and_asks_at_most_once_per_interval() {
    let (carrier, source) = carrier(&[[1u8; 32]]);
    let stranger = [9u8; 32];
    for _ in 0..20 {
        assert!(!carrier.admits(&stranger).await, "an unlisted key was admitted");
    }
    let asks = source.asks.load(Ordering::SeqCst);
    assert_eq!(asks, 1, "refused circuits asked the platform each time");
    assert!(carrier.admits(&[1u8; 32]).await, "the refresh lost a listed key");
}

/// Whether a circuit that came `via` and proved `key` passes the handshake, and as whose.
async fn proves(carrier: &Arc<HubCarrier>, via: NetworkPeer, key: [u8; 32]) -> Option<Dialer> {
    let keys = PeerKeys { carrier: carrier.clone(), via, proved: Mutex::new(None) };
    let request = AuthRequest {
        mode: AuthKind::Enrolled,
        invitation_id: None,
        grant: None,
        connection_attempt: ConnectionAttemptId([0; 16]),
        device_public_key: key,
        device_name: "Browser".into(),
        session: SessionId([0; 16]),
        lane: Lane::Control,
        lanes: vec![Lane::Control],
        generation: 0,
        inbound: InboundAuthEvidence::Network(via),
    };
    let granted = keys.authorize(request).await.is_ok();
    let proved = keys.proved.lock().unwrap().map(|(_, dialer)| dialer);
    assert_eq!(granted, proved.is_some());
    proved
}

/// A browser's key is a browser's, over the relay and no other way; a machine's stays a machine's
/// even when the platform names it as both.
#[tokio::test]
async fn a_browser_is_no_machine_and_comes_by_the_relay_only() {
    let (machine, browser) = ([1u8; 32], [2u8; 32]);
    let (carrier, _source) = carrier_with(&[machine], &[browser, machine]);
    assert!(!carrier.admits(&browser).await, "a browser passed for a machine");
    assert_eq!(carrier.registered_peers(), vec![b64(&machine)]);
    assert_eq!(proves(&carrier, NetworkPeer::Relay, browser).await, Some(Dialer::Browser));
    for via in [NetworkPeer::Tcp, NetworkPeer::Tls, NetworkPeer::Iroh] {
        assert_eq!(proves(&carrier, via, browser).await, None, "{via:?}");
    }
    for via in [NetworkPeer::Relay, NetworkPeer::Tcp, NetworkPeer::Iroh] {
        assert_eq!(proves(&carrier, via, machine).await, Some(Dialer::Machine), "{via:?}");
    }
}

/// A machine passes on the last answer; a browser on one asked for after its circuit came.
#[tokio::test]
async fn a_browser_is_let_in_by_an_answer_asked_for_it() {
    let browser = [2u8; 32];
    let (carrier, source) = carrier_with(&[[1u8; 32]], &[browser]);
    for asks in 1..=3 {
        assert_eq!(proves(&carrier, NetworkPeer::Relay, browser).await, Some(Dialer::Browser));
        assert_eq!(source.asks.load(Ordering::SeqCst), asks, "an old answer let a browser in");
    }
}

/// An answer that was asked for earlier and comes later does not bring a revoked browser back.
#[tokio::test]
async fn a_late_answer_does_not_replace_a_newer_one() {
    let browser = [2u8; 32];
    let (carrier, source) = carrier_with(&[], &[browser]);
    let (early, late) = (source.answer(), Instant::now());
    let none: CarrierAnswer = serde_json::from_value(serde_json::json!({
        "relay": "relay+do://relay.example", "slot": "s", "ticket": "t", "peers": [],
    }))
    .unwrap();
    set_allowed(&carrier.allowed, &none, late + Duration::from_millis(5));
    set_allowed(&carrier.allowed, &early, late);
    assert_eq!(carrier.listed(&browser), None);
}
