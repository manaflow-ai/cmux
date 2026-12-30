use super::*;

fn row(i: usize) -> Value {
    json!({"sessionId": format!("s{i}"), "timeBreakdown": {"spans": "x".repeat(900)}})
}

/// However many closed chats are read, the bytes kept stay under the bound, the
/// one just stored and the ones read since stay, and a form let go reads as not current.
#[test]
fn closed_rows_keep_at_most_their_bound() {
    const CAP: usize = 64 << 10;
    let mut rows = ClosedRows::with_cap(CAP);
    let stamp = (SummaryStamp::default(), 0);
    for i in 0..5_000 {
        let bytes: Arc<str> = serde_json::to_string(&row(i)).unwrap().into();
        rows.store(format!("s{i}"), i % 2 == 0, stamp, bytes);
        if i >= 1 {
            // A chat read now and then stays kept however many go by.
            assert!(rows.current("s1", false, stamp.0, 0).is_some(), "s1 at {i}");
        }
        let (forms, bytes) = rows.kept();
        assert!(bytes <= CAP, "{bytes} kept at {i}");
        assert!(forms <= CAP / 900, "{forms} forms at {i}");
        assert!(rows.current(&format!("s{i}"), i % 2 == 0, stamp.0, 0).is_some());
    }
    assert!(rows.current("s3", false, stamp.0, 0).is_none(), "an old form is let go");
    assert!(rows.entries.len() < 5_000 / 10, "{} entries", rows.entries.len());
    for i in 0..5_000 {
        rows.remove(&format!("s{i}"));
    }
    assert_eq!(rows.kept(), (0, 0));
    assert!(rows.entries.is_empty());
}

#[test]
fn own_row_text_shares_cached_bytes_without_double_serializing() {
    let cfg: Config = serde_json::from_value(json!({"store": {"mode": "memory"}})).unwrap();
    let hub = Hub::new(
        cfg.clone(),
        crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap(),
    );
    hub.insert_test_session(
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "closed-1",
            "name": "closed-1", "harness": "claude", "family": "claude",
            "cwd": "/w", "status": "closed", "createdAt": 1, "updatedAt": 1,
        }))
        .unwrap(),
    );
    let session = hub.resolve("closed-1").unwrap();
    let first = hub.own_row_text(&session, false);
    let second = hub.own_row_text(&session, false);
    assert!(
        Arc::ptr_eq(&first, &second),
        "own_row_text must return the same Arc<str> stored in closed_summary_cache"
    );
    assert_eq!(hub.closed_summary_builds.load(Ordering::SeqCst), 1);
}
