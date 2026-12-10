//! A circuit's relay authentications take the Connect ticket in hand; only a retry asks the
//! platform. Before, each dial's second authentication (its Connect) asked afresh.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use super::*;
use crate::hub_carrier::tickets::TicketCache;

/// A platform that counts Connect asks, and answers 503 while `down`.
struct Platform {
    asks: AtomicU64,
    down: AtomicBool,
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs()
}

#[async_trait]
impl Tickets for Platform {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("no register here".into())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        let n = self.asks.fetch_add(1, Ordering::SeqCst) + 1;
        if self.down.load(Ordering::SeqCst) {
            return Err("the hub answered 503 mesh.authority_unavailable".into());
        }
        Ok(serde_json::from_value(serde_json::json!({
            "relay": "relay+do://relay.example", "slot": format!("slot-{peer}"),
            "ticket": format!("t{n}"), "expires_at": now() + 300, "peer_key": peer,
        }))
        .unwrap())
    }
}

fn platform() -> Arc<Platform> {
    Arc::new(Platform { asks: AtomicU64::new(0), down: AtomicBool::new(false) })
}

/// One dial as `circuit_on` runs it: a Connect ticket from the cache, then the relay's two
/// authentications (the upgrade, then the Connect message).
async fn dial(cache: &Arc<TicketCache>, peer: &str) -> Result<(), String> {
    let tickets: Arc<dyn Tickets> =
        Arc::new(crate::hub_carrier::tickets::CachedTickets(cache.clone()));
    let answer = tickets.connect(peer).await?;
    let ticket = CircuitTicket::new(tickets, peer, "relay+do://relay.example", answer.ticket);
    let upgrade = ticket.next().await?;
    let connect = ticket.next().await?;
    assert_eq!(upgrade, connect, "one attempt authenticates with one ticket");
    Ok(())
}

#[tokio::test]
async fn an_attempts_upgrade_and_connect_share_the_ticket_in_hand() {
    let platform = platform();
    let ticket = CircuitTicket::new(platform.clone(), "peer-a", "relay+do://r", "kept".into());
    assert_eq!(ticket.next().await.unwrap(), "kept");
    assert_eq!(ticket.next().await.unwrap(), "kept");
    assert_eq!(platform.asks.load(Ordering::SeqCst), 0);
    // A retry (the relay refused or dropped the attempt): one fresh ask, for both of its uses.
    assert_eq!(ticket.next().await.unwrap(), "t1");
    assert_eq!(ticket.next().await.unwrap(), "t1");
    assert_eq!(platform.asks.load(Ordering::SeqCst), 1);
    assert_eq!(ticket.next().await.unwrap(), "t2");
    assert_eq!(platform.asks.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn a_hundred_dials_to_a_flapping_peer_ask_the_platform_once() {
    let platform = platform();
    let cache = TicketCache::new(platform.clone());
    for _ in 0..100 {
        dial(&cache, "peer-a").await.unwrap();
    }
    // Before: 101 asks (the first, then one fresh ask per dial's Connect).
    assert_eq!(platform.asks.load(Ordering::SeqCst), 1);
    assert_eq!(cache.stats().hits, 99);
}

#[tokio::test]
async fn a_sick_hub_fails_no_dial_whose_kept_ticket_is_good() {
    let platform = platform();
    let cache = TicketCache::new(platform.clone());
    dial(&cache, "peer-a").await.unwrap();
    platform.down.store(true, Ordering::SeqCst);
    // Before: each dial's Connect asked the 503ing hub, failed, and logged a renewal failure.
    for _ in 0..50 {
        dial(&cache, "peer-a").await.unwrap();
    }
    assert_eq!(platform.asks.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_refused_retry_still_says_why() {
    let platform = platform();
    platform.down.store(true, Ordering::SeqCst);
    let ticket = CircuitTicket::new(platform.clone(), "peer-a", "relay+do://r", "kept".into());
    ticket.next().await.unwrap();
    ticket.next().await.unwrap();
    let refused = ticket.next().await.unwrap_err();
    assert!(refused.contains("mesh.authority_unavailable"), "{refused}");
    // A failed fresh ask keeps nothing: the next authentication asks again.
    assert!(ticket.next().await.is_err());
    assert_eq!(platform.asks.load(Ordering::SeqCst), 2);
}

#[test]
fn a_hub_that_does_not_answer_is_hub_down_and_a_refusal_is_not() {
    for down in [
        "the hub: connection refused",
        "the hub answered 503 mesh.authority_unavailable",
        "the hub answered 429 rate_limited",
        "the hub answered 408 timeout",
    ] {
        assert!(hub_unavailable(down), "{down}");
    }
    for refused in
        ["the hub answered 403 forbidden", "machine.not_found", "relay WebSocket connection failed"]
    {
        assert!(!hub_unavailable(refused), "{refused}");
    }
}
