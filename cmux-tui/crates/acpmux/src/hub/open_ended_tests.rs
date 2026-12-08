use super::*;
use crate::hub::outbox::{Delivery, State};
use serde_json::json;
use std::sync::atomic::Ordering::SeqCst;

/// A message to `peer`'s session `session`, taken there and open on its peer.
fn open_to(id: &str, peer: &str, session: &str) -> Delivery {
    let now = crate::store::now_ms();
    serde_json::from_value(json!({
        "id": id, "target": format!("{peer}/lane-{session}"),
        "request": {"sessionId": format!("{peer}/{session}"), "prompt": [{"type": "text", "text": "red"}],
                    "_meta": {"acpmux": {"promptId": format!("p-{id}")}}},
        "state": "delivered", "openOnPeer": true, "createdAt": now, "updatedAt": now,
        "pin": {"peer": peer, "session": session, "generation": 7, "link": [1, 1]},
    }))
    .unwrap()
}

fn row(id: &str, status: &str) -> serde_json::Value {
    json!({"sessionId": id, "name": format!("lane-{id}"), "status": status, "createdAt": 7})
}

fn bounced(hub: &Hub, id: &str) -> bool {
    let d = hub.outbox.get(id).unwrap();
    let status = d.status();
    d.state == State::Failed && !d.open_on_peer && status["reason"] == "no_session"
}

fn still_open(hub: &Hub, id: &str) -> bool {
    let d = hub.outbox.get(id).unwrap();
    d.state == State::Delivered && d.open_on_peer
}

/// 2026-12-07: NOW escalations to `cmux21/chief` and `cmux34/ci-scheduler-v3-2` were taken by
/// those sessions, which then ended; they bounced only at a resend 19 to 25 hours later. Now a
/// message to a session that left its peer's list bounces when the list says so, with
/// `reason: no_session`; one to a hibernating or closed session, and one to a peer that is down
/// or has not listed yet, keeps waiting.
#[test]
fn a_message_to_a_session_that_ended_bounces_when_its_peer_lists_it_gone() {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let (tx, _rx) = tokio::sync::mpsc::channel(8);
    let b = crate::peer::Peer::new("b", "ws://127.0.0.1:9", None, None, tx.clone());
    let c = crate::peer::Peer::new("c", "ws://127.0.0.1:10", None, None, tx);
    hub.peers.lock().unwrap().insert("b".into(), b.clone());
    hub.peers.lock().unwrap().insert("c".into(), c.clone());
    for (id, peer, session) in [
        ("d-live", "b", "s-live"),
        ("d-ends", "b", "s-ends"),
        ("d-asleep", "b", "s-asleep"),
        ("d-closed", "b", "s-closed"),
        ("d-purged", "b", "s-purged"),
        ("d-down", "c", "s-far"),
    ] {
        hub.outbox.add(open_to(id, peer, session)).unwrap();
    }

    // Peer b's whole list, its link up: every pinned session there is listed.
    b.connected.store(true, SeqCst);
    let all = vec![
        row("s-live", "ready"),
        row("s-ends", "running"),
        row("s-asleep", "idle"),
        row("s-closed", "closed"),
        row("s-purged", "ready"),
    ];
    hub.seed_peer_listed(&b, all);
    assert!(b.rows_ready.load(SeqCst), "b's list is applied");
    for id in ["d-live", "d-ends", "d-asleep", "d-closed", "d-purged", "d-down"] {
        assert!(still_open(&hub, id), "{id}: its session is listed or its peer is not");
    }

    // s-ends leaves b's list: its message bounces now; the others stay open.
    let without = vec![
        row("s-live", "ready"),
        row("s-asleep", "idle"),
        row("s-closed", "closed"),
        row("s-purged", "ready"),
    ];
    hub.apply_peer_notice(
        "b",
        b.generation,
        crate::peer::PeerNotice::sessions_from_values(without),
    );
    assert!(bounced(&hub, "d-ends"), "{:?}", hub.outbox.get("d-ends"));
    let error = hub.outbox.get("d-ends").unwrap().error.unwrap();
    assert!(error.starts_with("no_session: no session s-ends on b any more"), "{error}");
    for id in ["d-live", "d-asleep", "d-closed", "d-purged", "d-down"] {
        assert!(still_open(&hub, id), "{id}");
    }

    // b purges s-purged: its message bounces at the purge.
    hub.apply_peer_notice(
        "b",
        b.generation,
        crate::peer::PeerNotice::SessionChanged {
            session: json!({"sessionId": "s-purged", "createdAt": 7}),
            kind: "purged".into(),
            seq: 1,
        },
    );
    assert!(bounced(&hub, "d-purged"));
    for id in ["d-live", "d-asleep", "d-closed", "d-down"] {
        assert!(still_open(&hub, id), "{id}");
    }

    // Peer c is down and never listed: its message waits (its 30-day bound, as before), and a
    // sweep finds nothing to bounce there.
    assert!(hub.bounce_open_to_ended("c").is_empty());
    assert!(still_open(&hub, "d-down"));

    // b's link drops: a list that comes before the new link is ready proves nothing.
    b.rows_ready.store(false, SeqCst);
    assert!(hub.bounce_open_to_ended("b").is_empty());
    // A bounced one bounces once: a later sweep leaves it as it is.
    b.rows_ready.store(true, SeqCst);
    assert!(hub.bounce_open_to_ended("b").is_empty(), "nothing else ended");
    assert!(bounced(&hub, "d-ends") && bounced(&hub, "d-purged"));
}
