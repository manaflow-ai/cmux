use super::*;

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

fn long_chat(
    id: &str,
    turns: usize,
    markers: bool,
) -> (std::sync::Arc<Hub>, std::sync::Arc<crate::hub::Session>) {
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
        for _ in 0..300 {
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
/// and kept ls and hello waiting under the duress bench's bigchat leg. Its first verdict is
/// still the last turn's, with that turn's reply.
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
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert!(rows[0].contains("is ready") && rows[0].contains("reply 4"), "{rows:?}");
        assert!(!rows[0].contains("reply 3"), "{rows:?}");
    }
}

/// A chat with no turn marker at all is read from its start, as before.
#[test]
fn a_chat_with_no_turn_is_read_from_its_start() {
    let (hub, session) = long_chat("bare", 0, false);
    hub.append(&session, "in", "tool_call_update", json!({"params": {"update": {}}}));
    assert_eq!(last_turn_start(&hub, &session.id), 0);
}
