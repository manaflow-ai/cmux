use super::*;

fn session_with(
    harness: &str,
    family: Option<&str>,
    agent_name: Option<&str>,
) -> (Arc<Hub>, Arc<Session>) {
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "agy-stream-test",
        "name": "agy-stream-test",
        "harness": harness,
        "family": family,
        "cwd": "/tmp",
        "status": "ready",
        "createdAt": 1,
        "updatedAt": 1
    }))
    .unwrap();
    if let Some(name) = agent_name {
        meta.agent_info = Some(json!({"name": name, "version": "1.5.20"}).into());
    }
    store.save(&meta).unwrap();
    let hub = Hub::new(config, store);
    let session = hub.resolve("agy-stream-test").unwrap();
    (hub, session)
}

fn chunk_record(session_id: &str, seq: u64, text: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "in".to_owned(),
        kind: "agent_message_chunk".to_owned(),
        msg: json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": { "type": "text", "text": text }
                }
            }
        }),
        host_seq: None,
    }
}

#[test]
fn strip_antigravity_warning_parses_only_framed_warning_chunks() {
    assert_eq!(
        strip_antigravity_warning("\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n"),
        Some("NOT_FOUND (code 404): Requested entity was not found.")
    );
    assert_eq!(
        strip_antigravity_warning(
            "\n⚠️ There was a network issue connecting to the server, please try again.\n"
        ),
        Some("There was a network issue connecting to the server, please try again.")
    );
    assert_eq!(
        strip_antigravity_warning(
            "\n⚠ agent executor error: generating and executing: unknown model key MODEL_PLACEHOLDER_M532: model not found\n"
        ),
        Some(
            "agent executor error: generating and executing: unknown model key MODEL_PLACEHOLDER_M532: model not found"
        )
    );
    assert_eq!(strip_antigravity_warning("⚠ Not framed with newlines"), None);
    assert_eq!(strip_antigravity_warning("\n⚠   \n"), None);
    assert_eq!(strip_antigravity_warning("Normal assistant reply.\n"), None);
}

/// Leo, 2026-12-03: "people have been getting banned... i dont wanna risk too much": acpmux
/// never sends an Antigravity chat a continuation by itself; any other harness keeps its own.
#[test]
fn an_antigravity_chat_is_never_auto_resumed() {
    let quota = "Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 4h25m5s.";
    let (_hub, agy) = session_with("antigravity", Some("antigravity"), None);
    assert_eq!(crate::hub::goal_watch::cut_plan(&agy, Some(quota)), (None, false));
    let (_hub, claude) = session_with("claude", None, None);
    assert_eq!(crate::hub::goal_watch::cut_plan(&claude, Some(quota)).0, Some("rate_limit"));
}

#[test]
fn antigravity_sole_warning_chunk_promotes_to_harness_error_with_chunk_seq() {
    for (harness, family, agent_name) in [
        ("antigravity", Some("antigravity"), None),
        ("custom-agy", Some("antigravity"), None),
        ("custom-profile", None, Some("Antigravity ACP Server")),
    ] {
        let (hub, session) = session_with(harness, family, agent_name);
        let rec = chunk_record(
            &session.id,
            1926,
            "\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n",
        );
        hub.before_agent_update(&session, rec.msg.get("params"));
        hub.after_agent_update(&session, &rec);
        hub.promote_antigravity_stream_error(&session);

        let fields = hub.turn_error_fields(&session, None);
        assert_eq!(
            fields.get("errorText"),
            Some(&json!("NOT_FOUND (code 404): Requested entity was not found."))
        );
        assert_eq!(fields.get("errorSource"), Some(&json!("antigravity")));
        assert_eq!(fields.get("errorChunkSeqs"), Some(&json!([1926])));
    }
}

#[test]
fn antigravity_error_after_partial_reply_marks_only_the_error_chunk() {
    let (hub, session) = session_with("antigravity", Some("antigravity"), None);
    let partial = chunk_record(&session.id, 100, "Let me check that file...");
    let err = chunk_record(
        &session.id,
        101,
        "\n⚠ There was a network issue connecting to the server, please try again.\n",
    );
    hub.before_agent_update(&session, partial.msg.get("params"));
    hub.after_agent_update(&session, &partial);
    hub.before_agent_update(&session, err.msg.get("params"));
    hub.after_agent_update(&session, &err);
    hub.promote_antigravity_stream_error(&session);

    let fields = hub.turn_error_fields(&session, None);
    assert_eq!(
        fields.get("errorText"),
        Some(&json!("There was a network issue connecting to the server, please try again."))
    );
    assert_eq!(fields.get("errorSource"), Some(&json!("antigravity")));
    assert_eq!(fields.get("errorChunkSeqs"), Some(&json!([101])));
}

#[test]
fn antigravity_ordinary_note_after_reply_or_recovered_warning_is_not_promoted() {
    // Ordinary note after a normal reply does not match a known error signature.
    let (hub, session) = session_with("antigravity", Some("antigravity"), None);
    let partial = chunk_record(&session.id, 10, "Done updating the config.");
    let note = chunk_record(&session.id, 11, "\n⚠ Remember to restart the server.\n");
    hub.before_agent_update(&session, partial.msg.get("params"));
    hub.after_agent_update(&session, &partial);
    hub.before_agent_update(&session, note.msg.get("params"));
    hub.after_agent_update(&session, &note);
    hub.promote_antigravity_stream_error(&session);
    assert!(hub.turn_error_fields(&session, None).is_empty());

    // A warning followed by a normal reply chunk is cleared.
    hub.reset_stream(&session);
    let warn = chunk_record(
        &session.id,
        20,
        "\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n",
    );
    let ok = chunk_record(&session.id, 21, "Recovered and finished.");
    hub.before_agent_update(&session, warn.msg.get("params"));
    hub.after_agent_update(&session, &warn);
    hub.before_agent_update(&session, ok.msg.get("params"));
    hub.after_agent_update(&session, &ok);
    hub.promote_antigravity_stream_error(&session);
    assert!(hub.turn_error_fields(&session, None).is_empty());

    // A warning followed by a tool call is cleared.
    hub.reset_stream(&session);
    hub.before_agent_update(&session, warn.msg.get("params"));
    hub.after_agent_update(&session, &warn);
    hub.before_agent_update(
        &session,
        Some(&json!({
            "update": {"sessionUpdate": "tool_call", "toolCallId": "t1", "status": "in_progress"}
        })),
    );
    hub.promote_antigravity_stream_error(&session);
    assert!(hub.turn_error_fields(&session, None).is_empty());
}

#[test]
fn non_antigravity_sessions_do_not_promote_warning_chunks() {
    let (hub, session) = session_with("claude", Some("claude"), Some("Claude Code"));
    let rec = chunk_record(
        &session.id,
        42,
        "\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n",
    );
    hub.before_agent_update(&session, rec.msg.get("params"));
    hub.after_agent_update(&session, &rec);
    hub.promote_antigravity_stream_error(&session);
    assert!(hub.turn_error_fields(&session, None).is_empty());
}
