//! A question the person answered in chat instead of picking an option is declined with that
//! reason (`Answerer::in_chat`), so the agent is never told "The user rejected this action"
//! (Leo, 2026-12-05: "ALSO THIS DOESNT WORK"). An answer in chat never grants anything.
#![cfg(unix)]
use super::*;
use super::person::Answerer;
use std::time::Duration;

fn fixture() -> (tempfile::TempDir, Arc<Hub>, Arc<Session>) {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap().join("repo");
    std::fs::create_dir(&cwd).unwrap();
    let mut config = Config { permission_policy: PermissionPolicy::Ask, ..Default::default() };
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, dir.path()).unwrap();
    let hub = Hub::new(config, store);
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "Chat",
        "harness": "claude", "cwd": cwd, "status": "ready", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    (dir, hub, session)
}

fn question() -> Value {
    json!({"sessionId": "chat", "toolCall": {
        "toolCallId": "q-1", "title": "AskUserQuestion", "kind": "other",
        "rawInput": {"questions": [{"question": "Which one?", "header": "Pick",
            "multiSelect": false, "options": [{"label": "A"}, {"label": "B"}, {"label": "C"}]}]}
    }, "options": [
        {"optionId": "allow_once", "name": "Answer", "kind": "allow_once"},
        {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
    ]})
}

async fn open(hub: &Arc<Hub>, session: &Arc<Session>) -> (tokio::task::JoinHandle<Value>, String) {
    let (h, s) = (hub.clone(), session.clone());
    let epoch = session.permission_epoch.load(Ordering::SeqCst);
    let ask = tokio::spawn(async move { h.handle_permission(&s, question(), epoch, None).await });
    for _ in 0..1000 {
        if let Some((id, _)) = session.pending_permissions().into_iter().next() {
            return (ask, id);
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("the question never opened");
}

#[test]
fn in_chat_is_read_from_the_answer() {
    let params = json!({"permissionId": "p", "optionId": "reject_once", "inChat": true});
    assert!(Answerer::of(true, &params).in_chat);
    let params = json!({"permissionId": "p", "optionId": "reject_once", "inChat": "yes"});
    assert!(!Answerer::of(true, &params).in_chat, "only a literal true");
    assert!(!Answerer::of(true, &json!({"permissionId": "p"})).in_chat);
}

#[tokio::test]
async fn a_decline_for_an_answer_in_chat_says_so() {
    let (_dir, hub, session) = fixture();
    let (ask, id) = open(&hub, &session).await;
    let answerer = Answerer { person: true, in_chat: true, ..Default::default() };
    hub.respond_permission(&session, &id, Some("reject_once".into()), None, None, answerer, Control::Local)
        .await
        .unwrap();
    let result = tokio::time::timeout(Duration::from_secs(5), ask).await.unwrap().unwrap();
    assert_eq!(result["outcome"]["optionId"], "reject_once", "{result}");
    assert_eq!(result["_meta"]["acpmux"]["reason"], "answered_in_chat", "{result}");
    assert_eq!(result["_meta"]["acpmux"]["message"], super::permissions::IN_CHAT_MESSAGE);
}

#[tokio::test]
async fn a_plain_decline_carries_no_in_chat_reason() {
    let (_dir, hub, session) = fixture();
    let (ask, id) = open(&hub, &session).await;
    let answerer = Answerer { person: true, ..Default::default() };
    hub.respond_permission(&session, &id, Some("reject_once".into()), None, None, answerer, Control::Local)
        .await
        .unwrap();
    let result = tokio::time::timeout(Duration::from_secs(5), ask).await.unwrap().unwrap();
    assert!(result.pointer("/_meta/acpmux/reason").is_none(), "{result}");
}

#[tokio::test]
async fn an_answer_in_chat_never_allows() {
    let (_dir, hub, session) = fixture();
    let (ask, id) = open(&hub, &session).await;
    let answerer = Answerer { person: true, in_chat: true, ..Default::default() };
    let refused = hub
        .respond_permission(&session, &id, Some("allow_once".into()), None, None, answerer, Control::Local)
        .await
        .unwrap_err();
    assert!(refused.message.contains("inChat"), "{}", refused.message);
    assert_eq!(session.pending_permissions().len(), 1, "the question is still open");
    ask.abort();
}
