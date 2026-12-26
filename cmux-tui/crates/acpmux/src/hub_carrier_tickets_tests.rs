use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;

use super::{CarrierAnswer, TicketCache, Tickets};

/// A platform that mints a numbered ticket per ask, good for `life` seconds, and refuses while
/// `refusing` is set. `wait` holds each ask that long (a slow platform).
struct Minting {
    asks: AtomicU64,
    life: u64,
    refusing: Mutex<bool>,
    wait: Duration,
    premint: Option<Vec<String>>,
}

impl Minting {
    fn new(life: u64) -> Arc<Self> {
        Arc::new(Self {
            asks: AtomicU64::new(0),
            life,
            refusing: Mutex::new(false),
            wait: Duration::ZERO,
            premint: None,
        })
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()
}

fn ticket(peer: &str, n: u64, life: u64) -> CarrierAnswer {
    serde_json::from_value(serde_json::json!({
        "relay": "relay+do://relay.example", "slot": format!("slot-{peer}"),
        "ticket": format!("t{n}"), "expires_at": now() + life, "peer_key": peer,
    }))
    .unwrap()
}

#[async_trait]
impl Tickets for Minting {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("no register here".into())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        let n = self.asks.fetch_add(1, Ordering::SeqCst) + 1;
        tokio::time::sleep(self.wait).await;
        if *self.refusing.lock().unwrap() {
            return Err("machine.not_found".into());
        }
        Ok(ticket(peer, n, self.life))
    }

    async fn connects(&self) -> Result<Option<Vec<CarrierAnswer>>, String> {
        Ok(self
            .premint
            .as_ref()
            .map(|peers| peers.iter().map(|p| ticket(p, 100, self.life)).collect::<Vec<_>>()))
    }
}

#[tokio::test]
async fn a_kept_ticket_serves_every_dial_until_its_renew_point() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    for _ in 0..20 {
        assert_eq!(cache.connect("A").await.unwrap().ticket, "t1");
    }
    assert_eq!(platform.asks.load(Ordering::SeqCst), 1);
    assert_eq!(cache.stats().hits, 19);
    // Another machine has its own ticket.
    assert_eq!(cache.connect("B").await.unwrap().ticket, "t2");
}

#[tokio::test]
async fn dials_that_arrive_together_share_one_ask() {
    let platform = Arc::new(Minting {
        wait: Duration::from_millis(50),
        ..Arc::into_inner(Minting::new(300)).unwrap()
    });
    let cache = TicketCache::new(platform.clone());
    let dials: Vec<_> = (0..16)
        .map(|_| {
            let cache = cache.clone();
            tokio::spawn(async move { cache.connect("A").await.unwrap().ticket })
        })
        .collect();
    for dial in dials {
        assert_eq!(dial.await.unwrap(), "t1");
    }
    assert_eq!(platform.asks.load(Ordering::SeqCst), 1);
}

#[tokio::test(start_paused = true)]
async fn a_refusal_is_never_kept() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    *platform.refusing.lock().unwrap() = true;
    assert!(cache.connect("A").await.is_err());
    tokio::time::advance(super::REFUSAL_HOLD_FIRST).await;
    assert!(cache.connect("A").await.is_err());
    *platform.refusing.lock().unwrap() = false;
    tokio::time::advance(super::REFUSAL_HOLD_FIRST * 2).await;
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t3");
}

#[tokio::test(start_paused = true)]
async fn a_refusal_holds_that_machines_asks_doubling_and_a_ticket_ends_the_hold() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    *platform.refusing.lock().unwrap() = true;
    // A dial loop and relay re-authentications in a hot loop: one ask, the rest answered held.
    for _ in 0..200 {
        assert_eq!(cache.connect("A").await.unwrap_err(), "machine.not_found");
        assert!(cache.fresh("A").await.is_err());
    }
    assert_eq!(platform.asks.load(Ordering::SeqCst), 1);
    assert_eq!(cache.stats().held, 399);
    // Another machine is asked on its own.
    assert!(cache.connect("B").await.is_err());
    assert_eq!(platform.asks.load(Ordering::SeqCst), 2);
    // The hold doubles: 1 s, 2 s, 4 s ... up to the cap, so a minute of refusals is a handful of asks.
    let mut asked = 1;
    let mut at = Duration::ZERO;
    while at < Duration::from_secs(60) {
        tokio::time::advance(Duration::from_millis(250)).await;
        at += Duration::from_millis(250);
        let _ = cache.connect("A").await;
        asked = platform.asks.load(Ordering::SeqCst) - 1;
    }
    assert!((5..=9).contains(&asked), "{asked} asks in a minute of refusals");
    // The platform answers again: within one hold the next dial has a ticket, and no hold stays.
    *platform.refusing.lock().unwrap() = false;
    tokio::time::advance(super::REFUSAL_HOLD_MAX).await;
    assert!(cache.connect("A").await.is_ok());
    *platform.refusing.lock().unwrap() = true;
    assert!(cache.fresh("A").await.is_err());
    tokio::time::advance(super::REFUSAL_HOLD_FIRST).await;
    let before = platform.asks.load(Ordering::SeqCst);
    let _ = cache.fresh("A").await;
    assert_eq!(platform.asks.load(Ordering::SeqCst), before + 1, "the hold starts over at 1 s");
}

#[tokio::test]
async fn a_relay_refusal_asks_fresh_and_keeps_the_new_ticket() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t1");
    assert_eq!(cache.fresh("A").await.unwrap().ticket, "t2");
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t2");
}

#[tokio::test]
async fn a_ticket_too_short_to_use_is_not_kept() {
    // Under the margin from the start: every dial asks, as before the cache.
    let platform = Minting::new(10);
    let cache = TicketCache::new(platform.clone());
    cache.connect("A").await.unwrap();
    cache.connect("A").await.unwrap();
    assert_eq!(platform.asks.load(Ordering::SeqCst), 2);
}

#[tokio::test(start_paused = true)]
async fn past_two_thirds_a_dial_takes_the_kept_ticket_and_one_renewal_runs() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t1");
    tokio::time::advance(Duration::from_secs(201)).await;
    // Due: the dial still gets t1 at once, and t2 is asked behind it (once, not per dial).
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t1");
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t1");
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    assert_eq!(platform.asks.load(Ordering::SeqCst), 2);
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t2");
}

#[tokio::test]
async fn seeded_tickets_answer_a_first_dial_without_an_ask() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    cache.seed(vec![ticket("A", 100, 300), ticket("B", 100, 300)]).await;
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t100");
    assert_eq!(cache.connect("B").await.unwrap().ticket, "t100");
    assert_eq!(platform.asks.load(Ordering::SeqCst), 0);
    // A seed with less life left than the kept ticket leaves it.
    cache.seed(vec![ticket("A", 200, 60)]).await;
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t100");
}

#[tokio::test]
async fn clear_forgets_every_ticket() {
    let platform = Minting::new(300);
    let cache = TicketCache::new(platform.clone());
    cache.connect("A").await.unwrap();
    cache.clear();
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t2");
}

#[tokio::test(start_paused = true)]
async fn premint_seeds_every_peer_and_stops_with_the_carrier() {
    let platform = Arc::new(Minting {
        premint: Some(vec!["A".into(), "B".into()]),
        ..Arc::into_inner(Minting::new(300)).unwrap()
    });
    let cache = TicketCache::new(platform.clone());
    let alive = Arc::new(());
    let loop_ = tokio::spawn(cache.clone().premint_until(Arc::downgrade(&alive)));
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    assert_eq!(cache.connect("B").await.unwrap().ticket, "t100");
    assert_eq!(platform.asks.load(Ordering::SeqCst), 0);
    drop(alive);
    tokio::time::advance(Duration::from_secs(201)).await;
    tokio::time::timeout(Duration::from_secs(1), loop_).await.unwrap().unwrap();
}

fn named(peer: &str, name: Option<&str>, host: Option<&str>) -> CarrierAnswer {
    let mut answer = ticket(peer, 1, 300);
    answer.peer_name = name.map(str::to_owned);
    answer.peer_host = host.map(str::to_owned);
    answer
}

#[test]
fn a_pre_minted_machine_is_reached_by_the_name_the_platform_gave_it() {
    let cache = TicketCache::new(Minting::new(300));
    assert_eq!(cache.named("cmux16"), None);
    cache.name_peers(&[
        named("K16", Some("cmux16"), Some("cmux16.local")),
        named("KLANE", Some("gcp-agent-lane-10"), Some("gcp-agent-lane-10.us-west1-c.internal")),
        named("KA", Some("twice"), None),
        named("KB", Some("Twice"), None),
        named("KNONE", None, None),
    ]);
    assert_eq!(cache.named("cmux16").as_deref(), Some("K16"));
    assert_eq!(cache.named("CMUX16").as_deref(), Some("K16"));
    assert_eq!(cache.named("cmux16.local").as_deref(), Some("K16"));
    assert_eq!(cache.named("gcp-agent-lane-10").as_deref(), Some("KLANE"));
    // Exact first, then without case: two machines one name apart only by case are told apart
    // by the exact name, and neither is picked by a third spelling.
    assert_eq!(cache.named("twice").as_deref(), Some("KA"));
    assert_eq!(cache.named("TWICE"), None);
    assert_eq!(cache.named(""), None);
    // The next pre-mint replaces the names: a machine no longer lent loses its name.
    cache.name_peers(&[named("KLANE", Some("gcp-agent-lane-10"), None)]);
    assert_eq!(cache.named("cmux16"), None);
}

#[tokio::test]
async fn a_pre_mint_names_its_machines() {
    let platform = Arc::new(Minting {
        asks: AtomicU64::new(0),
        life: 300,
        refusing: Mutex::new(false),
        wait: Duration::ZERO,
        premint: Some(vec!["K16".into()]),
    });
    let cache = TicketCache::new(platform.clone());
    let answers = platform.connects().await.unwrap().unwrap();
    // A platform that names no machine (before cmux-platform#1917) names nothing here.
    cache.name_peers(&answers);
    assert_eq!(cache.named("K16"), None);
    let answers: Vec<_> = answers
        .into_iter()
        .map(|mut a| {
            a.peer_name = Some("cmux16".into());
            a
        })
        .collect();
    cache.name_peers(&answers);
    assert_eq!(cache.named("cmux16").as_deref(), Some("K16"));
}

#[tokio::test(start_paused = true)]
async fn the_platforms_own_refusal_holds_every_machines_asks() {
    struct Down(AtomicU64);
    #[async_trait]
    impl Tickets for Down {
        async fn register(&self) -> Result<CarrierAnswer, String> {
            Err("no register here".into())
        }
        async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
            let n = self.0.fetch_add(1, Ordering::SeqCst);
            if n < 3 {
                return Err("the hub answered 503 mesh.authority_unavailable".into());
            }
            Ok(ticket(peer, n, 300))
        }
    }
    let platform = Arc::new(Down(AtomicU64::new(0)));
    let cache = TicketCache::new(platform.clone());
    // Sixty machines dialed at once while the platform answers 503: one ask, not sixty.
    for peer in 0..60 {
        let why = cache.connect(&format!("P{peer}")).await.unwrap_err();
        assert_eq!(why, "the hub answered 503 mesh.authority_unavailable");
    }
    assert_eq!(platform.0.load(Ordering::SeqCst), 1);
    tokio::time::advance(super::REFUSAL_HOLD_FIRST).await;
    assert!(cache.connect("P1").await.is_err());
    tokio::time::advance(super::REFUSAL_HOLD_FIRST * 2).await;
    assert!(cache.connect("P2").await.is_err());
    tokio::time::advance(super::REFUSAL_HOLD_FIRST * 4).await;
    // It answers again: the next ask has a ticket and the hold is gone for every machine.
    assert!(cache.connect("P3").await.is_ok());
    assert!(cache.connect("P4").await.is_ok());
    assert_eq!(platform.0.load(Ordering::SeqCst), 5);
}

#[test]
fn only_the_platforms_own_refusals_hold_every_machine() {
    use super::hub_wide;
    assert!(hub_wide("the hub answered 503 mesh.authority_unavailable"));
    assert!(hub_wide("the hub answered 429 mesh.rate_limited"));
    assert!(hub_wide("the hub: error sending request"));
    assert!(!hub_wide("the hub answered 404 machine.not_found"));
    assert!(!hub_wide("the hub answered 403 mesh.forbidden"));
    assert!(!hub_wide("machine.not_found"));
}

/// The platform with one paused Cloud machine: an ask in use starts it, any other does not.
struct Paused {
    plain: AtomicU64,
    used: AtomicU64,
    answer: Mutex<Result<bool, String>>,
}

impl Paused {
    fn new(answer: Result<bool, &str>) -> Arc<Self> {
        Arc::new(Self {
            plain: AtomicU64::new(0),
            used: AtomicU64::new(0),
            answer: Mutex::new(answer.map_err(str::to_owned)),
        })
    }

    fn counts(&self) -> (u64, u64) {
        (self.plain.load(Ordering::SeqCst), self.used.load(Ordering::SeqCst))
    }
}

#[async_trait]
impl Tickets for Paused {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Ok(ticket("self", 1, 300))
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        Ok(ticket(peer, self.plain.fetch_add(1, Ordering::SeqCst), 300))
    }

    async fn connect_in_use(&self, peer: &str) -> Result<(CarrierAnswer, bool), String> {
        let n = self.used.fetch_add(1, Ordering::SeqCst);
        self.answer.lock().unwrap().clone().map(|starting| (ticket(peer, 100 + n, 300), starting))
    }
}

/// A kept ticket reaches a paused machine's slot and starts nothing, so a person's act asks
/// although one is kept; what they type within five seconds is the same ask.
#[tokio::test(start_paused = true)]
async fn a_persons_act_asks_although_a_ticket_is_kept_and_asks_once() {
    let platform = Paused::new(Ok(true));
    let cache = TicketCache::new(platform.clone());
    cache.connect("A").await.unwrap();
    for _ in 0..40 {
        assert_eq!(cache.in_use("A").await, Ok(true));
        tokio::time::advance(Duration::from_millis(100)).await;
    }
    assert_eq!(platform.counts(), (1, 1), "40 keystrokes in 4 s are one ask");
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t100", "the dial behind it asks nothing");
    tokio::time::advance(super::WAKE_AGAIN).await;
    assert_eq!(cache.in_use("A").await, Ok(true));
    assert_eq!(platform.counts(), (1, 2));
}

/// Two machines that know each other: a day of what each daemon asks by itself (dials, relay
/// re-authentications, pre-mints) never says a person acts, so neither starts the other.
#[tokio::test(start_paused = true)]
async fn what_a_daemon_asks_by_itself_never_starts_a_machine() {
    let platform = Paused::new(Ok(true));
    let cache = TicketCache::new(platform.clone());
    let alive = Arc::new(());
    let premint = tokio::spawn(cache.clone().premint_until(Arc::downgrade(&alive)));
    for _ in 0..(24 * 60) {
        cache.connect("A").await.unwrap();
        cache.fresh("A").await.unwrap();
        tokio::time::sleep(Duration::from_secs(60)).await;
    }
    drop(alive);
    premint.abort();
    let (plain, used) = platform.counts();
    assert!(plain >= 24 * 60, "{plain}");
    assert_eq!(used, 0);
}

/// A machine its owner paused: the act is refused, and later dials are not held for it.
#[tokio::test(start_paused = true)]
async fn a_refused_act_holds_no_dial_and_the_next_one_hears_why_too() {
    let platform = Paused::new(Err("the hub answered 409 cloud.machine.paused"));
    let cache = TicketCache::new(platform.clone());
    let refused = Err("the hub answered 409 cloud.machine.paused".to_owned());
    for _ in 0..3 {
        assert_eq!(cache.in_use("A").await, refused);
        tokio::time::advance(Duration::from_secs(1)).await;
    }
    assert_eq!(platform.counts(), (0, 1), "one ask, whose refusal answers the next commands");
    assert_eq!(cache.connect("A").await.unwrap().ticket, "t0");
    *platform.answer.lock().unwrap() = Ok(true);
    tokio::time::advance(super::WAKE_AGAIN).await;
    assert_eq!(cache.in_use("A").await, Ok(true), "its owner started it");
}
