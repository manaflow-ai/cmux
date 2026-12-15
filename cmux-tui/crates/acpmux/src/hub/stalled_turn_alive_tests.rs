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
