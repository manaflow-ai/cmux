//! RFD 0181 B3's measure: what one placement waits on, and that what it does not wait on still
//! lands for the next one.
use super::*;
use crate::hub::hub_health::IN_FLIGHT;
use crate::mesh::{Ack, Heartbeat, HeartbeatReply, HubError, InMessage, OutMessage, Receipt};
use futures::future::BoxFuture;
use std::collections::BTreeMap;

fn hosts(n: usize) -> BTreeSet<String> {
    (0..n).map(|i| format!("lane-{i}")).collect()
}

#[test]
fn a_placement_waits_on_the_same_few_machines_at_40_as_at_139() {
    for seed in [1, 7, 0xdead_beef, u64::MAX] {
        let at_40 = wait_on(&hosts(40), seed);
        let at_139 = wait_on(&hosts(139), seed);
        assert_eq!((at_40.len(), at_139.len()), (SAMPLE, SAMPLE), "seed {seed}");
        assert!(at_139.is_subset(&hosts(139)));
    }
}

#[test]
fn a_few_machines_with_no_reading_are_all_waited_on() {
    assert_eq!(wait_on(&hosts(3), 9), hosts(3));
    assert!(wait_on(&BTreeSet::new(), 9).is_empty());
}

#[test]
fn draws_spread_over_every_machine() {
    let all = hosts(139);
    let mut seen = BTreeSet::new();
    let mut x = 0x9e37_79b9_7f4a_7c15u64;
    for _ in 0..2_000 {
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        seen.extend(wait_on(&all, x));
    }
    assert_eq!(seen.len(), 139, "no machine is never drawn");
}

/// A hub whose machines answer a health read after their own delay (`None`: never). An answer
/// is a build without the method (`{"unsupported": true}`): a reading all the same.
struct Fleet {
    after: BTreeMap<String, Option<Duration>>,
}

impl MeshHub for Fleet {
    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        Box::pin(futures::future::pending())
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Ok(()) })
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        Box::pin(async {
            Ok(HeartbeatReply { daemon_id: "d".into(), ttl_seconds: 90, ..Default::default() })
        })
    }
    fn send<'a>(&'a self, m: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        let after = m.to.host.as_ref().and_then(|h| self.after.get(h).copied().flatten());
        Box::pin(async move {
            let Some(after) = after else { return futures::future::pending().await };
            tokio::time::sleep(after).await;
            let mut r: Receipt = serde_json::from_value(serde_json::json!({
                "messageId": "m", "state": "refused", "createdAt": 1000,
                "detail": "mesh.read_unsupported: an older build"
            }))
            .unwrap();
            r.to = m.to.clone();
            Ok(r)
        })
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(futures::future::pending())
    }
}

const MACHINES: usize = 139;
const SEED: u64 = 0x5eed;
const SAMPLED_ANSWER: Duration = Duration::from_secs(1);
const REST_ANSWER: Duration = Duration::from_secs(3);

/// The machines one placement over [`MACHINES`] asks (the first [`IN_FLIGHT`] due) and, of
/// them, the ones it waits on.
fn asked_and_sampled() -> (Vec<String>, BTreeSet<String>) {
    let asked: Vec<String> = (0..IN_FLIGHT).map(|i| format!("lane-{i}")).collect();
    let sampled = wait_on(&asked.iter().cloned().collect(), SEED);
    (asked, sampled)
}

/// One placement through `fleet`: how long it waited, and the cache it filled.
async fn place_once(
    scope: &cmux_scope::Scope,
    fleet: Fleet,
) -> (Duration, Arc<StdMutex<HubHealth>>) {
    let cache: Arc<StdMutex<HubHealth>> = Arc::default();
    let hosts: Vec<String> = (0..MACHINES).map(|i| format!("lane-{i}")).collect();
    let hosts: Hosts = Arc::new(move |_| HealthHosts {
        listed: hosts.iter().cloned().collect(),
        pull: hosts.clone(),
    });
    let via: Via = Arc::new(|host| Some(format!("{host}-session")));
    let began = tokio::time::Instant::now();
    refresh_drawn(scope, Arc::new(fleet), cache.clone(), hosts, via, FIRST_WAIT, SEED).await;
    (began.elapsed(), cache)
}

#[tokio::test(start_paused = true)]
async fn background_refresh_pulls_a_newly_listed_host_and_preserves_a_pushers_pull() {
    let cache: Arc<StdMutex<HubHealth>> = Arc::default();
    let now = crate::store::now_ms();
    cache.lock().unwrap().answered("pusher", Some(serde_json::json!({"cpus": 8})), now);
    let joined = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let hosts: Hosts = {
        let joined = joined.clone();
        Arc::new(move |_| {
            let mut listed = BTreeSet::from(["pusher".to_owned()]);
            let mut pull = Vec::new();
            if joined.load(std::sync::atomic::Ordering::SeqCst) {
                listed.insert("new".into());
                pull.push("new".into());
            }
            HealthHosts { listed, pull }
        })
    };
    let (asked, mut received) = tokio::sync::mpsc::unbounded_channel();
    let via: Via = Arc::new(move |host| {
        asked.send(host.to_owned()).unwrap();
        Some(format!("{host}-session"))
    });
    let scope = cmux_scope::Scope::new("hub health membership test");
    let mesh = Arc::new(Fleet { after: BTreeMap::new() });
    refresh_drawn(&scope, mesh, cache.clone(), hosts, via, FIRST_WAIT, SEED).await;
    joined.store(true, std::sync::atomic::Ordering::SeqCst);
    let next = tokio::time::timeout(Duration::from_millis(2 * EVERY_MS), received.recv()).await;
    assert_eq!(next.expect("background refresh saw the new host").as_deref(), Some("new"));
    assert_eq!(cache.lock().unwrap().reading("pusher").unwrap().0, now);
}

#[tokio::test(start_paused = true)]
async fn a_stalled_machine_not_drawn_never_holds_a_placement_and_the_rest_land_after() {
    let (asked, sampled) = asked_and_sampled();
    let rest: Vec<&String> = asked.iter().filter(|h| !sampled.contains(*h)).collect();
    let stalled = rest[0].clone();
    let after = asked
        .iter()
        .map(|h| {
            let d = if *h == stalled {
                None
            } else if sampled.contains(h) {
                Some(SAMPLED_ANSWER)
            } else {
                Some(REST_ANSWER)
            };
            (h.clone(), d)
        })
        .collect();
    let scope = cmux_scope::Scope::new("hub health sample test");
    let (waited, cache) = place_once(&scope, Fleet { after }).await;
    // Before (every machine with no reading waited on): FIRST_WAIT, held by the stalled one.
    assert_eq!(waited, SAMPLED_ANSWER, "the slowest of the {SAMPLE} drawn, not of {IN_FLIGHT}");
    let read = |h: &str| cache.lock().unwrap().reading(h).is_some();
    assert!(sampled.iter().all(|h| read(h)), "the drawn ones are weighed now");
    assert!(rest.iter().all(|h| !read(h)), "the rest are still out when the placement goes on");

    tokio::time::sleep(REST_ANSWER).await;
    let landed: Vec<&&String> = rest.iter().filter(|h| read(h)).collect();
    assert_eq!(landed.len(), rest.len() - 1, "every one but the stalled one lands for the next");
    assert!(!read(&stalled));
}

#[tokio::test(start_paused = true)]
async fn a_stalled_drawn_machine_holds_a_placement_no_longer_than_the_first_wait() {
    let (asked, sampled) = asked_and_sampled();
    let stalled = sampled.iter().next().unwrap().clone();
    let after =
        asked.iter().map(|h| (h.clone(), (*h != stalled).then_some(SAMPLED_ANSWER))).collect();
    let scope = cmux_scope::Scope::new("hub health sample test");
    let (waited, _) = place_once(&scope, Fleet { after }).await;
    assert_eq!(waited, FIRST_WAIT);
}

#[tokio::test(start_paused = true)]
async fn background_refresh_is_nonblocking_coalesced_and_refreshes_stale_reading() {
    let cache: Arc<StdMutex<HubHealth>> = Arc::default();
    let now = crate::store::now_ms();
    let stale_at = now.saturating_sub(85 * 60_000);
    cache.lock().unwrap().answered("lane-0", Some(serde_json::json!({"cpus": 4})), stale_at);

    let hosts: Hosts = Arc::new(|_| HealthHosts {
        listed: BTreeSet::from(["lane-0".to_owned()]),
        pull: vec!["lane-0".to_owned()],
    });
    let ask_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let via: Via = {
        let ask_count = ask_count.clone();
        Arc::new(move |host| {
            ask_count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Some(format!("{host}-session"))
        })
    };
    let fleet = Arc::new(Fleet {
        after: BTreeMap::from([("lane-0".to_owned(), Some(Duration::from_secs(1)))]),
    });
    let scope = cmux_scope::Scope::new("hub health background refresh test");

    // Two rapid calls return immediately (non-blocking) and coalesce to a single ask.
    let began = tokio::time::Instant::now();
    trigger_background(&scope, fleet.clone(), cache.clone(), hosts.clone(), via.clone(), now);
    trigger_background(&scope, fleet, cache.clone(), hosts, via, now);
    assert_eq!(
        began.elapsed(),
        Duration::ZERO,
        "background refresh must never block _acpmux/peers"
    );
    assert_eq!(ask_count.load(std::sync::atomic::Ordering::SeqCst), 1, "asks must coalesce");

    // Once the background ask answers, the stale reading is replaced with a fresh one.
    tokio::time::sleep(Duration::from_secs(2)).await;
    let (refreshed_at, _) = cache.lock().unwrap().reading("lane-0").expect("refreshed reading");
    assert!(refreshed_at > stale_at, "stale reading should refresh in background");
}

#[tokio::test(start_paused = true)]
async fn placement_awaits_in_flight_background_refresh_for_missing_host() {
    let cache: Arc<StdMutex<HubHealth>> = Arc::default();
    let now = crate::store::now_ms();
    let stale_at = now.saturating_sub(85 * 60_000);
    cache.lock().unwrap().answered("lane-0", Some(serde_json::json!({"cpus": 4})), stale_at);

    let hosts: Hosts = Arc::new(|_| HealthHosts {
        listed: BTreeSet::from(["lane-0".to_owned()]),
        pull: vec!["lane-0".to_owned()],
    });
    let via: Via = Arc::new(|host| Some(format!("{host}-session")));
    let fleet = Arc::new(Fleet {
        after: BTreeMap::from([("lane-0".to_owned(), Some(Duration::from_secs(1)))]),
    });
    let scope = cmux_scope::Scope::new("hub health drain race test");

    // Simulate `_acpmux/peers` starting a non-blocking background refresh immediately before
    // `_acpmux/place` (e.g., `acpmux machine drain --to auto`).
    trigger_background(&scope, fleet.clone(), cache.clone(), hosts.clone(), via.clone(), now);
    assert!(cache.lock().unwrap().in_flight("lane-0"));

    // Placement must await the already-in-flight read instead of returning with a stale/missing
    // reading.
    let began = tokio::time::Instant::now();
    refresh_drawn(&scope, fleet, cache.clone(), hosts, via, FIRST_WAIT, SEED).await;
    assert_eq!(began.elapsed(), Duration::from_secs(1));
    let (refreshed_at, _) = cache.lock().unwrap().reading("lane-0").expect("refreshed reading");
    assert!(refreshed_at > stale_at, "placement must see the landed reading");
}

#[tokio::test]
async fn refresh_background_triggers_pull_for_live_hub_peer_with_stale_health() {
    use crate::config::{Config, StoreMode};
    use crate::mesh::{AddressBook, BookDaemon, BookSession};

    let mut config: Config = serde_json::from_value(serde_json::json!({})).expect("config");
    config.store.mode = StoreMode::Memory;
    let store =
        crate::store::open(&config.store, std::path::Path::new("/nonexistent")).expect("store");
    let hub = Hub::new(config, store);
    let fleet = Arc::new(Fleet {
        after: BTreeMap::from([("machine-b".to_owned(), Some(Duration::from_millis(10)))]),
    });
    hub.mesh.set(fleet);

    let now = crate::store::now_ms();
    let stale_at = now.saturating_sub(85 * 60_000);
    hub.apply_mesh_book(
        AddressBook {
            asleep: None,
            daemons: vec![BookDaemon {
                daemon_id: "d-b".into(),
                host: "machine-b".into(),
                user: "person-1".into(),
                last_seen_at: now,
                ..Default::default()
            }],
            sessions: vec![BookSession {
                name: "s1".into(),
                session_id: "0198f2a4-0000-7000-8000-00000000000b".into(),
                host: "machine-b".into(),
                daemon_id: "d-b".into(),
                harness: "claude".into(),
                state: "ready".into(),
                last_seen_at: now,
                ..Default::default()
            }],
        },
        "person-1",
        Some("d-a"),
    );
    hub.hub_health.lock().unwrap().answered(
        "machine-b",
        Some(serde_json::json!({"cpus": 4})),
        stale_at,
    );
    assert!(needs_background_refresh(&hub, now));

    refresh_background(&hub);

    // Wait briefly for the spawned ask to land and refresh the reading.
    let refreshed = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Some((at, _)) = hub.hub_health.lock().unwrap().reading("machine-b")
                && at > stale_at
            {
                return at;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("refresh_background should refresh stale reading for live hub peer");
    assert!(refreshed > stale_at);
    assert!(!needs_background_refresh(&hub, crate::store::now_ms()));

    // An offline peer (stale lastSeen) does not trigger background refreshes.
    hub.apply_mesh_book(
        AddressBook {
            asleep: None,
            daemons: vec![BookDaemon {
                daemon_id: "d-b".into(),
                host: "machine-b".into(),
                user: "person-1".into(),
                last_seen_at: now.saturating_sub(10 * 60_000),
                ..Default::default()
            }],
            sessions: Vec::new(),
        },
        "person-1",
        Some("d-a"),
    );
    hub.hub_health.lock().unwrap().answered(
        "machine-b",
        Some(serde_json::json!({"cpus": 4})),
        stale_at,
    );
    assert!(!needs_background_refresh(&hub, now));
}
