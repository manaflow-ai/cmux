//! A message that reaches a chat's previous holder during or right after its move answers where
//! the chat went (`queue_closing.rs` `closed_error`), never the plain "closing" refusal a
//! sender's outbox and the mesh relay read as a failure and drop (`server/outbox.rs` `next`;
//! its `Moved`/`Moving` cases: `server/outbox_moved_next_tests.rs`). The super-highway ring lost
//! ~70% of its messages on this path (`lost_by` "prev", 2026-11-30).

use super::super::*;
use crate::prompt_class::PromptClass;
use serde_json::json;

fn hub_with_chat(id: &str) -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": id, "name": id,
        "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let session = hub.resolve(id).unwrap();
    (hub, session)
}

/// Another agent's message to `session`, through the inbox as a relayed send arrives.
async fn send(hub: &Arc<Hub>, session: &Arc<Session>, id: &str) -> Result<Value, RpcError> {
    let blocks = [json!({"type": "text", "text": id})];
    hub.inbox_accept(
        session,
        &blocks,
        "test",
        id,
        "ring-sender",
        PromptClass::Fyi,
        true,
        None,
        None,
        None,
        false,
        false,
        None,
        &mut |_| {},
    )
    .await
}

fn moved_to(e: &RpcError) -> Option<Value> {
    e.data.as_ref().and_then(|d| d.get("movedTo")).cloned()
}

#[tokio::test]
async fn a_send_to_the_old_holder_during_and_after_a_move_says_where_the_chat_went() {
    let (hub, chat) = hub_with_chat("prev-holder");
    let transfer = uuid::Uuid::now_v7().to_string();
    *chat.moving.lock().unwrap() = Some(transfer.clone());
    // A stopped chat is closed before its move (`transfer_out.rs`): mid-move, a send is
    // waited for (`transfer.moving`), not refused as closing.
    chat.meta.lock().unwrap().status = SessionStatus::Closed;
    let during = send(&hub, &chat, "msg-during").await.expect_err("a chat mid-move takes none");
    assert!(during.message.starts_with("transfer.moving"), "mid-move answered {during:?}");

    // Committed: the old copy is closed, and a send to it is told where the chat runs now.
    chat.meta.lock().unwrap().status = SessionStatus::Idle;
    let to = json!({"host": "far-host", "sessionId": chat.id});
    hub.transfer_commit_with_epoch(
        &chat,
        &transfer,
        to.clone(),
        Some(chat.ownership_epoch()),
        None,
    )
    .await
    .unwrap();
    assert_eq!(chat.status(), SessionStatus::Closed);
    for id in ["msg-after-1", "msg-after-2"] {
        let after = send(&hub, &chat, id).await.expect_err("the old copy runs nothing");
        assert_eq!(moved_to(&after), Some(to.clone()), "{id} answered {after:?}");
    }
    assert!(chat.inbox().items.is_empty(), "the tombstone kept a message");
}

/// A chat closed for good (no move) still answers the plain refusal.
#[tokio::test]
async fn a_send_to_a_chat_closed_without_a_move_is_refused_as_closing() {
    let (hub, chat) = hub_with_chat("closed-chat");
    chat.meta.lock().unwrap().status = SessionStatus::Closed;
    let e = send(&hub, &chat, "msg-closed").await.expect_err("closed");
    assert_eq!(moved_to(&e), None);
    assert_eq!(e.data.as_ref().and_then(|d| d.get("reason")), Some(&json!("session.closing")));
}
