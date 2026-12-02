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
