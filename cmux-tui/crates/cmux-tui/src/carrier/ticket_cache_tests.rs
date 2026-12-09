//! [`TicketCache`]: a ticket that names its grant travels with that grant for
//! at most [`GRANT_LANES`] allocations, then the pair is fetched afresh with
//! the device key (cmuxterm-hq#19075); an unbound ticket is renewed as before.
//! Renewal is make-before-break at 2/3 of a ticket's life (RFD 0082 path 14), measured by the
//! handoff-gap probe at the end of this file.

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::json;

use super::answer::{CarrierAnswer, CarrierSource, SourceError, parse_answer};
use super::ticket_cache::{GRANT_LANES, TicketCache, ticket_names_grant};

const MACHINE: &str = "vm_0123456789abcdefghij";
const KEY: [u8; 32] = [7; 32];

fn ticket(n: usize, bound: bool) -> String {
    let mut claims = json!({"version": 2, "slot": "slot-1", "expires_at_unix": 4_000_000_000_u64});
    if bound {
        claims["grant"] = json!(format!("digest-{n}"));
    }
    format!("v2.{}.mac{n}", URL_SAFE_NO_PAD.encode(claims.to_string()))
}

fn answer(n: usize, bound: bool, expires_at: u64) -> CarrierAnswer {
    parse_answer(&json!({
        "relay": "relay+do://relay.example",
        "slot": "slot-1",
        "ticket": ticket(n, bound),
        "expires_at": expires_at,
        "grant": format!("grant.{n}.sig"),
    }))
    .unwrap()
}

/// Answers its nth fetch with pair n+1, recording the key each fetch carried.
struct Counting {
    bound: bool,
    keys: Mutex<Vec<Option<[u8; 32]>>>,
}

#[async_trait]
impl CarrierSource for Counting {
    async fn fetch(
        &self,
        machine: &str,
        key: Option<&[u8; 32]>,
    ) -> Result<CarrierAnswer, SourceError> {
        assert_eq!(machine, MACHINE);
        let mut keys = self.keys.lock().unwrap();
        keys.push(key.copied());
        Ok(answer(keys.len() + 1, self.bound, 4_000_000_000))
    }
}

fn make(bound: bool, first_expires_at: u64) -> (Arc<Counting>, Arc<TicketCache>) {
    let source = Arc::new(Counting { bound, keys: Mutex::new(Vec::new()) });
    let cache =
        TicketCache::new(source.clone(), MACHINE.into(), KEY, &answer(1, bound, first_expires_at));
    (source, cache)
}

#[test]
fn a_ticket_names_a_grant_only_through_its_claims() {
    assert!(ticket_names_grant(&ticket(1, true)));
    assert!(!ticket_names_grant(&ticket(1, false)));
    for bad in ["", "v2", "v2.!!.mac", "v1.e30.mac", "v2.e30.mac.extra", "opaque-ticket"] {
        assert!(!ticket_names_grant(bad), "{bad}");
    }
}

#[tokio::test]
async fn a_bound_pair_serves_four_lanes_then_is_fetched_afresh_with_the_device_key() {
    let (source, cache) = make(true, 4_000_000_000);
    for _ in 0..GRANT_LANES {
        let credential = cache.credential().await.unwrap();
        assert_eq!(credential.ticket.as_str(), ticket(1, true));
        assert_eq!(credential.grant.as_deref().map(String::as_str), Some("grant.1.sig"));
    }
    // The fourth lane spent the last grant: the next pair is fetched beside it with the device
    // key, so the fifth lane waits on nothing.
    settle().await;
    assert_eq!(*source.keys.lock().unwrap(), vec![Some(KEY)]);
    // A control socket's authentication spends no grant.
    assert_eq!(cache.ticket().await.unwrap(), ticket(2, true));

    let fifth = cache.credential().await.unwrap();
    assert_eq!(fifth.ticket.as_str(), ticket(2, true));
    assert_eq!(fifth.grant.as_deref().map(String::as_str), Some("grant.2.sig"));
    for _ in 1..GRANT_LANES {
        assert_eq!(cache.credential().await.unwrap().ticket.as_str(), ticket(2, true));
    }
    settle().await;
    assert_eq!(cache.credential().await.unwrap().ticket.as_str(), ticket(3, true));
    assert_eq!(*source.keys.lock().unwrap(), vec![Some(KEY), Some(KEY)]);
}

/// Lets a renewal spawned beside the held pair run to its end.
async fn settle() {
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn an_expiring_bound_pair_is_fetched_afresh_with_the_device_key() {
    let (source, cache) = make(true, 1);
    let credential = cache.credential().await.unwrap();
    assert_eq!(credential.ticket.as_str(), ticket(2, true));
    assert_eq!(*source.keys.lock().unwrap(), vec![Some(KEY)]);
}

#[tokio::test]
async fn an_unbound_ticket_carries_no_grant_and_is_renewed_ticket_only() {
    let (source, cache) = make(false, 4_000_000_000);
    for _ in 0..(GRANT_LANES * 3) {
        let credential = cache.credential().await.unwrap();
        assert_eq!(credential.ticket.as_str(), ticket(1, false));
        assert!(credential.grant.is_none(), "an unbound ticket's grant is not presented");
    }
    assert!(source.keys.lock().unwrap().is_empty());

    let (source, cache) = make(false, 1);
    assert_eq!(cache.credential().await.unwrap().ticket.as_str(), ticket(2, false));
    assert_eq!(*source.keys.lock().unwrap(), vec![None]);
}

/// A platform that mints `life` tickets after `latency`, and refuses every fetch made while
/// the run's clock is inside `down` (seconds since `start`).
struct Minting {
    life: u64,
    latency: Duration,
    down: Option<(f64, f64)>,
    start: tokio::time::Instant,
    fetches: AtomicU64,
}

#[async_trait]
impl CarrierSource for Minting {
    async fn fetch(
        &self,
        _machine: &str,
        _key: Option<&[u8; 32]>,
    ) -> Result<CarrierAnswer, SourceError> {
        let n = self.fetches.fetch_add(1, Ordering::SeqCst) as usize + 2;
        let asked = self.start.elapsed().as_secs_f64();
        tokio::time::sleep(self.latency).await;
        if self.down.is_some_and(|(from, to)| (from..to).contains(&asked)) {
            return Err(SourceError::retry("the platform answered 503"));
        }
        Ok(answer(n, false, unix() + self.life))
    }
}

fn unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()
}

#[derive(Debug, PartialEq, Eq)]
struct Gap {
    probes: u32,
    failed: u32,
    /// Probes that waited on a platform fetch.
    waited: u32,
    /// The longest a probe went unanswered.
    longest_ms: u128,
}

/// The handoff-gap probe for path 14: a lane allocation (`credential`) every 50 ms for `run`,
/// over 6 s tickets (1 s margin) from a platform that answers in 250 ms.
async fn probe(run: Duration, down: Option<(f64, f64)>) -> (Gap, u64) {
    let start = tokio::time::Instant::now();
    let source = Arc::new(Minting {
        life: 6,
        latency: Duration::from_millis(250),
        down,
        start,
        fetches: AtomicU64::new(0),
    });
    let first = answer(1, false, unix() + 6);
    let cache = TicketCache::with_margin(
        source.clone(),
        MACHINE.into(),
        KEY,
        &first,
        Duration::from_secs(1),
    );
    let mut gap = Gap { probes: 0, failed: 0, waited: 0, longest_ms: 0 };
    while start.elapsed() < run {
        let asked = tokio::time::Instant::now();
        let answered = cache.credential().await;
        let took = asked.elapsed();
        gap.probes += 1;
        gap.failed += u32::from(answered.is_err());
        gap.waited += u32::from(took >= Duration::from_millis(100));
        gap.longest_ms = gap.longest_ms.max(took.as_millis());
        tokio::time::sleep_until(asked + Duration::from_millis(50)).await;
    }
    (gap, source.fetches.load(Ordering::SeqCst))
}

/// Five expiries of a 6 s ticket: no allocation waits on the platform, none fails, and a
/// platform that refuses for 0.6 s where the old path fetched (4.8 s to 5.4 s) refuses none.
/// Real time (the ticket's expiry is wall-clock seconds); prints the table the PR quotes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn handoff_gap_six_second_tickets_renew_with_no_gap() {
    for (name, down) in [("steady", None), ("platform down 4.8-5.4 s", Some((4.8, 5.4)))] {
        let (gap, fetches) = probe(Duration::from_secs(30), down).await;
        println!(
            "handoff-gap path14 {name}: probes {} failed {} waited {} longest {} ms fetches {fetches}",
            gap.probes, gap.failed, gap.waited, gap.longest_ms
        );
        assert_eq!((gap.failed, gap.waited), (0, 0), "{name}: {gap:?}");
        assert!(gap.longest_ms < 100, "{name}: {gap:?}");
    }
}
