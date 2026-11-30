#![cfg(acpmux_tests_server)]
//! A watcher hears a chat's row at most once a frame, and a new chat's first row in the place it
//! stays (`frame_rows.rs`).
//!
//! Leo: "the sidebar keeps redrawing adjusting things keep moving and getting added" and "if it
//! was going to go get sent down anyways why bother flickering the top".

use crate::config::{Config, StoreMode};
use crate::rpc::{Message, method};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

fn hub_with_chat(id: &str) -> (Arc<crate::hub::Hub>, Arc<crate::hub::Session>) {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(config, store);
    let session = hub.insert_test_session(meta(id));
    (hub, session)
}

fn meta(id: &str) -> crate::store::SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "lane", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap()
}

/// A local connection that watches the list: its input, kept open, and its lines.
async fn watcher(hub: &Arc<crate::hub::Hub>) -> (mpsc::Sender<String>, mpsc::Receiver<String>) {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(65_536);
    tokio::spawn(super::serve_connection_with(hub.clone(), incoming, output, super::Origin::Local));
    let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "frame-test", "version": "0"}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let watch = json!({"enabled": true, "tools": false, "limit": 1});
    input.send(Message::request(2, method::MUX_WATCH, watch).to_line()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let line: Value = serde_json::from_str(&outgoing.recv().await.unwrap()).unwrap();
            if line["id"] == 2 {
                assert!(line.get("error").is_none(), "{line}");
                return;
            }
        }
    })
    .await
    .expect("the watch answers");
    (input, outgoing)
}

/// The `session_changed` rows of `id` heard within `window`.
async fn rows_of(client: &mut mpsc::Receiver<String>, id: &str, window: Duration) -> Vec<Value> {
    let mut rows = Vec::new();
    let end = tokio::time::Instant::now() + window;
    while let Ok(Some(line)) = tokio::time::timeout_at(end, client.recv()).await {
        if !line.contains("_acpmux/session_changed") {
            continue;
        }
        let line: Value = serde_json::from_str(&line).unwrap();
        // The watch's first rows (`kind: row`) are the list as it was, not a change.
        if line["params"]["sessionId"] == id && line["params"]["kind"] != "row" {
            rows.push(line["params"].clone());
        }
    }
    rows
}

/// N row changes of one chat within a frame reach the watcher as one row, the last.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn changes_within_a_frame_are_one_row() {
    const CHANGES: u64 = 12;
    let (hub, session) = hub_with_chat("frame-chat");
    let (_input, mut client) = watcher(&hub).await;
    let began = Instant::now();
    for n in 0..CHANGES {
        hub.append(&session, "mux", "status", json!({"status": "running", "n": n}));
    }
    let spent = began.elapsed();
    let last = session.meta().last_seq;
    let rows = rows_of(&mut client, "frame-chat", Duration::from_millis(400)).await;
    eprintln!("FRAME-ROWS changes {CHANGES} in {spent:?} rows {}", rows.len());
    assert_eq!(rows.last().and_then(|r| r["seq"].as_u64()), Some(last), "the last row is heard");
    // The appends took under a frame on any box this runs on; when one did not, a row a frame.
    let frames = (spent.as_millis() / super::frame_rows::FRAME.as_millis()) as usize + 1;
    if spent < super::frame_rows::FRAME {
        assert_eq!(rows.len(), 1, "{CHANGES} changes within one frame: {rows:?}");
    } else {
        assert!(rows.len() <= frames + 1, "{} rows for {frames} frames", rows.len());
    }
}

/// A new chat that is prompted at once: its first row is its row once working, so the sidebar
/// draws it once, in the tier it stays in, where it was drawn idle at the top of the idle tier
/// and then moved.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_new_chats_first_row_is_in_its_final_place() {
    let (hub, _seed) = hub_with_chat("frame-seed");
    let (_input, mut client) = watcher(&hub).await;
    let session = hub.insert_test_session(meta("frame-new"));
    hub.append(&session, "mux", "created", json!({"agent": "claude"}));
    // The prompt's turn starts a few milliseconds later (`run_prompt`).
    tokio::time::sleep(Duration::from_millis(20)).await;
    hub.set_test_turn(&session, Some(("t1", crate::store::now_ms())));
    hub.append(&session, "mux", "user_message", json!({"turnId": "t1"}));
    hub.append(&session, "mux", "turn_started", json!({"turnSeq": 1, "turnId": "t1"}));
    let final_state = crate::hub::views::lane(&hub.session_list_summary(&session))["state"].clone();
    assert_eq!(final_state, "working");
    let rows = rows_of(&mut client, "frame-new", Duration::from_millis(500)).await;
    let states: Vec<&Value> = rows.iter().map(|r| &r["session"]["lane"]["state"]).collect();
    eprintln!("FRAME-ROWS new chat rows {} states {states:?}", rows.len());
    assert_eq!(rows.len(), 1, "one row for the new chat: {rows:?}");
    assert_eq!(rows[0]["session"]["lane"]["state"], final_state, "first drawn where it stays");
    assert_eq!(rows[0]["kind"], "created", "still the chat's first row");
}

/// A new chat no prompt follows is still drawn, idle, once its wait for a turn ends.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_new_chat_with_no_prompt_is_drawn_at_the_bound() {
    let (hub, _seed) = hub_with_chat("frame-seed-2");
    let (_input, mut client) = watcher(&hub).await;
    let session = hub.insert_test_session(meta("frame-quiet"));
    let began = Instant::now();
    hub.append(&session, "mux", "created", json!({"agent": "claude"}));
    let rows = rows_of(&mut client, "frame-quiet", Duration::from_millis(600)).await;
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0]["session"]["lane"]["state"], "idle");
    assert!(began.elapsed() >= super::frame_rows::FIRST_TURN);
}

/// A chat created and purged within its frame is never drawn: its purge is the one row.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_gone_before_its_frame_is_never_drawn() {
    let (hub, _seed) = hub_with_chat("frame-seed-3");
    let (_input, mut client) = watcher(&hub).await;
    let session = hub.insert_test_session(meta("frame-gone"));
    hub.append(&session, "mux", "created", json!({"agent": "claude"}));
    hub.append(&session, "mux", "purged", json!({}));
    let rows = rows_of(&mut client, "frame-gone", Duration::from_millis(400)).await;
    let kinds: Vec<&Value> = rows.iter().map(|r| &r["kind"]).collect();
    assert!(kinds.iter().all(|k| *k == "purged"), "{kinds:?}");
}
