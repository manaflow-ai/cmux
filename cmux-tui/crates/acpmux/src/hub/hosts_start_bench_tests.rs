#![cfg(acpmux_tests_hub)]
//! The host-start bench: what one host start costs on a long chat that has had many hosts,
//! the check `prime_adoption_checkpoint` runs on every start (`Hub::prime_now`, inline here).
//! A profile of a loaded daemon (2026-11-30) put about 45% of its CPU under that check's scan of
//! the log's `host_started` copies. Leo, 2026-11-30: his computer was lagging badly, and the app
//! has plenty of room to go before it is immaculately performant.
//!
//! `cargo test -p acpmux --lib hosts_start_bench -- --ignored --nocapture`
//! (`ACPMUX_BENCH_TURNS`, `ACPMUX_BENCH_UPDATES`, `ACPMUX_BENCH_HOSTS`, `ACPMUX_BENCH_STARTS`).

use super::*;
use crate::config::{Config, StoreMode};
use crate::store::EventRecord;

#[derive(Default)]
struct Chat {
    records: Vec<EventRecord>,
    host_seq: u64,
}

impl Chat {
    fn push(&mut self, dir: &str, kind: &str, msg: Value, from_host: bool) {
        let host_seq = from_host.then(|| {
            self.host_seq += 1;
            self.host_seq
        });
        let seq = self.records.len() as u64 + 1;
        self.records.push(EventRecord {
            seq,
            at: 1_000 + seq,
            dir: dir.into(),
            kind: kind.into(),
            msg,
            host_seq,
        });
    }

    fn start(&mut self, incarnation: &str) {
        self.push("mux", "host_started", json!({"incarnation": incarnation}), false);
    }

    /// A closed turn streaming `updates` tool updates of about 1.5 KB.
    fn turn(&mut self, turn: u64, updates: u64) {
        let id = format!("t{turn}");
        self.push(
            "mux",
            "turn_started",
            json!({"turnId": id, "promptId": format!("p{turn}"), "prompt": "go", "client": "cli"}),
            false,
        );
        self.push("out", "session/prompt", json!({"jsonrpc": "2.0", "id": turn, "method": "session/prompt", "params": {"sessionId": "own"}}), true);
        let text = "x".repeat(1500);
        for n in 0..updates {
            let status = if n + 1 == updates { "completed" } else { "in_progress" };
            let update = json!({"sessionUpdate": "tool_call_update", "toolCallId": format!("c{turn}"), "status": status, "content": [{"type": "content", "content": {"type": "text", "text": text}}]});
            let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": update}});
            self.push("in", "tool_call_update", msg, true);
        }
        self.push(
            "in",
            "response",
            json!({"jsonrpc": "2.0", "id": turn, "result": {"stopReason": "end_turn"}}),
            true,
        );
        self.push("mux", "turn_result", json!({"turnId": id, "status": "completed"}), false);
    }
}

fn knob(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

/// This thread's CPU time.
fn thread_cpu() -> std::time::Duration {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `ts` is a valid, writable timespec for the call.
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &raw mut ts) };
    std::time::Duration::new(ts.tv_sec as u64, ts.tv_nsec as u32)
}

/// Bytes this thread has read (Linux `rchar`); None elsewhere.
fn read_bytes() -> Option<u64> {
    let io = std::fs::read_to_string("/proc/thread-self/io").ok()?;
    io.lines().find(|l| l.starts_with("rchar:"))?.split_whitespace().nth(1)?.parse().ok()
}

#[tokio::test]
#[ignore = "bench: cargo test -p acpmux --lib hosts_start_bench -- --ignored --nocapture"]
async fn hosts_start_bench_on_a_long_chat_with_many_hosts() {
    let turns = knob("ACPMUX_BENCH_TURNS", 1_000);
    let updates = knob("ACPMUX_BENCH_UPDATES", 50);
    let hosts = knob("ACPMUX_BENCH_HOSTS", 200).max(1);
    let starts = knob("ACPMUX_BENCH_STARTS", 40);
    let mut chat = Chat::default();
    for turn in 0..turns {
        if turn % (turns / hosts).max(1) == 0 {
            chat.start(&format!("old{turn}"));
        }
        chat.turn(turn, updates);
    }
    chat.start("h0");
    chat.turn(turns, 2);

    let root = std::env::temp_dir().join(format!("acpmux-start-bench-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": "chat0", "name": "chat0", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    drop(store);
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    for record in &chat.records {
        hub.store.append("chat0", record).unwrap();
    }
    hub.store.close_log("chat0");
    let session = hub.resolve("chat0").unwrap();
    session.seq.store(chat.records.len() as u64, Ordering::SeqCst);
    hub.catch_up(&session);
    let log_bytes: u64 =
        chat.records.iter().map(|r| serde_json::to_vec(r).unwrap().len() as u64 + 1).sum();
    let started_hosts = chat.records.iter().filter(|r| r.kind == "host_started").count();

    // The first host's start folds the log and saves the checkpoint every later start checks.
    hub.prime_now(&session, "h0");
    let first = hub.store.adoption_checkpoint("chat0").expect("the first start saves a checkpoint");

    let (mut read, mut cpu, mut refolds) = (0u64, std::time::Duration::ZERO, 0u64);
    let mut last = first;
    for n in 1..=starts {
        let incarnation = format!("h{n}");
        let from = chat.records.len();
        chat.start(&incarnation);
        chat.turn(turns + n, 2);
        for record in &chat.records[from..] {
            hub.store.append("chat0", record).unwrap();
        }
        session.seq.store(chat.records.len() as u64, Ordering::SeqCst);
        hub.catch_up(&session);
        let (bytes0, cpu0) = (read_bytes(), thread_cpu());
        hub.prime_now(&session, &incarnation);
        cpu += thread_cpu() - cpu0;
        if let (Some(b0), Some(b1)) = (bytes0, read_bytes()) {
            read += b1 - b0;
        }
        let now = hub.store.adoption_checkpoint("chat0").unwrap();
        refolds += u64::from(now != last);
        last = now;
    }
    let per = starts.max(1);
    eprintln!(
        "host-start bench: log {:.1} MB, {} records, {started_hosts} hosts started before; \
         {starts} host starts: {:.1} KB read and {:.3} ms CPU per start ({} re-folded)",
        log_bytes as f64 / 1e6,
        chat.records.len(),
        read as f64 / 1e3 / per as f64,
        cpu.as_secs_f64() * 1e3 / per as f64,
        refolds,
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
