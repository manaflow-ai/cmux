#![cfg(acpmux_tests_rest)]
//! A machine that joined after this one's Register answer was minted is admitted at once: its
//! circuit asks the platform for the peers again instead of being refused until this machine
//! re-registers (own-machine parity r11b: every port call refused "not one of this person's
//! machines" for the whole run). A key the platform still does not list stays refused.

use std::sync::atomic::{AtomicU64, Ordering};

use super::*;

/// A Register source whose peers are whatever the test puts in, counting its asks.
struct Peers {
    peers: Mutex<Vec<String>>,
    asks: AtomicU64,
}

#[async_trait]
impl Tickets for Peers {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        self.asks.fetch_add(1, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(20)).await;
        let peers = self.peers.lock().unwrap().clone();
        serde_json::from_value(serde_json::json!({
            "relay": "relay+do://relay.example", "slot": "s", "ticket": "t", "peers": peers,
        }))
        .map_err(|e| e.to_string())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("no connect here".into())
    }
}

fn b64(key: &[u8; 32]) -> String {
    base64::engine::general_purpose::STANDARD.encode(key)
}

fn answer(peers: &[String]) -> CarrierAnswer {
    serde_json::from_value(serde_json::json!({
        "relay": "relay+do://relay.example", "slot": "s", "ticket": "t", "peers": peers,
    }))
    .unwrap()
}

fn carrier(first: &[[u8; 32]]) -> (Arc<HubCarrier>, Arc<Peers>) {
    let peers = Mutex::new(first.iter().map(b64).collect());
    let source = Arc::new(Peers { peers, asks: AtomicU64::new(0) });
    let carrier = HubCarrier::new(source.clone(), [7u8; 32], Timings::default());
    carrier.allowed.set(&answer(&source.peers.lock().unwrap()), Asked::now());
    (carrier, source)
}

#[tokio::test]
async fn a_machine_that_joined_after_the_register_answer_is_admitted() {
    let (early, late) = ([1u8; 32], [2u8; 32]);
    let (carrier, source) = carrier(&[early]);
    assert!(carrier.admits(&early).await.is_some());
    assert_eq!(source.asks.load(Ordering::SeqCst), 1, "a listed key was not asked about");

    // The late machine registers: the platform lists it now, this carrier's answer does not.
    source.peers.lock().unwrap().push(b64(&late));
    assert!(carrier.admits(&late).await.is_some(), "a machine the platform lists now was refused");
    assert_eq!(source.asks.load(Ordering::SeqCst), 2);
    assert_eq!(carrier.registered_peers().len(), 2);
}

/// Circuits that arrive while an ask runs share the next one, and an answer to an earlier ask
/// that comes late never replaces a later one.
#[tokio::test]
async fn circuits_that_arrive_together_share_an_ask_and_a_late_answer_is_left() {
    let key = [1u8; 32];
    let (carrier, source) = carrier(&[key]);
    let before = Asked::now();
    let all = (0..20).map(|_| carrier.admits(&key));
    assert!(futures::future::join_all(all).await.iter().all(Option::is_some));
    let asks = source.asks.load(Ordering::SeqCst);
    assert!(asks <= 2, "{asks} asks for circuits that arrived together");

    carrier.allowed.set(&answer(&[]), before);
    assert_eq!(carrier.registered_peers().len(), 1, "an older answer replaced a newer one");
}

/// With no answer from the platform, the last one admits for the lapse and no longer, unless
/// this machine keeps its links through an outage. A key it did not list is refused.
#[tokio::test]
async fn the_last_answer_stands_in_for_the_lapse_only() {
    struct Down;
    #[async_trait]
    impl Tickets for Down {
        async fn register(&self) -> Result<CarrierAnswer, String> {
            std::future::pending().await
        }
        async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
            Err("down".into())
        }
    }
    let timings = Timings {
        lapse: Duration::from_millis(600),
        handshake: Duration::from_millis(200),
        ..Timings::default()
    };
    let carrier = HubCarrier::new(Arc::new(Down), [7u8; 32], timings);
    let key = [1u8; 32];
    carrier.allowed.set(&answer(&[b64(&key)]), Asked::now());
    assert!(carrier.admits(&key).await.is_some(), "a short outage refused a listed machine");
    assert!(carrier.admits(&[9u8; 32]).await.is_none());
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert!(carrier.admits(&key).await.is_none(), "an answer past the lapse admitted a machine");
    carrier.keep_through_outages(true);
    assert!(carrier.admits(&key).await.is_some(), "a server's link was refused in an outage");
    assert!(carrier.admits(&[9u8; 32]).await.is_none());
}

#[tokio::test]
async fn a_key_the_platform_never_lists_is_refused_and_asks_at_most_once_per_interval() {
    let (carrier, source) = carrier(&[[1u8; 32]]);
    let stranger = [9u8; 32];
    for _ in 0..20 {
        assert!(carrier.admits(&stranger).await.is_none(), "an unlisted key was admitted");
    }
    let asks = source.asks.load(Ordering::SeqCst);
    assert_eq!(asks, 1, "refused circuits asked the platform each time");
    assert!(carrier.admits(&[1u8; 32]).await.is_some(), "the refresh lost a listed key");
}

/// Each whole read of the hub's address book tells the carrier which machines are left. A
/// sleeping machine is still one of them, and a hub that does not name the sleeping ones says
/// nothing about a missing one.
#[tokio::test]
async fn a_read_of_the_address_book_drops_a_removed_machine() {
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let home = tempfile::tempdir().unwrap();
    let store = crate::store::open(&config.store, home.path()).unwrap();
    let hub = crate::hub::Hub::new(config, store);
    let (own, key) = ([7u8; 32], [1u8; 32]);
    let (carrier, _) = carrier(&[key]);
    hub.hub_carrier.set(carrier.clone());
    let read = |awake: &[[u8; 32]], asleep: Option<&[[u8; 32]]>| {
        let book: crate::mesh::AddressBook = serde_json::from_value(serde_json::json!({
            "daemons": awake.iter().map(|key| serde_json::json!({
                "daemonId": b64(key), "host": "far", "user": "person-1",
            })).collect::<Vec<_>>(),
            "asleep": asleep.map(|keys| keys.iter().map(|key| serde_json::json!({
                "daemonId": b64(key), "host": "far", "user": "person-1", "lastSeenAt": 1,
            })).collect::<Vec<_>>()),
        }))
        .unwrap();
        hub.apply_mesh_book(book, "person-1", Some(&b64(&own)));
        carrier.registered_peers().len()
    };
    assert_eq!(read(&[own, key], Some(&[])), 1);
    assert_eq!(read(&[own], Some(&[key])), 1, "a sleeping machine was taken for a removed one");
    assert_eq!(read(&[own], None), 1, "a hub that names no sleeping machine removed one");
    assert_eq!(read(&[own], Some(&[])), 0, "a removed machine is still admitted");
    assert_eq!(read(&[own, key], Some(&[])), 1, "a machine listed again stayed out");
}
