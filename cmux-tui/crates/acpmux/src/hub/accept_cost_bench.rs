//! What a forwarded prompt's first `_acpmux/prompt_accepted` costs the daemon that forwarded it,
//! right after a restart: the sender's copy of the message (`Hub::append_message_event_scoped`)
//! first loads the chat's message-id index from its journal. cosmic-gray, 2026-11-30: the
//! notice averaged ~284 ms each after a daemon restart.
//! `cargo test -p acpmux --release accept_cost_bench -- --ignored --nocapture`.

use crate::config::{Config, StoreMode};
use crate::hub::*;
use std::time::Instant;

fn chat(root: &std::path::Path, records: usize) -> Config {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, root).unwrap();
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": "c1", "name": "c1", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg.clone(), store);
    let session = hub.resolve("c1").unwrap();
    let chunk = "x".repeat(400);
    for n in 0..records {
        if n % 500 == 0 {
            hub.append_message_event_scoped(
                &session,
                json!({"name": "s", "sessionId": "c1"}),
                "hi".into(),
                format!("m{n}"),
                1,
                Some("t"),
                Some("p"),
            );
        } else {
            hub.append(&session, "out", "agent_message_chunk", json!({"text": chunk}));
        }
    }
    hub.seal();
    cfg
}

/// (first accept after a reopen, ms; the next one, ms) for a chat of `records` records.
fn first_accept_ms(records: usize, warm_index: bool) -> (f64, f64) {
    let root = std::env::temp_dir().join(format!("acpmux-accept-bench-{}", uuid::Uuid::now_v7()));
    let cfg = chat(&root, records);
    if warm_index {
        // A daemon before this one read the ids once: the kind copies exist on disk.
        let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
        let s = hub.resolve("c1").unwrap();
        let _ = hub.append_message_event_scoped(
            &s,
            json!({}),
            "w".into(),
            "warm".into(),
            1,
            Some("t"),
            Some("p"),
        );
        hub.seal();
    }
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    let session = hub.resolve("c1").unwrap();
    let accept = |id: &str| {
        let t = Instant::now();
        assert!(hub.append_message_event_scoped(
            &session,
            json!({"name": "s", "sessionId": "c1"}),
            "hi".into(),
            id.into(),
            1,
            Some("t"),
            Some("p"),
        ));
        t.elapsed().as_secs_f64() * 1e3
    };
    let first = accept("first");
    let next = accept("next");
    hub.seal();
    let _ = std::fs::remove_dir_all(&root);
    (first, next)
}

#[test]
#[ignore = "bench: run by hand, --release"]
fn first_accept_after_restart_cost() {
    for records in [1_000, 20_000, 100_000] {
        let cold = first_accept_ms(records, false);
        let warm = first_accept_ms(records, true);
        eprintln!(
            "accept_cost_bench records={records}: first accept cold index {:.2} ms (next {:.3}), \
             warm index {:.2} ms (next {:.3})",
            cold.0, cold.1, warm.0, warm.1
        );
    }
}
