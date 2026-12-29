use super::*;
use crate::config::{Config, StoreMode};

/// The agent's own answer to a turn settled `outcome_unknown` ("never received this turn's
/// prompt") came after all: the turn ends as the agent ended it, not as a failure.
#[tokio::test]
async fn a_late_answer_settles_an_outcome_unknown_turn_as_done() {
    let root = std::env::temp_dir().join(format!("acpmux-late-answer-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": "c1", "name": "c1", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    drop(store);
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    let session = hub.resolve("c1").unwrap();
    hub.append(
        &session,
        "mux",
        "turn_started",
        json!({"turnId": "t", "promptId": "p", "prompt": "go", "client": "cli"}),
    );
    let failed = json!({"status": "failed", "detail": "outcome_unknown", "turnSeq": 1, "turnId": "t", "promptId": "p", "error": "never received", "errorText": "never received", "trigger": false});
    hub.append_unknown_outcome(&session, failed.clone());
    assert_eq!(session.read_meta(|m| m.last_turn.clone()).unwrap().to_value()["status"], "failed");
    hub.settle_late_answer(&session, &failed, &json!({"stopReason": "end_turn"}));
    let last = hub
        .events("c1", 0, 10_000)
        .unwrap()
        .into_iter()
        .rfind(|e| e.kind == "turn_result")
        .expect("a turn_result");
    assert_eq!(last.msg["status"], "completed", "{:?}", last.msg);
    assert_eq!(last.msg["stopReason"], "end_turn");
    assert_eq!(last.msg["turnId"], "t");
    assert_eq!(
        session.read_meta(|m| m.last_turn.clone()).unwrap().to_value()["status"],
        "completed"
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
