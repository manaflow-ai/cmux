//! `turn_terminal.rs`: every turn the log opens ends in exactly one `turn_result`.

use super::*;
use crate::config::{Config, StoreMode};
use crate::store::EventRecord;
use std::path::{Path, PathBuf};
use std::sync::Arc;

struct Root(PathBuf);

impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn root() -> Root {
    Root(std::env::temp_dir().join(format!("acpmux-turn-terminal-{}", uuid::Uuid::now_v7())))
}

fn store_cfg() -> crate::config::StoreConfig {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    cfg.store
}

fn record(seq: u64, kind: &str, msg: Value) -> EventRecord {
    EventRecord {
        seq,
        at: 1_000 + seq,
        dir: "mux".into(),
        kind: kind.into(),
        msg,
        ..Default::default()
    }
}

/// Writes chat `c` with `records` under `root`, as a daemon that exited left it.
fn seed(root: &Path, records: &[EventRecord]) {
    let store = crate::store::open(&store_cfg(), root).unwrap();
    let last = records.last().map_or(0, |r| r.seq);
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": "c", "name": "chat c",
        "harness": "claude", "cwd": "/tmp", "status": "ready", "createdAt": 1,
        "updatedAt": 2, "lastSeq": last, "eventCount": records.len(),
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    for r in records {
        store.append("c", r).unwrap();
    }
    store.close_log("c");
    store.flush().unwrap();
}

fn open(root: &Path) -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, root).unwrap());
    let s = hub.resolve("c").unwrap();
    (hub, s)
}

/// The log's `turn_result` records, in order.
fn results(hub: &Hub, s: &Session) -> Vec<Value> {
    hub.store.flush_session(&s.id).ok();
    hub.store
        .events(&s.id, 0, 100_000)
        .unwrap()
        .into_iter()
        .filter(|r| r.dir == "mux" && r.kind == RESULT)
        .map(|r| r.msg)
        .collect()
}

/// The log's mux kinds with their turn ids, in order.
fn turns(hub: &Hub, s: &Session) -> Vec<(String, String)> {
    hub.store.flush_session(&s.id).ok();
    hub.store
        .events(&s.id, 0, 100_000)
        .unwrap()
        .into_iter()
        .filter(|r| r.dir == "mux" && KINDS.contains(&r.kind.as_str()))
        .map(|r| (r.kind, r.msg.get("turnId").and_then(Value::as_str).unwrap_or("").to_owned()))
        .collect()
}

fn started(turn: &str, prompt: &str) -> Value {
    json!({"turnId": turn, "promptId": prompt, "prompt": "p", "client": "t", "control": "local"})
}

fn message(turn: &str, prompt: &str) -> Value {
    json!({"turnId": turn, "promptId": prompt, "text": "p", "client": "t"})
}

/// Each turn id the log opens has exactly one `turn_result`, but `live` (still running).
fn every_turn_ends_once(hub: &Hub, s: &Session, live: Option<&str>) {
    let mut opened: Vec<String> = Vec::new();
    for (kind, turn) in turns(hub, s) {
        if matches!(kind.as_str(), "turn_started" | "user_message")
            && !turn.is_empty()
            && !opened.contains(&turn)
        {
            opened.push(turn);
        }
    }
    let ended = results(hub, s);
    for turn in opened {
        let n = ended.iter().filter(|r| r["turnId"] == json!(turn)).count();
        let want = usize::from(Some(turn.as_str()) != live);
        assert_eq!(n, want, "turn {turn}: {n} terminal events, want {want}: {ended:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_started_turn_a_newer_turn_replaces_ends_superseded() {
    let root = root();
    seed(&root.0, &[]);
    let (hub, s) = open(&root.0);
    hub.append(&s, "mux", "user_message", message("a", "pa"));
    hub.append(&s, "mux", "turn_started", started("a", "pa"));
    hub.append(&s, "mux", "user_message", message("b", "pb"));
    hub.append(&s, "mux", "turn_started", started("b", "pb"));
    let ended = results(&hub, &s);
    assert_eq!(ended.len(), 1, "{ended:?}");
    assert_eq!(ended[0]["turnId"], "a");
    assert_eq!(ended[0]["status"], SUPERSEDED);
    assert_eq!(ended[0]["reason"], reason::BY_NEWER_TURN);
    assert_eq!(ended[0]["supersededBy"], "b");
    assert_eq!(ended[0]["agentStarted"], true);
    // Written before the record that replaced it.
    let kinds = turns(&hub, &s);
    let at = kinds.iter().position(|(k, t)| k == RESULT && t == "a").unwrap();
    assert_eq!(kinds[at + 1], ("user_message".to_owned(), "b".to_owned()), "{kinds:?}");
    every_turn_ends_once(&hub, &s, Some("b"));
}

/// A queued inbox notice a newer notice took over before it started (2026-12-02: twenty such
/// `user_message`s in a row, none ever ended).
#[tokio::test(flavor = "multi_thread")]
async fn an_unstarted_prompt_a_newer_prompt_replaces_ends_superseded() {
    let root = root();
    seed(&root.0, &[]);
    let (hub, s) = open(&root.0);
    for n in 0..5 {
        hub.append(
            &s,
            "mux",
            "user_message",
            message(&format!("n{n}"), &format!("inbox-notice-{n}")),
        );
    }
    hub.append(&s, "mux", "turn_started", started("n4", "inbox-notice-4"));
    let ended = results(&hub, &s);
    assert_eq!(ended.len(), 4, "{ended:?}");
    for (n, r) in ended.iter().enumerate() {
        assert_eq!(r["turnId"], format!("n{n}"));
        assert_eq!(r["reason"], reason::BEFORE_START);
        assert_eq!(r["agentStarted"], false);
        assert_eq!(r["supersededBy"], format!("n{}", n + 1));
    }
    every_turn_ends_once(&hub, &s, Some("n4"));
}

/// The traced case: a turn started after one adoption, a second adoption, then the next inbox
/// notice's turn started with no end for it.
#[tokio::test(flavor = "multi_thread")]
async fn a_turn_open_across_an_adoption_ends_superseded_with_that_reason() {
    let root = root();
    seed(&root.0, &[]);
    let (hub, s) = open(&root.0);
    hub.append(&s, "mux", "host_adopted", json!({"incarnation": "i"}));
    hub.append(&s, "mux", "user_message", message("01a23273", "inbox-notice-a"));
    hub.append(&s, "mux", "turn_started", started("01a23273", "inbox-notice-a"));
    hub.append(&s, "mux", "turn_queued", json!({"on": "busy", "turnId": "01a23273"}));
    hub.append(&s, "mux", "host_adopted", json!({"incarnation": "i"}));
    hub.append(&s, "mux", "user_message", message("01a23279", "inbox-notice-b"));
    hub.append(&s, "mux", "host_adopted", json!({"incarnation": "i"}));
    hub.append(&s, "mux", "turn_started", started("01a23279", "inbox-notice-b"));
    let ended = results(&hub, &s);
    assert_eq!(ended.len(), 1, "{ended:?}");
    assert_eq!(ended[0]["turnId"], "01a23273");
    assert_eq!(ended[0]["reason"], reason::AFTER_ADOPTION);
    assert_eq!(ended[0]["supersededBy"], "01a23279");
    every_turn_ends_once(&hub, &s, Some("01a23279"));
}

/// A daemon that exited with a turn open: it ends once, whether the next daemon's load ends it
/// (`interrupted`) or, failing that, the next turn's seed from the log does (`superseded`).
#[tokio::test(flavor = "multi_thread")]
async fn a_turn_a_previous_daemon_left_open_ends_when_the_next_turn_opens() {
    let root = root();
    seed(
        &root.0,
        &[
            record(1, "user_message", message("old", "po")),
            record(2, "turn_started", started("old", "po")),
            record(3, "status", json!({"status": "running"})),
        ],
    );
    let (hub, s) = open(&root.0);
    hub.append(&s, "mux", "host_started", json!({"incarnation": "new"}));
    hub.append(&s, "mux", "user_message", message("next", "pn"));
    let ended = results(&hub, &s);
    assert_eq!(ended.len(), 1, "{ended:?}");
    assert_eq!(ended[0]["turnId"], "old");
    assert_eq!(ended[0]["turnSeq"], 2);
    assert_eq!(ended[0]["promptId"], "po");
    if ended[0]["status"] == SUPERSEDED {
        assert_eq!(ended[0]["reason"], reason::AFTER_ADOPTION);
    }
    every_turn_ends_once(&hub, &s, Some("next"));
}

/// What must not end a turn: its own start after its message (either order), a steer into it,
/// a queued prompt behind it, its own end, and a prompt the queue took back.
#[tokio::test(flavor = "multi_thread")]
async fn a_turn_s_own_records_and_steers_end_nothing() {
    let root = root();
    seed(&root.0, &[record(1, "turn_result", json!({"turnId": "z", "status": "completed"}))]);
    let (hub, s) = open(&root.0);
    // A watched turn logs its start before its message.
    hub.append(&s, "mux", "turn_started", started("a", "pa"));
    hub.append(&s, "mux", "user_message", message("a", "pa"));
    hub.append(&s, "mux", "user_message", json!({"turnId": "a", "promptId": "ps", "steer": true}));
    hub.append(&s, "mux", "queued", json!({"turnId": "q", "promptId": "pq"}));
    hub.append(&s, "mux", "turn_result", json!({"turnId": "a", "status": "completed"}));
    hub.append(&s, "mux", "user_message", message("b", "pb"));
    // Back to the queue before it started: the queue owns it now.
    hub.append(&s, "mux", "queued", json!({"turnId": "b", "promptId": "pb"}));
    hub.append(&s, "mux", "user_message", message("q", "pq"));
    hub.append(&s, "mux", "turn_started", started("q", "pq"));
    hub.append(&s, "mux", "turn_result", json!({"turnId": "q", "status": "failed"}));
    let ended = results(&hub, &s);
    assert_eq!(ended.len(), 3, "{ended:?}");
    assert!(ended.iter().all(|r| r["status"] != SUPERSEDED), "{ended:?}");
}

/// A prompt a client waits on hears its turn superseded, not nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_waiting_prompt_hears_its_turn_superseded() {
    let root = root();
    seed(&root.0, &[]);
    let (hub, s) = open(&root.0);
    let outcome = super::super::prompt_ledger::recover(&s, "pa");
    hub.append(&s, "mux", "turn_started", started("a", "pa"));
    hub.append(&s, "mux", "turn_started", started("b", "pb"));
    let heard = outcome.borrow().clone().expect("settled").expect("an answer");
    assert_eq!(heard["_meta"]["acpmux"]["status"], SUPERSEDED, "{heard}");
    assert_eq!(heard["_meta"]["acpmux"]["supersededBy"], "b", "{heard}");
}

/// The same prompt run again under a new turn: the old run's end lets the ledger follow it.
#[tokio::test(flavor = "multi_thread")]
async fn a_resend_of_the_same_prompt_marks_the_old_run_for_the_new_one() {
    let root = root();
    seed(&root.0, &[]);
    let (hub, s) = open(&root.0);
    hub.append(&s, "mux", "user_message", message("a", "p"));
    hub.append(&s, "mux", "user_message", message("b", "p"));
    let ended = results(&hub, &s);
    assert_eq!(ended.len(), 1, "{ended:?}");
    assert_eq!(ended[0][super::super::open_delivery::RERUN_ON_RESEND], true, "{ended:?}");
}

/// The seed reads the log's newest turn records only.
#[test]
fn the_seed_reads_the_newest_turn_records() {
    let back = |records: Vec<(&str, Value, u64)>| {
        let mut t = OpenTurns::default();
        t.seed(records.into_iter().map(|(k, m, s)| (k.to_owned(), m, s)));
        t.open().cloned()
    };
    // Ended: nothing open.
    assert_eq!(back(vec![("turn_result", json!({"turnId": "a"}), 9)]), None);
    // A message, its start behind it.
    let open = back(vec![
        ("user_message", message("a", "pa"), 9),
        ("turn_started", started("a", "pa"), 8),
    ])
    .unwrap();
    assert_eq!((open.turn_id.as_str(), open.turn_seq, open.adopted), ("a", 8, false));
    // Open across an adoption.
    let open = back(vec![("host_adopted", json!({}), 10), ("turn_started", started("a", "pa"), 8)])
        .unwrap();
    assert!(open.adopted);
    // Taken back to the queue after its message.
    assert_eq!(
        back(
            vec![("queued", json!({"turnId": "a"}), 10), ("user_message", message("a", "pa"), 9),]
        ),
        None
    );
    // A steer opens nothing.
    assert_eq!(back(vec![("user_message", json!({"turnId": "a", "steer": true}), 9)]), None);
}

/// A log that already holds an orphan (written before this fix) lists it as superseded at the
/// prompt that opened over it, not as running forever.
#[tokio::test(flavor = "multi_thread")]
async fn history_replays_an_existing_orphan_as_superseded() {
    let root = root();
    seed(
        &root.0,
        &[
            record(1, "user_message", message("a", "pa")),
            record(2, "turn_started", started("a", "pa")),
            record(3, "host_adopted", json!({"incarnation": "i"})),
            record(4, "user_message", message("b", "pb")),
            record(5, "turn_started", started("b", "pb")),
            record(6, "turn_result", json!({"turnId": "b", "status": "completed"})),
        ],
    );
    let (hub, s) = open(&root.0);
    let turns = hub.history(&s, 20);
    assert_eq!(turns.len(), 2, "{turns:?}");
    assert_eq!(turns[0]["status"], SUPERSEDED, "{turns:?}");
    assert_eq!(turns[0]["reason"], reason::NO_TERMINAL_EVENT, "{turns:?}");
    assert_eq!(turns[0]["endedAt"], 1_004, "{turns:?}");
    assert_eq!(turns[1]["status"], "completed", "{turns:?}");
}
