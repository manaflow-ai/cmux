#![cfg(acpmux_tests_hub)]
//! The person's steer that comes while another prompt holds the chat's turn and has not shown it
//! yet (its agent starting, its uploads read: `Session::turn_claimed`) queues behind it and
//! steers into that turn once it shows (`queue.rs` `QueuedPrompt::steer_on_start`). Before, it
//! waited in the queue for that whole turn (Leo, 2026-11-14, two prompts sent while the agent
//! ran landed in the queue: "but all my things should be steer by default in the app?").

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

/// A hub with one open chat on the stand-in agent steering as Claude Code does.
async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let argv = ["/usr/bin/env", "FAKE_CLAUDE_STEER=1", "python3", fake];
    let cfg = json!({"harnesses": {"fake": {
        "argv": argv,
        "env": {"ACPMUX_SESSION_CPU_CLASS": "normal"},
    }}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

fn send(
    hub: &Arc<Hub>,
    s: &Arc<Session>,
    prompt_id: &str,
    text: &str,
    steer: bool,
    accepted: Option<tokio::sync::oneshot::Sender<Value>>,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let opts = PromptOptions {
        prompt_id: Some(prompt_id.to_owned()),
        on_accepted: accepted.map(|tx| {
            Box::new(move |v| {
                let _ = tx.send(v);
            }) as Box<dyn FnOnce(Value) + Send>
        }),
        ..PromptOptions::default()
    };
    let blocks = vec![json!({"type": "text", "text": text})];
    let (hub, s) = (hub.clone(), s.clone());
    tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", steer, opts).await })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_steer_sent_as_a_turn_starts_steers_into_it_not_the_queue() {
    let (hub, s) = chat().await;
    // The first prompt holds the turn lock, stopped before its turn shows.
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let first = send(&hub, &s, "sos-a", "until-cancel", false, None);
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    assert!(s.turn().is_none(), "the first prompt has not shown its turn");

    // The person's steer comes now: no turn to steer into yet, so it waits behind the first.
    let (tx, accepted) = tokio::sync::oneshot::channel();
    let steer = send(&hub, &s, "sos-b", "steer this in", true, Some(tx));
    let accepted = tokio::time::timeout(WAIT, accepted).await.unwrap().unwrap();
    assert_eq!(accepted["queued"], json!(true), "{accepted}");
    // Its `queued` record says it only waits for the turn to show, so a client keeps its bubble in
    // the transcript instead of drawing it as a queued row (Leo, 2026-11-24).
    let queued = hub.events(&s.id, 0, 100_000).unwrap();
    let queued = queued.iter().find(|r| r.kind == "queued" && r.msg["promptId"] == "sos-b");
    let queued = queued.expect("the steer's queued record");
    assert_eq!(queued.msg["steerOnStart"], json!(true), "{}", queued.msg);

    // The first turn shows and runs until it is stopped: the steer goes into it, at once.
    release.send(()).unwrap();
    let answer = tokio::time::timeout(WAIT, steer)
        .await
        .expect("the steer went into the running turn, not behind it")
        .unwrap()
        .unwrap();
    assert_eq!(answer["stopReason"], "steered", "{answer}");
    let turn = s.turn().expect("the first turn still runs");
    assert_eq!(turn.prompt_id, "sos-a");
    let records = hub.events(&s.id, 0, 100_000).unwrap();
    let steered = records
        .iter()
        .find(|r| r.dir == "mux" && r.kind == "user_message" && r.msg["promptId"] == "sos-b");
    let steered = steered.expect("the steer's user_message");
    assert_eq!(steered.msg["steer"], json!(true), "{}", steered.msg);
    assert_eq!(steered.msg["turnId"], json!(turn.turn_id), "{}", steered.msg);
    // It went in once, and started no turn of its own.
    let starts =
        records.iter().filter(|r| r.kind == "turn_started" && r.msg["promptId"] == "sos-b").count();
    assert_eq!(starts, 0);
    assert!(s.queue().is_empty(), "nothing waits in the queue");

    let _ = hub.cancel(&s).await;
    let _ = tokio::time::timeout(WAIT, first).await;
    hub.shutdown_all().await;
}

/// A prompt the person queued on purpose (⌘Return, Queue for later: no `steer`) still waits for
/// the whole turn.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_queued_on_purpose_as_a_turn_starts_still_waits_for_it() {
    let (hub, s) = chat().await;
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let first = send(&hub, &s, "sos-c", "until-cancel", false, None);
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    let (tx, accepted) = tokio::sync::oneshot::channel();
    let later = send(&hub, &s, "sos-d", "after the turn", false, Some(tx));
    let accepted = tokio::time::timeout(WAIT, accepted).await.unwrap().unwrap();
    assert_eq!(accepted["queued"], json!(true), "{accepted}");
    // A queued row, as it waits for the whole turn.
    let queued = hub.events(&s.id, 0, 100_000).unwrap();
    let queued = queued.iter().find(|r| r.kind == "queued" && r.msg["promptId"] == "sos-d");
    assert!(queued.expect("its queued record").msg.get("steerOnStart").is_none());
    release.send(()).unwrap();
    let running = async {
        while s.turn().is_none() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    tokio::time::timeout(WAIT, running).await.expect("the first turn shows");
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!later.is_finished(), "a queued prompt went in before the turn ended");
    assert_eq!(s.queue().len(), 1, "it still waits");
    let _ = hub.cancel(&s).await;
    let _ = tokio::time::timeout(WAIT, first).await;
    let r = tokio::time::timeout(WAIT, later).await.unwrap().unwrap().unwrap();
    assert_eq!(r["stopReason"], "end_turn", "{r}");
    hub.shutdown_all().await;
}

/// Another agent's message sent as a task's end is (`bg_notify.rs`): from `acpmux`, a notice,
/// asking to steer.
fn send_notice(
    hub: &Arc<Hub>,
    s: &Arc<Session>,
    prompt_id: &str,
    accepted: tokio::sync::oneshot::Sender<Value>,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let provenance = json!({"kind": "notice", "from": "fromAgent", "fromName": "acpmux",
        "notice": {"sender": "acpmux", "severity": "info", "title": "Background command finished: w (exit 0)"}});
    let opts = PromptOptions {
        prompt_id: Some(prompt_id.to_owned()),
        resend: true,
        provenance: Some(provenance),
        agent: Some("acpmux".to_owned()),
        class: Some(crate::prompt_class::PromptClass::Result),
        on_accepted: Some(Box::new(move |v| {
            let _ = accepted.send(v);
        })),
        ..PromptOptions::default()
    };
    let blocks = vec![json!({"type": "text", "text": "a task ended"})];
    let (hub, s) = (hub.clone(), s.clone());
    tokio::spawn(async move { hub.prompt_with(&s, blocks, "acpmux", true, opts).await })
}

/// A task's end that came while no turn showed yet (a restart's continuation starting) steers
/// into that turn once it shows, as every later end does. Before, it waited for that whole turn
/// while later ends steered past it, and reached the agent as news once the turn ended: a1362,
/// 2026-12-03, two ends 21 h late after a resumed turn ran 20 h.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_agents_steer_sent_as_a_turn_starts_steers_into_it_not_after_it() {
    let (hub, s) = chat().await;
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    // acpmux's own continuation of a cut turn: no person's turn, no agent message to join.
    let opts = PromptOptions {
        prompt_id: Some("aso-a".to_owned()),
        provenance: Some(json!({"kind": "auto_resume"})),
        ..PromptOptions::default()
    };
    let first = {
        let (hub, s) = (hub.clone(), s.clone());
        let blocks = vec![json!({"type": "text", "text": "until-cancel"})];
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "acpmux", false, opts).await })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    assert!(s.turn().is_none(), "the first prompt has not shown its turn");

    let (tx, accepted) = tokio::sync::oneshot::channel();
    let notice = send_notice(&hub, &s, "bg-done-bg-0123456789ab", tx);
    let accepted = tokio::time::timeout(WAIT, accepted).await.unwrap().unwrap();
    assert_eq!(accepted["queued"], json!(true), "{accepted}");
    release.send(()).unwrap();
    let answer = tokio::time::timeout(WAIT, notice)
        .await
        .expect("the notice went into the running turn, not after it")
        .unwrap()
        .unwrap();
    assert_eq!(answer["stopReason"], "steered", "{answer}");
    let turn = s.turn().expect("the first turn still runs");
    assert_eq!(turn.prompt_id, "aso-a");
    assert!(s.queue().is_empty(), "nothing waits in the queue");
    let records = hub.events(&s.id, 0, 100_000).unwrap();
    let queued = records
        .iter()
        .find(|r| r.kind == "queued" && r.msg["promptId"] == "bg-done-bg-0123456789ab")
        .expect("the notice's queued record");
    // A restart restores it as one that steers in (`queue_restore.rs`).
    assert_eq!(queued.msg["agentSteer"], json!(true), "{}", queued.msg);

    let _ = hub.cancel(&s).await;
    let _ = tokio::time::timeout(WAIT, first).await;
    hub.shutdown_all().await;
}

/// The person's own turn still takes no other agent's message: a task's end sent into it waits
/// for it to end, then goes in as a turn of its own (`turns.rs` `persons_held`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_agents_steer_still_waits_out_the_persons_own_turn() {
    let (hub, s) = chat().await;
    let first = send(&hub, &s, "aso-c", "until-cancel", false, None);
    let running = async {
        while s.turn().is_none() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    tokio::time::timeout(WAIT, running).await.expect("the person's turn shows");
    assert!(s.turn().unwrap().persons, "the person's own turn");
    let (tx, accepted) = tokio::sync::oneshot::channel();
    let notice = send_notice(&hub, &s, "bg-done-bg-0123456789ac", tx);
    let accepted = tokio::time::timeout(WAIT, accepted).await.unwrap().unwrap();
    assert_eq!(accepted["queued"], json!(true), "{accepted}");
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!notice.is_finished(), "an agent's message went into the person's turn");
    assert_eq!(s.queue().len(), 1, "it still waits");
    let _ = hub.cancel(&s).await;
    let _ = tokio::time::timeout(WAIT, first).await;
    let r = tokio::time::timeout(WAIT, notice).await.unwrap().unwrap().unwrap();
    assert_eq!(r["stopReason"], "end_turn", "{r}");
    hub.shutdown_all().await;
}

/// Before a cold-starting harness finishes `initialize`, `session.steering` starts false and
/// `meta.agent_info` is None. A person's steer sent during that window must keep `steer_on_start`
/// and steer into the first turn once `initialize` enables steering, instead of sitting in the
/// queue while later steers overtake it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_persons_steer_before_initialize_steers_once_steering_is_known() {
    let (hub, s) = chat().await;
    // Simulate a cold-starting session whose initialize has not settled yet.
    s.steering.store(false, Ordering::SeqCst);
    s.meta.lock().unwrap().agent_info = None;

    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let first = send(&hub, &s, "sos-cold-a", "until-cancel", false, None);
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    assert!(s.turn().is_none(), "the first prompt has not shown its turn");

    let (tx, accepted) = tokio::sync::oneshot::channel();
    let steer = send(&hub, &s, "sos-cold-b", "steer once initialized", true, Some(tx));
    let accepted = tokio::time::timeout(WAIT, accepted).await.unwrap().unwrap();
    assert_eq!(accepted["queued"], json!(true), "{accepted}");
    // Before steering is confirmed, `queued` does not claim `steerOnStart` on the wire so a
    // non-steering harness would still show the prompt in the queue.
    let queued = hub.events(&s.id, 0, 100_000).unwrap();
    let queued = queued
        .iter()
        .find(|r| r.kind == "queued" && r.msg["promptId"] == "sos-cold-b")
        .expect("the pre-init steer's queued record");
    assert!(queued.msg.get("steerOnStart").is_none(), "{}", queued.msg);

    // Initialize settles with steering supported and the first turn starts.
    s.steering.store(true, Ordering::SeqCst);
    s.meta.lock().unwrap().agent_info = Some(json!({"name": "fake-steer"}).into());
    s.queue_moved.notify_waiters();
    release.send(()).unwrap();

    let answer = tokio::time::timeout(WAIT, steer)
        .await
        .expect("the pre-init steer went into the running turn once steering turned on")
        .unwrap()
        .unwrap();
    assert_eq!(answer["stopReason"], "steered", "{answer}");
    assert!(s.queue().is_empty(), "nothing left stuck in the queue");

    let _ = hub.cancel(&s).await;
    let _ = tokio::time::timeout(WAIT, first).await;
    hub.shutdown_all().await;
}

/// If a cold-starting harness finishes `initialize` with steering unsupported (e.g. Gemini CLI),
/// a pre-init steer stays queued behind the running turn instead of trying to steer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_persons_steer_before_initialize_stays_queued_when_harness_cannot_steer() {
    let (hub, s) = chat().await;
    s.steering.store(false, Ordering::SeqCst);
    s.meta.lock().unwrap().agent_info = None;

    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let first = send(&hub, &s, "sos-nonsteer-a", "until-cancel", false, None);
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();

    let (tx, accepted) = tokio::sync::oneshot::channel();
    let second = send(&hub, &s, "sos-nonsteer-b", "waits for next turn", true, Some(tx));
    let accepted = tokio::time::timeout(WAIT, accepted).await.unwrap().unwrap();
    assert_eq!(accepted["queued"], json!(true), "{accepted}");

    // Initialize settles with steering unsupported.
    s.meta.lock().unwrap().agent_info = Some(json!({"name": "gemini-cli"}).into());
    release.send(()).unwrap();

    let running = async {
        while s.turn().is_none() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    tokio::time::timeout(WAIT, running).await.expect("the first turn shows");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!second.is_finished(), "a non-steering harness must keep the prompt queued");
    assert_eq!(s.queue().len(), 1, "still queued behind the running turn");

    let _ = hub.cancel(&s).await;
    let _ = tokio::time::timeout(WAIT, first).await;
    let r = tokio::time::timeout(WAIT, second).await.unwrap().unwrap().unwrap();
    assert_eq!(r["stopReason"], "end_turn", "{r}");
    hub.shutdown_all().await;
}
