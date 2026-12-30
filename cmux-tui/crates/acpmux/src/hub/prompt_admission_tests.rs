//! The admission lease charges the runtime's time, not the wall's (RFD 0124: starved is slow,
//! never dead). Leo's Mac, 2026-11-27, load 187 on 15 cores: "prompt admission lease lapsed"
//! 388 times, 346 of them in the setup step, each holder still alive.

use super::*;
use crate::hub::{Hub, NewRequest};

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

/// Lets the lease task run what the clock made due.
async fn settle() {
    for _ in 0..8 {
        tokio::task::yield_now().await;
    }
}

/// Moves the paused clock `total` in steps of `step`, the runtime answering after each.
async fn run_for(total: Duration, step: Duration) {
    let mut moved = Duration::ZERO;
    while moved < total {
        tokio::time::advance(step).await;
        settle().await;
        moved += step;
    }
}

async fn held_admission() -> (Arc<Hub>, Arc<Admission>) {
    let (hub, s) = chat().await;
    tokio::time::pause();
    let admission = admit(&s, &hub.scope, Instant::now()).await;
    assert!(admission.held(), "an uncontended prompt holds its admission");
    // Its lease task arms its first timer before the clock moves.
    settle().await;
    (hub, admission)
}

/// The runtime ran nothing for 4 s (a host at load 187): the live holder keeps its place. Before,
/// the 3 s wall-clock lease let it go the moment the runtime came back.
#[tokio::test]
async fn a_starved_runtime_does_not_lapse_a_live_holders_lease() {
    let (_hub, admission) = held_admission().await;
    tokio::time::advance(Duration::from_secs(4)).await;
    settle().await;
    assert!(admission.held(), "4 s the runtime gave no task is starvation, not a stuck holder");
    // Starved again and again, it is charged only the ticks the runtime ran.
    for _ in 0..4 {
        tokio::time::advance(Duration::from_secs(2)).await;
        settle().await;
    }
    assert!(admission.held(), "12 s of starvation in four stalls charges about 1.5 s");
}

/// A holder stuck on an await while the runtime answers is let go after the bound, as before.
#[tokio::test]
async fn a_stuck_holder_on_a_responsive_runtime_lapses_at_the_bound() {
    let (_hub, admission) = held_admission().await;
    run_for(ADMISSION_BOUND - LEASE_TICK, Duration::from_millis(50)).await;
    assert!(admission.held(), "under the bound it still holds");
    run_for(LEASE_TICK * 2, Duration::from_millis(50)).await;
    assert!(!admission.held(), "past the bound of runtime time it is let go");
}

/// However starved the host, the wall cap lets a holder go.
#[tokio::test]
async fn a_holder_on_a_host_starved_for_good_lapses_at_the_wall_cap() {
    let (_hub, admission) = held_admission().await;
    let stall = Duration::from_secs(5);
    let mut wall = Duration::ZERO;
    while wall + stall < LEASE_WALL_CAP {
        tokio::time::advance(stall).await;
        settle().await;
        wall += stall;
    }
    assert!(admission.held(), "under the wall cap it still holds");
    tokio::time::advance(stall).await;
    settle().await;
    assert!(!admission.held(), "past the wall cap it is let go");
}

/// A holder that let go ends its lease task at its next tick.
#[tokio::test]
async fn a_released_admission_ends_its_lease_at_once() {
    let (_hub, admission) = held_admission().await;
    admission.release();
    run_for(LEASE_TICK * 2, LEASE_TICK).await;
    assert!(!admission.held());
}

/// Parking a held admission before a slow pre-admission wait drops the mutex at once, ends the
/// old lease task so it never interferes later, preserves `answer_due`, and lets `acquire` take
/// a fresh full-length lease once the wait finishes.
#[tokio::test]
async fn release_for_reacquire_drops_lock_ends_old_lease_and_reacquires_fresh() {
    let (hub, s) = chat().await;
    tokio::time::pause();
    let admission = admit(&s, &hub.scope, Instant::now()).await;
    settle().await;
    assert!(admission.held());
    assert!(s.prompt_admission.try_lock().is_err());
    let original_due = admission.answer_due();

    run_for(ADMISSION_BOUND - LEASE_TICK, Duration::from_millis(50)).await;
    assert!(admission.held(), "still held just before the bound");

    let parked = admission.release_for_reacquire(&s);
    assert_eq!(parked.answer_due(), original_due, "arrival deadline is preserved");
    assert!(
        s.prompt_admission.try_lock().is_ok(),
        "parking releases the session admission mutex immediately"
    );

    // Let the old lease task wake past the original bound and exit cleanly.
    run_for(LEASE_TICK * 4, Duration::from_millis(50)).await;

    // Re-acquire gets a fresh full ADMISSION_BOUND lease with no interference from the old task.
    parked.acquire(&s, &hub.scope).await;
    settle().await;
    assert!(parked.held());
    run_for(ADMISSION_BOUND - LEASE_TICK, Duration::from_millis(50)).await;
    assert!(parked.held(), "re-acquired admission gets a fresh full lease");
    run_for(LEASE_TICK * 2, Duration::from_millis(50)).await;
    assert!(!parked.held(), "re-acquired admission still lapses at its own bound");
}

/// A prompt admitted at the RPC layer that hits a startup adoption wait in `prompt_with` parks
/// its admission lock before awaiting instead of holding and lapsing the 3 s setup lease.
#[tokio::test]
async fn prompt_with_parks_held_admission_while_waiting_for_startup_adoption() {
    let (hub, s) = chat().await;
    hub.adoption_ready.send_replace(false);
    hub.load_plan.lock().unwrap().listed = true;

    let admission = admit(&s, &hub.scope, Instant::now()).await;
    assert!(s.prompt_admission.try_lock().is_err(), "RPC admission holds the session lock");

    let run = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            let opts = PromptOptions { admission: Some(admission), ..PromptOptions::default() };
            hub.prompt_with(&s, vec![json!({"type": "text", "text": "hi"})], "test", false, opts)
                .await
        })
    };

    tokio::time::timeout(Duration::from_secs(2), async {
        while s.prompt_admission.try_lock().is_err() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("prompt_with should park prompt_admission while blocked in wait_adopted");

    hub.adoption_ready.send_replace(true);
    let answer = tokio::time::timeout(Duration::from_secs(10), run)
        .await
        .expect("prompt finishes once adoption completes")
        .unwrap()
        .unwrap();
    assert!(answer.get("stopReason").is_some(), "{answer}");
}

/// `prompt_dedupe_may_scan_disk` returns true when the dedupe index is unloaded or when a resent
/// prompt id may join historical records below the recent window, and false on the O(1) memory
/// fast path (absent or recent-only).
#[tokio::test]
async fn prompt_dedupe_may_scan_disk_gates_admission_parking_for_resends() {
    let (hub, s) = chat().await;
    assert!(
        hub.prompt_dedupe_may_scan_disk(&s, "p-new"),
        "unloaded dedupe index must report disk scan possible"
    );

    hub.append_at(&s, "mux", "inbox", json!({"promptId": "p-old", "from": "peer"}), None, None);
    hub.load_prompt_dedupe_index(&s);

    assert!(
        !hub.prompt_dedupe_may_scan_disk(&s, "p-new"),
        "absent prompt id is answered from memory without disk scan"
    );
    assert!(
        hub.prompt_dedupe_may_scan_disk(&s, "p-old"),
        "historical prompt id below window_floor_seq falls back to disk scan"
    );

    hub.append_at(&s, "mux", "inbox", json!({"promptId": "p-recent", "from": "peer"}), None, None);
    assert!(
        !hub.prompt_dedupe_may_scan_disk(&s, "p-recent"),
        "recent prompt id in the in-memory window does not scan disk"
    );

    let _busy = s.prompt_index.lock().unwrap();
    assert!(
        hub.prompt_dedupe_may_scan_disk(&s, "p-new"),
        "busy prompt_index mutex must report disk scan possible without blocking"
    );
}
