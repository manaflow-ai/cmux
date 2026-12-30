#![cfg(acpmux_tests_server)]
//! `session/load` replay safety tests:
//! - early abort when a connection closes mid-replay (`conn.out.is_closed()`),
//! - coalescing adjacent `agent_message_chunk` and `agent_thought_chunk` text updates,
//! - enforcing [`super::REPLAY_BYTE_BUDGET`] well below `OUTBOUND_BYTE_BOUND`
//!   so huge histories replay their newest tail cleanly without tripping `reader.too_slow`.

use super::super::super::outbound::OUTBOUND_BYTE_BOUND;
use super::{COALESCED_CHUNK_TEXT_BYTES, REPLAY_BYTE_BUDGET, REPLAY_LIMIT};
use crate::config::{Config, StoreMode};
use crate::rpc::{Message, method};
use crate::store::{EventRecord, MemoryStore, SessionMeta, Store, StoreOps};
use anyhow::Result;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{Notify, mpsc};

const ID: &str = "replay-budget-chat";

fn session_meta(last_seq: u64) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": ID,
        "name": "replay-budget",
        "harness": "claude",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 3,
        "updatedAt": 3,
        "lastSeq": last_seq,
    }))
    .unwrap()
}

fn hub_from_store(store: Box<dyn Store>) -> Arc<crate::hub::Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    crate::hub::Hub::new(config, store)
}

fn memory_hub(records: Vec<EventRecord>) -> Arc<crate::hub::Hub> {
    let last_seq = records.last().map_or(0, |r| r.seq);
    let store = MemoryStore::default();
    store.save(&session_meta(last_seq)).unwrap();
    for rec in &records {
        store.append(ID, rec).unwrap();
    }
    hub_from_store(Box::new(store))
}

fn user_rec(seq: u64, text: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq * 10,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": text}),
        host_seq: None,
    }
}

fn update_rec(seq: u64, kind: &str, update: Value) -> EventRecord {
    EventRecord {
        seq,
        at: seq * 10,
        dir: "in".into(),
        kind: kind.into(),
        msg: json!({
            "jsonrpc": "2.0",
            "method": method::SESSION_UPDATE,
            "params": {"sessionId": ID, "update": update},
        }),
        host_seq: None,
    }
}

fn text_chunk_rec(seq: u64, kind: &str, text: &str, message_id: Option<&str>) -> EventRecord {
    let mut update = json!({
        "sessionUpdate": kind,
        "content": {"type": "text", "text": text},
    });
    if let Some(id) = message_id {
        update.as_object_mut().unwrap().insert("messageId".into(), json!(id));
    }
    update_rec(seq, kind, update)
}

async fn run_load(hub: &Arc<crate::hub::Hub>) -> (Vec<Value>, usize, Value) {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(4096);
    tokio::spawn(super::super::super::serve_connection_with(
        hub.clone(),
        incoming,
        output,
        super::super::super::Origin::Local,
    ));
    let hello =
        json!({"protocolVersion": 1, "clientInfo": {"name": "replay-test", "version": "0"}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let params = json!({"sessionId": ID, "cwd": "/tmp", "mcpServers": []});
    input.send(Message::request(2, method::SESSION_LOAD, params).to_line()).await.unwrap();

    let mut updates = Vec::new();
    let mut replayed_bytes = 0usize;
    tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let line =
                outgoing.recv().await.expect("connection closed before session/load answered");
            let msg: Value = serde_json::from_str(&line).unwrap();
            if msg["id"] == 2 {
                assert!(msg.get("error").is_none(), "session/load failed: {msg}");
                return (updates, replayed_bytes, msg["result"].clone());
            }
            if msg.get("error").is_some() {
                panic!("unexpected connection error during session/load: {msg}");
            }
            if msg["method"] == method::SESSION_UPDATE {
                replayed_bytes += line.len();
                updates.push(msg["params"].clone());
            }
        }
    })
    .await
    .expect("session/load answers")
}

/// A store wrapper that counts visited records in `scan` (once `armed`, after startup/window
/// setup) and drops the client's receiver once `close_at` records have been visited, simulating a
/// client disconnect mid-replay.
struct ClosingStore {
    inner: MemoryStore,
    armed: Arc<AtomicBool>,
    visited: Arc<AtomicUsize>,
    close_at: usize,
    receiver: Arc<Mutex<Option<mpsc::Receiver<String>>>>,
    scan_done: Arc<Notify>,
}

impl StoreOps for ClosingStore {}
impl Store for ClosingStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.inner.append(id, record)
    }
    fn flush_session(&self, id: &str) -> Result<()> {
        self.inner.flush_session(id)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.inner.delete(id)
    }
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<crate::store::NewestWindow> {
        self.inner.newest_window(id, before, n)
    }
    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.scan_kinds(id, kinds, visit)
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        let was_armed = self.armed.load(Ordering::SeqCst);
        let result = self.inner.scan(id, after, &mut |rec| {
            if was_armed {
                let count = self.visited.fetch_add(1, Ordering::SeqCst) + 1;
                if count == self.close_at {
                    // Drop the client's outbound receiver so the transport closes mid-scan.
                    let _ = self.receiver.lock().unwrap().take();
                }
            }
            visit(rec)
        });
        if was_armed {
            self.scan_done.notify_one();
        }
        result
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_aborts_early_when_connection_closes_mid_scan() {
    const TOTAL: u64 = 5_000;
    const CLOSE_AT: usize = 10;

    let inner = MemoryStore::default();
    inner.save(&session_meta(TOTAL)).unwrap();
    for seq in 1..=TOTAL {
        inner.append(ID, &user_rec(seq, &format!("msg {seq}"))).unwrap();
    }

    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    let armed = Arc::new(AtomicBool::new(false));
    let visited = Arc::new(AtomicUsize::new(0));
    let receiver = Arc::new(Mutex::new(None));
    let scan_done = Arc::new(Notify::new());
    let store = ClosingStore {
        inner,
        armed: armed.clone(),
        visited: visited.clone(),
        close_at: CLOSE_AT,
        receiver: receiver.clone(),
        scan_done: scan_done.clone(),
    };
    let hub = hub_from_store(Box::new(store));

    let conn_task = tokio::spawn(super::super::super::serve_connection_with(
        hub.clone(),
        incoming,
        output,
        super::super::super::Origin::Local,
    ));

    let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "abort-test", "version": "0"}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let init_reply = tokio::time::timeout(Duration::from_secs(10), outgoing.recv())
        .await
        .expect("initialize answers")
        .expect("initialize line");
    let init_msg: Value = serde_json::from_str(&init_reply).unwrap();
    assert_eq!(init_msg["id"], 1, "{init_msg}");

    // Warm the session and finish catch-up before arming so only session/load's scan_events counts.
    let _ = hub.newest_window(ID, REPLAY_LIMIT).unwrap();

    // Hand the receiver to ClosingStore and arm it right before session/load.
    *receiver.lock().unwrap() = Some(outgoing);
    armed.store(true, Ordering::SeqCst);

    let params = json!({"sessionId": ID, "cwd": "/tmp", "mcpServers": []});
    input.send(Message::request(2, method::SESSION_LOAD, params).to_line()).await.unwrap();

    tokio::time::timeout(Duration::from_secs(30), scan_done.notified())
        .await
        .expect("session/load scan finishes after abort");
    tokio::time::timeout(Duration::from_secs(30), conn_task)
        .await
        .expect("connection task exits after receiver closes")
        .unwrap();
    drop(input);

    let scanned = visited.load(Ordering::SeqCst);
    assert_eq!(
        scanned, CLOSE_AT,
        "expected scan_events to abort immediately at close_at={CLOSE_AT}, but scanned {scanned} of {TOTAL}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_coalesces_adjacent_text_and_thought_chunks_preserving_exact_content() {
    let mut records = Vec::new();
    let mut seq = 0u64;
    let mut next_seq = || {
        seq += 1;
        seq
    };

    records.push(user_rec(next_seq(), "explain"));

    // 50 thought chunks interleaved with non-replayed telemetry records (as real Claude logs do).
    let mut expected_thought = String::new();
    let mut last_thought_seq = 0u64;
    for i in 0..50 {
        let s = next_seq();
        records.push(EventRecord {
            seq: s,
            at: s * 10,
            dir: "in".into(),
            kind: "claude.system.thinking_tokens".into(),
            msg: json!({"estimated_tokens": i}),
            host_seq: None,
        });
        let piece = format!("t{i} ");
        expected_thought.push_str(&piece);
        last_thought_seq = next_seq();
        records.push(text_chunk_rec(last_thought_seq, "agent_thought_chunk", &piece, None));
    }

    // 100 message chunks with messageId "m1".
    let mut expected_m1 = String::new();
    let mut last_m1_seq = 0u64;
    for i in 0..100 {
        let piece = format!("word{i} ");
        expected_m1.push_str(&piece);
        last_m1_seq = next_seq();
        records.push(text_chunk_rec(last_m1_seq, "agent_message_chunk", &piece, Some("m1")));
    }

    // 30 message chunks with a different messageId "m2" must NOT merge into "m1".
    let mut expected_m2_before = String::new();
    for i in 0..30 {
        let piece = format!("b{i}-");
        expected_m2_before.push_str(&piece);
        records.push(text_chunk_rec(next_seq(), "agent_message_chunk", &piece, Some("m2")));
    }

    // Tool call separates adjacent "m2" runs.
    records.push(update_rec(
        next_seq(),
        "tool_call",
        json!({"sessionUpdate": "tool_call", "toolCallId": "tc-1", "title": "Read"}),
    ));

    // 40 message chunks with "m2" after the tool call.
    let mut expected_m2_after = String::new();
    for i in 0..40 {
        let piece = format!("a{i}.");
        expected_m2_after.push_str(&piece);
        records.push(text_chunk_rec(next_seq(), "agent_message_chunk", &piece, Some("m2")));
    }

    // Non-text content chunk must stay intact and break coalescing.
    records.push(update_rec(
        next_seq(),
        "agent_message_chunk",
        json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "image", "data": "abc", "mimeType": "image/png"}}),
    ));

    // A run exceeding COALESCED_CHUNK_TEXT_BYTES (80 KiB across 800 x 100B chunks) must split
    // into bounded chunks while preserving exact concatenated text.
    let mut expected_long = String::new();
    for i in 0..800 {
        let piece = format!("{i:04}-{}", "x".repeat(95));
        assert_eq!(piece.len(), 100);
        expected_long.push_str(&piece);
        records.push(text_chunk_rec(next_seq(), "agent_message_chunk", &piece, Some("m-long")));
    }

    let raw_chunk_count = 50 + 100 + 30 + 40 + 800;
    let hub = memory_hub(records);
    let (updates, _, answer) = run_load(&hub).await;

    assert!(answer["_meta"]["acpmux"].get("replayTruncated").is_none(), "{answer}");
    // 1 user + 1 thought + 1 m1 + 1 m2_before + 1 tool_call + 1 m2_after + 1 image + 3 long = 10.
    assert!(
        updates.len() < 15 && updates.len() * 50 < raw_chunk_count,
        "expected drastic frame reduction from {raw_chunk_count} chunks, got {} frames",
        updates.len()
    );

    assert_eq!(updates[0]["update"]["sessionUpdate"], "user_message_chunk");
    assert_eq!(updates[0]["update"]["content"]["text"], "explain");

    assert_eq!(updates[1]["update"]["sessionUpdate"], "agent_thought_chunk");
    assert_eq!(updates[1]["update"]["content"]["text"], expected_thought);
    assert_eq!(updates[1]["_meta"]["acpmux"]["seq"], last_thought_seq);
    assert_eq!(updates[1]["_meta"]["acpmux"]["at"], last_thought_seq * 10);
    assert_eq!(updates[1]["_meta"]["acpmux"]["replay"], true);

    assert_eq!(updates[2]["update"]["sessionUpdate"], "agent_message_chunk");
    assert_eq!(updates[2]["update"]["messageId"], "m1");
    assert_eq!(updates[2]["update"]["content"]["text"], expected_m1);
    assert_eq!(updates[2]["_meta"]["acpmux"]["seq"], last_m1_seq);

    assert_eq!(updates[3]["update"]["sessionUpdate"], "agent_message_chunk");
    assert_eq!(updates[3]["update"]["messageId"], "m2");
    assert_eq!(updates[3]["update"]["content"]["text"], expected_m2_before);

    assert_eq!(updates[4]["update"]["sessionUpdate"], "tool_call");
    assert_eq!(updates[4]["update"]["toolCallId"], "tc-1");

    assert_eq!(updates[5]["update"]["sessionUpdate"], "agent_message_chunk");
    assert_eq!(updates[5]["update"]["messageId"], "m2");
    assert_eq!(updates[5]["update"]["content"]["text"], expected_m2_after);

    assert_eq!(updates[6]["update"]["sessionUpdate"], "agent_message_chunk");
    assert_eq!(updates[6]["update"]["content"]["type"], "image");

    let long_frames = &updates[7..];
    assert!(
        long_frames.len() >= 3,
        "80 KiB run should split across >=3 frames: {}",
        long_frames.len()
    );
    let mut reconstructed = String::new();
    for frame in long_frames {
        assert_eq!(frame["update"]["sessionUpdate"], "agent_message_chunk");
        assert_eq!(frame["update"]["messageId"], "m-long");
        let text = frame["update"]["content"]["text"].as_str().unwrap();
        assert!(
            text.len() <= COALESCED_CHUNK_TEXT_BYTES,
            "coalesced chunk exceeded cap: {} > {COALESCED_CHUNK_TEXT_BYTES}",
            text.len()
        );
        reconstructed.push_str(text);
    }
    assert_eq!(reconstructed, expected_long);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_stays_below_outbound_byte_bound_on_huge_history() {
    // 1,500 tool updates of ~50 KiB each = ~75 MiB raw (> 64 MiB OUTBOUND_BYTE_BOUND),
    // yet far below REPLAY_LIMIT = 100,000. Without the byte budget, session/load overflows
    // OUTBOUND_BYTE_BOUND and hard-kills the connection with reader.too_slow.
    const BIG_COUNT: u64 = 1_500;
    let payload = "A".repeat(50 * 1024);
    let mut records = Vec::with_capacity((BIG_COUNT + 1) as usize);
    for seq in 1..=BIG_COUNT {
        records.push(update_rec(
            seq,
            "tool_call_update",
            json!({
                "sessionUpdate": "tool_call_update",
                "toolCallId": format!("call-{seq}"),
                "status": "completed",
                "rawOutput": payload,
            }),
        ));
    }
    let newest_seq = BIG_COUNT + 1;
    records.push(user_rec(newest_seq, "newest-after-huge"));

    let hub = memory_hub(records);

    // Pause before draining outgoing so all queued replay bytes accumulate in outbound first,
    // proving the replay itself stays below OUTBOUND_BYTE_BOUND even for a slow reader.
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(4096);
    tokio::spawn(super::super::super::serve_connection_with(
        hub,
        incoming,
        output,
        super::super::super::Origin::Local,
    ));
    let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "huge-test", "version": "0"}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let params = json!({"sessionId": ID, "cwd": "/tmp", "mcpServers": []});
    input.send(Message::request(2, method::SESSION_LOAD, params).to_line()).await.unwrap();

    // Give the replay time to finish enqueueing before the client starts reading.
    tokio::time::sleep(Duration::from_millis(200)).await;

    let mut replayed_bytes = 0usize;
    let mut saw_newest_prompt = false;
    let mut update_count = 0usize;
    let answer = tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let line =
                outgoing.recv().await.expect("connection closed (overrun) during huge replay");
            let msg: Value = serde_json::from_str(&line).unwrap();
            if msg["id"] == 2 {
                assert!(msg.get("error").is_none(), "session/load failed: {msg}");
                return msg["result"].clone();
            }
            if msg.get("error").is_some() {
                panic!("unexpected error (e.g. reader.too_slow): {msg}");
            }
            if msg["method"] == method::SESSION_UPDATE {
                replayed_bytes += line.len();
                update_count += 1;
                if msg["params"]["update"]["sessionUpdate"] == "user_message_chunk"
                    && msg["params"]["update"]["content"]["text"] == "newest-after-huge"
                {
                    saw_newest_prompt = true;
                }
            }
        }
    })
    .await
    .expect("session/load answers");

    assert!(saw_newest_prompt, "replay dropped the newest prompt instead of older history");
    assert!(
        update_count > 0 && (update_count as u64) < BIG_COUNT,
        "unexpected count {update_count}"
    );
    assert!(
        replayed_bytes <= REPLAY_BYTE_BUDGET,
        "replayed {replayed_bytes} bytes > REPLAY_BYTE_BUDGET {REPLAY_BYTE_BUDGET}"
    );
    assert!(
        replayed_bytes < OUTBOUND_BYTE_BOUND / 2 + 1024,
        "replayed {replayed_bytes} bytes is not safely below OUTBOUND_BYTE_BOUND {OUTBOUND_BYTE_BOUND}"
    );

    let truncated = &answer["_meta"]["acpmux"]["replayTruncated"];
    assert!(truncated.is_object(), "missing replayTruncated: {answer}");
    let skipped = truncated["skipped"].as_u64().unwrap();
    assert!(skipped > 0 && skipped < BIG_COUNT, "bad skipped={skipped} in {truncated}");
    assert_eq!(truncated["total"], newest_seq, "{truncated}");
    assert_eq!(truncated["limit"], REPLAY_LIMIT, "{truncated}");
    assert_eq!(truncated["byteBudget"], REPLAY_BYTE_BUDGET, "{truncated}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_coalesces_5000_step_chunk_heavy_chat_cleanly() {
    // 5,000 steps x 4 tiny chunks = 20,000 raw chunk records, plus 5,000 tool_call boundaries
    // would be 25,000 frames without coalescing; coalescing reduces each 4-chunk burst to 1 frame.
    let mut records = Vec::with_capacity(25_000);
    let mut seq = 0u64;
    for step in 0..5_000u64 {
        let msg_id = format!("m-{step}");
        for part in ["step ", "body ", "part ", "done"] {
            seq += 1;
            records.push(text_chunk_rec(seq, "agent_message_chunk", part, Some(&msg_id)));
        }
    }
    let hub = memory_hub(records);
    let (updates, replayed_bytes, answer) = run_load(&hub).await;

    assert!(answer["_meta"]["acpmux"].get("replayTruncated").is_none(), "{answer}");
    assert_eq!(updates.len(), 5_000, "each messageId's 4 chunks should coalesce into 1 frame");
    assert!(replayed_bytes < REPLAY_BYTE_BUDGET, "bytes={replayed_bytes}");
    assert_eq!(updates[0]["update"]["content"]["text"], "step body part done");
    assert_eq!(updates[4_999]["update"]["content"]["text"], "step body part done");
}
