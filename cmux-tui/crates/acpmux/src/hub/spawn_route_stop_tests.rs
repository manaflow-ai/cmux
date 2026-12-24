//! A confirmed account switch ends the chat's work (`Hub::set_chat_route_stopping_work`).

use super::*;

#[tokio::test]
async fn a_confirmed_switch_stops_background_work_and_moves_the_next_turn() {
    let root = tempfile::tempdir().unwrap();
    let (hub, _) = fixture(root.path());
    save_chatgpt(root.path(), "fixture-first-plan");
    let second = "chatgpt-second";
    let (dir, _) = routes::places(&*hub.config.read().await);
    let route = routes::find(dir.as_deref(), ROUTE).unwrap();
    routes::add(dir.as_deref(), second, &route.file, false).unwrap();
    let mut record = chatgpt::store::read(root.path(), ROUTE).unwrap().unwrap();
    record.sub = "fixture-second-account".into();
    record.access_token = "fixture-second-plan".into();
    chatgpt::store::write(root.path(), second, &record).unwrap();

    let session = hub
        .new_session(NewRequest { cwd: Some(root.path().to_owned()), ..NewRequest::default() })
        .await
        .unwrap();
    let prompt = || vec![json!({"type": "text", "text": "hello"})];
    hub.prompt(&session, prompt(), "test", false).await.unwrap();
    let child = hub.child_for(&session).await.unwrap();
    let before = session.meta();
    let update = json!({"params": {"update": {"sessionUpdate": "background_task_update",
        "toolCallId": "worker", "taskId": "worker", "state": "running", "command": "serve"}}});
    let event = hub.append(&session, "in", "background_task_update", update);
    hub.note_process(&session, &event, None);
    assert!(hub.holds_work_below(&session));

    let reply = hub.set_chat_route_stopping_work(&session, Some(second.into())).await.unwrap();
    assert_eq!(reply["applied"], "now", "background work does not hold a confirmed switch");
    assert!(!Arc::ptr_eq(&child, &hub.child_for(&session).await.unwrap()));
    hub.prompt(&session, prompt(), "test", false).await.unwrap();
    assert_eq!(
        session.launch_env.lock().unwrap().as_ref().unwrap()[CHATGPT_TOKEN],
        "fixture-second-plan"
    );
    // The same conversation, model and effort.
    let after = session.meta();
    assert_eq!(after.agent_session_id, before.agent_session_id);
    assert_eq!(after.model_request, before.model_request);
    assert!(!session.route_switch_stops_work.load(Ordering::SeqCst), "asked once, for one switch");
    hub.shutdown_all().await;
}

/// A chat on `ROUTE`, with a second signed-in plan to switch to.
async fn chat_with_a_second_plan(root: &std::path::Path) -> (Arc<Hub>, Arc<Session>, &'static str) {
    let (hub, _) = fixture(root);
    save_chatgpt(root, "fixture-first-plan");
    let second = "chatgpt-second";
    let (dir, _) = routes::places(&*hub.config.read().await);
    let route = routes::find(dir.as_deref(), ROUTE).unwrap();
    routes::add(dir.as_deref(), second, &route.file, false).unwrap();
    let mut record = chatgpt::store::read(root, ROUTE).unwrap().unwrap();
    record.sub = "fixture-second-account".into();
    record.access_token = "fixture-second-plan".into();
    chatgpt::store::write(root, second, &record).unwrap();
    let session = hub
        .new_session(NewRequest { cwd: Some(root.to_owned()), ..NewRequest::default() })
        .await
        .unwrap();
    let hello = vec![json!({"type": "text", "text": "hello"})];
    hub.prompt(&session, hello, "test", false).await.unwrap();
    (hub, session, second)
}

/// A Stop leaves the compaction flag set until the next turn starts: a confirmed switch that waited
/// for it ran that turn on the account the person had just left.
#[tokio::test]
async fn a_confirmed_switch_during_a_compaction_moves_the_next_turn() {
    let root = tempfile::tempdir().unwrap();
    let (hub, session, second) = chat_with_a_second_plan(root.path()).await;
    session.compacting.store(true, Ordering::SeqCst);
    let reply = hub.set_chat_route_stopping_work(&session, Some(second.into())).await.unwrap();
    assert_eq!(reply["applied"], "now");
    let hello = vec![json!({"type": "text", "text": "hello"})];
    hub.prompt(&session, hello, "test", false).await.unwrap();
    assert_eq!(
        session.launch_env.lock().unwrap().as_ref().unwrap()[CHATGPT_TOKEN],
        "fixture-second-plan"
    );
    assert!(!session.route_switch_stops_work.load(Ordering::SeqCst));
    hub.shutdown_all().await;
}

/// A prompt past its restart check, its turn not published yet, holds only the turn lock: the
/// confirmed switch counts a Stop it sees, instead of letting it run on the old account.
#[tokio::test]
async fn a_confirmed_switch_stops_a_prompt_that_is_starting() {
    let root = tempfile::tempdir().unwrap();
    let (hub, session, second) = chat_with_a_second_plan(root.path()).await;
    let starting = session.turn_lock.lock().await;
    let stops = session.cancels.load(Ordering::SeqCst);
    let reply = hub.set_chat_route_stopping_work(&session, Some(second.into())).await.unwrap();
    assert_eq!(reply["applied"], "after-cancel");
    assert!(session.cancels.load(Ordering::SeqCst) > stops, "the starting prompt sees a Stop");
    drop(starting);
    hub.shutdown_all().await;
}
