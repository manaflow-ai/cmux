//! What a peer's read ahead of a live chat costs this daemon (`hub/peer_snapshot/warm.rs`): the
//! newest page it asks when its copy is more than a page of seqs behind, against a read past its
//! copy (`afterSeq`). A busy host, 2026-11-29: two peers' `_acpmux/events` held ~500 ms each,
//! 942 s of every 10 min.
//!
//! Per log size (5k, 50k, 200k records, 8 MiB segments): the newest page; a read 800 seqs behind
//! at the old 128 KiB page and a 32 KiB one; a read at the end; and a read past a cursor halfway
//! through the log, in a local segment and in a cold one (read from its start, the old way, and
//! sought), with the page cache warm and dropped (`posix_fadvise` DONTNEED, Linux).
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
    EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, ..Default::default() }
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

/// Ms per call for `handle` and for serializing its reply, and the reply's bytes; `prep` runs
/// before each call, untimed.
fn ms(prep: impl Fn(), f: impl Fn() -> Value, n: u32) -> (f64, f64, usize) {
    let (mut handle, mut ser, mut bytes) = (0.0, 0.0, 0);
    for _ in 0..n {
        prep();
        let started = Instant::now();
        let v = f();
        let read = Instant::now();
        bytes = serde_json::to_vec(&v).unwrap().len();
        handle += (read - started).as_secs_f64();
        ser += read.elapsed().as_secs_f64();
    }
    let per = |t: f64| t * 1000.0 / f64::from(n);
    (per(handle), per(ser), bytes)
}

/// Drops the page cache of every file under `dir` (clean pages only, which a closed log's are).
fn drop_cache(dir: &std::path::Path) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            drop_cache(&path);
        } else if let Ok(file) = std::fs::File::open(&path) {
            #[cfg(target_os = "linux")]
            {
                use std::os::fd::AsRawFd;
                let _ = file.sync_all();
                // SAFETY: a valid fd, the whole file.
                unsafe { libc::posix_fadvise(file.as_raw_fd(), 0, 0, libc::POSIX_FADV_DONTNEED) };
            }
            #[cfg(not(target_os = "linux"))]
            drop(file);
        }
    }
}

/// Writes chat `id` of at least `records` records; its last seq.
fn chat(store: &dyn Store, id: &str, records: u64) -> u64 {
    let mut seq = 1;
    let mut n = 0;
    while seq <= records {
        seq = turn(store, id, seq, n, 200, 60, 4096);
        n += 1;
    }
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
        "cwd": "/tmp", "status": "running", "createdAt": 7, "updatedAt": 7,
        "lastSeq": seq - 1, "eventCount": seq - 1,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    seq - 1
}

fn one_size(records: u64) {
    let dir = cmux_unix_socket::short_test_dir("acpmux-peb");
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir.path()).unwrap();
    // Two copies of one chat: "hot" stays local, "cold" has its sealed segments archived.
    let last = chat(store.as_ref(), "hot", records);
    assert_eq!(chat(store.as_ref(), "cold", records), last);
    let mut cold = 0u64;
    while let Some(staged) =
        store.stage_cold_segments("cold", 64, crate::store::cold_segments::DEFAULT_LEVEL).unwrap()
    {
        cold += store.commit_cold_segments("cold", staged).unwrap().segments;
    }
    let hub = Hub::new(cfg, store);
    let ask = |id: &str, bytes: u64, at: Value| {
        let mut p = json!({"sessionId": id, "limit": 400, "maxBytes": bytes, "kinds": KINDS});
        for (k, v) in at.as_object().unwrap() {
            p[k] = v.clone();
        }
        p
    };
    let newest =
        ask("hot", 131072, json!({"beforeSeq": 9_007_199_254_740_991u64, "turnOpener": true}));
    // A copy 800 seqs behind (what one 30 s interval of a working turn appends).
    let behind = ask("hot", 131072, json!({"afterSeq": last - 800}));
    let behind_small = ask("hot", 32768, json!({"afterSeq": last - 800}));
    let at_end = ask("hot", 131072, json!({"afterSeq": last}));
    // Mid-log, 3/4 into a segment: half the log falls on a segment's first chunk (segments are
    // equal), where a read from the start decodes no more than a seek does.
    // With no segment cold there is no boundary to skip (and last / 1 would run past the end).
    let mid =
        if cold == 0 { last / 2 } else { (last / 2 + last / (cold + 1) * 3 / 4).min(last - 1) };
    let mid_hot = ask("hot", 131072, json!({"afterSeq": mid}));
    let mid_cold = ask("cold", 131072, json!({"afterSeq": mid}));
    // A peer's read: the reply cache is keyed on the unchanged log; each round of a live chat sees
    // a changed log, so each read here is a distinct ask the cache does not answer.
    let nonce = std::cell::Cell::new(0u64);
    let read = |p: &Value| {
        nonce.set(nonce.get() + 1);
        let mut p = p.clone();
        p["benchNonce"] = json!(nonce.get());
        handle(&hub, method::MUX_EVENTS, &p, None).unwrap()
    };
    let warm = || {};
    let cold_dir = dir.path().join("sessions").join("cold");
    let dropped = || drop_cache(&cold_dir);
    let seek_off = |off: bool| crate::store::COLD_SEEK_OFF.with(|c| c.set(off));
    let row = |name: &str, (h, s, b): (f64, f64, usize)| {
        eprintln!(
            "events-peer-bench: {last:>7} records | {name:<34} | {h:>8.3} ms read | {s:>6.3} ms serialize | {b:>7} B"
        );
    };
    eprintln!("events-peer-bench: {last} records, {cold} segments cold");
    row("newest page (old warm ask)", ms(warm, || read(&newest), 20));
    row("afterSeq 800 behind, 128 KiB", ms(warm, || read(&behind), 20));
    row("afterSeq 800 behind, 32 KiB", ms(warm, || read(&behind_small), 20));
    row("afterSeq at end", ms(warm, || read(&at_end), 20));
    row("afterSeq mid, local", ms(warm, || read(&mid_hot), 20));
    if cold > 0 {
        seek_off(true);
        row("afterSeq mid, cold, from start", ms(warm, || read(&mid_cold), 20));
        row("afterSeq mid, cold, from start, uncached", ms(dropped, || read(&mid_cold), 10));
        seek_off(false);
        row("afterSeq mid, cold, sought", ms(warm, || read(&mid_cold), 20));
        row("afterSeq mid, cold, sought, uncached", ms(dropped, || read(&mid_cold), 10));
    }
}

#[test]
#[ignore = "bench: prints ms per peer read of a live chat by log size"]
fn events_peer_bench() {
    for records in [5_000, 50_000, 200_000] {
        one_size(records);
    }
}
