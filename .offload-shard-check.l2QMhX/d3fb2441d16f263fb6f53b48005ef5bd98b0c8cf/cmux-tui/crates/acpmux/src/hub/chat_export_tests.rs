use super::*;

fn event(seq: u64, at: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at, dir: dir.into(), kind: kind.into(), msg, host_seq: None }
}

fn update(kind: &str, update: Value) -> Value {
    let mut update = update;
    update["sessionUpdate"] = json!(kind);
    json!({"method": "session/update", "params": {"update": update}})
}

#[test]
fn turns_keep_prompt_answer_and_tool_calls() {
    let events = vec![
        event(1, 10, "mux", "user_message", json!({"text": "Inspect the file"})),
        event(
            2,
            11,
            "in",
            "tool_call",
            update(
                "tool_call",
                json!({"toolCallId": "t1", "title": "Read file", "kind": "read", "status": "completed"}),
            ),
        ),
        event(
            3,
            12,
            "in",
            "agent_message_chunk",
            update("agent_message_chunk", json!({"content": {"type": "text", "text": "Done"}})),
        ),
    ];
    let (turns, _) = turns_from_events(&events);
    assert_eq!(turns.len(), 1);
    assert_eq!(turns[0].prompt, "Inspect the file");
    assert_eq!(turns[0].answer, "Done");
    assert_eq!(turns[0].tool_calls[0]["title"], "Read file");
}

#[test]
fn export_of_a_live_session_is_one_call_and_round_trips() {
    let mut cfg: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "portable", "name": "Saved chat",
        "harness": "codex", "cwd": std::env::temp_dir(), "status": "idle",
        "createdAt": 1, "updatedAt": 2, "sessionEnv": {"OPTCHAT_TURN_SEAL": "secret"}
    }))
    .unwrap();
    // A store keeps a session's events only once it holds the session (`MemoryStore::append`).
    hub.store.save(&meta).unwrap();
    let session = hub.insert_test_session(meta);
    hub.append(&session, "mux", "user_message", json!({"text": "remember this"}));
    let answer = json!({"content": {"type": "text", "text": "I remember"}});
    hub.append(&session, "in", "agent_message_chunk", update("agent_message_chunk", answer));
    let out = export_value(&hub, None, &json!({"sessionId": "portable"})).unwrap();
    let text = out["content"].as_str().unwrap();
    assert!(!text.contains("secret"), "session env must never leave the machine");
    let bundle: PortableBundle = serde_json::from_str(text).unwrap();
    assert_eq!(bundle.schema, SCHEMA);
    let chat = &bundle.chats[0];
    assert_eq!((chat.key.as_str(), chat.title.as_deref()), ("acpmux:portable", Some("Saved chat")));
    assert_eq!(
        (chat.turns[0].prompt.as_str(), chat.turns[0].answer.as_str()),
        ("remember this", "I remember")
    );
    assert_eq!(chat.events.len(), 2);
    assert_eq!(
        serde_json::from_str::<PortableBundle>(&serde_json::to_string(&bundle).unwrap()).unwrap(),
        bundle
    );
    assert!(export_value(&hub, None, &json!({"format": "markdown", "all": true})).is_err());
    assert!(export_value(&hub, None, &json!({})).is_err());
}
