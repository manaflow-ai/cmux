//! The router alone (`interest.rs`): who an event reaches, in what order, and how an inbox lags.

use super::*;
use crate::store::EventRecord;
use serde_json::json;
use std::sync::Arc;

fn event(session: &str, dir: &str, kind: &str) -> HubEvent {
    HubEvent {
        session_id: session.into(),
        record: Arc::new(EventRecord {
            seq: 0,
            at: 0,
            dir: dir.into(),
            kind: kind.into(),
            msg: json!({}),
            host_seq: None,
        }),
        remote: None,
        update_line: Default::default(),
        event_params: Default::default(),
        row: Default::default(),
        list_seq: 0,
        peer_batch: false,
    }
}

fn send(router: &Router, ev: HubEvent) {
    router.send(ev, |_| ());
}

fn drain(inbox: &Inbox) -> Vec<String> {
    let mut seen = Vec::new();
    loop {
        match inbox.try_recv() {
            Ok(ev) => seen.push(format!("{}:{}", ev.session_id, ev.record.kind)),
            Err(TryRecvError::Lagged(n)) => seen.push(format!("lagged:{n}")),
            Err(_) => return seen,
        }
    }
}

#[test]
fn an_event_reaches_only_the_inboxes_that_want_it() {
    let router = Router::new(64);
    let (idle, pane, watcher, chats) =
        (router.inbox(), router.inbox(), router.inbox(), router.inbox());
    router.attach(&pane, "a");
    router.set_watching(&watcher, true);
    router.hear_activity(&chats);
    send(&router, event("a", "in", "agent_message_chunk"));
    send(&router, event("b", "in", "agent_message_chunk"));
    send(&router, event("b", "mux", "titled"));
    send(&router, event("b", "mux", "status"));
    assert!(drain(&idle).is_empty(), "a connection that asked for nothing is never woken");
    assert_eq!(drain(&pane), ["a:agent_message_chunk"]);
    assert_eq!(drain(&watcher), ["b:titled", "b:status"]);
    assert_eq!(drain(&chats), ["b:status"]);
    assert_eq!(idle.routed(), 0);
}

#[test]
fn a_connection_named_twice_gets_an_event_once_in_order() {
    let router = Router::new(64);
    let both = router.inbox();
    router.attach(&both, "a");
    router.set_watching(&both, true);
    router.hear_activity(&both);
    for kind in ["status", "agent_message_chunk", "titled", "turn_end"] {
        send(&router, event("a", if kind == "agent_message_chunk" { "in" } else { "mux" }, kind));
    }
    assert_eq!(drain(&both), ["a:status", "a:agent_message_chunk", "a:titled", "a:turn_end"]);
}

#[test]
fn a_full_inbox_drops_its_oldest_and_says_how_many_once() {
    let router = Router::new(3);
    let pane = router.inbox();
    router.attach(&pane, "a");
    for n in 0..5 {
        send(&router, event("a", "mux", &format!("k{n}")));
    }
    assert_eq!(drain(&pane), ["lagged:2", "a:k2", "a:k3", "a:k4"]);
    // Events it does not want never fill it.
    for _ in 0..10 {
        send(&router, event("b", "mux", "titled"));
    }
    assert!(drain(&pane).is_empty());
}

#[test]
fn detach_pause_and_close_stop_the_routing() {
    let router = Router::new(64);
    let pane = router.inbox();
    router.attach(&pane, "a");
    router.set_watching(&pane, true);
    router.detach(&pane, "a");
    router.set_watching(&pane, false);
    send(&router, event("a", "mux", "titled"));
    assert!(drain(&pane).is_empty());
    router.attach(&pane, "a");
    router.forget(&pane);
    send(&router, event("a", "mux", "titled"));
    assert_eq!(pane.try_recv().err(), Some(TryRecvError::Closed));
    assert_eq!(router.inboxes(), 0);
}

#[tokio::test]
async fn recv_waits_for_the_next_routed_event() {
    let router = Arc::new(Router::new(64));
    let pane = router.inbox();
    router.attach(&pane, "a");
    let reader = {
        let pane = pane.clone();
        tokio::spawn(async move { pane.recv().await.map(|ev| ev.record.kind.clone()) })
    };
    tokio::task::yield_now().await;
    send(&router, event("b", "mux", "titled"));
    send(&router, event("a", "mux", "renamed"));
    assert_eq!(reader.await.unwrap().ok().as_deref(), Some("renamed"));
}

#[test]
fn router_send_drops_routes_lock_before_push_and_broadcast_and_handles_concurrent_senders() {
    let router = Arc::new(Router::new(10_000));

    // 1. Broadcast callback can mutate routes (attach/detach) without deadlocking, proving
    // `routes` lock is dropped before `broadcast(ev)` runs.
    let pane = router.inbox();
    let extra = router.inbox();
    router.attach(&pane, "s0");
    router.send(event("s0", "in", "agent_message_chunk"), |_ev| {
        router.attach(&extra, "s0");
        assert!(router.hears("s0"));
        router.detach(&extra, "s0");
    });
    assert_eq!(drain(&pane), ["s0:agent_message_chunk"]);

    // 2. A stalled inbox queue mutex (slow subscriber) does NOT block `routes` mutations
    // (`attach` / `detach` / `hears`), proving `routes` lock is dropped before `inbox.push()`.
    let stalled = router.inbox();
    router.attach(&stalled, "stalled-session");
    let guard = lock(&stalled.queue);
    let router_for_send = Arc::clone(&router);
    let entered_send = Arc::new(std::sync::Barrier::new(2));
    let entered_clone = Arc::clone(&entered_send);
    let sender = std::thread::spawn(move || {
        entered_clone.wait();
        router_for_send.send(event("stalled-session", "in", "agent_message_chunk"), |_| ());
    });
    entered_send.wait();
    // Give the sender thread a moment to enter `stalled.push()` and block on `stalled.queue`.
    std::thread::sleep(std::time::Duration::from_millis(10));
    let other = router.inbox();
    router.attach(&other, "other-session");
    assert!(router.hears("other-session"));
    router.detach(&other, "other-session");
    drop(guard);
    sender.join().unwrap();
    assert_eq!(drain(&stalled), ["stalled-session:agent_message_chunk"]);
    router.forget(&stalled);
    router.forget(&other);
    router.forget(&pane);
    router.forget(&extra);

    // 3. Exercises both inline (<= INLINE_TARGETS) and heap (> INLINE_TARGETS) target paths with
    // deduplication across attached + watching + activity, plus 16 concurrent sender threads.
    let mut many = Vec::new();
    for _ in 0..12 {
        let ib = router.inbox();
        router.attach(&ib, "hot");
        router.set_watching(&ib, true);
        router.hear_activity(&ib);
        many.push(ib);
    }
    send(&router, event("hot", "mux", "status"));
    for ib in &many {
        assert_eq!(drain(ib), ["hot:status"], "each of 12 overlapping inboxes gets event once");
    }

    let mut handles = Vec::new();
    for t in 0..16usize {
        let router = Arc::clone(&router);
        handles.push(std::thread::spawn(move || {
            for n in 0..250usize {
                let kind = if n % 50 == 0 { "status" } else { "agent_message_chunk" };
                let dir = if kind == "status" { "mux" } else { "in" };
                send(&router, event("hot", dir, kind));
                if t == 0 && n % 25 == 0 {
                    let transient = router.inbox();
                    router.attach(&transient, "transient");
                    router.detach(&transient, "transient");
                    router.forget(&transient);
                }
            }
        }));
    }
    for h in handles {
        h.join().unwrap();
    }
    for ib in &many {
        let got = drain(ib);
        assert_eq!(got.len(), 16 * 250, "all concurrent events delivered cleanly");
    }
}
