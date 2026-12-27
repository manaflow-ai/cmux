#![cfg(acpmux_tests_server)]
//! A whole long Codex chat read back the way the phone pages its history (`_acpmux/events`,
//! `beforeSeq`, 4 MiB pages, tool output cut to 64 KiB, chunks joined), whole and `lean`
//! (`hub/lean.rs`), and where a page's time goes: the store's read and parse of the log, the page
//! (`Hub::events_page`), and the reply's JSON.
//!
//! Off by default (it writes about 100 MB); run it with
//! `ACPMUX_EVENTS_BENCH=1 cargo test -p acpmux --release --lib events_read_bench -- --nocapture`.
//! `ACPMUX_EVENTS_BENCH_CALLS=N` sets how many commands the chat runs (default 3000). The chat
//! has the shape of one measured Codex chat (2026-12-18, 107k records): each command a
//! `tool_call`, a run of output snapshots the store kept without their content
//! (`supersededContent`, `droppedOutputDelta`), a few with their increment, and the call's
//! end with its whole output; between commands a streamed reply; and a title and the plan's
//! limits every few records.

use crate::config::{Config, StoreMode};
use crate::rpc::method;
use crate::store::{EventRecord, LocalStore, SessionMeta, Store};
use serde_json::{Value, json};
use std::time::Instant;

const ID: &str = "codex-chat";

fn rec(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord {
        seq,
        at: 1_797_566_388_833 + seq * 37,
        dir: dir.into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    }
}

fn update(seq: u64, update: Value, subagent: Option<&str>) -> EventRecord {
    let kind = update["sessionUpdate"].as_str().unwrap_or_default().to_owned();
    let mut params = json!({"sessionId": "01a2874e-5a82-7381-94d4-150a55979fcc", "update": update});
    if let Some(id) = subagent {
        params["_meta"] = json!({"acpmux": {"subagent": id}});
    }
    rec(seq, "in", &kind, json!({"jsonrpc": "2.0", "method": "session/update", "params": params}))
}

fn output(call: u64, lines: usize) -> String {
    (0..lines)
        .map(|n| format!("repo/Sources/Panels/File{call}_{n}.swift: matched line {n}\n"))
        .collect()
}

/// The chat's records, oldest first.
fn chat(calls: u64) -> Vec<EventRecord> {
    let mut out = Vec::new();
    let mut seq = 0;
    let mut next = || {
        seq += 1;
        seq
    };
    out.push(rec(
        next(),
        "mux",
        "user_message",
        json!({"promptId": "p1", "turnId": "t1", "text": "go"}),
    ));
    out.push(rec(next(), "mux", "turn_started", json!({"promptId": "p1", "turnId": "t1"})));
    for call in 0..calls {
        let sub = format!("01a2874e-9d0e-78e2-baa3-{call:012}");
        let owner = (call % 3 != 0).then_some(sub.as_str());
        let id = format!("exec-{call:08}-4824-4302-bb7c-7fd6ae4fddb7");
        let command = format!("rg -n 'pattern {call}' repo/Sources | head -200");
        out.push(update(
            next(),
            json!({"sessionUpdate": "tool_call", "toolCallId": id, "kind": "execute",
                "title": command, "status": "in_progress",
                "_meta": {"codexAppServer": {"itemType": "commandExecution"}},
                "rawInput": {"command": command, "commandLine": format!("/bin/zsh -lc '{command}'"),
                    "cwd": "/Users/someone/Development/project"},
                "locations": [{"path": "/Users/someone/Development/project",
                    "_meta": {"acpmux": {"canonicalPath": "/Users/someone/Development/project"}}}]}),
            owner,
        ));
        let lines = 20 + (call as usize % 7) * 40;
        for n in 0..10u64 {
            out.push(update(
                next(),
                json!({"sessionUpdate": "tool_call_update", "toolCallId": id,
                    "_meta": {"acpmux": {"supersededContent": 4000 + n * 100, "droppedOutputDelta": 512}}}),
                owner,
            ));
        }
        out.push(update(
            next(),
            json!({"sessionUpdate": "tool_call_update", "toolCallId": id,
                "_meta": {"acpmux": {"supersededContent": 9000},
                    "terminal_output_delta": {"data": output(call, lines / 4)}}}),
            owner,
        ));
        out.push(update(
            next(),
            json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed",
                "content": [{"type": "content", "content": {"type": "text", "text": output(call, lines)}}],
                "_meta": {"terminal_output_delta": {"data": output(call, 2)}}}),
            owner,
        ));
        for n in 0..3 {
            out.push(update(
                next(),
                json!({"sessionUpdate": "agent_message_chunk", "messageId": format!("msg_{call}"),
                    "content": {"type": "text", "text": format!("word {n} of the reply ")}}),
                owner,
            ));
        }
        out.push(update(
            next(),
            json!({"sessionUpdate": "session_info_update",
                "_meta": {"codexAppServer": {"rateLimits": {"primary": {"usedPercent": 75, "windowMinutes": 10080}}}}}),
            None,
        ));
        out.push(rec(next(), "mux", "usage_limits",
            json!({"usageLimits": {"plan": "pro", "windows": [{"id": "weekly", "usedPercent": 75.0, "windowMins": 10080}]}})));
    }
    out.push(rec(
        next(),
        "mux",
        "turn_result",
        json!({"promptId": "p1", "turnId": "t1", "status": "completed"}),
    ));
    out
}

const KINDS: &[&str] = &[
    "transcript",
    "queue_updated",
    "queue_order",
    "queue_paused",
    "queue_resumed",
    "claude.system.api_retry",
    "bookmarks",
    "elevation_request",
    "elevation_decision",
];

struct Read {
    pages: usize,
    records: usize,
    json: usize,
    page_ms: f64,
    reply_ms: f64,
}

/// The chat read back whole, newest page first, as the phone pages it.
fn read_back(hub: &std::sync::Arc<crate::hub::Hub>, lean: bool) -> Read {
    let mut read = Read { pages: 0, records: 0, json: 0, page_ms: 0.0, reply_ms: 0.0 };
    let mut before = u64::MAX / 2;
    loop {
        let params = json!({"sessionId": ID, "limit": 100000, "maxBytes": 4 << 20,
            "toolOutputMaxBytes": 65536, "joinChunks": true, "kinds": KINDS,
            "beforeSeq": before, "lean": lean});
        let t = Instant::now();
        let page = super::handle(hub, method::MUX_EVENTS, &params, None).unwrap();
        read.page_ms += t.elapsed().as_secs_f64() * 1000.0;
        let t = Instant::now();
        let line = crate::rpc::Message::ok(1u64.into(), page.clone()).to_line();
        read.reply_ms += t.elapsed().as_secs_f64() * 1000.0;
        read.json += line.len();
        read.pages += 1;
        let events = page["events"].as_array().unwrap();
        read.records += events.len();
        if events.is_empty() || page["hasMore"] != json!(true) {
            return read;
        }
        before = events.iter().filter_map(|e| e["seq"].as_u64()).min().unwrap();
    }
}

#[test]
fn events_read_bench() {
    if std::env::var_os("ACPMUX_EVENTS_BENCH").is_none() {
        return;
    }
    let calls = std::env::var("ACPMUX_EVENTS_BENCH_CALLS")
        .ok()
        .and_then(|n| n.parse().ok())
        .unwrap_or(3000);
    let dir = std::env::temp_dir().join(format!("acpmux-events-bench-{}", uuid::Uuid::now_v7()));
    let sessions = dir.join("sessions");
    let records = chat(calls);
    let last = records.last().map_or(0, |r| r.seq);
    {
        let writer = LocalStore::new(sessions.clone(), 64 << 20).unwrap();
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": ID, "name": ID, "harness": "codex",
            "cwd": "/tmp", "status": "idle", "createdAt": 3, "updatedAt": 3,
            "lastSeq": last, "eventCount": last,
        }))
        .unwrap();
        writer.save(&meta).unwrap();
        for r in &records {
            writer.append(ID, r).unwrap();
        }
        Store::flush_session(&writer, ID).unwrap();
    }
    let log_bytes: usize =
        records.iter().map(|r| serde_json::to_vec(r).map_or(0, |v| v.len() + 1)).sum();
    drop(records);
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = LocalStore::new(sessions.clone(), 64 << 20).unwrap();
    let hub = crate::hub::Hub::new(config, Box::new(store));
    // The log's lines read back and parsed, nothing else: what any page of it costs at least.
    let t = Instant::now();
    let mut parsed = 0usize;
    let reader = LocalStore::new(sessions.clone(), 64 << 20).unwrap();
    Store::scan_back(&reader, ID, 0, u64::MAX, &|_, _| false, &mut |_rec| {
        parsed += 1;
        true
    })
    .unwrap();
    let scan_ms = t.elapsed().as_secs_f64() * 1000.0;
    for round in 0..3 {
        for lean in [false, true] {
            let r = read_back(&hub, lean);
            println!(
                "events-bench round={round} lean={lean} log_mb={:.1} scan_parse_ms={scan_ms:.0} \
                 parsed={parsed} pages={} records={} json_mb={:.1} page_ms={:.0} reply_json_ms={:.0}",
                log_bytes as f64 / 1e6,
                r.pages,
                r.records,
                r.json as f64 / 1e6,
                r.page_ms,
                r.reply_ms,
            );
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// Live-shaped Antigravity + full-access `_acpmux/events` benchmark (gated on `ACPMUX_EVENTS_BENCH`):
/// compares pre-parse skip, `PageReplies` `Arc<String>` cache + non-spoken `permission_auto`
/// caching, and direct `handle_serialized` wire path against legacy `Value` paths.
#[test]
fn events_tail_and_cache_bench() {
    if std::env::var_os("ACPMUX_EVENTS_BENCH").is_none() {
        return;
    }
    let dir = std::env::temp_dir().join(format!("acpmux-tail-bench-{}", uuid::Uuid::now_v7()));
    let sessions = dir.join("sessions");
    let child = "1a34a1af-205a-4932-a8b1-a4259ef22832";
    let parent = "910df3d4-cf12-4b41-a3de-b85e8173541e";
    let big_cmd = "x".repeat(4000);
    let mut seq = 0u64;
    let mut next = || {
        seq += 1;
        seq
    };
    let mut records = Vec::new();
    // Mirror live cosmic-gray segment proportions (~7 MB):
    // ~750 ignored AGY child tools (~4.6 MB), ~260 in session/request_permission (~0.9 MB),
    // ~260 mux permission_auto (~0.9 MB), ~200 parent transcript events (~0.5 MB).
    for turn in 0..20usize {
        records.push(EventRecord {
            seq: next(),
            at: 1_798_400_000_000 + turn as u64,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"promptId": format!("p{turn}"), "text": format!("turn {turn}")}),
            host_seq: None,
        });
        for i in 0..38usize {
            records.push(EventRecord {
                seq: next(),
                at: 1_798_400_000_000 + i as u64,
                dir: "in".into(),
                kind: if i % 3 == 0 { "tool_call" } else { "tool_call_update" }.into(),
                msg: json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "_meta": {"acpmux": {"subagent": "call_17085597035585809955"}},
                        "sessionId": parent,
                        "update": {
                            "args": {"CommandLine": big_cmd},
                            "sessionUpdate": if i % 3 == 0 { "tool_call" } else { "tool_call_update" },
                            "toolCallId": format!("{child}:call_{turn}_{i}")
                        }
                    }
                }),
                host_seq: None,
            });
            if i % 3 == 0 {
                records.push(EventRecord {
                    seq: next(),
                    at: 1_798_400_000_000 + i as u64,
                    dir: "in".into(),
                    kind: "session/request_permission".into(),
                    msg: json!({
                        "id": format!("{turn}-{i}"),
                        "jsonrpc": "2.0",
                        "method": "session/request_permission",
                        "params": {
                            "sessionId": parent,
                            "toolCall": {"args": {"CommandLine": big_cmd}, "toolCallId": format!("{child}:call_{turn}_{i}")}
                        }
                    }),
                    host_seq: None,
                });
                records.push(EventRecord {
                    seq: next(),
                    at: 1_798_400_000_000 + i as u64,
                    dir: "mux".into(),
                    kind: "permission_auto".into(),
                    msg: json!({
                        "fullAccess": "full-access",
                        "optionId": "allow",
                        "permissionId": format!("perm-{turn}-{i}"),
                        "request": {
                            "sessionId": parent,
                            "toolCall": {"title": "run_command", "args": {"CommandLine": big_cmd}}
                        }
                    }),
                    host_seq: None,
                });
            }
        }
        for c in 0..8usize {
            records.push(EventRecord {
                seq: next(),
                at: 1_798_400_000_000 + c as u64,
                dir: "in".into(),
                kind: "agent_message_chunk".into(),
                msg: json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": parent,
                        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": format!("reply chunk {turn}-{c} ")}}
                    }
                }),
                host_seq: None,
            });
        }
    }
    let last = records.last().map_or(0, |r| r.seq);
    {
        let writer = LocalStore::new(sessions.clone(), 64 << 20).unwrap();
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": ID, "name": ID, "harness": "antigravity",
            "cwd": "/tmp", "status": "idle", "createdAt": 3, "updatedAt": 3,
            "lastSeq": last, "eventCount": last,
        }))
        .unwrap();
        writer.save(&meta).unwrap();
        for r in &records {
            writer.append(ID, r).unwrap();
        }
        Store::flush_session(&writer, ID).unwrap();
    }
    let log_bytes: usize =
        records.iter().map(|r| serde_json::to_vec(r).map_or(0, |v| v.len() + 1)).sum();
    let total_records = records.len();
    drop(records);

    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = LocalStore::new(sessions.clone(), 64 << 20).unwrap();
    let hub = crate::hub::Hub::new(config, Box::new(store));

    let ask = json!({
        "sessionId": ID,
        "beforeSeq": u64::MAX / 2,
        "limit": 400,
        "maxBytes": 256 * 1024,
        "kinds": ["transcript"],
    });
    let filter =
        crate::hub::EventFilter::parse(ask.get("kinds")).unwrap().omitting_superseded(true);

    // 1. Legacy baseline simulation: scan_back over the exact same 1,460-record span without
    //    AGY child-tool / `in` request pre-parse skip (every ignored line parsed into Value).
    let reader = LocalStore::new(sessions.clone(), 64 << 20).unwrap();
    let legacy_skip =
        |dir: &[u8], kind: &[u8]| dir != b"in" && dir != b"mux" || kind == b"response";
    let parsed_0 = crate::store::PARSED_LINES.with(|n| n.get());
    let t = Instant::now();
    let mut legacy_kept = 0usize;
    Store::scan_back(&reader, ID, 0, u64::MAX, &legacy_skip, &mut |rec| {
        if filter.matches(&rec) {
            legacy_kept += 1;
            if legacy_kept >= 400 {
                return false;
            }
        }
        true
    })
    .unwrap();
    let legacy_cold_ms = t.elapsed().as_secs_f64() * 1000.0;
    let legacy_parsed = crate::store::PARSED_LINES.with(|n| n.get()) - parsed_0;

    // 2. Optimized cold miss via handle_serialized (pre-parse skip + fast record_bytes + direct serialize)
    let parsed_0 = crate::store::PARSED_LINES.with(|n| n.get());
    let t = Instant::now();
    let first_json = super::handle_serialized(&hub, &ask, None, None).unwrap();
    let first_wire = crate::server::list_reply::reply_line_in(&json!(1), first_json.clone());
    let opt_cold_ms = t.elapsed().as_secs_f64() * 1000.0;
    let opt_parsed = crate::store::PARSED_LINES.with(|n| n.get()) - parsed_0;

    // 3. Repeat read (50x): optimized Arc<String> PageReplies hit + reply_line_in
    let t = Instant::now();
    let mut total_hit_bytes = 0usize;
    for _ in 0..50 {
        let hit = super::handle_serialized(&hub, &ask, None, None).unwrap();
        let line = crate::server::list_reply::reply_line_in(&json!(1), hit);
        total_hit_bytes += line.len();
    }
    let opt_hit_us = (t.elapsed().as_secs_f64() * 1e6) / 50.0;

    // 4. Legacy cache-hit simulation (50x): Value::clone() + Message::ok(...).to_line()
    let val: Value = serde_json::from_str(&first_json).unwrap();
    let t = Instant::now();
    let mut legacy_hit_bytes = 0usize;
    for _ in 0..50 {
        let cloned = val.clone();
        let line = crate::rpc::Message::ok(json!(1), cloned).to_line();
        legacy_hit_bytes += line.len();
    }
    let legacy_hit_us = (t.elapsed().as_secs_f64() * 1e6) / 50.0;

    // 5. Sealed historical hit after tail growth (50x): O(1) prefix splice vs Value::clone+to_line
    let hist_ask = json!({
        "sessionId": ID,
        "beforeSeq": last - 10,
        "limit": 400,
        "maxBytes": 256 * 1024,
        "kinds": ["transcript"],
    });
    let _ = super::handle_serialized(&hub, &hist_ask, None, None).unwrap();
    let session = hub.resolve(ID).unwrap();
    hub.append(&session, "in", "agent_message_chunk", json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":parent,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"tail"}}}}));
    let t = Instant::now();
    for _ in 0..50 {
        let hit = super::handle_serialized(&hub, &hist_ask, None, None).unwrap();
        let _line = crate::server::list_reply::reply_line_in(&json!(1), hit);
    }
    let sealed_hit_us = (t.elapsed().as_secs_f64() * 1e6) / 50.0;

    println!(
        "tail-bench log_mb={:.2} total_records={total_records} reply_kb={:.1} \
         legacy_cold_ms={legacy_cold_ms:.2} legacy_parsed={legacy_parsed} \
         opt_cold_ms={opt_cold_ms:.2} opt_parsed={opt_parsed} \
         legacy_val_hit_us={legacy_hit_us:.1} opt_arc_hit_us={opt_hit_us:.1} sealed_splice_us={sealed_hit_us:.1} \
         wire_eq={}",
        log_bytes as f64 / 1e6,
        first_wire.len() as f64 / 1024.0,
        total_hit_bytes == legacy_hit_bytes,
    );
    let _ = std::fs::remove_dir_all(&dir);
}
