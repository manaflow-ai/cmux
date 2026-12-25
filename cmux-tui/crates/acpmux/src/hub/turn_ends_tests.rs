use super::*;

const BUILD: &str = "0123456789ab 2026-12-25";

fn kinds(ends: &TurnEnds) -> Value {
    ends.block(BUILD).unwrap()["kinds"].clone()
}

#[test]
fn turn_ends_are_counted_by_kind_of_chat_and_how_they_ended() {
    let mut e = TurnEnds::new(100);
    let answered = json!({"status": "completed", "outputTokens": 3});
    e.ended("new", 150, false, &answered);
    e.ended("new", 150, false, &json!({"status": "completed"}));
    e.ended("phone", 150, true, &answered);
    e.ended("phone", 150, true, &json!({"status": "cancelled"}));
    // A chat from before this start: its first turn is a resume, the next one a chat's.
    e.ended("old", 50, false, &answered);
    e.ended("old", 50, false, &answered);
    assert_eq!(
        e.block(BUILD).unwrap(),
        json!({"build": "0123456789ab", "since": 100, "kinds": {
            "device": {"with_tokens": 1, "without_tokens": 0, "cancelled": 1, "failed": {}},
            "chat": {"with_tokens": 2, "without_tokens": 1, "cancelled": 0, "failed": {}},
            "resume": {"with_tokens": 1, "without_tokens": 0, "cancelled": 0, "failed": {}},
        }})
    );
    assert_eq!(e.block("unstamped"), None, "a build with no hash counts for none");
}

/// A turn the last daemon's end cut is written by this one: it is no first turn after the start.
#[test]
fn turn_ends_a_cut_turn_leaves_the_resume_for_the_next_one() {
    let mut e = TurnEnds::new(100);
    e.ended("old", 50, false, &json!({"status": "failed", "detail": "outcome_unknown"}));
    e.ended("old", 50, false, &json!({"status": "completed", "outputTokens": 1}));
    let kinds = kinds(&e);
    assert_eq!(kinds["chat"]["failed"], json!({"outcome_unknown": 1}), "{kinds}");
    assert_eq!(kinds["resume"]["with_tokens"], 1, "{kinds}");
}

#[test]
fn turn_ends_name_a_failure_by_a_fixed_word_only() {
    let code = |result: Value| code_of(&result);
    assert_eq!(code(json!({"errorKind": "spawn.failed"})), "spawn.failed");
    assert_eq!(code(json!({"errorCode": "x", "errorKind": "usage.limit"})), "usage.limit");
    assert_eq!(
        code(json!({"error": "remote chain refused: /home/a person/x"})),
        "remote.sandbox_refused"
    );
    assert_eq!(code(json!({"error": "remote start refused: x"})), "remote.start_refused");
    assert_eq!(code(json!({"error": "session.folder_missing: x"})), "session.folder_missing");
    for own in [json!({"errorCode": "a person's words"}), json!({"error": "words"}), json!({})] {
        assert_eq!(code(own), "other");
    }
}

/// A refused start has no turn: without its own count a build that refuses every chat of another
/// device reports nothing at all.
#[test]
fn turn_ends_count_a_refused_start_of_another_device() {
    let mut e = TurnEnds::new(100);
    let refused = |reason: &str, message: &str| {
        RpcError::internal(message).with_data(json!({ "reason": reason }))
    };
    e.start_refused(&refused("remote.sandbox_refused", "remote chain refused: /home/a person/x"));
    e.start_refused(&RpcError::internal(
        "claude did not start: agent process closed (claude): remote sandbox keeper: x",
    ));
    e.start_refused(&refused("remote.start_refused", "remote start refused: x"));
    // The person's own mistakes say nothing about the build.
    e.start_refused(&refused("remote.cwd_outside_roots", "cwd is refused"));
    e.start_refused(&RpcError::invalid_params("unknown model"));
    assert_eq!(
        kinds(&e),
        json!({"device": {"with_tokens": 0, "without_tokens": 0, "cancelled": 0,
            "failed": {"remote.sandbox_refused": 2, "remote.start_refused": 1}}})
    );
}

/// Every end of a turn reaches the counts through `record_last_turn`.
#[test]
fn turn_ends_follow_the_recorded_turns() {
    let store = crate::store::MemoryStore::default();
    let hub = Hub::new(crate::config::Config::default(), Box::new(store));
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "s", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1, "remoteOrigin": true,
    }))
    .unwrap();
    let session = hub.make_session(meta);
    for _ in 0..2 {
        hub.record_last_turn(&session, &json!({"status": "completed", "outputTokens": 1}));
    }
    let counted = kinds(&hub.cloud_report.turn_ends.lock().unwrap());
    assert_eq!(counted["resume"]["with_tokens"], 1, "{counted}");
    assert_eq!(counted["device"]["with_tokens"], 1, "{counted}");
}
