//! What Ollama's reviewer leaves to the person reaches the person (`ollama/review.rs`), whatever
//! policy the chat holds.
use super::*;

#[tokio::test]
async fn what_the_reviewer_leaves_to_the_person_no_policy_answers() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, dir.path()).unwrap();
    let hub = Hub::new(config, store);
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "ollama-auto", "name": "Auto",
        "harness": "ollama", "family": "ollama", "cwd": dir.path(), "status": "ready",
        "createdAt": 1, "updatedAt": 1, "permissionPolicy": "approve-all",
        "modes": {"currentModeId": "auto", "availableModes": [
            {"id": "ask", "name": "Ask"}, {"id": "auto", "name": "Auto"},
            {"id": "yolo", "name": "Full access"},
        ]},
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    let request = |left: bool| {
        json!({"sessionId": "ollama-auto", "toolCall": {
            "toolCallId": "t", "title": "Read a.txt", "kind": "read",
            "_meta": {"cmux": {"asksPerson": left}},
        }, "options": [
            {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
            {"optionId": "reject", "name": "Reject", "kind": "reject_once"},
        ]})
    };
    let ask = |left: bool| {
        let epoch = session.permission_epoch.load(Ordering::SeqCst);
        let (hub, session, request) = (hub.clone(), session.clone(), request(left));
        tokio::spawn(async move {
            hub.handle_permission(&session, request, epoch, Some("turn-1".into())).await
        })
    };
    // The chat allowance answers only while a turn runs.
    *session.turn.lock().unwrap() =
        Some(TurnInfo { turn_id: "turn-1".into(), ..TurnInfo::default() });
    assert_eq!(ask(false).await.unwrap()["outcome"]["optionId"], "allow", "the policy answers");
    // Nor does an earlier "allow for this chat", which answers the rest.
    hub.set_policy(&session, PermissionPolicy::Ask).await;
    session.permissions.lock().unwrap().chat_allowed = true;
    assert_eq!(ask(false).await.unwrap()["outcome"]["optionId"], "allow", "the allowance answers");
    let left = ask(true);
    tokio::time::timeout(std::time::Duration::from_secs(10), async {
        while session.pending_permissions().is_empty() {
            assert!(!left.is_finished(), "answered without the person");
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("the question waits for the person");
    left.abort();

    // Picking Ask takes back every policy that would answer for the person, and no narrower one.
    let params = json!({"modeId": "ask"});
    for (held, then) in [
        ("approve-all", "ask"),
        ("approve-edits", "ask"),
        ("approve-reads", "ask"),
        ("ask", "ask"),
        ("deny-all", "deny-all"),
    ] {
        hub.set_policy(&session, held.parse().unwrap()).await;
        hub.person_widens_policy_for(&session, method::SESSION_SET_MODE, &params).await;
        assert_eq!(session.meta().permission_policy.as_deref(), Some(then), "{held}");
    }
}
