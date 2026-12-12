#![cfg(acpmux_tests_hub)]
//! `history_fold.rs`: a read folds only what is new, and answers as a whole-log read does.
#![cfg(acpmux_tests_hub)]

use super::*;
use crate::config::{Config, StoreMode};

struct Root(PathBuf);

impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord {
        seq,
        at: 1_000 + seq,
        dir: dir.into(),
        kind: kind.into(),
        msg,
        ..Default::default()
    }
}

/// Turn `turn`'s records from seq `first`: a prompt, a tool call, a padded update, its result.
fn turn(first: u64, turn: u64) -> Vec<EventRecord> {
    vec![
        record(first, "mux", "user_message", json!({"text": format!("question {turn}")})),
        record(first + 1, "in", "tool_call", json!({"params": {"update": {"title": "ls"}}})),
        record(
            first + 2,
            "in",
            "tool_call_update",
            json!({"params": {"update": {"content": "x".repeat(4096)}}}),
        ),
        record(first + 3, "mux", "turn_result", json!({"stopReason": "end_turn"})),
    ]
}

fn chat(store: &dyn crate::store::Store, id: &str, turns: u64) {
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": format!("chat {id}"),
        "harness": "claude", "cwd": "/tmp", "status": "closed", "createdAt": 1,
        "updatedAt": 2, "lastSeq": turns * 4, "eventCount": turns * 4,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    for t in 0..turns {
        for r in turn(t * 4 + 1, t) {
            store.append(id, &r).unwrap();
        }
    }
}

fn open(root: &Path) -> Arc<Hub> {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, root).unwrap())
}

fn root() -> Root {
    Root(std::env::temp_dir().join(format!("acpmux-history-fold-{}", uuid::Uuid::now_v7())))
}

/// A whole-log read: the chat's fold dropped first, as a daemon start leaves it.
fn whole(hub: &Hub, s: &Session, limit: usize) -> Vec<Value> {
    let kept = s.history_fold.lock().unwrap().take();
    let out = hub.history(s, limit);
    *s.history_fold.lock().unwrap() = kept;
    out
}

/// Writes chat `c` of `turns` turns under `root`, its store closed after.
fn seed(root: &Path, turns: u64) {
    let store = crate::store::open(&open_cfg(), root).unwrap();
    chat(&*store, "c", turns);
    store.close_log("c");
    store.flush().unwrap();
}

/// Appends turns `from..to` to a live hub's chat, as the append path would.
fn grow(hub: &Hub, s: &Session, from: u64, to: u64) {
    for t in from..to {
        for r in turn(t * 4 + 1, t) {
            hub.store.append(&s.id, &r).unwrap();
        }
    }
    s.meta.lock().unwrap().last_seq = to * 4;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_read_after_new_records_answers_as_a_whole_log_read() {
    let root = root();
    seed(&root.0, 30);
    let hub = open(&root.0);
    let s = hub.resolve("c").unwrap();
    assert_eq!(hub.history(&s, 20), whole(&hub, &s, 20));
    grow(&hub, &s, 30, 45);
    // A turn left open: its prompt without a result.
    hub.store.append(&s.id, &record(181, "mux", "user_message", json!({"text": "open"}))).unwrap();
    s.meta.lock().unwrap().last_seq = 181;
    hub.store.flush().unwrap();
    for limit in [1, 20, 100] {
        assert_eq!(hub.history(&s, limit), whole(&hub, &s, limit), "limit {limit}");
    }
    assert_eq!(hub.history(&s, 100).len(), 46);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_log_end_below_the_fold_starts_it_over() {
    let root = root();
    seed(&root.0, 10);
    let hub = open(&root.0);
    let s = hub.resolve("c").unwrap();
    assert_eq!(hub.history(&s, 100).len(), 10);
    // A cut to 5 turns: the store keeps through seq 20, the end says so.
    assert!(hub.store.truncate_after(&s.id, 20).unwrap());
    s.meta.lock().unwrap().last_seq = 20;
    assert_eq!(hub.history(&s, 100).len(), 5);
    grow(&hub, &s, 5, 8);
    assert_eq!(hub.history(&s, 100), whole(&hub, &s, 100));
}

fn open_cfg() -> crate::config::StoreConfig {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    cfg.store
}

/// `cargo test -p acpmux --lib history_fold_cost -- --ignored --nocapture`: ms per read of a
/// 2,000-turn chat (8,000 records, 33 MB), the first read and the ones after a new turn.
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn history_fold_cost() {
    let root = root();
    seed(&root.0, 2000);
    let hub = open(&root.0);
    let s = hub.resolve("c").unwrap();
    let reads = 20u32;
    // Before: every read folds the whole log, as `Hub::history` did (`whole` drops the fold).
    let mut before = std::time::Duration::ZERO;
    let mut after = std::time::Duration::ZERO;
    for i in 0..reads {
        grow(&hub, &s, 2000 + u64::from(i), 2001 + u64::from(i));
        let t = std::time::Instant::now();
        let whole_read = whole(&hub, &s, 20);
        before += t.elapsed();
        let t = std::time::Instant::now();
        let folded = hub.history(&s, 20);
        after += t.elapsed();
        assert_eq!(folded, whole_read);
    }
    let ms = |d: std::time::Duration| d.as_secs_f64() * 1e3 / f64::from(reads);
    println!("MEASURE history before_ms={:.2} after_ms={:.3}", ms(before), ms(after));
}

/// `cargo test -p acpmux --lib history_read_cost -- --ignored --nocapture`: ms per
/// `Hub::history` call on a 2,000-turn chat (8,000 records, 33 MB), one new turn before each,
/// through `Hub::history` alone, so the same harness runs against the code before the fold.
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn history_read_cost() {
    let root = root();
    seed(&root.0, 2000);
    let hub = open(&root.0);
    let s = hub.resolve("c").unwrap();
    let reads = 20u32;
    let t = std::time::Instant::now();
    let _ = hub.history(&s, 20);
    let first = t.elapsed();
    let mut each = Vec::new();
    for i in 0..reads {
        grow(&hub, &s, 2000 + u64::from(i), 2001 + u64::from(i));
        let t = std::time::Instant::now();
        assert_eq!(hub.history(&s, 20).len(), 20);
        each.push(t.elapsed());
    }
    each.sort();
    let ms = |d: std::time::Duration| d.as_secs_f64() * 1e3;
    let mean = each.iter().map(|d| ms(*d)).sum::<f64>() / f64::from(reads);
    println!(
        "MEASURE history_read first_ms={:.2} mean_ms={:.3} p50_ms={:.3} max_ms={:.3}",
        ms(first),
        mean,
        ms(each[each.len() / 2]),
        ms(*each.last().unwrap())
    );
}

/// `acp history` keeps a turn result's `detail`: a turn a daemon restart cut short reads as the
/// interrupted outcome (status failed, detail outcome_unknown), not as a plain failure.
#[test]
fn a_history_row_keeps_the_turn_results_detail() {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id":"history-detail", "name":"detail", "harness":"fake",
        "cwd":"/tmp", "status":"idle", "createdAt":1, "updatedAt":1
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub.resolve("history-detail").unwrap();
    hub.append(&session, "client", "user_message", json!({"text": "cut short"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"turnId": "cut", "status": "failed", "detail": "outcome_unknown"}),
    );
    hub.append(&session, "client", "user_message", json!({"text": "done"}));
    hub.append(&session, "mux", "turn_result", json!({"turnId": "done", "status": "completed"}));

    let turns = hub.history(&session, 20);
    let cut = turns.iter().find(|t| t["prompt"] == "cut short").unwrap();
    assert_eq!(cut["status"], "failed");
    assert_eq!(cut["detail"], "outcome_unknown");
    let done = turns.iter().find(|t| t["prompt"] == "done").unwrap();
    assert_eq!(done["status"], "completed");
    assert!(done.get("detail").is_none(), "a result with no detail adds none: {done}");
}
