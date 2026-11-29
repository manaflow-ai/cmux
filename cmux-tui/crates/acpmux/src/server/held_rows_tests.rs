//! A chat's held turn-opening rows go to a peer daemon's link that reads `earlier`
//! (`session_patch::EARLIER_KINDS`) as one notice, its kinds in order; to any other connection
//! each still goes as its own notice, as before.

use crate::config::{Config, StoreMode};
use crate::rpc::{Message, method};
use crate::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const OWN: &str = "own-chat";

fn hub() -> Arc<crate::hub::Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": OWN, "name": OWN,
        "harness": "fake", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    crate::hub::Hub::new(config, store)
}

/// A peer's link watching and attached to [`OWN`], asking for patches; `features` its `features` list.
async fn link(
    hub: &Arc<crate::hub::Hub>,
    features: Option<&[&str]>,
) -> (mpsc::Sender<String>, mpsc::Receiver<String>) {
    let (input, incoming) = mpsc::channel(64);
    let (output, mut outgoing) = mpsc::channel(256);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Peer));
    let mut acpmux = json!({"sessionChangedDelta": crate::server::session_patch::VERSION});
    if let Some(features) = features {
        acpmux[crate::server::client_features::FIELD] = json!(features);
    }
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {},
        "clientInfo": {"name": crate::peer::CLIENT_NAME, "version": "0"}, "_meta": {"acpmux": acpmux}});
    for (id, m, params) in [
        (1, method::INITIALIZE, hello),
        (2, method::MUX_WATCH, json!({"enabled": true})),
        (3, method::MUX_ATTACH, json!({"sessionId": OWN, "limit": 0})),
    ] {
        input.send(Message::request(id, m, params).to_line()).await.unwrap();
        let reply = next(&mut outgoing, |line| line["id"] == id).await;
        assert!(reply.get("error").is_none(), "{m}: {reply}");
    }
    (input, outgoing)
}

async fn next(outgoing: &mut mpsc::Receiver<String>, stop: impl Fn(&Value) -> bool) -> Value {
    let mut seen = Vec::new();
    let found = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let line: Value = serde_json::from_str(&outgoing.recv().await.unwrap()).unwrap();
            if stop(&line) {
                return line;
            }
            seen.push(format!("{} {}", line["method"], line["params"]["kind"]));
        }
    })
    .await;
    found.unwrap_or_else(|_| panic!("the line comes; heard instead: {seen:?}"))
}

/// [`OWN`]'s row notices from `from` on, until one of kind `last`: each as its `earlier`
/// kinds and its own.
async fn heard(outgoing: &mut mpsc::Receiver<String>, from: u64, last: &str) -> Vec<Vec<String>> {
    let mut notices = Vec::new();
    loop {
        let line = next(outgoing, |line| {
            matches!(
                line["method"].as_str(),
                Some(method::MUX_SESSION_CHANGED | method::MUX_SESSION_PATCH)
            ) && line["params"]["sessionId"] == OWN
                && line["params"]["seq"].as_u64().is_some_and(|seq| seq >= from)
        })
        .await;
        let p = &line["params"];
        let mut kinds: Vec<String> = p["earlier"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|pair| format!("{}@{}", pair[0].as_str().unwrap(), pair[1]))
            .collect();
        kinds.push(format!("{}@{}", p["kind"].as_str().unwrap(), p["seq"]));
        let done = p["kind"] == last;
        notices.push(kinds);
        if done {
            return notices;
        }
    }
}

#[tokio::test(start_paused = true)]
async fn a_links_held_rows_go_as_one_notice_with_every_kind_in_order() {
    let hub = hub();
    let (_new, mut new_out) =
        link(&hub, Some(&[crate::server::session_patch::EARLIER_KINDS])).await;
    let (_old, mut old_out) = link(&hub, None).await;
    let s = hub.resolve(OWN).unwrap();

    // A turn's opening rows, then its first row that is not held: one notice of all four.
    let opened: Vec<u64> = ["user_message", "turn_started", "status"]
        .into_iter()
        .map(|kind| hub.append(&s, "mux", kind, json!({"text": "go", "status": "running"})).seq)
        .collect();
    let end = hub.append(&s, "mux", "turn_end", json!({"stopReason": "end_turn"})).seq;
    let want = vec![
        format!("user_message@{}", opened[0]),
        format!("turn_started@{}", opened[1]),
        format!("status@{}", opened[2]),
        format!("turn_end@{end}"),
    ];
    let new = heard(&mut new_out, opened[0], "turn_end").await;
    assert_eq!(new, vec![want.clone()], "one notice, every kind in order");
    // A link that does not list it hears each row alone, in the same order.
    let old = heard(&mut old_out, opened[0], "turn_end").await;
    assert_eq!(old.concat(), want);
    assert_eq!(old.len(), 4, "{old:?}");

    // Held rows that go at their bound (no row after them yet): one notice too.
    let again: Vec<u64> = ["user_message", "turn_started", "status"]
        .into_iter()
        .map(|kind| hub.append(&s, "mux", kind, json!({"text": "again", "status": "running"})).seq)
        .collect();
    let want: Vec<String> = ["user_message", "turn_started", "status"]
        .iter()
        .zip(&again)
        .map(|(kind, seq)| format!("{kind}@{seq}"))
        .collect();
    let new = heard(&mut new_out, again[0], "status").await;
    assert_eq!(new, vec![want]);
}
