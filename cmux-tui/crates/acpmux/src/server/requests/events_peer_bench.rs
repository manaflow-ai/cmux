//! What a peer's read ahead of a live chat costs this daemon (`hub/peer_snapshot/warm.rs`): the
//! newest page it asks when its copy is more than a page of seqs behind, against a read past its
//! copy (`afterSeq`). cosmic-gray 2026-11-29 22:3xZ: peers air-blue and huge-blue's
//! `_acpmux/events` held ~500 ms each, 942 s of every 10 min.
//!
//! `cargo test -p acpmux --release --lib events_peer_bench -- --ignored --nocapture`

use super::*;
use crate::store::{EventRecord, SessionMeta, Store};
use std::time::Instant;

const KINDS: [&str; 7] = [
    "transcript",
    "available_commands_update",
    "usage_update",
    "config_option_update",
    "bookmarks",
    "secret_request",
    "secret_decision",
];

fn rec(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, host_seq: None }
}

/// One working turn from `seq`: its prompt, then `chunks` reply chunks and `tools` tool calls
/// whose updates each carry `output` bytes, as a coding agent's turn logs them. Returns the next seq.
fn turn(
    store: &dyn Store,
    id: &str,
    mut seq: u64,
    n: u64,
    chunks: u64,
    tools: u64,
    output: usize,
) -> u64 {
    let mut put = |r: EventRecord| store.append(id, &r).unwrap();
    put(rec(
        seq,
        "mux",
        "user_message",
        json!({"text": format!("prompt {n}"), "promptId": format!("p{n}")}),
    ));
    seq += 1;
    let body = "x".repeat(output);
    for i in 0..chunks.max(tools) {
        if i < chunks {
            put(rec(
                seq,
                "in",
                "session/update",
                json!({"method": "session/update", "params": {
                "sessionId": id, "update": {"sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "a few words of the reply "}}}}),
            ));
            seq += 1;
        }
        if i < tools {
            let call = format!("call-{n}-{i}");
            put(rec(
                seq,
                "in",
                "session/update",
                json!({"method": "session/update", "params": {
                "sessionId": id, "update": {"sessionUpdate": "tool_call", "toolCallId": call,
                "title": "Bash", "kind": "execute", "status": "in_progress"}}}),
            ));
            seq += 1;
            put(rec(
                seq,
                "in",
                "session/update",
                json!({"method": "session/update", "params": {
                "sessionId": id, "update": {"sessionUpdate": "tool_call_update", "toolCallId": call,
                "status": "completed", "content": [{"type": "content",
                "content": {"type": "text", "text": body}}]}}}),
            ));
            seq += 1;
        }
    }
    seq
}

fn ms(f: impl Fn() -> Value, n: u32) -> (f64, usize) {
    let mut bytes = 0;
    let started = Instant::now();
    for _ in 0..n {
        bytes = serde_json::to_vec(&f()).unwrap().len();
    }
    (started.elapsed().as_secs_f64() * 1000.0 / f64::from(n), bytes)
}

#[test]
#[ignore = "bench: prints ms per peer read of a live chat"]
fn events_peer_bench() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-peb");
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir.path()).unwrap();
    let id = "live";
    // A long chat: 60 turns of 200 chunks and 60 tool calls of 4 KiB output, then the one running.
    let mut seq = 1;
    for n in 0..60 {
        seq = turn(store.as_ref(), id, seq, n, 200, 60, 4096);
    }
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
        "cwd": "/tmp", "status": "running", "createdAt": 7, "updatedAt": 7,
        "lastSeq": seq - 1, "eventCount": seq - 1,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(cfg, store);
    let last = seq - 1;
    let newest = json!({"sessionId": id, "limit": 400, "maxBytes": 131072, "kinds": KINDS,
                        "beforeSeq": 9_007_199_254_740_991u64, "turnOpener": true});
    // A copy 800 seqs behind (what one 30 s interval of a working turn appends).
    let behind = last - 800;
    let delta = json!({"sessionId": id, "limit": 400, "maxBytes": 131072, "kinds": KINDS,
                       "afterSeq": behind});
    let caught_up = json!({"sessionId": id, "limit": 400, "maxBytes": 131072, "kinds": KINDS,
                           "afterSeq": last});
    // A peer's read: caller none, the reply cache keyed on the unchanged log; each round of a live
    // chat sees a changed log, so each read here is a distinct ask the cache does not answer.
    let nonce = std::cell::Cell::new(0u64);
    let read = |p: &Value| {
        nonce.set(nonce.get() + 1);
        let mut p = p.clone();
        p["benchNonce"] = json!(nonce.get());
        handle(&hub, method::MUX_EVENTS, &p, None).unwrap()
    };
    let (n_ms, n_bytes) = ms(|| read(&newest), 20);
    let (d_ms, d_bytes) = ms(|| read(&delta), 20);
    let (c_ms, c_bytes) = ms(|| read(&caught_up), 20);
    eprintln!(
        "events-peer-bench: log {last} records; newest page {n_ms:.2} ms {n_bytes} B; \
         afterSeq 800 behind {d_ms:.2} ms {d_bytes} B; afterSeq at end {c_ms:.3} ms {c_bytes} B"
    );
}
