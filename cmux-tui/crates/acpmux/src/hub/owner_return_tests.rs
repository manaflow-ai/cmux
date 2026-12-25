//! The daemon side of the owner's return, end to end with a fake mover: a real hub with real
//! chats, some placed by AutoCloud. Nothing here moves a real chat or signals a real process.

use super::*;
use crate::clock::ManualClock;
use serde_json::json;
use std::future::Future;
use std::pin::Pin;
use std::sync::Mutex as StdMutex;

#[derive(Default)]
struct FakeTarget(StdMutex<Vec<String>>);

impl Mover for FakeTarget {
    fn move_off<'a>(
        &'a self,
        id: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + Send + 'a>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(id.to_owned());
            Ok("fake-target".into())
        })
    }
}

fn meta(id: &str, placed: bool) -> SessionMeta {
    let mut m: SessionMeta = serde_json::from_value(json!({"schema": META_SCHEMA, "id": id,
        "name": id, "harness": "fake", "cwd": "/tmp", "status": "idle", "createdAt": 1,
        "updatedAt": 1}))
    .unwrap();
    m.placed_by = placed.then(|| crate::autocloud_enroll::PLACED_BY_AUTOCLOUD.to_owned());
    m
}

/// A hub with placed chats `placed-idle` and `placed-busy` (a running turn) and the owner's own
/// `mine`.
fn fixture() -> (Arc<Hub>, Arc<ManualClock>) {
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    for (id, placed) in [("placed-idle", true), ("placed-busy", true), ("mine", false)] {
        store.save(&meta(id, placed)).unwrap();
    }
    let hub = Hub::new(cfg, store);
    let clock = ManualClock::new();
    hub.set_clock(clock.clone());
    for id in ["placed-idle", "placed-busy", "mine"] {
        hub.resolve(id).unwrap();
    }
    let busy = hub.resolve("placed-busy").unwrap();
    busy.turn_claimed.store(true, Ordering::SeqCst);
    clock.advance(std::time::Duration::from_secs(60));
    (hub, clock)
}

/// The owner comes back: the idle placed chat moves with a note, the busy one stays (paused,
/// never moved), the owner's own chat is never touched; away, nothing moves.
#[tokio::test]
async fn owner_return_moves_placed_idle_chats_only() {
    let (hub, clock) = fixture();
    let target = FakeTarget::default();
    let mut r = Returner::default();
    let plan = r.tick(&hub, true, Some(900.0), &target).await;
    assert!(plan.actions.is_empty());
    clock.advance(TICK);
    let plan = r.tick(&hub, true, Some(1.0), &target).await;
    assert!(plan.returned);
    assert_eq!(*target.0.lock().unwrap(), ["placed-idle"]);
    assert!(plan.actions.contains(&Action::Pause { id: "placed-busy".into() }));
    let s = hub.resolve("placed-idle").unwrap();
    let notes = hub.store.events(&s.id, 0, 1000).unwrap();
    assert!(notes.iter().any(|e| e.dir == "mux" && e.kind == NOTE_KIND));
    // Tried within the cooldown: not moved again.
    clock.advance(TICK);
    r.tick(&hub, true, Some(1.0), &target).await;
    assert_eq!(*target.0.lock().unwrap(), ["placed-idle"]);
}

/// Not enrolled: nothing placed moves, even with the owner at the keyboard.
#[tokio::test]
async fn owner_return_not_enrolled_moves_nothing() {
    let (hub, _clock) = fixture();
    let target = FakeTarget::default();
    let mut r = Returner::default();
    r.tick(&hub, false, Some(0.0), &target).await;
    assert!(target.0.lock().unwrap().is_empty());
}

/// Idle with zero placed sessions: the loop parks with zero HID polls and zero ticks, then wakes
/// immediately once an AutoCloud-placed session is indexed.
#[tokio::test(start_paused = true)]
async fn owner_return_loop_parks_without_hid_polls_until_placed_session_arrives() {
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    store.save(&meta("mine", false)).unwrap();
    let hub = Hub::new(cfg, store);
    let clock = ManualClock::new();
    hub.set_clock(clock.clone());
    hub.resolve("mine").unwrap();

    let idle_polls = Arc::new(AtomicU64::new(0));
    let idle_polls_loop = idle_polls.clone();
    let target = Arc::new(FakeTarget::default());
    let target_loop = target.clone();
    let weak = Arc::downgrade(&hub);
    let handle = tokio::spawn(async move {
        owner_return_loop_with(
            weak,
            target_loop.as_ref(),
            || async { true },
            move || {
                let n = idle_polls_loop.fetch_add(1, Ordering::SeqCst);
                Some(if n == 0 { 900.0 } else { 1.0 })
            },
        )
        .await;
    });

    // Advance 60s with zero placed sessions: must stay parked with zero HID polls.
    tokio::time::advance(std::time::Duration::from_secs(60)).await;
    tokio::task::yield_now().await;
    assert_eq!(idle_polls.load(Ordering::SeqCst), 0, "no HID polls while no placed sessions exist");

    // Add a placed session and index it: the parked loop wakes and starts polling.
    hub.store.save(&meta("placed-new", true)).unwrap();
    let placed = hub.resolve("placed-new").unwrap();
    hub.update_live_session_index(&placed);

    // Yield and advance two ticks so away -> back triggers a move.
    tokio::task::yield_now().await;
    clock.advance(std::time::Duration::from_secs(60));
    tokio::time::advance(TICK).await;
    tokio::task::yield_now().await;
    clock.advance(TICK);
    tokio::time::advance(TICK).await;
    tokio::task::yield_now().await;
    assert!(idle_polls.load(Ordering::SeqCst) >= 2, "woke and polled once placed session arrived");
    assert_eq!(*target.0.lock().unwrap(), ["placed-new"]);

    hub.stop_idle_reaper();
    tokio::time::timeout(std::time::Duration::from_secs(1), handle)
        .await
        .expect("owner_return_loop exits on stop")
        .unwrap();
}
