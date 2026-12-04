//! A peer daemon's link reads only this daemon's own sessions in its `_acpmux/watch` reply.
//! The link drops every mirrored row (`peer.rs` `watch_sessions`), and on one lane VM those rows
//! were 4815 of 5241 (2026-10-30): 17 MB with tools, over the 15 MiB message limit, so every
//! peer's handshake there failed.

use super::super::{Origin, serve_connection_with};
use crate::config::{Config, StoreMode};
use crate::peer::{Peer, PeerNotice};
use crate::rpc::{Message, method};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const OWN: &str = "own-chat";

/// A hub with one chat of its own and one mirrored from its peer `box`.
async fn hub_with_mirrored_row_status(status: &str) -> Arc<crate::hub::Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": OWN, "name": OWN,
        "harness": "fake", "cwd": "/tmp", "status": status, "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = crate::hub::Hub::new(config, store);
    let (tx, _rx) = mpsc::channel(8);
    let peer = Peer::new("box", "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert("box".to_owned(), peer.clone());
    let remote_name = if status != "closed" { OWN } else { "lane" };
    let row = json!({"sessionId": "m1", "name": remote_name, "status": "idle", "updatedAt": 5});
    let mut settled = peer.settled();
    for notice in [PeerNotice::sessions_from_values(vec![row]), PeerNotice::Connected] {
        hub.peer_notices.send(("box".to_owned(), peer.generation, notice)).await.unwrap();
    }
    tokio::time::timeout(Duration::from_secs(5), settled.wait_for(|n| *n >= 1))
        .await
        .expect("the hub applies the notices")
        .unwrap();
    assert_eq!(hub.remote_sessions().len(), 1);
    hub
}

async fn hub_with_a_mirrored_row() -> Arc<crate::hub::Hub> {
    hub_with_mirrored_row_status("idle").await
}

/// One resolve request on a connection, including the initialize that establishes its origin.
async fn resolved(hub: &Arc<crate::hub::Hub>, origin: Origin, query: &str) -> Value {
    let (input, incoming) = mpsc::channel(64);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, origin));
    for (id, method, params) in [
        (
            1,
            method::INITIALIZE,
            json!({"protocolVersion": 1, "clientInfo": {"name": "test", "version": "0"}}),
        ),
        (2, method::MUX_RESOLVE, json!({"query": query})),
    ] {
        input.send(Message::request(id, method, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(5), outgoing.recv())
                .await
                .unwrap()
                .unwrap();
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == id {
                if id == 1 {
                    assert!(reply.get("error").is_none(), "initialize: {reply}");
                    break;
                }
                return reply;
            }
        }
    }
    unreachable!()
}

/// The `_acpmux/watch` reply's rows on a connection of `origin` named `client`, `tools` or not.
async fn watched(
    hub: &Arc<crate::hub::Hub>,
    origin: Origin,
    client: &str,
    tools: bool,
) -> Vec<Value> {
    let (input, incoming) = mpsc::channel(64);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, origin));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {},
        "clientInfo": {"name": client, "version": "0"}});
    for (id, m, params) in [
        (1, method::INITIALIZE, hello),
        (2, method::MUX_WATCH, json!({"enabled": true, "withTools": tools})),
    ] {
        input.send(Message::request(id, m, params).to_line()).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let line = outgoing.recv().await.unwrap();
                let reply: Value = serde_json::from_str(&line).unwrap();
                if reply["id"] == id {
                    return reply;
                }
            }
        })
        .await
        .unwrap();
        assert!(reply.get("error").is_none(), "{m}: {reply}");
        if m == method::MUX_WATCH {
            return reply["result"]["sessions"].as_array().cloned().unwrap_or_default();
        }
    }
    unreachable!()
}

fn ids(rows: &[Value]) -> Vec<&str> {
    let mut ids: Vec<&str> = rows.iter().filter_map(|r| r["sessionId"].as_str()).collect();
    ids.sort_unstable();
    ids
}

#[tokio::test]
async fn a_peer_link_watch_lists_only_this_daemons_own_sessions() {
    let hub = hub_with_a_mirrored_row().await;
    // A link served as a peer (it proved the peer token), with or without tools.
    assert_eq!(ids(&watched(&hub, Origin::Peer, crate::peer::CLIENT_NAME, true).await), [OWN]);
    assert_eq!(ids(&watched(&hub, Origin::Peer, crate::peer::CLIENT_NAME, false).await), [OWN]);
    // Any other client still reads every session, its peers' too, whatever name it gives:
    // the peer client's name keeps a client out of presence, and filters no data.
    assert_eq!(ids(&watched(&hub, Origin::Web, crate::peer::CLIENT_NAME, true).await), ["m1", OWN]);
    assert_eq!(ids(&watched(&hub, Origin::Local, "cli", true).await), ["m1", OWN]);
}

#[tokio::test]
async fn a_peer_resolve_names_no_machine_in_match_or_refusal() {
    let hub = hub_with_a_mirrored_row().await;
    let machine = crate::pairing::machine_name();

    let match_reply = resolved(&hub, Origin::Peer, OWN).await;
    assert!(match_reply.get("error").is_none(), "{match_reply}");
    let match_text = match_reply.to_string();
    assert!(!match_text.contains(&machine), "peer resolve leaked this machine: {match_reply}");
    assert!(!match_text.contains("box"), "peer resolve leaked a peer name: {match_reply}");

    let refusal = resolved(&hub, Origin::Peer, "no-such-chat").await;
    assert!(refusal.get("error").is_some(), "{refusal}");
    let refusal_text = refusal.to_string();
    assert!(!refusal_text.contains(&machine), "peer refusal leaked this machine: {refusal}");
    assert!(!refusal_text.contains("box"), "peer refusal leaked a peer name: {refusal}");
}

#[tokio::test]
async fn a_closed_local_chat_resolves_through_the_request_with_a_connected_peer() {
    let hub = hub_with_mirrored_row_status("closed").await;
    let reply = resolved(&hub, Origin::Local, OWN).await;
    assert!(reply.get("error").is_none(), "{reply}");
    assert_eq!(reply["result"]["session"]["sessionId"], OWN);
    assert_eq!(reply["result"]["session"]["name"], OWN);
    assert_eq!(reply["result"]["session"]["host"], crate::pairing::machine_name());
}

/// `_acpmux/sessions` requests on one connection, each answered in turn: their replies.
async fn listed(hub: &Arc<crate::hub::Hub>, origin: Origin, reads: &[Value]) -> Vec<Value> {
    let (input, incoming) = mpsc::channel(64);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, origin));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {},
        "clientInfo": {"name": "test", "version": "0"}});
    let mut requests = vec![(method::INITIALIZE, hello)];
    requests.extend(reads.iter().map(|params| (method::MUX_SESSIONS, params.clone())));
    let mut replies = Vec::new();
    for (id, (m, params)) in (1_u64..).zip(requests) {
        input.send(Message::request(id, m, params).to_line()).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let line = outgoing.recv().await.unwrap();
                let reply: Value = serde_json::from_str(&line).unwrap();
                if reply["id"] == id {
                    return reply;
                }
            }
        })
        .await
        .unwrap();
        if id > 1 {
            replies.push(reply);
        }
    }
    replies
}

/// `idsOnly` (CHATS-SEARCH, the phone's Workspaces search hop): a page's ids alone, in the list's
/// order, with `more` and the cursor of the rest, and no row; a search's ids are its matches. It
/// takes a `limit` of at most 4096, and no `pendingOnly`.
#[tokio::test]
async fn an_ids_only_page_is_its_ids_in_order_and_no_row() {
    let hub = hub_with_a_mirrored_row().await;
    let replies = listed(
        &hub,
        Origin::Local,
        &[
            json!({"idsOnly": true, "limit": 10}),
            json!({"idsOnly": true, "limit": 1}),
            json!({"idsOnly": true, "limit": 10, "localOnly": true}),
            json!({"idsOnly": true, "limit": 10, "query": "zebra"}),
            json!({"idsOnly": true}),
            json!({"idsOnly": true, "limit": 5000}),
            json!({"idsOnly": true, "pendingOnly": true}),
        ],
    )
    .await;
    let result = |at: usize| replies[at]["result"].clone();
    let ids = |at: usize| result(at)["sessionIds"].clone();
    // The peer's row is newer (updatedAt 5) than this daemon's (1).
    assert_eq!(ids(0), json!(["m1", OWN]), "{}", replies[0]);
    assert_eq!(result(0)["sessions"], json!([]));
    assert_eq!(
        (result(0)["more"].clone(), result(0)["nextCursor"].clone()),
        (json!(false), Value::Null)
    );
    assert_eq!(ids(1), json!(["m1"]));
    assert_eq!(result(1)["more"], json!(true));
    let next = result(1)["nextCursor"].as_str().expect("a cursor for the rest").to_owned();
    assert_eq!(ids(2), json!([OWN]));
    assert_eq!((ids(3), result(3)["more"].clone()), (json!([]), json!(false)));
    for refused in &replies[4..7] {
        assert!(refused.get("error").is_some(), "{refused}");
    }
    let rest =
        listed(&hub, Origin::Local, &[json!({"idsOnly": true, "limit": 1, "cursor": next})]).await;
    assert_eq!(rest[0]["result"]["sessionIds"], json!([OWN]), "{}", rest[0]);
}

/// `ids` (the phone's capped link hub, paging-design 3.5): the rows of the chats named, newest
/// first, this daemon's and a peer's, built as a list page builds them, with the ids that have
/// none as `missing` in the order asked, and no cursor. `localOnly` leaves the peer's out. At most
/// 64 ids, and no page, other filter (`archived: false` is one: the chats not archived) or tools;
/// a watch refuses it.
#[tokio::test]
async fn an_ids_read_is_those_rows_and_the_ids_with_none() {
    let hub = hub_with_a_mirrored_row().await;
    let too_many: Vec<String> = (0..65).map(|n| format!("c{n}")).collect();
    let replies = listed(
        &hub,
        Origin::Local,
        &[
            json!({"ids": [OWN, "gone", "m1", OWN]}),
            json!({"ids": ["m1", OWN], "localOnly": true}),
            json!({"limit": 10}),
            json!({"ids": []}),
            json!({"ids": too_many}),
            json!({"ids": [OWN], "limit": 5}),
            json!({"ids": [OWN], "cursor": "k1.2"}),
            json!({"ids": [OWN], "withTools": true}),
            json!({"ids": [OWN], "query": "own"}),
            json!({"ids": [OWN], "pendingOnly": true}),
            json!({"ids": [OWN], "archived": false}),
            json!({"ids": [3]}),
            json!({"ids": OWN}),
        ],
    )
    .await;
    let result = |at: usize| replies[at]["result"].clone();
    let ids = |at: usize| -> Vec<String> {
        let rows = result(at)["sessions"].as_array().cloned().unwrap_or_default();
        rows.iter().map(|row| row["sessionId"].as_str().unwrap_or_default().to_owned()).collect()
    };
    // The peer's row is newer (updatedAt 5) than this daemon's (1); a repeat is read once.
    assert_eq!(ids(0), ["m1", OWN], "{}", replies[0]);
    assert_eq!(result(0)["missing"], json!(["gone"]));
    assert!(result(0).get("nextCursor").is_none(), "{}", replies[0]);
    assert_eq!(ids(1), [OWN], "{}", replies[1]);
    assert_eq!(result(1)["missing"], json!(["m1"]));
    // Each row is the one a page of the list sends.
    let rows = |at: usize| result(at)["sessions"].as_array().cloned().unwrap_or_default();
    for row in rows(0) {
        assert!(rows(2).contains(&row), "{row} is not the list's row: {}", replies[2]);
    }
    for refused in &replies[3..] {
        assert!(refused.get("error").is_some(), "{refused}");
    }
    assert!(crate::hub::session_pages::refuse_watch_filters(&json!({"ids": [OWN]})).is_err());
    assert!(crate::hub::session_pages::refuse_watch_filters(&json!({"ids": null})).is_ok());
}
