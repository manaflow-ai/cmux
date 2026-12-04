//! A delivery whose chat moved on: the machine it was sent to answers that it has no such
//! session, and the mesh hub's book lists the chat, under the same id, on another machine. The
//! delivery follows it there (`moved_on`, `follow_move`) instead of failing `no_session`.

use super::*;
use crate::config::{Config, StoreMode};
use crate::mesh::{
    Ack, AddressBook, BookDaemon, BookSession, Heartbeat, HeartbeatReply, HubError, InMessage,
    MeshHub, OutMessage, Receipt,
};
use futures::future::BoxFuture;
use std::sync::Mutex;

/// The chat's id, the same on every machine it moved through.
const CHAT: &str = "00000000-0000-7000-8000-00000000c0de";

struct BookHub {
    book: AddressBook,
    posts: Mutex<Vec<OutMessage>>,
    /// Machines whose copy of the chat is closed: the hub refuses a post to them as it does a
    /// session it lists no more (`404 mesh.unknown_recipient`).
    unlisted: Vec<&'static str>,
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
        if message.to.host.as_deref().is_some_and(|h| self.unlisted.contains(&h)) {
            let e = HubError {
                status: Some(404),
                code: Some("mesh.unknown_recipient".into()),
                source: crate::mesh::HubErrorSource::Hub,
                ..HubError::refused("no such recipient")
            };
            return Box::pin(async move { Err(e) });
        }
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

#[tokio::test]
async fn a_chat_the_old_machine_no_longer_has_is_followed_to_where_the_book_lists_it() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    // The hub lists the chat live on `far`, a machine only the hub reaches from here.
    let book = AddressBook {
        daemons: vec![BookDaemon { host: "far".into(), ..BookDaemon::default() }],
        sessions: vec![BookSession {
            name: "cuts".into(),
            session_id: CHAT.into(),
            host: "far".into(),
            ..BookSession::default()
        }],
    };
    let stub = Arc::new(BookHub { book, posts: Mutex::default(), unlisted: Vec::new() });
    hub.mesh.set(stub.clone());
    // `old`, the machine the chat first moved to, is up and lists its sessions: not this one.
    let (tx, _rx) = tokio::sync::mpsc::channel(8);
    let old = crate::peer::Peer::new("old", "ws://127.0.0.1:9", None, None, tx);
    hub.peers.lock().unwrap().insert("old".to_owned(), old.clone());
    let other = json!({"sessionId": "00000000-0000-7000-8000-0000000000aa", "name": "other",
                       "status": "idle", "turnCount": 1, "updatedAt": 5});
    hub.seed_peer_back(&old, vec![other]);
    // What following the first hop of the chat's move left: a delivery to `old/CHAT`.
    let target = format!("old/{CHAT}");
    let now = crate::store::now_ms();
    let mut d = super::retry_delay_tests::delivery(now, false);
    d.id = "moved-on".into();
    d.target.clone_from(&target);
    d.request = json!({
        "sessionId": target,
        "prompt": [{"type": "text", "text": "the CI pool is yours"}],
        "_meta": {"acpmux": {"promptId": "00000000-0000-7000-8000-0000000000bb"}},
    });
    hub.outbox.add(d).unwrap();
    spawn(hub.clone(), "moved-on".into());
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let d = loop {
        let changed = hub.outbox.changed.notified();
        let d = hub.outbox.get("moved-on").unwrap();
        if matches!(d.state, State::Delivered | State::Failed | State::Held)
            || !stub.posts.lock().unwrap().is_empty()
        {
            break d;
        }
        assert!(tokio::time::timeout_at(deadline, changed).await.is_ok(), "no outcome: {d:?}");
    };
    assert_ne!(d.state, State::Failed, "followed, not failed no_session: {d:?}");
    assert_eq!(d.target, format!("far/{CHAT}"), "{d:?}");
    let posts = stub.posts.lock().unwrap();
    assert_eq!(posts.len(), 1, "carried by the hub to where the chat is now: {d:?}");
    assert_eq!(posts[0].to.host.as_deref(), Some("far"), "{:?}", posts[0].to);
}

/// A chain of moves, by the hub alone: the send names `old/CHAT`, whose copy closed when the
/// chat moved on, so the hub answers `404 mesh.unknown_recipient`. The book lists the chat on
/// `far`: the delivery follows it there instead of bouncing "the mesh hub refused it" (the ring
/// probe's lost sends, 2026-11-30 23:41Z).
#[tokio::test]
async fn a_send_the_hub_no_longer_lists_follows_the_chat_by_the_book() {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let book = AddressBook {
        daemons: vec![BookDaemon { host: "far".into(), ..BookDaemon::default() }],
        sessions: vec![BookSession {
            name: "cuts".into(),
            session_id: CHAT.into(),
            host: "far".into(),
            ..BookSession::default()
        }],
    };
    let stub = Arc::new(BookHub { book, posts: Mutex::default(), unlisted: vec!["old"] });
    hub.mesh.set(stub.clone());
    let target = format!("old/{CHAT}");
    let now = crate::store::now_ms();
    let mut d = super::retry_delay_tests::delivery(now, false);
    d.id = "unlisted".into();
    d.target.clone_from(&target);
    d.request = json!({
        "sessionId": target,
        "prompt": [{"type": "text", "text": "the CI pool is yours"}],
        "_meta": {"acpmux": {"promptId": "00000000-0000-7000-8000-0000000000cc"}},
    });
    hub.outbox.add(d).unwrap();
    spawn(hub.clone(), "unlisted".into());
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let d = loop {
        let changed = hub.outbox.changed.notified();
        let d = hub.outbox.get("unlisted").unwrap();
        let reached_far =
            stub.posts.lock().unwrap().iter().any(|p| p.to.host.as_deref() == Some("far"));
        if matches!(d.state, State::Failed | State::Held) || reached_far {
            break d;
        }
        assert!(tokio::time::timeout_at(deadline, changed).await.is_ok(), "no outcome: {d:?}");
    };
    assert_ne!(d.state, State::Failed, "followed, not bounced: {d:?}");
    let posts = stub.posts.lock().unwrap();
    let hosts: Vec<_> = posts.iter().map(|p| p.to.host.clone()).collect();
    assert_eq!(hosts.first().cloned().flatten().as_deref(), Some("old"), "{hosts:?}");
    assert_eq!(hosts.last().cloned().flatten().as_deref(), Some("far"), "{hosts:?}");
}
