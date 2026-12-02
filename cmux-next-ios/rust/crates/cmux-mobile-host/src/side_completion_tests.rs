use super::*;

#[test]
fn only_the_matching_reply_completes_a_request() {
    let completion = SideCompletion::default();
    let (line, mut wait) =
        completion.prepare(br#"{"id":12,"cmd":"select-tab","surface":5}"#.to_vec(), None).unwrap();
    assert_eq!(serde_json::from_slice::<Value>(&line).unwrap()["id"], 12);
    completion.answer(br#"{"id":12,"event":"tree-changed"}"#.to_vec());
    completion.answer(br#"{"id":13,"ok":true}"#.to_vec());
    assert!(matches!(wait.try_recv(), Err(oneshot::error::TryRecvError::Empty)));
    let reply = br#"{"id":12,"ok":true}"#.to_vec();
    assert_eq!(completion.answer(reply.clone()), reply);
    assert!(wait.try_recv().is_ok());
}

#[test]
fn missing_and_null_ids_complete_without_exposing_the_internal_id() {
    let completion = SideCompletion::default();
    for request in [serde_json::json!({"cmd":"identify"}), serde_json::json!({"id":null,"cmd":"identify"})] {
        let original_id = request.get("id").cloned();
        let (line, mut wait) = completion.prepare(request.to_string().into_bytes(), None).unwrap();
        let forwarded: Value = serde_json::from_slice(&line).unwrap();
        assert!(forwarded["id"].as_str().is_some_and(|id| id.starts_with("mobile-side-")));

        // An uncorrelated daemon reply must not unblock this request.
        completion.answer(br#"{"ok":true}"#.to_vec());
        completion.answer(br#"{"id":null,"ok":true}"#.to_vec());
        assert!(matches!(wait.try_recv(), Err(oneshot::error::TryRecvError::Empty)));

        let reply = serde_json::json!({"id":forwarded["id"],"ok":true});
        let reply = completion.answer(reply.to_string().into_bytes());
        let restored: Value = serde_json::from_slice(&reply).unwrap();
        assert_eq!(restored.get("id"), original_id.as_ref());
        assert_eq!(restored["ok"], true);
        assert!(wait.try_recv().is_ok());
    }
}

#[test]
fn closed_scope_drops_pending_and_rejects_late_registration() {
    let completion = Arc::new(SideCompletion::default());
    let scope = completion.scope();
    let task_handle = Arc::clone(&completion);
    let (_, mut waiting) = completion.prepare(br#"{"cmd":"identify"}"#.to_vec(), None).unwrap();
    drop(scope);
    assert!(matches!(waiting.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
    // A child task can outlive the service's scope, but cannot add work.
    assert!(task_handle.prepare(br#"{"cmd":"identify"}"#.to_vec(), None).is_none());
}
