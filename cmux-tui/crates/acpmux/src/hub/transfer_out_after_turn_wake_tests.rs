//! An `--after-turn` move begins the moment the running turn ends, not a poll later, and no
//! queued or new prompt starts another turn ahead of it while it waits (the ring probe's 180 s
//! stall, 2026-11-30: a 250 ms poll let each queued prompt take the turn lock first).

use super::super::*;
use crate::config::{Config, StoreMode};
use serde_json::json;
use std::time::{Duration, Instant};

fn running_turn() -> TurnInfo {
    TurnInfo {
        trigger: false,
        started_at: 1,
        client: "test".into(),
        prompt_preview: String::new(),
        masked_preview: String::new(),
        turn_id: "turn-busy".into(),
        prompt_id: "prompt-busy".into(),
        turn_seq: 1,
        control: Control::Web,
        doing: Default::default(),
        notice: false,
        persons: false,
        accepted: true,
        device: None,
    }
}

#[tokio::test]
async fn an_after_turn_move_begins_when_the_turn_ends_and_holds_new_turns_meanwhile() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    let hub = Hub::new(config, store);
    let id = format!("after-turn-wake-{}", uuid::Uuid::now_v7());
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id,
        "harness": "fake", "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    *session.turn.lock().unwrap() = Some(running_turn());

    let begin = json!({"sessionId": session.id, "afterTurn": true, "afterTurnTimeoutMs": 30_000});
    let mover = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.transfer_request("_acpmux/transfer_begin", &begin).await })
    };
    let deadline = Instant::now() + Duration::from_secs(5);
    while !session.move_waiting() {
        assert!(Instant::now() < deadline, "the move never waited for the turn");
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    // While it waits, no turn may start ahead of it: queued prompts see it as a move.
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!mover.is_finished(), "the move began under a running turn");
    assert!(session.move_waiting());

    // The turn ends: the move begins at once, well inside the 1 s backstop.
    let ended = Instant::now();
    session.clear_turn();
    let begun = tokio::time::timeout(Duration::from_secs(5), mover).await.unwrap().unwrap();
    let took = ended.elapsed();
    let begun = begun.expect("the move begins once the turn ends");
    assert!(took < Duration::from_millis(500), "began {took:?} after the turn ended");
    assert!(!session.move_waiting(), "the wait mark outlived the wait");
    assert!(session.moving().is_some(), "the move holds the chat");

    let abort = json!({"sessionId": session.id, "transferId": begun["transferId"], "epoch": begun["epoch"]});
    hub.transfer_request("_acpmux/transfer_abort", &abort).await.unwrap();
}
