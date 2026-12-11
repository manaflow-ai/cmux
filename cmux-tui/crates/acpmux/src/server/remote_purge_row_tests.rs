#![cfg(acpmux_tests_server)]
//! A peer's chat that goes reaches a watcher as its id, its qualified id and its peer, as this
//! daemon's own purges do, not as its whole row: about 4.6 KB each, 600 a minute to every watcher
//! (a phone's chat list among them) on a Mac linked to 124 machines (2026-11-30), when every
//! client reads only which row went.

use crate::config::{Config, StoreMode};
use crate::peer::{Peer, PeerNotice};
use crate::rpc::{Message, method};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const PEER: &str = "box";
const CHAT: &str = "peer-chat-1";

async fn hub_with_a_peer_chat() -> (Arc<crate::hub::Hub>, Arc<Peer>) {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(config, store);
    let (tx, _rx) = mpsc::channel(8);
    let peer = Peer::new(PEER, "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert(PEER.to_owned(), peer.clone());
    let row = json!({"sessionId": CHAT, "name": "lane", "harness": "claude", "cwd": "/work",
        "status": "idle", "updatedAt": 10, "title": "a long title ".repeat(40),
        "lastPrompt": "a long prompt ".repeat(80), "tools": [{"name": "Bash"}]});
    let mut settled = peer.settled();
    for notice in [PeerNotice::sessions_from_values(vec![row]), PeerNotice::Connected] {
        hub.peer_notices.send((PEER.to_owned(), peer.generation, notice)).await.unwrap();
    }
    tokio::time::timeout(Duration::from_secs(10), settled.wait_for(|n| *n >= 1))
        .await
        .expect("the hub applies the notices")
        .unwrap();
    assert_eq!(hub.remote_sessions().len(), 1);
    (hub, peer)
}

async fn next(outgoing: &mut mpsc::Receiver<String>, stop: impl Fn(&Value) -> bool) -> String {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let text = outgoing.recv().await.unwrap();
            let line: Value = serde_json::from_str(&text).unwrap();
            if stop(&line) {
                return text;
            }
        }
    })
    .await
    .expect("the line comes")
}

#[tokio::test]
async fn a_peer_chat_that_goes_is_announced_by_its_ids_alone() {
    let (hub, peer) = hub_with_a_peer_chat().await;
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(256);
    tokio::spawn(crate::server::serve_connection_with(
        hub.clone(),
        incoming,
        output,
        crate::server::Origin::Local,
    ));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {},
        "clientInfo": {"name": "cmux-ios", "version": "0"}});
    for (id, m, params) in
        [(1, method::INITIALIZE, hello), (2, method::MUX_WATCH, json!({"enabled": true}))]
    {
        input.send(Message::request(id, m, params).to_line()).await.unwrap();
        next(&mut outgoing, |line| line["id"] == id).await;
    }
    let purge = PeerNotice::SessionChanged {
        session: std::sync::Arc::new(json!({"sessionId": CHAT})),
        kind: "purged".into(),
        seq: 2,
    };
    hub.peer_notices.send((PEER.to_owned(), peer.generation, purge)).await.unwrap();
    let text = next(&mut outgoing, |line| {
        line["method"] == method::MUX_SESSION_CHANGED && line["params"]["kind"] == "purged"
    })
    .await;
    let line: Value = serde_json::from_str(&text).unwrap();
    let params = &line["params"];
    assert_eq!(params["sessionId"], CHAT);
    assert_eq!(params["peer"], PEER);
    let session = params["session"].as_object().expect("a session object");
    let mut keys: Vec<&str> = session.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["peer", "qualifiedSessionId", "sessionId"], "{session:?}");
    assert_eq!(session["sessionId"], CHAT);
    assert_eq!(session["peer"], PEER);
    assert_eq!(session["qualifiedSessionId"], params["qualifiedSessionId"]);
    // The row it held was over 1.5 KB; the notice is its ids.
    assert!(text.len() < 400, "{} bytes: {text}", text.len());
    assert!(hub.remote_sessions().is_empty());
}
