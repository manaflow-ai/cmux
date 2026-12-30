//! The source's side of a parked circuit (`hub/transfer_park.rs`): a body reaches a waiter or
//! falls back to the hub, and a hand-off with no answer is never retried over the hub.

use super::*;
use crate::config::{Config, StoreMode};
use std::time::Duration;

fn fake() -> &'static str {
    crate::manifest_path("/tests/fake_agent.py")
}
const PEER: &str = "peer-daemon";

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake()]}},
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

struct RefusingPages(&'static str);

impl super::transfer_pull::PageSource for RefusingPages {
    fn call<'a>(
        &'a mut self,
        _method: &'a str,
        _params: Value,
    ) -> futures::future::BoxFuture<'a, Result<Value, RpcError>> {
        let msg = self.0;
        Box::pin(async move { Err(RpcError::new(-32000, msg)) })
    }
}

#[tokio::test]
async fn park_for_move_cleans_up_stage_dir_when_source_reports_not_yours() {
    let hub = hub();
    let stage_id = format!("parkclean-{}", uuid::Uuid::now_v7());
    let stage_dir = transfers_dir().join(format!("in-{stage_id}"));
    std::fs::create_dir_all(&stage_dir).unwrap();
    std::fs::write(stage_dir.join("dummy"), "bytes").unwrap();
    assert!(stage_dir.is_dir());

    hub.clone()
        .park_for_move(
            Box::new(RefusingPages("transfer.not_yours: this move does not go to the machine")),
            PEER.to_owned(),
            None,
            "pre-gone".to_owned(),
            stage_id.clone(),
            "s-1".to_owned(),
        )
        .await;
    assert!(
        !stage_dir.exists(),
        "stranded stage directory must be removed when source no longer holds the prepare"
    );

    // By contrast, a transient transport drop does not delete the stage immediately so a
    // hub-delivered move can still claim it.
    let stage_id2 = format!("parkkeep-{}", uuid::Uuid::now_v7());
    let stage_dir2 = transfers_dir().join(format!("in-{stage_id2}"));
    std::fs::create_dir_all(&stage_dir2).unwrap();
    hub.park_for_move(
        Box::new(RefusingPages("circuit closed")),
        PEER.to_owned(),
        None,
        "pre-keep".to_owned(),
        stage_id2,
        "s-1".to_owned(),
    )
    .await;
    assert!(stage_dir2.is_dir(), "transient circuit close should keep stage for hub fallback");
    let _ = std::fs::remove_dir_all(&stage_dir2);
}
