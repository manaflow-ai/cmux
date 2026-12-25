//! Detector for a message lost to a dead session (cmuxterm-hq
//! `docs/handbook/lost-message-to-dead-session.md`; Leo, 2026-11-24: "well clearly we need to
//! have better listeners/scheduling to make sure those messages are recievable").
//!
//! Before: a send to `HOST/NAME` on a peer that was down answered "queued", was relayed to the
//! mesh hub later, refused there as unknown four times and failed, and its sender never heard.
//! Now each of the three sends that failed that way reaches a live session or is refused in the
//! sender's own call: a dead name, a renamed name (a session that took it over), and a role
//! address (`goal:SLUG`). One that cannot be checked is queued saying so, and if it fails it is a
//! dead letter.

use super::*;
use crate::config::{Config, StoreMode};
use crate::mesh::{
    Ack, AddressBook, BookDaemon, BookSession, Heartbeat, HeartbeatReply, HubError, InMessage,
    MeshHub, OutMessage, Receipt,
};
use futures::future::BoxFuture;
use std::sync::Mutex;

/// A hub whose address book is `book` and which takes every post.
struct BookHub {
    book: AddressBook,
    posts: Mutex<Vec<OutMessage>>,
}

impl MeshHub for BookHub {
    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        Box::pin(async { Ok(Vec::new()) })
    }

    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Ok(()) })
    }

    fn heartbeat<'a>(
        &'a self,
        _: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        Box::pin(async {
            Ok(HeartbeatReply { daemon_id: "inst_a".into(), ttl_seconds: 90, ..Default::default() })
        })
    }

    fn sessions(&self) -> BoxFuture<'_, Result<AddressBook, HubError>> {
        let book = self.book.clone();
        Box::pin(async move { Ok(book) })
    }

    fn send<'a>(&'a self, message: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        self.posts.lock().unwrap().push(message.clone());
        let mut receipt: Receipt = serde_json::from_value(json!({
            "messageId": "msg_00000000000000000000000000000001", "state": "queued",
            "createdAt": 1000
        }))
        .unwrap();
        receipt.to = message.to.clone();
        Box::pin(async move { Ok(receipt) })
    }

    fn receipt<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        let receipt: Receipt =
            serde_json::from_value(json!({"messageId": id, "state": "delivered", "createdAt": 1}))
                .unwrap();
        Box::pin(async move { Ok(receipt) })
    }
}

fn session(host: &str, name: &str, former: &[&str]) -> BookSession {
    BookSession {
        name: name.into(),
        session_id: format!("id-{name}"),
        host: host.into(),
        former_names: former.iter().map(|n| (*n).to_owned()).collect(),
        ..BookSession::default()
    }
}

/// A hub with the mesh on, the address book `book`, and peers `down` it has links to that are
/// all down.
fn setup(book: AddressBook, down: &[&str]) -> (Arc<Hub>, Arc<BookHub>) {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let stub = Arc::new(BookHub { book, posts: Mutex::default() });
    hub.mesh.set(stub.clone());
    for name in down {
        let (tx, _rx) = tokio::sync::mpsc::channel(8);
        let peer = crate::peer::Peer::new(name, "ws://127.0.0.1:9", None, None, tx);
        hub.peers.lock().unwrap().insert((*name).to_owned(), peer);
    }
    (hub, stub)
}

fn chat(hub: &Hub, id: &str, name: &str) -> Arc<crate::hub::Session> {
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": name, "harness": "pi",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    hub.insert_test_session(meta)
}

fn send(target: &str) -> Value {
    json!({"request": {
        "sessionId": target,
        "prompt": [{"type": "text", "text": "the CI pool is yours"}],
    }})
}

async fn call(hub: &Arc<Hub>, params: Value) -> Result<Value, Value> {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let lines = [
        Message::request(1, method::INITIALIZE, hello),
        Message::request(2, method::MUX_SEND_QUEUE, params),
    ];
    for line in lines {
        input.send(line.to_line()).await.unwrap();
    }
    loop {
        let line = tokio::time::timeout(Duration::from_secs(20), outgoing.recv()).await;
        let reply: Value = serde_json::from_str(&line.unwrap().unwrap()).unwrap();
        if reply.get("id") == Some(&json!(2)) {
            return match reply.get("error") {
                Some(e) => Err(e.clone()),
                None => Ok(reply["result"].clone()),
            };
        }
    }
}

fn live(hosts: &[&str], sessions: Vec<BookSession>) -> AddressBook {
    AddressBook {
        asleep: None,
        daemons: hosts
            .iter()
            .map(|h| BookDaemon { host: (*h).into(), ..BookDaemon::default() })
            .collect(),
        sessions,
    }
}

#[tokio::test]
async fn a_dead_name_on_a_down_peer_is_refused_in_the_call() {
    // The peer's link here is down, but the hub lists its host live, without the name.
    let (hub, stub) = setup(live(&["far"], vec![session("far", "other", &[])]), &["far"]);
    let e = call(&hub, send("far/goal-ci-a-2")).await.unwrap_err();
    assert!(e["message"].as_str().unwrap().starts_with("no session: far/goal-ci-a-2"), "{e}");
    assert_eq!(e["data"]["reason"], "send.no_session");
    assert!(stub.posts.lock().unwrap().is_empty(), "nothing queued, nothing posted");
    assert!(hub.outbox.list(None, 10).0.is_empty(), "nothing kept");
}

#[tokio::test]
async fn a_renamed_name_reaches_the_session_that_took_it_over() {
    // The session restarted under a new name on another host and recorded the old one.
    let book = live(&["near"], vec![session("near", "goal-ci-240936", &["far/goal-ci-a-2"])]);
    let (hub, stub) = setup(book, &["far"]);
    let sent = call(&hub, send("far/goal-ci-a-2")).await.unwrap();
    // Taken by the hub at once, the answer still says it went to another session.
    assert_eq!(sent["redirectedFrom"], "far/goal-ci-a-2", "{sent}");
    let posts = stub.posts.lock().unwrap();
    assert_eq!(posts.len(), 1, "posted to the heir through the hub");
    assert_eq!(posts[0].to.name.as_deref(), Some("goal-ci-240936"));
    assert_eq!(posts[0].to.host.as_deref(), Some("near"));
}

#[tokio::test]
async fn a_dead_name_taken_over_here_goes_to_the_session_here() {
    let (hub, _stub) = setup(live(&[], vec![]), &["far"]);
    let heir = chat(&hub, "s-heir", "goal-ci-240936");
    hub.succeed(&heir, &["far/goal-ci-a-2".to_owned()]).unwrap();
    let sent = call(&hub, send("far/goal-ci-a-2")).await.unwrap();
    assert_eq!(sent["target"], "s-heir", "{sent}");
    assert_eq!(sent["redirectedFrom"], "far/goal-ci-a-2");
}

#[tokio::test]
async fn a_role_address_reaches_its_holder() {
    let (hub, _stub) = setup(live(&[], vec![]), &[]);
    let owner = chat(&hub, "s-owner", "goal-ci-240936");
    hub.claim_role(&owner, "goal:ci-linux-on-pool").unwrap();
    let sent = call(&hub, send("goal:ci-linux-on-pool")).await.unwrap();
    assert_eq!(sent["target"], "s-owner", "{sent}");
    assert_eq!(sent["redirectedFrom"], "goal:ci-linux-on-pool");
}

#[tokio::test]
async fn an_unchecked_send_says_so_and_its_failure_is_a_dead_letter() {
    let dir = cmux_unix_socket::short_test_dir("acpmux-dl");
    // The hub lists no daemon for the host: it may come back, so the send is kept, unchecked.
    let (hub, _stub) = setup(live(&[], vec![]), &["far"]);
    hub.outbox.open(&dir.path().join("outbox.json"));
    hub.start_bounces();
    let sent = call(&hub, send("far/asleep")).await.unwrap();
    assert_eq!(sent["recipientChecked"], false, "{sent}");
    assert!(sent["recipientNote"].as_str().unwrap().starts_with("not checked"));
    let id = sent["deliveryId"].as_str().unwrap().to_owned();
    hub.outbox.update(&id, |d| {
        d.state = crate::hub::outbox::State::Failed;
        d.error = Some("failed attempt 4: the hub answered 404 mesh.unknown_recipient".into());
    });
    let path = dir.path().join(crate::hub::dead_letters::FILE);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let text = loop {
        if let Ok(text) = std::fs::read_to_string(&path)
            && !text.is_empty()
        {
            break text;
        }
        assert!(tokio::time::Instant::now() < deadline, "no dead letter");
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    let line: Value = serde_json::from_str(text.lines().next().unwrap()).unwrap();
    assert_eq!(line["deliveryId"], id);
    assert_eq!(line["target"], "far/asleep");
    assert!(line["reason"].as_str().unwrap().contains("unknown_recipient"));
    assert_eq!(line["text"], "the CI pool is yours");
}

/// A book row for `name` on `host` with mux id `id` and harness session id `agent`.
fn with_ids(host: &str, name: &str, id: &str, agent: &str) -> BookSession {
    BookSession {
        session_id: id.into(),
        agent_session_id: Some(agent.into()),
        harness: "claude".into(),
        ..session(host, name, &[])
    }
}

const MUX_ID: &str = "00000000-0000-7000-8000-00000000a001";
const AGENT_ID: &str = "00000000-0000-7000-8000-00000000b002";

#[tokio::test]
async fn an_agent_link_reaches_the_session_it_names_on_the_hubs_book() {
    // Before: the link was split at its first `/`, posted to host `cmux:`, and refused by the
    // hub as unknown after every attempt.
    for id in [MUX_ID, AGENT_ID] {
        let book = live(&["far"], vec![with_ids("far", "coord/cuts", MUX_ID, AGENT_ID)]);
        let (hub, stub) = setup(book, &[]);
        let link = format!("cmux://agent/claude/{id}");
        let sent = call(&hub, send(&link)).await.unwrap();
        assert_eq!(sent["redirectedFrom"], link, "{sent}");
        let posts = stub.posts.lock().unwrap();
        assert_eq!(posts.len(), 1, "posted through the hub");
        assert_eq!(posts[0].to.host.as_deref(), Some("far"), "{:?}", posts[0].to);
        assert_eq!(posts[0].to.session_id.as_deref(), Some(MUX_ID), "{:?}", posts[0].to);
    }
}

#[tokio::test]
async fn an_agent_link_reaches_a_session_here_by_its_harness_id() {
    let (hub, stub) = setup(live(&[], vec![]), &[]);
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s-here", "name": "here", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "agentSessionId": AGENT_ID,
    }))
    .unwrap();
    hub.insert_test_session(meta);
    let sent = call(&hub, send(&format!("cmux://agent/claude/{AGENT_ID}"))).await.unwrap();
    assert_eq!(sent["target"], "s-here", "{sent}");
    assert!(stub.posts.lock().unwrap().is_empty(), "nothing went to the hub");
}

#[tokio::test]
async fn an_agent_link_nothing_has_is_refused_in_the_call() {
    let (hub, stub) = setup(live(&["far"], vec![session("far", "other", &[])]), &[]);
    let e = call(&hub, send(&format!("cmux://agent/claude/{MUX_ID}"))).await.unwrap_err();
    assert!(e["message"].as_str().unwrap().starts_with(&format!("no session: {MUX_ID}")), "{e}");
    assert_eq!(e["data"]["reason"], "send.no_session");
    assert!(stub.posts.lock().unwrap().is_empty(), "nothing posted");
    assert!(hub.outbox.list(None, 10).0.is_empty(), "nothing kept");
    let e = call(&hub, send("cmux://agent/claude")).await.unwrap_err();
    assert!(e["message"].as_str().unwrap().starts_with("not a usable agent link"), "{e}");
}

#[tokio::test]
async fn a_dead_name_on_a_host_only_the_hub_reaches_is_refused_in_the_call() {
    // `far` is no peer of this daemon: before, the send was queued unchecked, refused by the
    // hub as unknown on each attempt, and its sender heard minutes later from a dead letter.
    let book = live(&["far"], vec![with_ids("far", "coord/cuts", MUX_ID, AGENT_ID)]);
    let (hub, stub) = setup(book, &[]);
    let e = call(&hub, send("far/cuts")).await.unwrap_err();
    assert!(e["message"].as_str().unwrap().starts_with("no session: far/cuts"), "{e}");
    assert!(stub.posts.lock().unwrap().is_empty(), "nothing posted");
    assert!(hub.outbox.list(None, 10).0.is_empty(), "nothing kept");
    // Its live name there goes through.
    call(&hub, send("far/coord/cuts")).await.unwrap();
    assert_eq!(stub.posts.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn a_name_that_moved_from_a_host_only_the_hub_reaches_goes_to_its_heir() {
    let book = live(&["near"], vec![session("near", "cuts-2", &["far/cuts"])]);
    let (hub, stub) = setup(book, &[]);
    let sent = call(&hub, send("far/cuts")).await.unwrap();
    assert_eq!(sent["redirectedFrom"], "far/cuts", "{sent}");
    let posts = stub.posts.lock().unwrap();
    assert_eq!(posts[0].to.host.as_deref(), Some("near"));
    assert_eq!(posts[0].to.name.as_deref(), Some("cuts-2"));
}

#[tokio::test]
async fn a_chat_that_moved_on_past_its_last_hop_here_is_found_by_its_id_on_the_book() {
    // This machine's closed copy says the chat went to `old`; it has moved on to `far` since,
    // under the same id. Before: the send followed the old hop and failed `no_session`.
    let book = live(&["far"], vec![with_ids("far", "coord/cuts", MUX_ID, AGENT_ID)]);
    let (hub, stub) = setup(book, &[]);
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": MUX_ID, "name": "coord/cuts",
        "harness": "claude", "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 1,
        "movedTo": {"host": "old", "sessionId": MUX_ID, "cwd": "/tmp"},
    }))
    .unwrap();
    hub.insert_test_session(meta);
    let sent = call(&hub, send("coord/cuts")).await.unwrap();
    // The daemon reads the closed chat's name as its id before the outbox sees it: the answer
    // names that id as where the send was asked to go, and the live address it went to.
    assert_eq!(sent["redirectedFrom"], MUX_ID, "{sent}");
    assert_eq!(sent["target"], format!("far/{MUX_ID}"), "{sent}");
    let posts = stub.posts.lock().unwrap();
    assert_eq!(posts.len(), 1, "posted through the hub");
    assert_eq!(posts[0].to.host.as_deref(), Some("far"), "{:?}", posts[0].to);
    assert_eq!(posts[0].to.session_id.as_deref(), Some(MUX_ID), "{:?}", posts[0].to);
}
