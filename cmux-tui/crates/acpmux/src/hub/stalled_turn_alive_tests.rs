use super::*;
use crate::clock::ManualClock;

fn alive_records(hub: &Hub, session: &Session) -> usize {
    hub.store
        .events(&session.id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.dir == "mux" && e.kind == "turn_alive")
        .count()
}

/// A heard running turn logs `turn_alive` at its first sign and then at most once an
/// [`ALIVE_EVERY`], however often the tap hears it; an idle chat logs none.
#[test]
fn a_heard_turn_logs_alive_at_most_once_a_period() {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let clock = ManualClock::new();
    hub.set_clock(clock.clone());
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "alive", "name": "alive",
        "harness": "claude", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.heard_now(&session);
    assert_eq!(alive_records(&hub, &session), 0, "no turn runs: nothing to keep");
    *session.turn.lock().unwrap() =
        Some(TurnInfo::prompted("cli", "go", "t1", "p1", Default::default()));
    hub.watch_stalled_turn(&session, None);
    clock.advance(std::time::Duration::from_secs(1));
    hub.harness_beat(&session);
    for _ in 0..50 {
        hub.heard_now(&session);
        clock.advance(std::time::Duration::from_secs(1));
    }
    assert_eq!(alive_records(&hub, &session), 1);
    hub.model_heard_now(&session);
    assert_eq!(alive_records(&hub, &session), 2, "the first answer survives an immediate swap");
    clock.advance(ALIVE_EVERY);
    for _ in 0..50 {
        hub.model_heard_now(&session);
    }
    assert_eq!(alive_records(&hub, &session), 3);
    let every = ALIVE_EVERY.as_secs();
    assert!(every * 4 < 10 * 60, "a period of {every}s leaves an adopted count too stale");
}

/// When acpmux drops a live model update (such as a checklist or `plan` update in `todo_tools.rs`),
/// `dropped_model_update_alive` logs `turn_alive` on the shorter [`DROPPED_MODEL_ALIVE_EVERY`]
/// cadence instead of waiting [`ALIVE_EVERY`], without duplicating an immediate first-answer record.
#[test]
fn dropped_model_updates_log_alive_on_shorter_period() {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let clock = ManualClock::new();
    hub.set_clock(clock.clone());
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "alive-drop", "name": "alive-drop",
        "harness": "antigravity", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    *session.turn.lock().unwrap() =
        Some(TurnInfo::prompted("cli", "go", "t1", "p1", Default::default()));
    hub.watch_stalled_turn(&session, None);
    clock.advance(std::time::Duration::from_secs(1));

    // First model update (even if dropped) logs immediately via model_heard_now; an immediate
    // dropped_model_update_alive call in the same instant does not duplicate it.
    hub.model_heard_now(&session);
    hub.dropped_model_update_alive(&session);
    assert_eq!(alive_records(&hub, &session), 1);

    // Another dropped update before DROPPED_MODEL_ALIVE_EVERY is still throttled.
    clock.advance(std::time::Duration::from_secs(2));
    hub.dropped_model_update_alive(&session);
    assert_eq!(alive_records(&hub, &session), 1);

    // Past DROPPED_MODEL_ALIVE_EVERY (well under ALIVE_EVERY), clients hear the model is alive.
    clock.advance(DROPPED_MODEL_ALIVE_EVERY);
    hub.dropped_model_update_alive(&session);
    assert_eq!(alive_records(&hub, &session), 2);
}

/// A live `subagent_spawned` or dropped `plan` / `update_steps` update through the tap records
/// `turn_alive` with `progress: "modelAnswered"` so transcript clients do not stay stuck waiting
/// on the model's first reply.
#[test]
fn tap_logs_turn_alive_for_dropped_todo_and_subagent_spawned() {
    let hub = Arc::new(Hub::new(
        crate::config::Config::default(),
        Box::new(crate::store::MemoryStore::default()),
    ));
    let clock = ManualClock::new();
    hub.set_clock(clock.clone());
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "tap-drop", "name": "tap-drop",
        "harness": "antigravity", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    *session.turn.lock().unwrap() =
        Some(TurnInfo::prompted("cli", "go", "t1", "p1", Default::default()));
    hub.watch_stalled_turn(&session, None);
    let tap = hub.session_tap(&session);

    clock.advance(std::time::Duration::from_secs(1));
    let plan = crate::rpc::Message::Notification {
        method: crate::rpc::method::SESSION_UPDATE.into(),
        params: Some(json!({
            "sessionId": "tap-drop",
            "update": { "sessionUpdate": "plan", "entries": [{"content": "step 1", "status": "in_progress"}] }
        })),
    };
    assert!(tap(crate::agent::Direction::In, &plan, None));

    // Dropped `plan` must not be stored as a `plan` event, but MUST log `turn_alive` with modelAnswered.
    let events = hub.store.events(&session.id, 0, 10_000).unwrap();
    assert!(!events.iter().any(|e| e.kind == "plan"));
    let alives: Vec<_> =
        events.iter().filter(|e| e.dir == "mux" && e.kind == "turn_alive").collect();
    assert_eq!(alives.len(), 1);
    assert_eq!(alives[0].msg["progress"], "modelAnswered");

    // A later dropped `update_steps` past DROPPED_MODEL_ALIVE_EVERY logs another `turn_alive`.
    clock.advance(DROPPED_MODEL_ALIVE_EVERY);
    let update_steps = crate::rpc::Message::Notification {
        method: crate::rpc::method::SESSION_UPDATE.into(),
        params: Some(json!({
            "sessionId": "tap-drop",
            "update": { "sessionUpdate": "tool_call", "toolCallId": "c-steps", "title": "Run update_steps", "status": "in_progress" }
        })),
    };
    assert!(tap(crate::agent::Direction::In, &update_steps, None));
    assert_eq!(alive_records(&hub, &session), 2);

    // `subagent_spawned` counts as model work (`from_the_model`).
    let spawned = crate::rpc::Message::Notification {
        method: crate::rpc::method::SESSION_UPDATE.into(),
        params: Some(json!({
            "sessionId": "tap-drop",
            "update": { "sessionUpdate": "subagent_spawned", "subagentSessionId": "sub-1", "name": "worker" }
        })),
    };
    let before_heard = session.heard.load(Ordering::SeqCst);
    assert!(tap(crate::agent::Direction::In, &spawned, None));
    assert_eq!(session.heard.load(Ordering::SeqCst), before_heard + 1);
}
