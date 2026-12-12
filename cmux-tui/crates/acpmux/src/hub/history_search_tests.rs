use super::*;
use crate::store::EventRecord;
use serde_json::json;

fn closed_meta(
    id: &str,
    name: &str,
    title: Option<&str>,
    harness: &str,
    agent_session_id: Option<&str>,
    updated: u64,
) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": name,
        "title": title,
        "harness": harness,
        "agentSessionId": agent_session_id,
        "cwd": "/tmp",
        "status": "closed",
        "createdAt": 1,
        "updatedAt": updated,
    }))
    .unwrap()
}

fn append_reply(hub: &Hub, id: &str, seq: u64, at: u64, message_id: &str, text: &str) {
    hub.store
        .append(
            id,
            &EventRecord {
                seq,
                at,
                dir: "in".to_owned(),
                kind: "agent_message_chunk".to_owned(),
                msg: json!({
                    "params": {
                        "update": {
                            "messageId": message_id,
                            "content": { "type": "text", "text": text }
                        }
                    }
                }),
                ..Default::default()
            },
        )
        .unwrap();
}

#[tokio::test]
async fn search_history_finds_evicted_chats_with_title_and_harness() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    let meta = closed_meta(
        "s-evicted",
        "build-agent",
        Some("Ship dev build"),
        "antigravity",
        Some("ext-123"),
        500,
    );
    hub.store.save(&meta).unwrap();
    append_reply(
        &hub,
        "s-evicted",
        1,
        500,
        "m1",
        "Created dev build cmux-dev-77224 at https://downloads.example/cmux-dev-77224.dmg",
    );
    drop(hub.insert_test_session(meta));
    hub.warm_list_order_for_test();
    std::thread::sleep(std::time::Duration::from_millis(2));
    assert_eq!(hub.evict_now_for_test("s-evicted"), None, "session should evict");
    assert!(!hub.sessions.lock().unwrap().contains_key("s-evicted"));

    let answer = hub
        .search_history(
            &json!({"allSessions": true, "query": "cmux-dev-77224", "limit": 10, "perSession": 1}),
            false,
        )
        .await
        .unwrap();
    let hits = answer["hits"].as_array().unwrap();
    assert_eq!(hits.len(), 1, "{answer}");
    assert_eq!(hits[0]["sessionId"], "s-evicted");
    assert_eq!(hits[0]["title"], "Ship dev build");
    assert_eq!(hits[0]["harness"], "antigravity");
    assert_eq!(hits[0]["agentSessionId"], "ext-123");
    assert_eq!(hits[0]["matches"], 1);
    assert!(hits[0]["preview"].as_str().unwrap().contains("cmux-dev-77224"));
}

#[tokio::test]
async fn per_session_prevents_one_chat_from_crowding_out_others() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    let newer = closed_meta("s-new", "new-chat", Some("New chat"), "claude", None, 900);
    let older = closed_meta("s-old", "old-chat", Some("Old chat"), "codex", None, 400);
    hub.store.save(&newer).unwrap();
    hub.store.save(&older).unwrap();
    append_reply(&hub, "s-new", 1, 700, "m1", "first dev build link");
    append_reply(&hub, "s-new", 2, 800, "m2", "second dev build link");
    append_reply(&hub, "s-new", 3, 900, "m3", "third dev build link");
    append_reply(&hub, "s-old", 1, 400, "m4", "earlier dev build artifact");
    drop(hub.insert_test_session(newer));
    drop(hub.insert_test_session(older));

    let answer = hub
        .search_history(
            &json!({"allSessions": true, "query": "dev build", "limit": 2, "perSession": 1, "timeoutMs": 3000}),
            false,
        )
        .await
        .unwrap();
    let hits = answer["hits"].as_array().unwrap();
    assert_eq!(hits.len(), 2, "{answer}");
    assert_eq!(hits[0]["sessionId"], "s-new");
    assert_eq!(hits[0]["matches"], 3);
    assert_eq!(hits[0]["preview"], "third dev build link");
    assert_eq!(hits[1]["sessionId"], "s-old");
    assert_eq!(hits[1]["matches"], 1);
    assert_eq!(hits[1]["preview"], "earlier dev build artifact");
}

#[tokio::test]
async fn rejects_invalid_per_session_and_timeout() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    for params in [
        json!({"allSessions": true, "query": "dev", "perSession": 0}),
        json!({"allSessions": true, "query": "dev", "perSession": "one"}),
        json!({"allSessions": true, "query": "dev", "timeoutMs": 0}),
        json!({"allSessions": true, "query": "dev", "timeoutMs": "fast"}),
    ] {
        assert!(hub.search_history(&params, false).await.is_err(), "{params}");
    }
}
