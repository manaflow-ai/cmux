//! The source's side of a parked circuit (`hub/transfer_park.rs`): a body reaches a waiter or
//! falls back to the hub, and a hand-off with no answer is never retried over the hub.

use super::*;
use crate::config::{Config, StoreMode};
use std::time::Duration;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const PEER: &str = "peer-daemon";

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// A prepare going to `PEER`, and the `await_move` params for its stage.
fn prepared() -> (Value, std::path::PathBuf) {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let prepare_id = format!("pre-parktest{}x{n}", std::process::id());
    let dir = transfers_dir().join(&prepare_id);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(TO_HUB), PEER).unwrap();
    let stage_id = format!("st{}", &prepare_id[4..]);
    (json!({"transferId": prepare_id, "stageId": stage_id}), dir)
}

#[tokio::test]
async fn only_the_prepares_target_parks() {
    let hub = hub();
    let (params, dir) = prepared();
    assert!(hub.park_move("someone-else", &params).is_err());
    assert!(hub.park_move("", &params).is_err());
    let parking = hub.park_move(PEER, &params).unwrap();
    assert!(hub.has_parked_move(&parking.stage_id));
    hub.unpark_move(&parking.stage_id, parking.id);
    assert!(!hub.has_parked_move(&parking.stage_id));
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_circuit_closed_before_the_hand_off_leaves_the_move_to_the_hub() {
    let hub = hub();
    let (params, dir) = prepared();
    let body = json!({"transferId": "t-1"});
    let wait = Duration::from_secs(5);

    // Unparked and closed (`await_move`'s timeout or close path).
    let parking = hub.park_move(PEER, &params).unwrap();
    let stage = parking.stage_id.clone();
    hub.unpark_move(&stage, parking.id);
    drop(parking);
    assert!(hub.move_over_circuit(PEER, &stage, body.clone(), wait).await.is_none());

    // Closed while still registered: the send fails and the body comes back.
    let parking = hub.park_move(PEER, &params).unwrap();
    drop(parking.hand);
    assert!(hub.move_over_circuit(PEER, &stage, body.clone(), wait).await.is_none());

    // Handed over, then given back unsent (a close racing the hand-off).
    let mut parking = hub.park_move(PEER, &params).unwrap();
    let waiter = tokio::spawn(async move {
        let handoff = (&mut parking.hand).await.unwrap();
        let _ = handoff.answer.send(Err(Unmoved::NotSent));
    });
    assert!(hub.move_over_circuit(PEER, &stage, body.clone(), wait).await.is_none());
    waiter.await.unwrap();

    // A waiter parked by another machine never takes the body.
    let _parking = hub.park_move(PEER, &params).unwrap();
    assert!(hub.move_over_circuit("someone-else", &stage, body, wait).await.is_none());
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_hand_off_with_no_answer_is_unknown_never_the_hub() {
    let hub = hub();
    let (params, dir) = prepared();
    let wait = Duration::from_secs(5);

    // The circuit drops after it took the body: its answer sender goes with it.
    let mut parking = hub.park_move(PEER, &params).unwrap();
    let stage = parking.stage_id.clone();
    let waiter = tokio::spawn(async move { drop((&mut parking.hand).await.unwrap()) });
    let answered = hub.move_over_circuit(PEER, &stage, json!({}), wait).await;
    let error = answered.expect("a body handed over is never left to the hub").unwrap_err();
    assert!(error.message.contains("transfer.unanswered"), "{}", error.message);
    assert_eq!(error.data.as_ref().unwrap()["unknown"], true);
    waiter.await.unwrap();

    // Taken and never answered within the wait: the same.
    let mut parking = hub.park_move(PEER, &params).unwrap();
    let (held_tx, held_rx) = tokio::sync::oneshot::channel();
    let waiter = tokio::spawn(async move {
        let _ = held_tx.send((&mut parking.hand).await.unwrap());
    });
    let answered = hub.move_over_circuit(PEER, &stage, json!({}), Duration::from_millis(200)).await;
    let error = answered.expect("a body handed over is never left to the hub").unwrap_err();
    assert!(error.message.contains("transfer.unanswered"), "{}", error.message);
    waiter.await.unwrap();
    drop(held_rx);

    // A refusal comes back as the hub path's.
    let mut parking = hub.park_move(PEER, &params).unwrap();
    let waiter = tokio::spawn(async move {
        let handoff = (&mut parking.hand).await.unwrap();
        let mut answering = Some(("t-2".to_owned(), handoff.answer));
        take_moved(&mut answering, &json!({"transferId": "t-2", "error": {"message": "no"}}))
            .unwrap();
    });
    let error = hub.move_over_circuit(PEER, &stage, json!({}), wait).await.unwrap().unwrap_err();
    assert_eq!(error.data.as_ref().unwrap()["refused"], true);
    waiter.await.unwrap();

    // And a result as the hub's answer.
    let mut parking = hub.park_move(PEER, &params).unwrap();
    let waiter = tokio::spawn(async move {
        let handoff = (&mut parking.hand).await.unwrap();
        let mut answering = Some(("t-3".to_owned(), handoff.answer));
        take_moved(&mut answering, &json!({"transferId": "t-3", "result": {"sessionId": "s"}}))
            .unwrap();
    });
    let moved = hub.move_over_circuit(PEER, &stage, json!({}), wait).await.unwrap().unwrap();
    assert_eq!(moved["moved"]["sessionId"], "s");
    assert_eq!(moved["daemonId"], PEER);
    waiter.await.unwrap();
    let _ = std::fs::remove_dir_all(dir);
}

/// A move's listing told over its circuit (`note_listed`) answers the source's `listed` ask
/// whether it came before or after that ask, with no hub trip.
#[tokio::test]
async fn a_listing_told_over_the_circuit_answers_the_ask_before_or_after_it() {
    let early = format!("t-told-early-{}", std::process::id());
    let told = json!({"transferId": early, "listed": true, "listedMs": 277});
    note_listed(PEER, Some(&early), &told).unwrap();
    let answer = tokio::time::timeout(Duration::from_millis(50), listed_over_circuit(&early, PEER))
        .await
        .expect("told before the ask: answered at once");
    assert_eq!(answer, json!({"listed": true, "listedMs": 277, "via": "circuit"}));

    let late = format!("t-told-late-{}", std::process::id());
    let asking = tokio::spawn({
        let late = late.clone();
        async move { listed_over_circuit(&late, PEER).await }
    });
    tokio::time::sleep(Duration::from_millis(20)).await;
    let told = json!({"transferId": late, "listed": true, "listedMs": 90});
    note_listed(PEER, Some(&late), &told).unwrap();
    let answer = tokio::time::timeout(Duration::from_secs(2), asking).await.unwrap().unwrap();
    assert_eq!(answer["listedMs"], 90);
}

/// Only the circuit a move was answered on tells that move's listing; an ask naming another
/// machine never takes it (it waits on the hub, as before).
#[tokio::test]
async fn only_the_moves_own_circuit_tells_its_listing() {
    let id = format!("t-told-own-{}", std::process::id());
    let told = json!({"transferId": id, "listed": true, "listedMs": 1});
    assert!(note_listed(PEER, None, &told).is_err(), "no move answered on this circuit");
    assert!(note_listed(PEER, Some("t-other"), &told).is_err(), "another move's circuit");
    note_listed(PEER, Some(&id), &told).unwrap();
    let elsewhere = listed_over_circuit(&id, "someone-else");
    assert!(tokio::time::timeout(Duration::from_millis(50), elsewhere).await.is_err());
}

/// Before→after for the source's `listed` ask (`transfer_hub_listed`): over the hub it waited
/// the heartbeat and then the hub's legs (the 2026-12-01 00:48Z probe: `listedMs` 277, the ask
/// 481 ms after the commit); raced with the circuit it is answered when the target tells it,
/// here with a 250 ms stand-in for the hub's legs.
#[tokio::test]
async fn the_circuits_listing_beats_the_hubs_legs() {
    let id = format!("t-told-race-{}", std::process::id());
    let heartbeat = Duration::from_millis(60);
    let hub_legs = Duration::from_millis(250);
    let started = std::time::Instant::now();
    tokio::spawn({
        let id = id.clone();
        async move {
            tokio::time::sleep(heartbeat).await;
            let told = json!({"transferId": id, "listed": true, "listedMs": 60});
            note_listed(PEER, Some(&id), &told).unwrap();
        }
    });
    let answer = tokio::select! {
        biased;
        told = listed_over_circuit(&id, PEER) => told,
        _ = tokio::time::sleep(heartbeat + hub_legs) => json!({"via": "hub"}),
    };
    let after = started.elapsed();
    eprintln!("listed: before {:?} (heartbeat + hub legs), after {after:?}", heartbeat + hub_legs);
    assert_eq!(answer["via"], "circuit");
    assert!(after < heartbeat + hub_legs, "{after:?}");
}

/// The stage's split as the source answers it: the hub's control legs are what the target's
/// own steps leave of the source's wait.
#[test]
fn a_stages_split_names_the_hubs_legs() {
    let target = json!({"guardMs": 3, "dialMs": 850, "pagesMs": 120, "finishMs": 15,
                        "targetMs": 990});
    let steps =
        super::super::transfer_hub_precopy::stage_steps(&target, Duration::from_millis(1296));
    assert_eq!(steps["stageMs"], 1296);
    assert_eq!(steps["controlMs"], 306);
    assert_eq!(steps["dialMs"], 850);
    // A target before the split: only the source's own wait.
    let old = super::super::transfer_hub_precopy::stage_steps(&Value::Null, Duration::ZERO);
    assert_eq!(old, json!({"stageMs": 0}));
}

/// Only the machine a prepare goes to (its `to-hub`) tells that stage over a circuit; the
/// source's wait takes it whether it came before or after, and an ask naming another machine
/// never takes it (it waits on the hub, as before).
#[tokio::test]
async fn only_the_prepares_target_tells_its_stage() {
    let (params, dir) = prepared();
    let prepare_id = params["transferId"].as_str().unwrap().to_owned();
    let told = json!({"transferId": prepare_id, "stageId": params["stageId"],
                      "stageSteps": {"targetMs": 990}});
    assert!(note_staged("someone-else", &told).is_err(), "not the prepare's target");
    assert!(note_staged("", &told).is_err());
    let unplain = json!({"transferId": "t-not-a-prepare", "stageId": params["stageId"]});
    assert!(note_staged(PEER, &unplain).is_err(), "a move id is not a stage's");
    let elsewhere = staged_over_circuit(&prepare_id, "someone-else");
    assert!(tokio::time::timeout(Duration::from_millis(50), elsewhere).await.is_err());

    note_staged(PEER, &told).unwrap();
    let answer =
        tokio::time::timeout(Duration::from_millis(50), staged_over_circuit(&prepare_id, PEER))
            .await
            .expect("told before the wait: answered at once");
    assert_eq!(answer["stageId"], params["stageId"]);
    assert_eq!(answer["stageSteps"]["targetMs"], 990);
    let _ = std::fs::remove_dir_all(dir);
}

/// Before→after for the source's stage (`send_stage`): over the hub it waited the target's
/// work and then the op `move`'s answer legs (the 2026-12-01 00:48Z probe: `controlMs` about
/// 300 to 500 of each stage); raced with the circuit it is answered when the target tells it,
/// here with a 250 ms stand-in for the hub's legs.
#[tokio::test]
async fn the_circuits_stage_beats_the_hubs_legs() {
    let (params, dir) = prepared();
    let prepare_id = params["transferId"].as_str().unwrap().to_owned();
    let target_work = Duration::from_millis(60);
    let hub_legs = Duration::from_millis(250);
    let started = std::time::Instant::now();
    tokio::spawn({
        let told = json!({"transferId": prepare_id, "stageId": params["stageId"],
                          "stageSteps": {"targetMs": 60}});
        async move {
            tokio::time::sleep(target_work).await;
            note_staged(PEER, &told).unwrap();
        }
    });
    let answer = tokio::select! {
        biased;
        told = staged_over_circuit(&prepare_id, PEER) => told,
        _ = tokio::time::sleep(target_work + hub_legs) => json!({"via": "hub"}),
    };
    let after = started.elapsed();
    eprintln!("stage: before {:?} (target + hub legs), after {after:?}", target_work + hub_legs);
    assert_eq!(answer["stageId"], params["stageId"], "{answer}");
    assert!(after < target_work + hub_legs, "{after:?}");
    let _ = std::fs::remove_dir_all(dir);
}
