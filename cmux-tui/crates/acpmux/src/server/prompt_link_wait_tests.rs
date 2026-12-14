//! A prompt for a peer's chat sent while the peer's link is down for a moment (a daemon restart,
//! a Wi-Fi blip) waits a short time for the link and goes once it is back
//! (`peer_forward::PROMPT_LINK_WAIT`), instead of being refused at once. A link still down at the
//! end of the wait keeps the prompt queued for the link (`peer_forward::LinkWait`): in this
//! daemon's outbox for a unix-socket client, on its request for the app's pane, and it goes once,
//! when the link is back. The acpmux CLI, which queues a refused send itself, and a peer that was
//! removed, refuse as before.
//!
//! The tests run on paused tokio time: the link comes back at a virtual instant, and the times
//! measured are virtual ones.

use super::*;
use crate::config::{Config, StoreMode};
use std::time::Duration;

const CHAT: &str = "0190f2a4-7c1e-7d3a-9f00-00000000b11b";

/// A hub with peer `far` listing one chat, its link down.
fn hub_with_peer() -> (Arc<Hub>, Arc<crate::peer::Peer>) {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let peer = hub.seed_down_peer("far", vec![row()]);
    (hub, peer)
}

fn row() -> Value {
    json!({"sessionId": CHAT, "name": "lane", "status": "idle", "turnCount": 1, "updatedAt": 5})
}

fn prompt(prompt_id: &str) -> Value {
    json!({
        "sessionId": format!("far/{CHAT}"),
        "prompt": [{"type": "text", "text": "through the blip"}],
        "_meta": {"acpmux": {"promptId": prompt_id}},
    })
}

/// `session/prompt` on a new unix-socket connection to `hub`: its result or its error, and how
/// long after it was sent the answer came.
async fn send(hub: &Arc<Hub>, params: Value) -> (Result<Value, Value>, Duration) {
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let (reply, took, _) = send_as(hub, Origin::Local, hello, params).await;
    (reply, took)
}

/// [`send`] on a connection of `origin` that says `hello` at `initialize`, and the
/// `_acpmux/prompt_accepted` notices it heard before the answer.
async fn send_as(
    hub: &Arc<Hub>,
    origin: Origin,
    hello: Value,
    params: Value,
) -> (Result<Value, Value>, Duration, Vec<Value>) {
    let (input, incoming) = mpsc::channel(8);
    let (output, mut outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, origin));
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let sent = tokio::time::Instant::now();
    input.send(Message::request(2, method::SESSION_PROMPT, params).to_line()).await.unwrap();
    let mut accepted = Vec::new();
    loop {
        // Past the longest wait a prompt may declare (10 min), so a capped wait ends on its own.
        let line = tokio::time::timeout(Duration::from_secs(3600), outgoing.recv()).await;
        let reply: Value = serde_json::from_str(&line.unwrap().unwrap()).unwrap();
        if reply.get("method") == Some(&json!(method::MUX_PROMPT_ACCEPTED)) {
            accepted.push(reply["params"].clone());
        }
        if reply.get("id") == Some(&json!(2)) {
            let took = sent.elapsed();
            return match reply.get("error") {
                Some(e) => (Err(e.clone()), took, accepted),
                None => (Ok(reply["result"].clone()), took, accepted),
            };
        }
    }
}

/// What the acpmux CLI says at `initialize` from a terminal (`cli_caller.rs`).
fn cli_hello() -> Value {
    json!({"protocolVersion": 1, "clientCapabilities": {},
           "clientInfo": {"name": crate::cli_caller::CLI_NAME, "version": "test"},
           "_meta": {"acpmux": {crate::cli_caller::PROTOCOL_FIELD: crate::cli_caller::PROTOCOL,
                                crate::cli_caller::KIND_FIELD: crate::cli_caller::KIND_TERMINAL}}})
}

/// `peer`'s link back as a finished handshake leaves it: ready, its chats listed, and the hub
/// told, so that link's restores are decided (`restore_peer_journals`) and the restore gate lets
/// a prompt go.
async fn link_up(hub: &Arc<Hub>, peer: &crate::peer::Peer) {
    peer.open_link_for_tests();
    // A finished handshake from a current daemon advertises the trust gate, which a prompt
    // from the app's pane (`Origin::LocalApp`, gated) needs to go out.
    peer.seed_trust_gate(true);
    hub.seed_peer_back(peer, vec![row()]);
    let notice = (peer.name.clone(), peer.generation, crate::peer::PeerNotice::Connected);
    let _ = hub.peer_notices.send(notice).await;
}

/// The link comes back `after` from now, as a finished handshake leaves it, and the far daemon
/// answers the prompt it then takes: the prompt's line, or None when none came.
fn link_back_after(
    hub: &Arc<Hub>,
    peer: &Arc<crate::peer::Peer>,
    after: Duration,
) -> tokio::task::JoinHandle<Value> {
    let (hub, peer) = (hub.clone(), peer.clone());
    tokio::spawn(async move {
        tokio::time::sleep(after).await;
        link_up(&hub, &peer).await;
        let answer = json!({"stopReason": "end_turn"});
        peer.answer_until_for_tests(method::SESSION_PROMPT, answer).await
    })
}

fn reason(e: &Value) -> Option<&str> {
    e.pointer("/data/reason").and_then(Value::as_str)
}

/// (1) A prompt sent while the link is down for 3 s goes once the link is back, exactly once,
/// and its caller gets the far daemon's answer.
#[tokio::test(start_paused = true)]
async fn a_prompt_sent_while_the_link_blips_goes_once_it_is_back() {
    let (hub, peer) = hub_with_peer();
    let back = link_back_after(&hub, &peer, Duration::from_secs(3));
    let (reply, took) = send(&hub, prompt("prompt-blip")).await;
    let reply = reply.expect("refused while the link came back within the wait");
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    assert!(took >= Duration::from_secs(3) && took < PROMPT_LINK_WAIT, "{took:?}");
    let line = back.await.unwrap();
    assert_eq!(line.pointer("/params/_meta/acpmux/promptId"), Some(&json!("prompt-blip")));
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent twice");
}

/// (2) A link down for a minute, well past the live wait: the prompt is kept in this daemon's
/// outbox and answered as queued for the link (its acceptance notice too), never refused, and it
/// goes exactly once when the link comes back. The same prompt id sent again meanwhile (a
/// client's retry) is the same delivery, never a second run.
#[tokio::test(start_paused = true)]
async fn a_link_down_for_a_minute_queues_the_prompt_and_it_goes_once_when_back() {
    let (hub, peer) = hub_with_peer();
    let back = link_back_after(&hub, &peer, Duration::from_secs(60));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let (reply, took, notices) =
        send_as(&hub, Origin::Local, hello.clone(), prompt("prompt-long-outage")).await;
    let reply = reply.expect("a link down past the wait refused the prompt");
    assert_eq!(reply["stopReason"], "queued", "{reply}");
    assert_eq!(reply["queued"], true, "{reply}");
    assert_eq!(reply["state"], "queued", "{reply}");
    assert_eq!(reply["waitingFor"], "peer_link", "{reply}");
    assert_eq!(reply["promptId"], "prompt-long-outage", "{reply}");
    let delivery = reply["deliveryId"].as_str().expect("no delivery id").to_owned();
    assert!(took >= PROMPT_QUEUED_AFTER && took < Duration::from_secs(60), "{took:?}");
    let notice = notices.iter().find(|n| n["promptId"] == "prompt-long-outage");
    let notice = notice.expect("no prompt_accepted for the queued prompt");
    assert_eq!((&notice["queued"], &notice["waitingFor"]), (&json!(true), &json!("peer_link")));
    // A retry of the same prompt id while the link is still down: the same delivery.
    let (again, _, _) = send_as(&hub, Origin::Local, hello, prompt("prompt-long-outage")).await;
    let again = again.expect("the retry was refused");
    assert_eq!(again["deliveryId"], json!(delivery), "{again}");
    // The link comes back: the outbox sends it, once.
    let line = back.await.unwrap();
    assert_eq!(line.pointer("/params/_meta/acpmux/promptId"), Some(&json!("prompt-long-outage")));
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent twice");
    let d = hub.outbox.get(&delivery).expect("the delivery is gone");
    assert_eq!(d.state, crate::hub::outbox::State::Delivered, "{d:?}");
}

/// (2b) The acpmux CLI, which queues a refused send in the outbox itself ("machine is
/// unreachable; queued here"), still hears the refusal at the end of the live wait: the same
/// unreachable error, its data saying it was not sent and may be tried again, and nothing reaches
/// the link after.
#[tokio::test(start_paused = true)]
async fn the_cli_hears_a_link_down_past_the_wait_refused_as_before() {
    let (hub, peer) = hub_with_peer();
    let (reply, took, _) =
        send_as(&hub, Origin::Local, cli_hello(), prompt("prompt-cli-outage")).await;
    let e = reply.expect_err("a link down past the wait took the CLI's prompt");
    assert_eq!(reason(&e), Some("peer_unreachable"), "{e}");
    assert_eq!(e.pointer("/data/retryable"), Some(&json!(true)), "{e}");
    assert!(took >= PROMPT_LINK_WAIT, "refused before the wait ended: {took:?}");
    // The link coming back later does not send the refused prompt.
    link_up(&hub, &peer).await;
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent after its refusal");
}

/// (2c) The app's pane (`Origin::LocalApp`), whose prompts the outbox does not carry: its prompt
/// waits on its request as long as the link takes, a minute here, and goes once when it is back,
/// its answer the far daemon's.
#[tokio::test(start_paused = true)]
async fn the_apps_prompt_waits_on_its_request_through_a_minute_long_outage() {
    let (hub, peer) = hub_with_peer();
    let back = link_back_after(&hub, &peer, Duration::from_secs(60));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let (reply, took, _) =
        send_as(&hub, Origin::LocalApp, hello, prompt("prompt-app-outage")).await;
    let reply = reply.expect("the app's prompt was refused during the outage");
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    assert!(took >= Duration::from_secs(60), "{took:?}");
    let line = back.await.unwrap();
    assert_eq!(line.pointer("/params/_meta/acpmux/promptId"), Some(&json!("prompt-app-outage")));
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent twice");
}

/// (2d) `acpmux run`, which reads the reply under its own `--timeout`, says how long it waits
/// (`_meta.acpmux.linkWaitMs`): its prompt waits for the link that long, not the 8 s a sender
/// that keeps a refused send gets. The remote-ssh-reconnect probe (2026-12-14): after a 150 s
/// ssh drop the chat sent at network back was refused at 8.0 s while the link came back at
/// 12.3 s, and its `run --timeout 60` exited 1 with time to spare.
#[tokio::test(start_paused = true)]
async fn a_cli_run_waits_for_the_link_as_long_as_it_waits_for_the_reply() {
    let (hub, peer) = hub_with_peer();
    let back = link_back_after(&hub, &peer, Duration::from_secs(12));
    let mut params = prompt("prompt-cli-run");
    params["_meta"]["acpmux"]["linkWaitMs"] = json!(60_000);
    let (reply, took, _) = send_as(&hub, Origin::Local, cli_hello(), params).await;
    let reply = reply.expect("refused while the link came back within the run's own wait");
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    assert!(took >= Duration::from_secs(12) && took < Duration::from_secs(60), "{took:?}");
    let line = back.await.unwrap();
    assert_eq!(line.pointer("/params/_meta/acpmux/promptId"), Some(&json!("prompt-cli-run")));
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent twice");
}

/// (2e) A declared wait still ends: a link that stays down past it refuses the run's prompt as
/// unreachable at its end (retryable, nothing sent), and a wait longer than the cap is held to it.
#[tokio::test(start_paused = true)]
async fn a_cli_runs_declared_link_wait_ends_and_is_capped() {
    let (hub, peer) = hub_with_peer();
    let mut params = prompt("prompt-cli-run-down");
    params["_meta"]["acpmux"]["linkWaitMs"] = json!(20_000);
    let (reply, took, _) = send_as(&hub, Origin::Local, cli_hello(), params).await;
    let e = reply.expect_err("a link down past the declared wait took the prompt");
    assert_eq!(reason(&e), Some("peer_unreachable"), "{e}");
    assert_eq!(e.pointer("/data/retryable"), Some(&json!(true)), "{e}");
    assert!(took >= Duration::from_secs(20) && took < Duration::from_secs(21), "{took:?}");
    let mut params = prompt("prompt-cli-run-cap");
    params["_meta"]["acpmux"]["linkWaitMs"] = json!(u64::MAX);
    let (reply, took, _) = send_as(&hub, Origin::Local, cli_hello(), params).await;
    assert_eq!(reason(&reply.expect_err("took the prompt")), Some("peer_unreachable"));
    let cap = Duration::from_secs(10 * 60);
    assert!(took >= cap && took < cap + Duration::from_secs(1), "{took:?}");
    link_up(&hub, &peer).await;
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent after its refusal");
}

/// (3) A peer that is removed while a prompt waits for it refuses at once: no wait out.
#[tokio::test(start_paused = true)]
async fn a_removed_peer_refuses_a_waiting_prompt_at_once() {
    let (hub, peer) = hub_with_peer();
    let stopper = peer.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(500)).await;
        stopper.stop();
    });
    let (reply, took) = send(&hub, prompt("prompt-removed")).await;
    let e = reply.expect_err("a stopped peer took the prompt");
    assert_eq!(reason(&e), Some("peer_unreachable"), "{e}");
    assert!(took < Duration::from_secs(1), "waited {took:?} on a stopped peer");
    // A peer stopped before the prompt came refuses it with no wait at all.
    let (reply, took) = send(&hub, prompt("prompt-removed-before")).await;
    assert!(reply.is_err() && took < Duration::from_millis(50), "{reply:?} after {took:?}");
}

/// (3b) A peer removed while the app's prompt waits on its request past the live wait refuses
/// it at once, too.
#[tokio::test(start_paused = true)]
async fn a_removed_peer_refuses_a_held_prompt_at_once() {
    let (hub, peer) = hub_with_peer();
    let stopper = peer.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(45)).await;
        stopper.stop();
    });
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    let (reply, took, _) =
        send_as(&hub, Origin::LocalApp, hello, prompt("prompt-removed-held")).await;
    let e = reply.expect_err("a stopped peer took the held prompt");
    assert_eq!(reason(&e), Some("peer_unreachable"), "{e}");
    assert!(took < Duration::from_secs(46), "waited {took:?} on a stopped peer");
}

/// A client that leaves while its prompt waits gets no late send: its wait ends with it.
#[tokio::test(start_paused = true)]
async fn a_caller_that_leaves_while_its_prompt_waits_gets_no_late_send() {
    let (hub, peer) = hub_with_peer();
    let (input, incoming) = mpsc::channel(8);
    let (output, outgoing) = mpsc::channel(64);
    tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Local));
    let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let line = Message::request(2, method::SESSION_PROMPT, prompt("prompt-gone")).to_line();
    input.send(line).await.unwrap();
    tokio::time::sleep(Duration::from_secs(1)).await;
    drop((input, outgoing));
    tokio::time::sleep(Duration::from_secs(1)).await;
    link_up(&hub, &peer).await;
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(peer.queued_for_tests(method::SESSION_PROMPT).await, 0, "sent for a caller gone");
}

/// The duress table for the PR: the same prompt against a link cut for 1 s, 3 s, 10 s and 60 s, 20
/// times each with a seeded jitter of up to 250 ms on the cut, on paused (virtual) tokio time.
/// It prints, per cut, the share delivered, queued for the link and refused, and the p50/p95 time
/// to the answer.
/// It asserts nothing, so the same harness measures the build before the change too.
#[tokio::test(start_paused = true)]
async fn duress_table_prompt_through_a_cut_link() {
    const REPS: usize = 20;
    let mut seed: u64 = 0x5eed_b11b;
    let mut jitter = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        Duration::from_millis(seed % 250)
    };
    let mut table = String::from(
        "| link cut | delivered | queued | refused | delivered p50 / p95 | queued p50 / p95 | refused p50 / p95 |\n|---|---|---|---|---|---|---|\n",
    );
    for cut in [1u64, 3, 10, 60] {
        let (mut ok, mut queued, mut refused) = (Vec::new(), Vec::new(), Vec::new());
        for rep in 0..REPS {
            let (hub, peer) = hub_with_peer();
            let back = link_back_after(&hub, &peer, Duration::from_secs(cut) + jitter());
            let (reply, took) = send(&hub, prompt(&format!("prompt-{cut}-{rep}"))).await;
            match reply {
                Ok(v) if v["stopReason"] == "queued" => queued.push(took),
                Ok(_) => ok.push(took),
                Err(_) => refused.push(took),
            }
            back.abort();
        }
        let pct = |mut v: Vec<Duration>, q: f64| -> String {
            if v.is_empty() {
                return "-".into();
            }
            v.sort();
            let at = ((v.len() as f64 - 1.0) * q).round() as usize;
            format!("{:.2} s", v[at].as_secs_f64())
        };
        let (n_ok, n_queued, n_refused) = (ok.len(), queued.len(), refused.len());
        table.push_str(&format!(
            "| {cut} s | {n_ok}/{REPS} | {n_queued}/{REPS} | {n_refused}/{REPS} | {} / {} | {} / {} | {} / {} |\n",
            pct(ok.clone(), 0.5),
            pct(ok, 0.95),
            pct(queued.clone(), 0.5),
            pct(queued, 0.95),
            pct(refused.clone(), 0.5),
            pct(refused, 0.95),
        ));
    }
    println!("{table}");
}

/// `count` prompts for the one chat, each on its own connection of `origin`, sent `gap` apart
/// while the link is down, and the link back `after` from the first: the prompt ids in the order
/// the far daemon took them.
async fn order_through_a_cut(
    origin: Origin,
    count: usize,
    gap: Duration,
    after: Duration,
) -> Vec<String> {
    let (hub, peer) = hub_with_peer();
    let mut sends = Vec::new();
    for n in 0..count {
        let hub = hub.clone();
        sends.push(tokio::spawn(async move {
            tokio::time::sleep(gap * n as u32).await;
            let hello = json!({"protocolVersion": 1, "clientCapabilities": {}});
            send_as(&hub, origin, hello, prompt(&format!("in-order-{n:02}"))).await
        }));
    }
    tokio::time::sleep(after).await;
    link_up(&hub, &peer).await;
    let mut taken = Vec::new();
    for _ in 0..count {
        let line =
            peer.answer_until_for_tests(method::SESSION_PROMPT, json!({"stopReason": "end_turn"}));
        let line = tokio::time::timeout(Duration::from_secs(120), line)
            .await
            .expect("a prompt never came");
        let id = line.pointer("/params/_meta/acpmux/promptId").and_then(Value::as_str);
        taken.push(id.expect("a prompt with no id").to_owned());
    }
    for send in sends {
        send.abort();
    }
    taken
}

fn in_sent_order(count: usize) -> Vec<String> {
    (0..count).map(|n| format!("in-order-{n:02}")).collect()
}

/// (4) Several prompts to one chat sent during one cut reach the far daemon in the order they
/// were sent, not in the order their waits happen to wake (review of cmux#53265: "two prompts to
/// the same chat during one cut can arrive out of order"): on the live wait (a 3 s cut) and on
/// the app's held request (a minute's cut).
#[tokio::test(start_paused = true)]
async fn prompts_sent_during_one_cut_reach_the_chat_in_the_order_sent() {
    let taken =
        order_through_a_cut(Origin::Local, 8, Duration::from_millis(40), Duration::from_secs(3))
            .await;
    assert_eq!(taken, in_sent_order(8), "live wait");
    let taken = order_through_a_cut(
        Origin::LocalApp,
        8,
        Duration::from_millis(40),
        Duration::from_secs(60),
    )
    .await;
    assert_eq!(taken, in_sent_order(8), "held request");
}

/// The duress number for the ordering: 20 runs of 8 prompts through a 3 s cut, each run's gap
/// between sends and its cut seeded-jittered: how many runs reached the chat out of order.
/// Asserts nothing: it prints the order off (before) and on (after), from one build.
#[tokio::test(start_paused = true)]
async fn duress_table_prompt_order_through_a_cut() {
    let mut seed: u64 = 0x0dde_0001;
    let mut next = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let runs = 20;
    let mut rows = String::new();
    for (label, unordered) in
        [("before (each prompt wakes on its own)", true), ("after (the chat's turn)", false)]
    {
        super::prompt_order::unordered_for_tests(unordered);
        let mut out_of_order = 0;
        for _ in 0..runs {
            let gap = Duration::from_millis(1 + next() % 60);
            let cut = Duration::from_secs(3) + Duration::from_millis(next() % 250);
            let taken = order_through_a_cut(Origin::Local, 8, gap, cut).await;
            out_of_order += usize::from(taken != in_sent_order(8));
        }
        rows += &format!("| {label} | 8 | {runs} | {out_of_order}/{runs} |\n");
    }
    super::prompt_order::unordered_for_tests(false);
    println!("| build | prompts per cut | runs | out of order |\n|---|---|---|---|\n{rows}");
}
