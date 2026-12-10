use super::*;

/// A turn whose model has not answered its prompt is due after [`FIRST_SIGN_PERIOD`], not the
/// 6 h default; the model's first sign gives it the full period back.
#[test]
fn a_turn_the_model_never_began_stalls_after_ten_minutes() {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "first-sign", "name": "first-sign",
        "harness": "claude", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    let session = hub.make_session(meta);
    let day: u64 = 24 * 3_600_000_000_000;
    let first = FIRST_SIGN_PERIOD.as_nanos() as u64;
    assert_eq!(Hub::own_period(&session, day), first);
    session.heard.fetch_add(1, Ordering::SeqCst);
    assert_eq!(Hub::own_period(&session, day), day);
    // Inside a tool call the model has worked: four full periods.
    session.prompt_heard.store(session.heard.load(Ordering::SeqCst), Ordering::SeqCst);
    session.open_tools.lock().unwrap().insert("t".into());
    assert_eq!(Hub::own_period(&session, day), day * OPEN_TOOL_PERIODS);
}

/// 2026-11-30: turns ended at ten minutes ("Paused after an error: the agent showed no sign of
/// work for 10m") while their Claude Code was alive, retrying a 409 or 429 or waiting on a slow
/// gateway. A harness that began its model request waits on it as work: the turn gets
/// [`OPEN_REQUEST_PERIOD`] of total silence, not [`FIRST_SIGN_PERIOD`], and every beat (a retry,
/// a new request) starts the count again.
#[test]
fn a_turn_waiting_on_an_open_model_request_is_not_cut_at_ten_minutes() {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "open-request", "name": "open-request",
        "harness": "claude", "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    let session = hub.make_session(meta);
    let day: u64 = 24 * 3_600_000_000_000;
    let first = FIRST_SIGN_PERIOD.as_nanos() as u64;
    let open = OPEN_REQUEST_PERIOD.as_nanos() as u64;
    *session.stalled_counted.lock().unwrap() = Some("t1".into());
    assert_eq!(Hub::own_period(&session, day), first);
    note_began(&session, "t1");
    assert_eq!(Hub::own_period(&session, day), open);
    assert!(open > first, "an open request waits longer than a harness that never began");
    // A shorter configured period stays.
    assert_eq!(Hub::own_period(&session, first / 2), first / 2);
    // The model's first sign gives the turn its full period, as before.
    session.heard.fetch_add(1, Ordering::SeqCst);
    assert_eq!(Hub::own_period(&session, day), day);
    // A new turn has begun nothing yet.
    session.prompt_heard.store(session.heard.load(Ordering::SeqCst), Ordering::SeqCst);
    *session.stalled_counted.lock().unwrap() = Some("t2".into());
    assert_eq!(Hub::own_period(&session, day), first);
}

/// The beats an adopted turn's log holds count as its harness alive (`hosts/journal.rs`): Claude's
/// `requesting` status, its retry and API error lines, and acpmux's `turn_retrying` the model API
/// answered (live, `turn_retry.rs` beats on no other); a retry with no status and its other
/// bookkeeping do not.
#[test]
fn logged_harness_beats_are_the_request_and_its_retries() {
    let rec = |dir: &str, kind: &str, msg: Value| crate::store::EventRecord {
        dir: dir.into(),
        kind: kind.into(),
        msg,
        ..Default::default()
    };
    let beat = super::super::tap::logged_harness_beat;
    assert!(beat(&rec("in", "claude.system.status", json!({"status": "requesting"}))));
    assert!(!beat(&rec("in", "claude.system.status", json!({"status": "compacting"}))));
    assert!(beat(&rec("in", "claude.system.api_retry", json!({"attempt": 1}))));
    assert!(beat(&rec("mux", "turn_retrying", json!({"attempt": 1, "errorStatus": 529}))));
    assert!(!beat(&rec("mux", "turn_retrying", json!({"attempt": 1}))));
    assert!(!beat(&rec("mux", "turn_retrying", json!({"attempt": 1, "errorStatus": null}))));
    assert!(!beat(&rec("in", "claude.command_lifecycle", json!({"state": "started"}))));
    assert!(!beat(&rec("mux", "usage_stats", json!({}))));
}
