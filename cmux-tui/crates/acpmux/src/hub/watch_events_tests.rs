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

fn long_chat(id: &str, turns: usize, markers: bool) -> (Arc<Hub>, Arc<Session>) {
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id,
        "harness": "fake", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    crate::store::Store::save(hub.store.as_ref(), &meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    for turn in 0..turns {
        hub.append(&session, "mux", "user_message", json!({"text": format!("prompt {turn}")}));
        if markers {
            hub.append(&session, "mux", "turn_started", json!({"turnId": format!("t{turn}")}));
        }
        // 200 records a turn: one turn fits a watch's 256-record page, five do not.
        for _ in 0..200 {
            hub.append(&session, "in", "tool_call_update", json!({"params": {"update": {}}}));
        }
        let mut reply = chunk(&format!("reply {turn}"), 0);
        reply["params"]["sessionId"] = json!(id);
        hub.append(&session, "in", "agent_message_chunk", reply);
        hub.append(
            &session,
            "mux",
            "turn_result",
            json!({"turnId": format!("t{turn}"), "status": "completed"}),
        );
    }
    (hub, session)
}

fn first_marker(hub: &Hub, id: &str, kind: &str) -> u64 {
    hub.events(id, 0, 100_000).unwrap().iter().rev().find(|e| e.kind == kind).unwrap().seq
}

/// A new watch on a long chat reads from its last turn, not its first record: a watch armed
/// on a 100k-record chat walked 400 pages, each with a watch-file write, on a core worker,
/// and kept ls and hello waiting under the duress bench's bigchat leg. It reads one page and
/// still holds the last turn's reply and mark; an old turn wakes nothing (the first verdict is
/// the session summary's, here a running chat's).
#[tokio::test]
async fn a_new_watch_on_a_long_chat_reads_only_its_last_turn() {
    for markers in [true, false] {
        let (hub, session) = long_chat(&format!("long-{markers}"), 5, markers);
        let start =
            first_marker(&hub, &session.id, if markers { "turn_started" } else { "user_message" });
        let cursor = seed(&hub, &session.id, None);
        assert_eq!(cursor.seq, start - 1, "markers {markers}");
        let mut watch = super::super::watches::Watch {
            id: "w".into(),
            to: "starter".into(),
            sessions: vec![session.id.clone()],
            until: vec!["ready".into()],
            once: true,
            active: true,
            cursors: [(session.id.clone(), cursor)].into_iter().collect(),
            ..Default::default()
        };
        let (rows, more) = collect(&hub, &mut watch, &session.id).await.unwrap();
        assert!(!more, "the last turn fits one page");
        assert!(rows.is_empty(), "{rows:?}");
        let read = &watch.cursors[&session.id];
        assert_eq!(read.reply, "reply 4", "markers {markers}");
        assert!(read.turn_mark.contains("t4"), "{}", read.turn_mark);
    }
}

/// A chat with no turn marker at all is read from its start, as before.
#[test]
fn a_chat_with_no_turn_is_read_from_its_start() {
    let (hub, session) = long_chat("bare", 0, false);
    hub.append(&session, "in", "tool_call_update", json!({"params": {"update": {}}}));
    let last = session.meta.lock().unwrap().last_seq;
    assert_eq!(last_turn_start(&hub, &session.id, last), 0);
}

/// A chat of prompts with no `turn_result` (the duress bench's bigchat chats) is looked back
/// on only `LAST_TURN_SCAN` records, not to seq 0: a new watch's seed costs the same however
/// long the chat is.
#[test]
fn a_new_watch_looks_back_a_bounded_window_on_a_chat_with_no_result() {
    let (hub, session) = long_chat("prompts", 0, false);
    for i in 0..3 * LAST_TURN_SCAN {
        if i % 4 == 0 {
            hub.append(&session, "mux", "user_message", json!({"text": format!("p{i}")}));
        } else {
            hub.append(&session, "in", "tool_call_update", json!({"params": {"update": {}}}));
        }
    }
    let last = session.meta.lock().unwrap().last_seq;
    let start = last_turn_start(&hub, &session.id, last);
    assert!(start >= last - LAST_TURN_SCAN, "start {start} last {last}");
    assert!(seed(&hub, &session.id, None).seq >= last - LAST_TURN_SCAN);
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
    let seeded_at_newest = cursor.seq + 1 >= newest;
    watch.cursors.insert(session.id.clone(), cursor);
    collect(&hub, &mut watch, &session.id).await.unwrap();
    let c = &watch.cursors[&session.id];
    // The seed starts a new watch at its chat's last turn (`last_turn_start`); a cursor that
    // starts at 0 jumps there on its first read instead.
    assert!(c.jumped || seeded_at_newest, "the first read did not look for the newest turn");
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

/// Review of #77937: a single running turn longer than `LAST_TURN_SCAN`, whose only matching
/// reply text came before the window, armed mid-turn and finished without repeating it. A
/// running turn's start is known (`TurnInfo::turn_seq`), so the seed reads all of it, and the
/// watch wakes as one that read the chat from seq 0 does: `matchIn: turn` wakes on the earlier
/// text; `replyStart` does not, since the turn's final reply (after its tool calls) never said it.
#[tokio::test]
async fn a_running_turn_longer_than_the_window_keeps_its_earlier_match() {
    let wake = |from_zero: bool, match_in: MatchIn| async move {
        let (hub, session, mut watch) = final_watch();
        watch.match_in = match_in;
        hub.append(&session, "mux", "turn_started", json!({"turnId": "t1"}));
        let turn_seq = session.meta.lock().unwrap().last_seq;
        said(&hub, &session, "FINAL: the report, said once");
        for _ in 0..2 * LAST_TURN_SCAN {
            hub.append(&session, "in", "tool_call_update", json!({"params": {"update": {}}}));
        }
        let mut turn =
            crate::hub::TurnInfo::prompted("test", "work", "t1", "p1", crate::hub::Control::Local);
        turn.turn_seq = turn_seq;
        *session.turn.lock().unwrap() = Some(turn);
        let cursor = seed(&hub, &session.id, None);
        if !from_zero {
            assert_eq!(cursor.seq, turn_seq - 1, "the seed skipped the running turn's start");
        }
        let cursor = if from_zero { Cursor { seq: 0, ..cursor } } else { cursor };
        watch.cursors.insert(session.id.clone(), cursor);
        let mut found = Vec::new();
        for _ in 0..64 {
            let (rows, more) = collect(&hub, &mut watch, &session.id).await.unwrap();
            found.extend(rows);
            if !more {
                break;
            }
        }
        assert!(found.is_empty(), "the turn has not ended yet: {found:?}");
        *session.turn.lock().unwrap() = None;
        hub.append(&session, "mux", "turn_result", json!({"turnId": "t1", "status": "completed"}));
        for _ in 0..64 {
            let (rows, more) = collect(&hub, &mut watch, &session.id).await.unwrap();
            found.extend(rows);
            if !more {
                break;
            }
        }
        found
    };
    let turn = wake(false, MatchIn::Turn).await;
    assert_eq!(turn.len(), 1, "matchIn turn lost the earlier FINAL text: {turn:?}");
    assert_eq!(turn, wake(true, MatchIn::Turn).await);
    let start = wake(false, MatchIn::ReplyStart).await;
    assert!(
        start.is_empty(),
        "replyStart read a reply before tool calls as the final one: {start:?}"
    );
    assert_eq!(start, wake(true, MatchIn::ReplyStart).await);
}
