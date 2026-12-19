//! RFD 0049 R1: a send to a session only the team hub routes (`HOST/NAME` on a machine with no
//! peer link here) is kept in the outbox when the hub does not take it in a way that passes (a
//! 5xx, a 429, no answer, no connection). It answers `queued` with its prompt id and delivery id
//! within `INLINE_WAIT`, and the outbox posts it again under the same key until the hub takes it,
//! once. A refusal of the hub's own still fails. While the hub fails, one post probes it per
//! window (`mesh_gate.rs`), so an overloaded hub is not hammered by every queued send.
//!
//! Before (2026-11-22 21:13Z): "Not sent to HOST/NAME:
//! the mesh hub did not take it: the hub answered 503 mesh.unavailable ... 0 of 2 sent."

use super::*;
use crate::config::{Config, StoreMode};
use crate::mesh::{
    Ack, Heartbeat, HeartbeatReply, HubError, InMessage, MeshHub, OutMessage, Receipt, Target,
};
use futures::future::BoxFuture;
use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

/// What the stub hub does with one post.
#[derive(Clone)]
enum Answer {
    Take,
    Fail(u16, &'static str),
    /// Accepts the request and never answers.
    Stall,
}

#[derive(Default)]
struct StubHub {
    /// Answers for the next posts, in order; past them every post is taken.
    script: Mutex<VecDeque<Answer>>,
    /// Names the hub does not know: refused, whatever the script says.
    unknown: Vec<&'static str>,
    /// When any: the hub's live sessions `(id, name, host)`, matched as the hub matches a
    /// prompt's `to` (cmux-platform `Core.ts` `resolveTarget`: every field given equals the
    /// row's, `name` against names only); a post that matches none is refused unknown.
    live: Vec<(&'static str, &'static str, &'static str)>,
    /// Every post that reached it.
    posts: Mutex<Vec<OutMessage>>,
    /// The message it holds under each idempotency key: one per key, however often it is posted.
    held: Mutex<HashMap<String, String>>,
    /// Until when (the runtime's clock) every post is answered 503, whatever the script says.
    down_until: Mutex<Option<tokio::time::Instant>>,
}

fn hub_status(status: u16, code: &str) -> HubError {
    let mut e = HubError::refused(format!("the hub answered {status} {code}"));
    e.refused = !(status == 408 || status == 429 || status >= 500);
    e.status = Some(status);
    e.code = Some(code.into());
    e
}

impl MeshHub for StubHub {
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

    fn send<'a>(&'a self, message: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        self.posts.lock().unwrap().push(message.clone());
        let name = message.to.name.clone().unwrap_or_default();
        let down = self.down_until.lock().unwrap().is_some_and(|u| tokio::time::Instant::now() < u);
        let to = &message.to;
        let unmatched = !self.live.is_empty()
            && !self.live.iter().any(|(id, name, host)| {
                (to.session_id.is_some() || to.name.is_some())
                    && to.session_id.as_deref().is_none_or(|v| v == *id)
                    && to.name.as_deref().is_none_or(|v| v == *name)
                    && to.host.as_deref().is_none_or(|v| v == *host)
            });
        let answer = if self.unknown.contains(&name.as_str()) || unmatched {
            Answer::Fail(404, "mesh.unknown_recipient")
        } else if down {
            Answer::Fail(503, "mesh.unavailable")
        } else {
            self.script.lock().unwrap().pop_front().unwrap_or(Answer::Take)
        };
        Box::pin(async move {
            match answer {
                Answer::Take => {
                    let n = self.held.lock().unwrap().len() + 1;
                    let id = self
                        .held
                        .lock()
                        .unwrap()
                        .entry(message.idempotency_key.clone())
                        .or_insert_with(|| format!("msg_{n:032}"))
                        .clone();
                    Ok(receipt(&id, "queued", message.to.clone()))
                }
                Answer::Fail(status, code) => {
                    let mut e = hub_status(status, code);
                    if code == "mesh.unknown_recipient" {
                        e.refused = true;
                    }
                    Err(e)
                }
                Answer::Stall => std::future::pending().await,
            }
        })
    }

    fn receipt<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move { Ok(receipt(id, "delivered", Target::default())) })
    }
}

fn receipt(id: &str, state: &str, to: Target) -> Receipt {
    let mut receipt: Receipt = serde_json::from_value(json!({
        "messageId": id, "state": state, "createdAt": 1000
    }))
    .unwrap();
    receipt.to = to;
    receipt
}

fn setup(stub: StubHub) -> (Arc<Hub>, Arc<StubHub>) {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let stub = Arc::new(stub);
    hub.mesh.set(stub.clone());
    (hub, stub)
}

async fn call(hub: &Arc<Hub>, m: &str, params: Value) -> Result<Value, Value> {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    for line in [Message::request(1, method::INITIALIZE, hello), Message::request(2, m, params)] {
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

fn request(target: &str, prompt_id: &str) -> Value {
    json!({"request": {
        "sessionId": target,
        "prompt": [{"type": "text", "text": "from a lane VM"}],
        // One text to many far sessions is what these tests send; the script fan-out guard
        // (`script_fanout.rs`, tested in `script_fanout_tests.rs`) would refuse the ninth.
        "_meta": {"acpmux": {"promptId": prompt_id, "fanoutOk": true}},
    }})
}

/// `send_queue` of `params`, and how long it took on the runtime's clock and on the wall's.
async fn timed_send(hub: &Arc<Hub>, params: Value) -> (Result<Value, Value>, Duration, Duration) {
    let (runtime, wall) = (tokio::time::Instant::now(), std::time::Instant::now());
    let answer = call(hub, method::MUX_SEND_QUEUE, params).await;
    (answer, runtime.elapsed(), wall.elapsed())
}

/// The delivery once it settles, within `within` of the runtime's clock.
async fn settled(hub: &Arc<Hub>, id: &str, within: Duration) -> Delivery {
    let deadline = tokio::time::Instant::now() + within;
    loop {
        let changed = hub.outbox.changed.notified();
        let d = hub.outbox.get(id).unwrap();
        if d.settled() {
            return d;
        }
        assert!(tokio::time::timeout_at(deadline, changed).await.is_ok(), "not settled: {d:?}");
    }
}

const BOUND: Duration = Duration::from_millis(500);

fn relay_backlog(hub: &Hub, count: usize) -> Vec<Delivery> {
    let now = crate::store::now_ms();
    (0..count)
        .map(|n| {
            let mut d = super::retry_delay_tests::delivery(now, false);
            d.id = format!("delivery-{n}");
            let key = format!("prompt-{n}");
            d.request = request(&d.target, &key)["request"].clone();
            d.attempts = 1;
            d.relay_post = Some(OutMessage {
                to: Target { name: Some("lane".into()), ..Default::default() },
                from: Default::default(),
                kind: crate::mesh::Kind::Prompt,
                op: None,
                body: "from a lane VM".into(),
                mode: Default::default(),
                idempotency_key: key,
            });
            hub.outbox.add(d).unwrap()
        })
        .collect()
}

/// Replay the backlog while the first eight relay posts hang. Once their deadlines pass,
/// the same queue must drain, including the timed-out posts on their retry schedule.
#[tokio::test(start_paused = true)]
async fn outbox_replay_bounds_stalled_attempts_and_drains() {
    const COUNT: usize = 547;
    let (hub, stub) =
        setup(StubHub { script: Mutex::new(vec![Answer::Stall; 8].into()), ..StubHub::default() });
    let pending = relay_backlog(&hub, COUNT);
    resume(&hub, pending);
    // The paused clock advances when runnable tasks have parked. The relay deadline is 30 s.
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(stub.posts.lock().unwrap().len(), 8);
    assert_eq!(hub.outbox.unsettled(), COUNT);
    let attempted = (0..COUNT)
        .filter(|n| hub.outbox.get(&format!("delivery-{n}")).unwrap().attempts > 1)
        .count();
    assert_eq!(attempted, 8, "admission must precede the journal write");

    // All eight posts have now timed out. Even while the relay's gate holds the backlog,
    // each delivery leaves its slot free until its next attempt.
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert!(hub.mesh.gate().shut());
    assert_eq!(hub.outbox_attempts.available_permits(), 8);

    for n in 0..COUNT {
        let d = settled(&hub, &format!("delivery-{n}"), Duration::from_secs(120)).await;
        assert_eq!(d.state, State::Delivered);
    }
    assert_eq!(stub.held.lock().unwrap().len(), COUNT);
}

/// The hubslow duress leg: eight posts the hub holds take every attempt slot, so a new send's
/// first attempt cannot start. `acpmux send --no-wait`'s quick wait answers `queued` at once
/// rather than waiting out its 500 ms (send p99 520 ms before, 2026-11-29).
#[tokio::test(start_paused = true)]
async fn quick_wait_ends_when_no_attempt_slot_is_free() {
    let (hub, stub) =
        setup(StubHub { script: Mutex::new(vec![Answer::Stall; 8].into()), ..StubHub::default() });
    let held = relay_backlog(&hub, 8);
    resume(&hub, held);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(stub.posts.lock().unwrap().len(), 8);
    assert_eq!(hub.outbox_attempts.available_permits(), 0);

    let now = crate::store::now_ms();
    let mut fresh = super::retry_delay_tests::delivery(now, false);
    fresh.id = "fresh".into();
    fresh.request = request(&fresh.target, "prompt-fresh")["request"].clone();
    let fresh = hub.outbox.add(fresh).unwrap();
    resume(&hub, vec![fresh]);
    let asked = tokio::time::Instant::now();
    let (status, settled) =
        outbox_status(&hub, "fresh", &json!({"waitMs": 500, "firstAttempt": true})).await.unwrap();
    assert!(!settled);
    assert_eq!(asked.elapsed(), Duration::ZERO, "the quick wait ran: {status}");
    assert_eq!(status["status"], json!("queued"), "{status}");

    // Without `firstAttempt` the wait is the caller's (`send --status --wait`).
    let asked = tokio::time::Instant::now();
    let _ = outbox_status(&hub, "fresh", &json!({"waitMs": 500})).await.unwrap();
    assert_eq!(asked.elapsed(), Duration::from_millis(500));
}

/// A single status observation contains the receipt and the settled flag, while internal
/// mesh receipts continue to require the mesh-authorized lookup.
#[tokio::test]
async fn outbox_status_observes_one_compact_receipt_and_hides_mesh_bookkeeping() {
    let (hub, _) = setup(StubHub::default());
    let mut d = super::retry_delay_tests::delivery(crate::store::now_ms(), false);
    d.id = "status-snapshot".into();
    d.state = State::Delivered;
    d.accepted = Some(json!({"sessionId": "receiver", "relayDeliveryId": "mesh:receipt"}));
    let expected = d.status();
    hub.outbox.add(d).unwrap();

    let (reply, settled) = outbox_status(&hub, "status-snapshot", &json!({})).await.unwrap();
    assert!(settled);
    assert_eq!(reply, expected);
    assert!(reply.get("request").is_none());
    assert!(reply.get("proof").is_none());

    assert!(hub.outbox.record_team_receipt("receipt", "team", Some("sender")));
    assert!(outbox_status(&hub, "mesh:receipt", &json!({})).await.is_err());
}

/// A stalled book makes every active attempt call block_in_place. With a small blocking
/// pool, unbounded replay exhausts even the replacement worker that should drive timers.
#[test]
fn outbox_replay_leaves_a_worker_for_timers_while_the_book_is_held() {
    use std::sync::mpsc as sync_channel;
    let (started, starts) = sync_channel::channel();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .max_blocking_threads(12)
        .on_thread_start(move || {
            let _ = started.send(());
        })
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (hub, _) = setup(StubHub::default());
        let pending = relay_backlog(&hub, 547);
        let (locked, lock) = sync_channel::channel();
        let (release, released) = sync_channel::channel();
        let holder = std::thread::spawn({
            let hub = hub.clone();
            move || {
                hub.outbox.hold_book_for_then(Duration::ZERO, || {
                    locked.send(()).unwrap();
                    let _ = released.recv_timeout(Duration::from_secs(15));
                })
            }
        });
        lock.recv_timeout(Duration::from_secs(5)).unwrap();
        resume(&hub, pending);
        // One runtime worker and a replacement for each of the eight blocked attempts.
        for _ in 0..9 {
            starts.recv_timeout(Duration::from_secs(5)).expect("replay reached the held book");
        }
        let (tick, observed) = sync_channel::channel();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(20)).await;
            let _ = tick.send(());
        });
        let timely = observed.recv_timeout(Duration::from_secs(2));
        release.send(()).unwrap();
        holder.join().unwrap();
        timely.expect("a timer must run while retry attempts are blocked");
    });
}

#[tokio::test(start_paused = true)]
async fn a_hub_503_queues_the_send_and_the_outbox_delivers_it_once() {
    let script = [Answer::Fail(503, "mesh.unavailable"), Answer::Fail(503, "mesh.unavailable")];
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let params = request("far-host/lane", "prompt-hub-503");
    let (answer, runtime, wall) = timed_send(&hub, params).await;
    let queued = answer.expect("a 503 never fails the send");
    assert!(runtime < BOUND && wall < BOUND, "took {runtime:?} / {wall:?}");
    assert_eq!(queued["status"], "queued", "{queued}");
    assert_eq!(queued["promptId"], "prompt-hub-503", "{queued}");
    let id = queued["deliveryId"].as_str().unwrap().to_owned();
    assert!(!id.starts_with(super::super::mesh_send::PREFIX), "kept in the outbox: {queued}");
    assert!(queued["error"].as_str().unwrap().contains("hub 503"), "{queued}");

    // `send --status` reads it as queued, with why.
    let status = call(&hub, method::MUX_SEND_STATUS, json!({"deliveryId": id})).await.unwrap();
    assert!(matches!(status["status"].as_str(), Some("queued" | "delivering")), "{status}");
    assert!(status["error"].as_str().unwrap().contains("hub 503"), "{status}");

    let d = settled(&hub, &id, Duration::from_secs(600)).await;
    assert_eq!(d.state, State::Delivered, "{d:?}");
    assert_eq!(d.accepted.as_ref().unwrap()["via"], "mesh", "{d:?}");
    let posts = stub.posts.lock().unwrap();
    assert!(posts.iter().all(|m| m.idempotency_key == "prompt-hub-503"), "one key: {posts:?}");
    assert_eq!(stub.held.lock().unwrap().len(), 1, "the hub holds it once");
    // The two 503s and the post it took: the gate kept the delivery's first attempt (right after
    // the send's own post failed) from asking.
    assert_eq!(posts.len(), 3, "{posts:?}");
    assert!(!hub.mesh.gate().shut(), "the hub's answer opened the gate");
}

#[tokio::test(start_paused = true)]
async fn a_stalled_hub_queues_the_send_within_the_bound_and_the_retry_delivers_it_once() {
    let (hub, stub) =
        setup(StubHub { script: Mutex::new([Answer::Stall].into()), ..StubHub::default() });
    let params = request("far-host/lane", "prompt-stalled");
    let (answer, runtime, wall) = timed_send(&hub, params).await;
    let queued = answer.expect("a hub that does not answer never fails the send");
    assert!(runtime < BOUND && wall < BOUND, "took {runtime:?} / {wall:?}");
    assert_eq!(queued["status"], "queued", "{queued}");
    assert!(queued["error"].as_str().unwrap().contains("did not answer"), "{queued}");
    let id = queued["deliveryId"].as_str().unwrap().to_owned();
    let d = settled(&hub, &id, Duration::from_secs(600)).await;
    assert_eq!(d.state, State::Delivered, "{d:?}");
    // The stalled post may have reached the hub; the retry is the same message under its key.
    assert_eq!(stub.held.lock().unwrap().len(), 1);
    assert!(stub.posts.lock().unwrap().iter().all(|m| m.idempotency_key == "prompt-stalled"));
}

/// A hub that holds every request (`hubslow`): the first send waits [`INLINE_WAIT`] for it and is
/// queued; a send the instant the gate's window ends is queued at once, with no inline probe, since
/// the queued delivery's retry is the probe (`mesh_send::post_or_queue`). Before, the first send
/// after each window drew the probe and paid the whole wait (duress bench, 2026-11-28: hubslow
/// send p99 513 ms with p50 13 ms).
#[tokio::test(start_paused = true)]
async fn a_send_after_a_stalled_hubs_window_is_not_the_probe() {
    let script = vec![Answer::Stall; 100_000];
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let (first, runtime, _) = timed_send(&hub, request("far-host/lane-a", "prompt-slow-a")).await;
    assert_eq!(first.unwrap()["status"], "queued");
    assert!(runtime >= crate::server::mesh_send::INLINE_WAIT, "the first send asked: {runtime:?}");
    assert!(hub.mesh.gate().shut());
    // Each send lands the instant a window ends while the retry's own probe still waits on the
    // hub (the queue's wakes come up to `GATE_JITTER` later). That instant is when a send used to
    // claim the probe itself and wait the whole `INLINE_WAIT`; at a fixed pace a send hits it
    // only now and then (the bench: 1 run in 3).
    let (mut slow, mut at_window_end) = (Vec::new(), 0);
    for n in 0..300 {
        let reopens = hub.mesh.gate().reopens_at().filter(|at| *at > tokio::time::Instant::now());
        match reopens {
            Some(at) => {
                tokio::time::sleep_until(at).await;
                at_window_end += 1;
            }
            None => tokio::time::sleep(Duration::from_millis(400)).await,
        }
        let params = request(&format!("far-host/lane-{n}"), &format!("prompt-slow-b{n}"));
        let (answer, runtime, _) = timed_send(&hub, params).await;
        assert_eq!(answer.unwrap()["status"], "queued");
        if runtime >= Duration::from_millis(50) {
            slow.push((n, runtime));
        }
    }
    assert!(at_window_end >= 10, "only {at_window_end} sends landed as a window ended");
    assert!(slow.is_empty(), "sends that waited on the hub: {slow:?}");
    // The outbox still probes: the retries asked the hub again, not only the first send.
    assert!(stub.posts.lock().unwrap().len() > 1, "the queued deliveries' retries probe");
}

/// `acpmux send --no-wait` asks `send_status` for up to 500 ms of the first attempt
/// (`firstAttempt`); a delivery the hub did not take is mid-probe on a hub that holds requests, so
/// the answer must not wait for it (duress bench `hubslow`: the CLI's send p99 521 ms, 24 of 100
/// sends, with the daemon's own answer at 9 ms).
#[tokio::test(start_paused = true)]
async fn a_quick_status_of_a_hub_queued_send_does_not_wait_for_the_probe() {
    let script = vec![Answer::Stall; 100_000];
    let (hub, _stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let mut waited = Vec::new();
    for n in 0..40 {
        let params = request(&format!("far-host/lane-{n}"), &format!("prompt-quick-{n}"));
        let (answer, _, _) = timed_send(&hub, params).await;
        let id = answer.unwrap()["deliveryId"].as_str().unwrap().to_owned();
        let began = tokio::time::Instant::now();
        let status = call(
            &hub,
            method::MUX_SEND_STATUS,
            json!({"deliveryId": id, "waitMs": 500, "firstAttempt": true}),
        )
        .await
        .unwrap();
        assert!(matches!(status["status"].as_str(), Some("queued" | "delivering")), "{status}");
        if began.elapsed() >= Duration::from_millis(50) {
            waited.push((n, began.elapsed()));
        }
        tokio::time::sleep(Duration::from_millis(700)).await;
    }
    assert!(waited.is_empty(), "quick statuses that waited on the hub: {waited:?}");
}

/// A batch to two recipients, one the hub does not know and one while it answers 503: each keeps
/// its own row (`acpmux_mcp_send.rs` sends a batch as one `send_queue` per recipient). The
/// unknown name fails with the hub's reason, the other is queued and delivered.
#[tokio::test(start_paused = true)]
async fn a_batch_with_one_bad_recipient_keeps_its_rows() {
    let (hub, stub) = setup(StubHub {
        script: Mutex::new([Answer::Fail(503, "mesh.unavailable")].into()),
        unknown: vec!["nobody"],
        ..StubHub::default()
    });
    let (good, runtime, _) = timed_send(&hub, request("far-host/lane", "prompt-batch-good")).await;
    assert!(runtime < BOUND);
    let good = good.unwrap();
    assert_eq!(good["status"], "queued", "{good}");
    // The gate is shut by the 503, so the second recipient's send is queued without asking; its
    // refusal comes from the outbox's attempt.
    let (bad, _, _) = timed_send(&hub, request("far-host/nobody", "prompt-batch-bad")).await;
    let bad = bad.unwrap();
    assert_eq!(bad["status"], "queued", "{bad}");
    let good = settled(&hub, good["deliveryId"].as_str().unwrap(), Duration::from_secs(600)).await;
    let bad = settled(&hub, bad["deliveryId"].as_str().unwrap(), Duration::from_secs(1200)).await;
    assert_eq!(good.state, State::Delivered, "{good:?}");
    assert_eq!(bad.state, State::Failed, "{bad:?}");
    // A name the hub never lists fails after its bounded attempts, not on the first 404.
    assert_eq!(bad.attempts, super::UNKNOWN_RECIPIENT_ATTEMPTS, "{bad:?}");
    let error = bad.error.unwrap_or_default();
    assert!(
        error.contains("mesh hub refused it") && error.contains("unknown_recipient"),
        "{error}"
    );
    assert_eq!(stub.held.lock().unwrap().len(), 1);
}

/// A refusal of the hub's own (here a 403) is not retried: the send fails with its reason, and a
/// name the hub does not know is `no session`, as before.
#[tokio::test]
async fn a_refusal_of_the_hubs_own_still_fails_the_send() {
    let (hub, stub) = setup(StubHub {
        script: Mutex::new([Answer::Fail(403, "mesh.forbidden")].into()),
        unknown: vec!["nobody"],
        ..StubHub::default()
    });
    let e = call(&hub, method::MUX_SEND_QUEUE, request("far-host/lane", "prompt-403")).await;
    let e = e.unwrap_err();
    assert!(e["message"].as_str().unwrap().contains("refused it"), "{e}");
    let e = call(&hub, method::MUX_SEND_QUEUE, request("far-host/nobody", "prompt-unknown")).await;
    assert_eq!(e.unwrap_err()["data"]["reason"], "no_session");
    assert!(hub.outbox.list(None, 10).0.is_empty(), "nothing kept");
    assert_eq!(stub.posts.lock().unwrap().len(), 2);
}

/// While the hub answers 503, fifty sends are all queued at once and the hub sees one post per
/// window, not fifty: the gate (`mesh_gate.rs`) keeps an overloaded hub from being hammered.
#[tokio::test(start_paused = true)]
async fn a_failing_hub_is_probed_once_per_window_not_by_every_send() {
    let script = vec![Answer::Fail(503, "mesh.unavailable"); 1000];
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let mut ids = Vec::new();
    for n in 0..50 {
        let params = request(&format!("far-host/lane-{n}"), &format!("prompt-gate-{n}"));
        let (answer, runtime, _) = timed_send(&hub, params).await;
        assert!(runtime < BOUND);
        let queued = answer.unwrap();
        assert_eq!(queued["status"], "queued", "{queued}");
        ids.push(queued["deliveryId"].as_str().unwrap().to_owned());
    }
    assert_eq!(stub.posts.lock().unwrap().len(), 1, "only the first send asked the hub");
    // Ten minutes of retries by fifty deliveries: windows of 1, 2, 4 ... 60 s, so a dozen or so
    // probes, never one per delivery per retry.
    tokio::time::sleep(Duration::from_secs(600)).await;
    let posts = stub.posts.lock().unwrap().len();
    assert!(posts <= 25, "{posts} posts in ten minutes");
    assert!(ids.iter().all(|id| !hub.outbox.get(id).unwrap().settled()), "all still kept");
}

/// A send after the gate's window has passed still answers at once: the probe is the outbox's
/// retry, never a caller's send waiting `INLINE_WAIT` on a hub that holds every post (the duress
/// bench's hubslow leg).
#[tokio::test(start_paused = true)]
async fn a_send_never_probes_a_shut_gate_the_outbox_retry_does() {
    let script = vec![Answer::Stall; 1000];
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let (first, _, _) = timed_send(&hub, request("far-host/lane-0", "prompt-probe-0")).await;
    assert_eq!(first.unwrap()["status"], "queued");
    assert!(hub.mesh.gate().shut());
    for n in 1..20 {
        // Past every window so far: a send here once took the probe and waited.
        tokio::time::sleep(Duration::from_secs(70)).await;
        let posts_before = stub.posts.lock().unwrap().len();
        let started = tokio::time::Instant::now();
        let params = request(&format!("far-host/lane-{n}"), &format!("prompt-probe-{n}"));
        let answer = call(&hub, method::MUX_SEND_QUEUE, params).await.unwrap();
        assert_eq!(answer["status"], "queued", "{answer}");
        assert!(
            started.elapsed() < super::super::mesh_send::INLINE_WAIT,
            "send {n} waited {:?}",
            started.elapsed()
        );
        assert_eq!(stub.posts.lock().unwrap().len(), posts_before, "send {n} asked the hub");
    }
    // The outbox's retries did probe the hub in those windows.
    assert!(stub.posts.lock().unwrap().len() > 1);
}

/// The before/after numbers in the PR (one harness for both: this test needs nothing the fix
/// added, so it runs on the base as it is). `n` sends through `_acpmux/send_queue` while the hub
/// answers 503, then while it stalls (takes the request and never answers), each cut off at
/// [`BENCH_CUTOFF`]. Prints each leg's latency, p50 and p99, on the wall's clock and the
/// runtime's (paused, so a stall costs no wall time), and what the sends came back as. The hub
/// then answers again, and the leg prints how many of the sends it holds, which is `n` exactly
/// when each was delivered once.
#[tokio::test(start_paused = true)]
async fn bench_send_queue_latency_with_the_hub_failing() {
    const N: usize = 200;
    for (leg, answer) in
        [("hub503", Answer::Fail(503, "mesh.unavailable")), ("hubslow", Answer::Stall)]
    {
        let script = vec![answer; 100_000];
        let (hub, stub) =
            setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
        let (mut wall, mut clock) = (Vec::new(), Vec::new());
        let (mut queued, mut failed, mut cut) = (0, 0, 0);
        for n in 0..N {
            let params = request(&format!("far-host/lane-{n}"), &format!("prompt-{leg}-{n}"));
            let (runtime, started) = (tokio::time::Instant::now(), std::time::Instant::now());
            let send = call_within(&hub, method::MUX_SEND_QUEUE, params, BENCH_CUTOFF).await;
            wall.push(started.elapsed());
            clock.push(runtime.elapsed());
            match send {
                Some(Ok(row)) if row["status"] == "queued" => queued += 1,
                Some(Ok(_)) => {}
                Some(Err(_)) => failed += 1,
                None => cut += 1,
            }
        }
        // The hub answers again: what the outbox kept reaches it.
        stub.script.lock().unwrap().clear();
        tokio::time::sleep(Duration::from_secs(900)).await;
        let held = stub.held.lock().unwrap().len();
        let posts = stub.posts.lock().unwrap().len();
        println!(
            "BENCH leg={leg} n={N} wall_p50={:?} wall_p99={:?} clock_p50={:?} clock_p99={:?} \
             queued={queued} failed={failed} cut_at_{}s={cut} hub_holds_after_recovery={held} \
             hub_posts={posts}",
            pct(&mut wall, 50),
            pct(&mut wall, 99),
            pct(&mut clock, 50),
            pct(&mut clock, 99),
            BENCH_CUTOFF.as_secs(),
        );
    }
}

/// How long the bench lets one send take before it counts it as cut off.
const BENCH_CUTOFF: Duration = Duration::from_secs(10);

fn pct(samples: &mut [Duration], p: usize) -> Duration {
    samples.sort();
    samples[(samples.len() * p / 100).min(samples.len() - 1)]
}

/// [`call`], cut off after `within`: None when it did not answer in time.
async fn call_within(
    hub: &Arc<Hub>,
    m: &str,
    params: Value,
    within: Duration,
) -> Option<Result<Value, Value>> {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    for line in [Message::request(1, method::INITIALIZE, hello), Message::request(2, m, params)] {
        input.send(line.to_line()).await.unwrap();
    }
    let deadline = tokio::time::Instant::now() + within;
    loop {
        let line = tokio::time::timeout_at(deadline, outgoing.recv()).await.ok()??;
        let reply: Value = serde_json::from_str(&line).unwrap();
        if reply.get("id") == Some(&json!(2)) {
            return Some(match reply.get("error") {
                Some(e) => Err(e.clone()),
                None => Ok(reply["result"].clone()),
            });
        }
    }
}

/// RFD 0086 item 2's duress number: the hub answers 503 for [`OUTAGE`] while [`SENDS`] sends are
/// made, one every [`OUTAGE`] / [`SENDS`]. Every send is answered `queued` within the bound, none
/// is lost (the hub holds each once after it recovers), and the line printed says how long the
/// outbox took to drain from the moment the hub answered again, on the runtime's clock (paused,
/// so the outage costs no wall time) and the wall's.
#[tokio::test(start_paused = true)]
async fn duress_a_30s_hub_503_loses_none_of_100_sends_and_drains_on_recovery() {
    const SENDS: u32 = 100;
    const OUTAGE: Duration = Duration::from_secs(30);
    let (hub, stub) = setup(StubHub::default());
    let start = tokio::time::Instant::now();
    let recovered_at = start + OUTAGE;
    *stub.down_until.lock().unwrap() = Some(recovered_at);
    let mut ids = Vec::new();
    let mut slowest = Duration::ZERO;
    for n in 0..SENDS {
        tokio::time::sleep_until(start + OUTAGE * n / SENDS).await;
        let params = request(&format!("far-host/lane-{n}"), &format!("prompt-duress-{n}"));
        let (answer, runtime, wall) = timed_send(&hub, params).await;
        slowest = slowest.max(runtime).max(wall);
        let queued = answer.expect("a hub 503 never fails the send");
        assert_eq!(queued["status"], "queued", "{queued}");
        ids.push(queued["deliveryId"].as_str().unwrap().to_owned());
    }
    assert!(slowest < BOUND, "a send took {slowest:?}");
    tokio::time::sleep_until(recovered_at).await;
    let wall = std::time::Instant::now();
    let mut lost = 0;
    for id in &ids {
        let d = settled(&hub, id, Duration::from_secs(900)).await;
        if d.state != State::Delivered {
            lost += 1;
        }
    }
    let drain = tokio::time::Instant::now() - recovered_at;
    let drain_wall = wall.elapsed();
    let held = stub.held.lock().unwrap().len();
    let posts = stub.posts.lock().unwrap().len();
    println!(
        "DURESS hub503_for={}s sends={SENDS} lost={lost} hub_holds={held} hub_posts={posts} \
         slowest_send={slowest:?} drain_after_recovery={drain:?} drain_wall={drain_wall:?}",
        OUTAGE.as_secs(),
    );
    assert_eq!(lost, 0, "every send delivered");
    assert_eq!(held, SENDS as usize, "the hub holds each send once");
}

/// A delivery that followed its chat's move over the hub names `HOST/ID` on a machine only the
/// hub reaches (`follow_move` leaves it with no hub post). It goes through the hub to that id,
/// never failing as "no session HOST/ID on" this machine, as six messages to one moved chat did
/// on 2026-11-25.
#[tokio::test(start_paused = true)]
async fn a_followed_hub_move_goes_through_the_hub_not_a_lookup_here() {
    let (hub, stub) = setup(StubHub::default());
    let id = "01a2116d-0000-7000-8000-000000000001";
    let target = format!("far-host/{id}");
    let mut d = super::retry_delay_tests::delivery(crate::store::now_ms(), false);
    d.id = "followed-hub-move".into();
    d.target.clone_from(&target);
    d.request = json!({
        "sessionId": target,
        "prompt": [{"type": "text", "text": "after the move"}],
        "_meta": {"acpmux": {"promptId": "prompt-followed-move"}},
    });
    d.error = Some(format!("the chat moved; following it to {target}"));
    assert!(hub.mesh_only_host(&target), "only the hub reaches {target}");
    let d = hub.outbox.add(d).unwrap();
    let delivering = {
        let hub = hub.clone();
        let id = d.id.clone();
        tokio::spawn(async move { deliver(&hub, &id).await })
    };
    let d = settled(&hub, &d.id, Duration::from_secs(600)).await;
    delivering.abort();
    assert_eq!(d.state, State::Delivered, "{d:?}");
    assert!(!d.no_session(), "{d:?}");
    let posts = stub.posts.lock().unwrap();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(posts[0].to.session_id.as_deref(), Some(id), "{posts:?}");
    assert_eq!(posts[0].to.host.as_deref(), Some("far-host"), "{posts:?}");
    assert_eq!(posts[0].idempotency_key, "prompt-followed-move", "{posts:?}");
}

/// RFD 0180 (EAGAIN, not ENOENT): a kept delivery whose target the hub does not list yet (its
/// machine paused, restarting or between heartbeats) waits on the outbox's back-off and is
/// delivered once the hub lists it, under its one key. Before: failed on the first 404 ("the
/// mesh hub refused it: the hub answered 404 mesh.unknown_recipient"), 3 of 69 deliveries on
/// one lane VM, 2026-11-23 to 11-25.
#[tokio::test(start_paused = true)]
async fn a_name_the_hub_lists_late_is_delivered_not_failed() {
    let script = [
        Answer::Fail(503, "mesh.unavailable"),
        Answer::Fail(404, "mesh.unknown_recipient"),
        Answer::Fail(404, "mesh.unknown_recipient"),
        Answer::Fail(404, "mesh.unknown_recipient"),
    ];
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let (answer, _, _) = timed_send(&hub, request("far-host/waking", "prompt-unlisted")).await;
    let queued = answer.expect("a 503 queues it");
    assert_eq!(queued["status"], "queued", "{queued}");
    let id = queued["deliveryId"].as_str().unwrap().to_owned();
    let d = settled(&hub, &id, Duration::from_secs(1200)).await;
    assert_eq!(d.state, State::Delivered, "{d:?}");
    assert_eq!(stub.held.lock().unwrap().len(), 1, "the hub holds it once");
    let posts = stub.posts.lock().unwrap();
    assert!(posts.iter().all(|m| m.idempotency_key == "prompt-unlisted"), "{posts:?}");
    assert_eq!(posts.len(), 5, "the 503, three 404s and the post it took: {posts:?}");
}

#[test]
fn only_an_unlisted_name_with_attempts_left_waits() {
    let unknown = hub_status(404, "mesh.unknown_recipient");
    assert!(super::unknown_recipient_waits(&unknown, 1));
    assert!(super::unknown_recipient_waits(&unknown, super::UNKNOWN_RECIPIENT_ATTEMPTS - 1));
    assert!(!super::unknown_recipient_waits(&unknown, super::UNKNOWN_RECIPIENT_ATTEMPTS));
    assert!(!super::unknown_recipient_waits(&hub_status(403, "mesh.forbidden"), 1));
}

/// A hub that flaps: it fails every post (503), but something else it answers between them opens
/// its gate every 3 s (a 4xx for one name is not a passing failure, so `mesh_send::note` opens it).
/// Each opening used to wake every queued delivery for another post at once: on one control host,
/// 2026-11-28, that was 250-280 outbox requests a minute and the daemon at 154% CPU for an hour.
/// One wake per back-off step: fifty deliveries cost their own schedules, not fifty per flap.
#[tokio::test(start_paused = true)]
async fn a_flapping_hub_gate_wakes_each_delivery_once_per_back_off_not_per_flap() {
    const SENDS: usize = 50;
    const FLAP: Duration = Duration::from_secs(3);
    const SPAN: Duration = Duration::from_secs(600);
    let (hub, stub) = setup(StubHub::default());
    *stub.down_until.lock().unwrap() = Some(tokio::time::Instant::now() + SPAN * 2);
    let mut ids = Vec::new();
    for n in 0..SENDS {
        let params = request(&format!("far-host/lane-{n}"), &format!("prompt-flap-{n}"));
        let (answer, _, _) = timed_send(&hub, params).await;
        let queued = answer.unwrap();
        assert_eq!(queued["status"], "queued", "{queued}");
        ids.push(queued["deliveryId"].as_str().unwrap().to_owned());
    }
    let flapper = {
        let hub = hub.clone();
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(FLAP).await;
                hub.mesh.gate().answered();
            }
        })
    };
    let before = stub.posts.lock().unwrap().len();
    tokio::time::sleep(SPAN).await;
    flapper.abort();
    let posts = stub.posts.lock().unwrap().len() - before;
    let flaps = SPAN.as_secs() / FLAP.as_secs();
    // An attempt is a store write and a request built whether or not the shut gate then keeps it
    // from the hub, so attempts, not hub posts (the gate already bounds those), are the cost.
    let attempts: u32 = ids.iter().map(|id| hub.outbox.get(id).unwrap().attempts).sum();
    println!(
        "FLAP sends={SENDS} flaps={flaps} attempts_in_{}s={attempts} hub_posts={posts}",
        SPAN.as_secs()
    );
    // Each delivery's own back-off (2, 5, 10, 30, 60, 120, 300 s: about eight in ten minutes),
    // and a probe or two per flap for the whole queue. Before: every delivery tried on every
    // flap and every reopening, 20000 attempts.
    let bound = SENDS * 8 + flaps as usize * 4;
    assert!(attempts as usize <= bound, "{attempts} attempts in ten minutes (bound {bound})");
    assert!(ids.iter().all(|id| !hub.outbox.get(id).unwrap().settled()), "all still kept");
}

/// The listed id and name of a hub-listed session on a machine with no peer link here, as
/// `acpmux ls` printed them on 2026-11-29 (`lane-host-b`'s start-matrix lane).
const LS_ID: &str = "01a223d7-32c8-764b-80b7-10ac52096b06";
const LS_HOST: &str = "lane-host-b";
const LS_NAME: &str = "start-matrix-phone";

fn ls_listed_hub() -> (Arc<Hub>, Arc<StubHub>) {
    setup(StubHub { live: vec![(LS_ID, LS_NAME, LS_HOST)], ..StubHub::default() })
}

/// The `sessionId` `acpmux ls` prints for a session only the hub routes is an address a send
/// takes, though the hub's book does not answer in time to qualify it (`send_check::bare_id`).
/// Before: the bare id went to the hub as a `name`, which it matches only against names, and the
/// send bounced `404 mesh.unknown_recipient` (leo-relay's dead letter 01a225be-..., 2026-11-29).
#[tokio::test(start_paused = true)]
async fn a_session_id_ls_lists_is_a_routable_recipient_through_the_hub() {
    let (hub, stub) = ls_listed_hub();
    let sent = call(&hub, method::MUX_SEND_QUEUE, request(LS_ID, "prompt-ls-bare-id")).await;
    let sent = sent.expect("the id ls printed is taken");
    assert!(sent.get("redirectedFrom").is_none(), "{sent}");
    let posts = stub.posts.lock().unwrap();
    let to = &posts.last().expect("posted to the hub").to;
    assert_eq!((to.session_id.as_deref(), to.name.as_deref()), (Some(LS_ID), None), "{to:?}");
}

/// The sender's name an inbox shows for an authenticated sender with a label,
/// `HOST/NAME (label: L)`, is the address it decorates: a reply to it reaches that session, and
/// the answer says what it was read as. Before: the whole string went to the hub as a name and
/// bounced (leo-relay's dead letter 01a225ba-...).
#[tokio::test(start_paused = true)]
async fn an_inbox_shown_sender_with_its_label_reaches_the_address_it_decorates() {
    let (hub, stub) = ls_listed_hub();
    let address = format!("{LS_HOST}/{LS_NAME}");
    let shown = format!("{address} (label: {address})");
    let sent = call(&hub, method::MUX_SEND_QUEUE, request(&shown, "prompt-ls-shown")).await;
    let sent = sent.expect("the shown name is taken");
    assert_eq!(sent["redirectedFrom"], json!(shown), "{sent}");
    let posts = stub.posts.lock().unwrap();
    let to = &posts.last().expect("posted to the hub").to;
    assert_eq!((to.name.as_deref(), to.host.as_deref()), (Some(LS_NAME), Some(LS_HOST)), "{to:?}");
}

/// A hub refusal of a send names the fields it was asked by, not a bare "no session".
#[tokio::test(start_paused = true)]
async fn an_unknown_recipient_refusal_names_the_fields_the_hub_was_asked_by() {
    let (hub, _) = ls_listed_hub();
    let e = call(&hub, method::MUX_SEND_QUEUE, request("far-host/nobody", "prompt-ls-none")).await;
    let e = e.unwrap_err();
    assert_eq!(e["data"]["reason"], "no_session", "{e}");
    let text = e["message"].as_str().unwrap();
    assert!(text.contains("name `nobody` on host `far-host`"), "{text}");
    assert!(text.contains("acpmux resolve far-host/nobody"), "{text}");
}

/// A send relay in `dir` (`sendRelay`): its listing names `listed` on `far-host`, and its send
/// keeps each message in `sent-N.txt` (its target first) and exits `exit`.
#[cfg(unix)]
fn broker(dir: &std::path::Path, listed: &[&str], exit: i32) -> crate::config::SendRelay {
    use std::os::unix::fs::PermissionsExt as _;
    let rows: Vec<Value> = listed
        .iter()
        .enumerate()
        .map(|(n, name)| json!({"peer": "far-host", "sessionId": format!("sid-{n}"), "name": name}))
        .collect();
    std::fs::write(dir.join("listing.json"), json!({"sessions": rows}).to_string()).unwrap();
    let script = dir.join("broker");
    let body = format!(
        "#!/bin/sh\nd={dir}\nif [ \"$1\" = sessions ]; then cat \"$d/listing.json\"; exit 0; fi\n\
         n=$(ls \"$d\" | grep -c '^sent-')\n         printf \"%s\\n\" \"${{ACPMUX_SEND_CLASS-}}\" > \"$d/class-$n.txt\"\n{{ echo \"$2\"; cat; }} > \"$d/sent-$n.txt\"\n\
         echo '{{\"deliveryId\": \"lg-'$n'\"}}'\nexit {exit}\n",
        dir = dir.display()
    );
    std::fs::write(&script, body).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let program = script.display().to_string();
    crate::config::SendRelay {
        argv: vec![program.clone(), "send".into()],
        ls_argv: Some(vec![program, "sessions".into()]),
    }
}

/// The messages the broker in `dir` was handed, in order.
#[cfg(unix)]
fn broker_sent(dir: &std::path::Path) -> Vec<String> {
    let mut sent: Vec<_> = std::fs::read_dir(dir)
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("sent-")))
        .collect();
    sent.sort();
    sent.iter().map(|p| std::fs::read_to_string(p).unwrap()).collect()
}

/// Three kept sends whose target the hub answers 404 for on every attempt: the hub is
/// reachable but has forgotten the target. How many fail, with `relay` as the send relay.
#[cfg(unix)]
async fn three_sends_the_hub_forgot(
    relay: Option<crate::config::SendRelay>,
    home: &std::path::Path,
) -> usize {
    let mut script = vec![Answer::Fail(503, "mesh.unavailable")];
    script.extend(vec![Answer::Fail(404, "mesh.unknown_recipient"); 40]);
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    let _ = hub.outbox.open(&home.join("outbox.json"));
    hub.config.write().await.send_relay = relay;
    let mut ids = Vec::new();
    for n in 0..3 {
        let key = format!("prompt-forgot-{n}");
        let (answer, _, _) = timed_send(&hub, request("far-host/coord", &key)).await;
        let queued = answer.expect("kept while the hub fails");
        assert_eq!(queued["status"], "queued", "{queued}");
        ids.push(queued["deliveryId"].as_str().unwrap().to_owned());
    }
    let mut failed = 0;
    for id in &ids {
        let d = settled(&hub, id, Duration::from_secs(1200)).await;
        if d.state == State::Failed {
            failed += 1;
        }
    }
    assert!(stub.held.lock().unwrap().is_empty(), "the hub never took one");
    failed
}

/// 2026-11-29 09:20-09:27Z: sends to a session `acpmux ls` listed as working
/// (from the send relay's listing) were queued, answered `404 mesh.unknown_recipient` by the hub
/// on every attempt and bounced, while `lane-gh send` through the broker delivered. The outbox
/// now hands such a delivery to the relay: 3 of 3 bounced before, 0 of 3 after, each delivered
/// once with its whole text.
#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn a_name_only_the_relay_lists_is_handed_to_it_not_bounced() {
    let before = tempfile::tempdir().unwrap();
    assert_eq!(three_sends_the_hub_forgot(None, before.path()).await, 3, "before: all bounce");

    let home = tempfile::tempdir().unwrap();
    let relay = broker(home.path(), &["coord"], 0);
    assert_eq!(three_sends_the_hub_forgot(Some(relay), home.path()).await, 0, "after: none");
    let sent = broker_sent(home.path());
    assert_eq!(sent.len(), 3, "each handed over once: {sent:?}");
    assert!(sent.iter().all(|s| s == "far-host/coord\nfrom a lane VM"), "{sent:?}");
}

/// A question that the hub does not know still reaches the target daemon through the broker
/// with its class, so the target can wake locally instead of holding it as an FYI.
#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn a_question_class_is_preserved_when_the_broker_hands_over() {
    let home = tempfile::tempdir().unwrap();
    let relay = broker(home.path(), &["coord"], 0);
    let mut script = vec![Answer::Fail(503, "mesh.unavailable")];
    script.extend(vec![Answer::Fail(404, "mesh.unknown_recipient"); 4]);
    let (hub, stub) = setup(StubHub { script: Mutex::new(script.into()), ..StubHub::default() });
    hub.config.write().await.send_relay = Some(relay);
    let mut params = request("far-host/coord", "prompt-question");
    params["request"]["_meta"]["acpmux"]["class"] = json!("question");
    let (answer, _, _) = timed_send(&hub, params).await;
    let id = answer.unwrap()["deliveryId"].as_str().unwrap().to_owned();
    let d = settled(&hub, &id, Duration::from_secs(1200)).await;
    assert_eq!(d.state, State::Delivered, "{d:?}");
    assert!(stub.held.lock().unwrap().is_empty(), "the hub did not take it");
    assert_eq!(std::fs::read_to_string(home.path().join("class-0.txt")).unwrap(), "question\n");
}

/// A name the relay does not list either (a typo) waits out its attempts and fails as before:
/// the relay is never handed a message for a session nobody lists.
#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn a_name_nobody_lists_still_fails_and_the_relay_is_not_asked() {
    let home = tempfile::tempdir().unwrap();
    let relay = broker(home.path(), &["someone-else"], 0);
    assert_eq!(three_sends_the_hub_forgot(Some(relay), home.path()).await, 3);
    assert!(broker_sent(home.path()).is_empty());
}

/// A relay that refuses it sent nothing: the hub's path goes on (and here fails), the mark is
/// cleared, and the reason says the relay refused it too.
#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn a_relay_that_refuses_leaves_the_hubs_path() {
    let home = tempfile::tempdir().unwrap();
    let relay = broker(home.path(), &["coord"], 3);
    assert_eq!(three_sends_the_hub_forgot(Some(relay), home.path()).await, 3);
    // Each attempt that met a 404 asked the relay again: it never took one.
    assert!(broker_sent(home.path()).len() >= 3);
}

/// A delivery saved as maybe handed to the relay (a crash or a relay past its deadline) is
/// failed, never sent again another way.
#[test]
fn a_delivery_maybe_handed_over_is_not_sent_again() {
    let now = crate::store::now_ms();
    let mut d = super::retry_delay_tests::delivery(now, false);
    assert!(super::super::outbox_broker::handed_before(&d).is_none());
    d.broker_maybe = true;
    let why = super::super::outbox_broker::handed_before(&d).unwrap();
    assert!(why.contains("not sent again"), "{why}");
    let saved: Delivery = serde_json::from_value(serde_json::to_value(&d).unwrap()).unwrap();
    assert!(saved.broker_maybe, "kept across a restart");
}
