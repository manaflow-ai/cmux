#![cfg(acpmux_tests_server)]
//! A newer `_acpmux/chats_window` (or close) of a window supersedes the older asks of that window
//! on its connection: they leave the connection's work budget at once, answered `stale`, instead
//! of each waiting for its own slow scan. The app's chats palette asks once per keystroke over one
//! connection; with a slow index every superseded ask held one of the connection's 64 slots until
//! its answer, and the next asks were refused `connection.busy` (262 of 287 in a probe of the live
//! daemon, #76735), one answer taking 106 s behind the queued scans.

use crate::chats::ChatSources;
use crate::config::{Config, StoreMode};
use crate::hub::Hub;
use crate::rpc::{Message, method};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

/// More asks than the connection's work budget (`REQUEST_WORK_LIMIT`).
const ASKS: u64 = super::REQUEST_WORK_LIMIT as u64 + 36;
/// What each read of the window takes: a slow index.
const SLOW: Duration = Duration::from_millis(250);
/// The gap between two asks: a keystroke's, far shorter than a read, long enough that each ask
/// records its generation before the next is read (asks read in one burst find a newer one
/// recorded and answer `stale` at once, as no person types).
const KEYSTROKE: Duration = Duration::from_millis(5);

fn session_id(i: usize) -> String {
    format!("00000000-0000-4000-8000-{i:012}")
}

struct Setup {
    _home: tempfile::TempDir,
    _hub: Arc<Hub>,
    input: mpsc::Sender<String>,
    out: mpsc::Receiver<String>,
}

/// Three chats in a temp home, the chat index started, and one connection whose input takes every
/// ask at once.
async fn setup() -> Setup {
    let home = tempfile::tempdir().unwrap();
    let home_path = std::fs::canonicalize(home.path()).unwrap();
    let projects = home_path.join(".claude/projects/-work");
    std::fs::create_dir_all(&projects).unwrap();
    for i in 0..3 {
        let line = json!({"type": "user", "isSidechain": false, "cwd": "/work",
            "sessionId": session_id(i), "timestamp": format!("2026-10-01T01:00:0{i}.000Z"),
            "message": {"role": "user", "content": format!("chat {i}")}});
        std::fs::write(projects.join(format!("{}.jsonl", session_id(i))), format!("{line}\n"))
            .unwrap();
    }
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    hub.start_chats(ChatSources {
        home: home_path.clone(),
        acpmux_home: home_path.join(".acpmux"),
        env: Arc::new(|_: &str| None),
        launch_roots: Vec::new(),
        user_roots: Vec::new(),
    })
    .await
    .unwrap();
    let (input, incoming) = mpsc::channel(1024);
    let (output, out) = mpsc::channel(8192);
    tokio::spawn(super::serve_connection_with(hub.clone(), incoming, output, super::Origin::Local));
    let hello =
        json!({"protocolVersion": 1, "clientInfo": {"name": "supersede-test", "version": "0"}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    Setup { _home: home, _hub: hub, input, out }
}

/// Reads until every id in `ids` is answered (30 s at most): each answer by id, and the window
/// messages read meanwhile.
async fn answers(
    out: &mut mpsc::Receiver<String>,
    ids: std::ops::RangeInclusive<u64>,
) -> (BTreeMap<u64, Value>, Vec<Value>, BTreeMap<u64, Duration>) {
    let started = Instant::now();
    let (mut answers, mut windows, mut at) = (BTreeMap::new(), Vec::new(), BTreeMap::new());
    tokio::time::timeout(Duration::from_secs(30), async {
        while answers.len() < ids.clone().count() {
            let v: Value = serde_json::from_str(&out.recv().await.unwrap()).unwrap();
            if v["method"] == "_acpmux/chats_window_changed" {
                windows.push(v["params"].clone());
            } else if let Some(id) = v["id"].as_u64().filter(|id| ids.contains(id)) {
                at.insert(id, started.elapsed());
                answers.insert(id, v);
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{} of {} asks answered within 30 s", answers.len(), ids.count()));
    (answers, windows, at)
}

fn refused(answers: &BTreeMap<u64, Value>) -> Vec<u64> {
    answers
        .iter()
        .filter(|(_, v)| v["error"]["data"]["reason"] == "connection.busy")
        .map(|(id, _)| *id)
        .collect()
}

/// A palette typed fast over a slow index: every keystroke's ask supersedes the one before.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn more_superseding_asks_than_the_work_budget_are_never_refused_busy() {
    const WINDOW: &str = "w-supersede-typing";
    super::chat_windows::SLOW_READS.lock().unwrap().insert(WINDOW.into(), SLOW);
    let Setup { _home, _hub, input, mut out } = setup().await;
    for g in 1..=ASKS {
        let query = "chat".chars().cycle().take(g as usize).collect::<String>();
        let params = json!({"window": WINDOW, "gen": g, "query": query, "limit": 10});
        input
            .send(Message::request(1 + g, "_acpmux/chats_window", params).to_line())
            .await
            .unwrap();
        tokio::time::sleep(KEYSTROKE).await;
    }
    let (answers, windows, at) = answers(&mut out, 2..=1 + ASKS).await;
    assert_eq!(refused(&answers), Vec::<u64>::new(), "superseded asks held the work budget");
    for (id, answer) in &answers {
        assert!(answer.get("error").is_none(), "ask {id}: {answer}");
    }
    let last = &answers[&(1 + ASKS)]["result"];
    assert_eq!(last["ready"], true, "the newest ask is served: {last}");
    // Its rows came before its answer, and no older scan queued ahead of it: one scan that was
    // under way when it came, and its own.
    assert!(windows.iter().any(|w| w["gen"] == ASKS && w["full"] == true), "{windows:?}");
    let took = at[&(1 + ASKS)];
    assert!(took < SLOW * 8, "the newest ask waited {took:?} behind superseded scans");
    drop(input);
}

/// A close supersedes the asks of its window still waiting, as a newer ask does.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_close_frees_the_asks_it_supersedes() {
    const WINDOW: &str = "w-supersede-close";
    super::chat_windows::SLOW_READS.lock().unwrap().insert(WINDOW.into(), SLOW);
    let Setup { _home, _hub, input, mut out } = setup().await;
    for g in 1..=ASKS {
        let params = json!({"window": WINDOW, "gen": g, "limit": 10});
        input
            .send(Message::request(1 + g, "_acpmux/chats_window", params).to_line())
            .await
            .unwrap();
        tokio::time::sleep(KEYSTROKE).await;
    }
    let close = json!({"window": WINDOW, "gen": ASKS + 1});
    input
        .send(Message::request(2 + ASKS, "_acpmux/chats_window_close", close).to_line())
        .await
        .unwrap();
    let (answers, _, at) = answers(&mut out, 2..=2 + ASKS).await;
    assert_eq!(refused(&answers), Vec::<u64>::new(), "superseded asks held the work budget");
    let closed = &answers[&(2 + ASKS)];
    assert!(closed.get("error").is_none(), "{closed}");
    let took = at[&(2 + ASKS)];
    assert!(took < SLOW * 8, "the close waited {took:?} behind superseded scans");
    drop(input);
}
