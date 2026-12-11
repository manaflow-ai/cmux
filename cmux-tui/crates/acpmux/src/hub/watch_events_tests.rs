use super::*;
use crate::hub::Session;
use std::sync::Arc;

fn chunk(text: &str, ids: usize) -> Value {
    let mut msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c",
        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}});
    // Short id fields that, read first, would fill the stub before its text.
    for n in 0..ids {
        msg[format!("field{n:03}Id")] = json!("i".repeat(200));
    }
    msg
}

/// A `match` at the longest a watch takes, split across two long reply chunks that both come
/// as stubs, is still found: each stub keeps at least the pattern's length of its text's ends,
/// before any field (review of #40800: a 5000-char pattern across an 80 KB chunk was lost).
#[test]
fn a_longest_match_across_two_stubbed_chunks_is_found() {
    let pattern = format!("{}{}", "a".repeat(1500), "b".repeat(crate::hub::MAX_MATCH_BYTES - 1500));
    let first = format!("{}{}", "x".repeat(80 * 1024), "a".repeat(1500));
    let second =
        format!("{}{}", "b".repeat(crate::hub::MAX_MATCH_BYTES - 1500), "y".repeat(80 * 1024));
    let mut c = Cursor::default();
    for text in [&first, &second] {
        let stub = super::super::paging::stub_msg(&chunk(text, 60), 90 * 1024, Some(&pattern));
        let omitted = &stub["_meta"]["acpmux"]["omitted"];
        assert_eq!(omitted["matched"], false, "neither chunk holds it alone");
        c.stub_text(omitted, Some(&pattern));
    }
    assert!(c.matched, "the match across the two chunks was lost");
}

/// A hub holding one session, and a once watch on it for a reply that starts with `FINAL`.
fn final_watch() -> (Arc<Hub>, Arc<Session>, super::super::watches::Watch) {
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "lane", "name": "lane",
        "harness": "fake", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    let store = crate::store::MemoryStore::default();
    crate::store::Store::save(&store, &meta).unwrap();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    let watch = super::super::watches::Watch {
        id: "w".into(),
        to: "starter".into(),
        sessions: vec![session.id.clone()],
        until: vec!["ready".into(), "permission".into()],
        match_text: Some("FINAL".into()),
        match_in: MatchIn::ReplyStart,
        once: true,
        active: true,
        cursors: [(session.id.clone(), Default::default())].into_iter().collect(),
        ..Default::default()
    };
    (hub, session, watch)
}

fn said(hub: &Hub, session: &Session, text: &str) {
    hub.append(
        session,
        "in",
        "agent_message_chunk",
        json!({"jsonrpc": "2.0", "method": "session/update",
        "params": {"sessionId": session.id, "update": {"sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": text}}}}),
    );
}

const ROUTE: &str = "The model route isn't answering (route.example): the agent tried 7 times and its model has not answered since the chat started, so acpmux ended the turn instead of waiting out the agent's retries. Retry when the route is back.";

/// A watch for a lane's final report never woke when the lane's turn failed: the turn had no
/// reply to match, so its starter waited on, told nothing (25 min and 2 h on one host). A failed
/// turn that nothing retries wakes it, with the error; a turn that only says something else
/// still does not.
#[tokio::test]
async fn a_failed_turn_wakes_a_watch_that_waits_for_a_matching_reply() {
    let (hub, session, mut watch) = final_watch();
    let rows = |hub: Arc<Hub>, mut watch: super::super::watches::Watch, id: String| async move {
        let (rows, _) = collect(&hub, &mut watch, &id).await.unwrap();
        (rows, watch)
    };
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t1"}));
    said(&hub, &session, "Working on it.");
    hub.append(&session, "mux", "turn_result", json!({"turnId": "t1", "status": "completed"}));
    let (found, w) = rows(hub.clone(), watch, session.id.clone()).await;
    watch = w;
    assert!(found.is_empty(), "a reply that is not the report woke it: {found:?}");

    assert_eq!(crate::turn_errors::resume_cause(ROUTE, ROUTE), None, "this error is retried");
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t2"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"turnId": "t2", "status": "failed", "errorText": ROUTE}),
    );
    let (found, w) = rows(hub.clone(), watch, session.id.clone()).await;
    watch = w;
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(found[0].contains("is failed") && found[0].contains("isn't answering"), "{found:?}");
    let (found, _) = rows(hub.clone(), watch, session.id.clone()).await;
    assert!(found.is_empty(), "the same failure woke it twice: {found:?}");
}

/// A turn the hub retries by itself (its agent process died) wakes no one until the retries are
/// over: then once, with the last error. A retry a person stopped wakes no one.
#[tokio::test]
async fn a_retried_failure_wakes_the_watch_only_when_its_retries_give_up() {
    let (hub, session, mut watch) = final_watch();
    let died = "agent process closed";
    assert!(crate::turn_errors::resume_cause(died, died).is_some(), "this error is not retried");
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t1"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"turnId": "t1", "status": "failed", "errorText": died}),
    );
    hub.append(&session, "mux", "auto_resume_scheduled", json!({"turnId": "t1"}));
    let (found, _) = collect(&hub, &mut watch, &session.id).await.unwrap();
    assert!(found.is_empty(), "a failure the hub retries woke it: {found:?}");

    hub.append(&session, "mux", "auto_resume_settled", json!({"turnId": "t1", "why": "stopped"}));
    let (found, _) = collect(&hub, &mut watch, &session.id).await.unwrap();
    assert!(found.is_empty(), "a person's Stop woke it: {found:?}");

    hub.append(&session, "mux", "turn_started", json!({"turnId": "t2"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"turnId": "t2", "status": "failed", "errorText": died}),
    );
    hub.append(
        &session,
        "mux",
        "auto_resume_exhausted",
        json!({"turnId": "t2", "attempts": 3, "reason": "agent_exited"}),
    );
    let (found, _) = collect(&hub, &mut watch, &session.id).await.unwrap();
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(found[0].contains("after 3 tries") && found[0].contains(died), "{found:?}");
}

/// A watch only for a close is not woken by a failed turn.
#[tokio::test]
async fn a_failed_turn_leaves_a_watch_for_a_close_alone() {
    let (hub, session, mut watch) = final_watch();
    watch.until = vec!["closed".into()];
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t1"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"turnId": "t1", "status": "failed", "errorText": ROUTE}),
    );
    let (found, _) = collect(&hub, &mut watch, &session.id).await.unwrap();
    assert!(found.is_empty(), "{found:?}");
}

/// A watch armed on a long chat read it from its first record, in pages, before it reached the
/// chat's end, and kept the daemon busy while deliveries stalled. The first read starts at the
/// newest turn; a short chat is read whole as before.
#[tokio::test]
async fn a_watch_on_a_long_chat_starts_its_first_read_at_the_newest_turn() {
    let (hub, session, mut watch) = final_watch();
    watch.match_text = None;
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t0"}));
    for n in 0..(WATCH_JUMP_MIN + 50) {
        said(&hub, &session, &format!("old {n}"));
    }
    hub.append(&session, "mux", "turn_result", json!({"turnId": "t0", "status": "completed"}));
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t1"}));
    let newest = hub.events(&session.id, 0, usize::MAX).unwrap().last().unwrap().seq;
    said(&hub, &session, "new");
    let cursor = seed(&hub, &session.id, None);
    watch.cursors.insert(session.id.clone(), cursor);
    collect(&hub, &mut watch, &session.id).await.unwrap();
    let c = &watch.cursors[&session.id];
    assert!(c.jumped, "the first read did not look for the newest turn");
    assert!(c.seq >= newest, "the cursor is at {} and never passed the old turn ({newest})", c.seq);
}

#[tokio::test]
async fn a_watch_on_a_short_chat_reads_it_whole() {
    let (hub, session, mut watch) = final_watch();
    watch.match_text = None;
    hub.append(&session, "mux", "turn_started", json!({"turnId": "t0"}));
    said(&hub, &session, "old");
    hub.append(&session, "mux", "turn_result", json!({"turnId": "t0", "status": "completed"}));
    let cursor = seed(&hub, &session.id, None);
    watch.cursors.insert(session.id.clone(), cursor);
    collect(&hub, &mut watch, &session.id).await.unwrap();
    assert!(!watch.cursors[&session.id].jumped);
}

/// A delayed first collection must still see the turn that was running when the
/// watch was armed, even when a newer turn has started in the meantime.
#[tokio::test]
async fn a_delayed_long_chat_watch_keeps_completions_after_arming() {
    let (hub, session, mut watch) = final_watch();
    hub.append(&session, "mux", "turn_started", json!({"turnId": "old"}));
    for n in 0..(WATCH_JUMP_MIN + 50) {
        said(&hub, &session, &format!("old {n}"));
    }
    hub.append(&session, "mux", "turn_result", json!({"turnId": "old", "status": "completed"}));
    hub.append(&session, "mux", "turn_started", json!({"turnId": "armed"}));
    watch.cursors.insert(session.id.clone(), seed(&hub, &session.id, None));

    said(&hub, &session, "FINAL report");
    hub.append(&session, "mux", "turn_result", json!({"turnId": "armed", "status": "completed"}));
    hub.append(&session, "mux", "turn_started", json!({"turnId": "later"}));
    said(&hub, &session, "unrelated");
    hub.append(&session, "mux", "turn_result", json!({"turnId": "later", "status": "completed"}));

    let (found, _) = collect(&hub, &mut watch, &session.id).await.unwrap();
    assert_eq!(found.len(), 1, "{found:?}");
    assert!(found.iter().any(|row| row.contains("FINAL report")), "{found:?}");
    assert!(watch.cursors.get(&session.id).is_some_and(|c| c.jumped));
    let (found, _) = collect(&hub, &mut watch, &session.id).await.unwrap();
    assert!(found.is_empty(), "{found:?}");
}

#[test]
fn newest_turn_request_uses_the_exclusive_arming_bound() {
    let page = newest_turn_page("chat", 401);
    assert_eq!(page.get("beforeSeq"), Some(&json!(401)));
}
