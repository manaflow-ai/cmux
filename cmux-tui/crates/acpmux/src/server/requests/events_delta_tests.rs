//! RPC-level validation and pagination tests for `_acpmux/events` `ownershipEpoch` + `afterHash`.

use super::*;
use crate::hub::migration_fence::GENESIS_HASH;
use crate::store::{MemoryStore, SessionMeta, Store};

fn delta_test_hub() -> (Arc<Hub>, Arc<crate::hub::Session>) {
    let store = MemoryStore::default();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "delta-chat",
        "name": "delta-chat",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "lastSeq": 0,
        "eventCount": 0,
    }))
    .expect("valid session meta");
    store.save(&meta).expect("save meta");
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(store));
    let session = hub.resolve("delta-chat").expect("resolve session");
    (hub, session)
}

#[test]
fn events_rejects_malformed_epoch_and_after_hash() {
    let (hub, _session) = delta_test_hub();
    for bad_epoch in [json!(-1), json!("3"), json!(1.5), json!(true), json!({})] {
        let err = handle(
            &hub,
            method::MUX_EVENTS,
            &json!({"sessionId": "delta-chat", "ownershipEpoch": bad_epoch}),
            None,
        )
        .expect_err("malformed ownershipEpoch must be rejected");
        assert_eq!(err.code, -32602);
    }
    for bad_hash in [json!("not-hex"), json!("0000"), json!(123), json!(true), json!({})] {
        let err = handle(
            &hub,
            method::MUX_EVENTS,
            &json!({"sessionId": "delta-chat", "afterHash": bad_hash}),
            None,
        )
        .expect_err("malformed afterHash must be rejected");
        assert_eq!(err.code, -32602);
    }
}

#[test]
fn events_enforces_authoritative_session_ownership_epoch() {
    let (hub, session) = delta_test_hub();
    hub.advance_session_ownership_epoch(&session, 4).expect("advance session epoch");

    let stale = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "delta-chat", "ownershipEpoch": 3}),
        None,
    )
    .expect_err("stale session epoch must be rejected");
    assert_eq!(stale.code, -32000);
    assert_eq!(
        stale.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
        Some("stale_ownership_epoch")
    );
    assert_eq!(
        stale.data.as_ref().and_then(|d| d.get("currentEpoch")).and_then(Value::as_u64),
        Some(4)
    );

    let ok = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "delta-chat", "ownershipEpoch": 4, "afterHash": GENESIS_HASH}),
        None,
    )
    .expect("matching epoch succeeds");
    assert_eq!(ok.get("deltaStatus").and_then(Value::as_str), Some("in_sync"));
    assert_eq!(ok.get("ownershipEpoch").and_then(Value::as_u64), Some(4));
}

#[test]
fn events_delta_rejects_filter_and_shaping_params() {
    let (hub, _session) = delta_test_hub();
    let bad_cases = [
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "kinds": ["agent_message_chunk"]}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "subagent": "sub-1"}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "match": "hello"}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "recordMaxBytes": 512}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "toolOutputMaxBytes": 512}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "joinChunks": true}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "sinceSeen": true}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "beforeSeq": 2}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "turns": 2}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "cursor": "w1.2"}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "promptIndex": true}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "turnOpener": true}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "limit": 0}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "afterSeq": -1}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "maxBytes": "bad"}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "maxBytes": 0}),
        json!({"sessionId": "delta-chat", "afterHash": GENESIS_HASH, "lean": true}),
    ];
    for params in bad_cases {
        let err = handle(&hub, method::MUX_EVENTS, &params, None)
            .expect_err("unsupported delta param must be rejected");
        assert_eq!(err.code, -32602, "expected invalid_params for {params}");
    }
}

#[test]
fn events_delta_rpc_resumes_paginated_cursor_with_page_hash() {
    let (hub, session) = delta_test_hub();
    for i in 1..=5u64 {
        hub.append(&session, "in", "agent_message_chunk", json!({"text": format!("msg-{i}")}));
    }

    let p1 = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "delta-chat", "afterSeq": 0, "afterHash": GENESIS_HASH, "limit": 2}),
        None,
    )
    .expect("page 1");
    assert_eq!(p1.get("deltaStatus").and_then(Value::as_str), Some("delta"));
    assert_eq!(p1.get("hasMore").and_then(Value::as_bool), Some(true));
    assert_eq!(p1.get("pageThrough").and_then(Value::as_u64), Some(2));
    assert_eq!(p1.get("lastSeq").and_then(Value::as_u64), Some(5));
    let page1_hash = p1.get("pageHash").and_then(Value::as_str).expect("pageHash").to_owned();
    let head_hash = p1.get("headHash").and_then(Value::as_str).expect("headHash").to_owned();
    assert_ne!(page1_hash, head_hash);

    let p2 = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "delta-chat", "afterSeq": 2, "afterHash": page1_hash, "limit": 2}),
        None,
    )
    .expect("page 2");
    assert_eq!(p2.get("deltaStatus").and_then(Value::as_str), Some("delta"));
    assert_eq!(p2.get("hasMore").and_then(Value::as_bool), Some(true));
    assert_eq!(p2.get("pageThrough").and_then(Value::as_u64), Some(4));
    let page2_hash = p2.get("pageHash").and_then(Value::as_str).expect("pageHash").to_owned();

    let p3 = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "delta-chat", "afterSeq": 4, "afterHash": page2_hash, "limit": 2}),
        None,
    )
    .expect("page 3");
    assert_eq!(p3.get("deltaStatus").and_then(Value::as_str), Some("delta"));
    assert_eq!(p3.get("hasMore").and_then(Value::as_bool), Some(false));
    assert_eq!(p3.get("pageThrough").and_then(Value::as_u64), Some(5));
    assert_eq!(p3.get("pageHash").and_then(Value::as_str), Some(head_hash.as_str()));

    let done = handle(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "delta-chat", "afterSeq": 5, "afterHash": head_hash}),
        None,
    )
    .expect("in_sync");
    assert_eq!(done.get("deltaStatus").and_then(Value::as_str), Some("in_sync"));
}

#[tokio::test]
async fn dispatch_loads_deferred_session_epoch_and_fails_closed_on_unreadable_epoch() {
    let make_deferred = |id: &str, epoch_val: Value| {
        let store = MemoryStore::default();
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "fake",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
            "lastSeq": 1,
            "eventCount": 1,
        }))
        .expect("valid meta");
        store.save(&meta).expect("save meta");
        let rec: crate::store::EventRecord = serde_json::from_value(json!({
            "seq": 1,
            "at": 10,
            "dir": "mux",
            "kind": "transferred_in",
            "msg": {"epoch": epoch_val},
        }))
        .expect("valid transfer record");
        store.append(id, &rec).expect("append transfer record");
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        Hub::new_deferred(cfg, Box::new(store), crate::mailbox::Mailbox::memory())
    };

    // Valid durable epoch 7: dispatch loads the deferred log, rejects stale epoch 0/6, accepts 7.
    let hub = make_deferred("def-valid", json!(7));
    let stale = dispatch(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "def-valid", "ownershipEpoch": 0}),
        None,
    )
    .await
    .expect_err("stale epoch 0 must be rejected after deferred log load");
    assert_eq!(stale.code, -32000);
    assert_eq!(
        stale.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
        Some("stale_ownership_epoch")
    );
    assert_eq!(
        stale.data.as_ref().and_then(|d| d.get("currentEpoch")).and_then(Value::as_u64),
        Some(7)
    );

    let ok = dispatch(
        &hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "def-valid", "ownershipEpoch": 7, "afterHash": GENESIS_HASH}),
        None,
    )
    .await
    .expect("epoch 7 delta succeeds after deferred log load");
    assert_eq!(ok.get("ownershipEpoch").and_then(Value::as_u64), Some(7));
    assert_eq!(ok.get("deltaStatus").and_then(Value::as_str), Some("delta"));

    // Unreadable/malformed durable epoch: dispatch fails closed with ownership_epoch_invalid.
    let bad_hub = make_deferred("def-bad", json!("corrupt"));
    let invalid = dispatch(
        &bad_hub,
        method::MUX_EVENTS,
        &json!({"sessionId": "def-bad", "afterHash": GENESIS_HASH}),
        None,
    )
    .await
    .expect_err("unreadable durable epoch must fail closed");
    assert_eq!(invalid.code, -32000);
    assert_eq!(
        invalid.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
        Some("ownership_epoch_invalid")
    );
}
