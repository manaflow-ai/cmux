#![cfg(acpmux_tests_hub)]
//! A restart hands a running turn to the next daemon (`shutdown.rs`): the old daemon writes no end
//! of its own for it, whether the shutdown took the turn or its end was already under way, so the
//! next daemon finds the turn cut and continues it (`restart_resume.rs`).

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

/// A hub on the stand-in agent, its store in `dir`.
fn hub_in(dir: &std::path::Path) -> Arc<Hub> {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir).unwrap();
    Hub::new(cfg, store)
}

/// A hub on the stand-in agent with `env`, whose agent messages wait in the queue (no inbox).
fn queue_hub_in(dir: &std::path::Path, env: Value) -> Arc<Hub> {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let harness = json!({"argv": ["python3", fake], "env": env});
    let cfg = json!({"harnesses": {"fake": harness}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Local;
    cfg.agent_inbox = Some(false);
    let store = crate::store::open(&cfg.store, dir).unwrap();
    Hub::new(cfg, store)
}

/// Waits, bounded, until `done`.
async fn until(what: &str, done: impl Fn() -> bool) {
    let deadline = tokio::time::Instant::now() + WAIT;
    while !done() {
        assert!(tokio::time::Instant::now() < deadline, "never: {what}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// The `kind` records of the chat's log.
fn records(hub: &Hub, s: &Session, kind: &str) -> Vec<Value> {
    let records = hub.events(&s.id, 0, 100_000).unwrap();
    records.into_iter().filter(|r| r.kind == kind).map(|r| r.msg).collect()
}

/// The turn's end was under way when the shutdown began (Sol review of #28503): its agent died,
/// `finish_turn` took the turn and is held there, so the shutdown finds no turn to take. Let go
/// after the shutdown began, the end writes nothing, and the next daemon continues the turn.
#[tokio::test]
async fn a_turn_whose_end_was_under_way_at_a_restart_is_continued_by_the_next_daemon() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.finish_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let opts = PromptOptions { prompt_id: Some("p-cut".to_owned()), ..PromptOptions::default() };
    let blocks = vec![json!({"type": "text", "text": "die-later: gone"})];
    let turn = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    assert!(s.turn().is_none(), "the end took the turn before the shutdown");
    hub.shutdown_all_with_auto_resume(true).await;
    let _ = release.send(());
    let answer = tokio::time::timeout(WAIT, turn).await.unwrap().unwrap();
    assert!(answer.is_err(), "{answer:?}");
    for kind in ["turn_result", "turn_error", "auto_resume_scheduled"] {
        let late = records(&hub, &s, kind);
        assert!(late.is_empty(), "the old daemon wrote a {kind} after the shutdown: {late:?}");
    }
    let id = s.id.clone();
    drop(s);
    drop(hub);

    let hub = hub_in(&dir);
    let s = hub.resolve(&id).unwrap();
    hub.session_log(&s).await;
    let queued = records(&hub, &s, "queued");
    assert!(
        queued.iter().any(|m| m["promptId"] == "p-cut~resume-1"),
        "the cut turn's continuation was not queued: {queued:?}"
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A route switch asked during a turn moves the chat when the turn ends (`route_switch.rs`), but
/// not once a shutdown began (Sol review of #28503): the agent the shutdown left for the next
/// daemon (here one whose child it could not reach) stays alive, unkilled by a restart that could
/// not start it again anyway.
#[tokio::test]
async fn a_turn_ending_after_a_shutdown_began_leaves_the_kept_agent_to_the_next_daemon() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.finish_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    let turn = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await
        })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    s.route_switch.store(true, Ordering::SeqCst);
    let child = s.child.lock().await.clone().expect("the turn's agent");
    {
        // The shutdown cannot reach this child: it keeps it for the next daemon.
        let _held = s.child.lock().await;
        hub.shutdown_all().await;
    }
    let _ = release.send(());
    let answer = tokio::time::timeout(WAIT, turn).await.unwrap().unwrap();
    assert!(answer.is_ok(), "{answer:?}");
    let kept = s.child.lock().await.clone();
    assert!(kept.is_some_and(|c| Arc::ptr_eq(&c, &child)), "the turn's end took the kept agent");
    assert!(child.is_alive().await, "the turn's end killed the agent the shutdown kept");
    child.kill().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A restart left for the turn's end (a route switch, an update's `restart_harnesses`) waits
/// while work runs below the chat: the turn's end keeps its agent, and the background subagents
/// its exit would end, and marks it to restart once quiet (cosmic-gray, 2026-11-26: a
/// coordinator lost about 15 background subagents at each of four NIGHTLY installs).
#[tokio::test]
async fn a_restart_left_for_the_turn_end_waits_while_work_runs_below() {
    let dir = std::env::temp_dir().join(format!("acpmux-work-below-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.finish_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    let turn = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await
        })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    s.route_switch.store(true, Ordering::SeqCst);
    *s.work_below_since.lock().unwrap() = 1;
    let child = s.child.lock().await.clone().expect("the turn's agent");
    let _ = release.send(());
    let answer = tokio::time::timeout(WAIT, turn).await.unwrap().unwrap();
    assert!(answer.is_ok(), "{answer:?}");
    let kept = s.child.lock().await.clone();
    assert!(
        kept.is_some_and(|c| Arc::ptr_eq(&c, &child)),
        "the turn's end restarted an agent with work below it"
    );
    assert!(child.is_alive().await, "the turn's end ended an agent with work below it");
    assert!(s.respawn_when_quiet.load(Ordering::SeqCst), "not marked to restart once quiet");
    assert!(s.route_switch.load(Ordering::SeqCst), "a later quiet turn end no longer restarts it");
    *s.work_below_since.lock().unwrap() = 0;
    child.kill().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// What the old daemon writes once its shutdown is done can land after the next daemon read the
/// log (it lets go of `daemon.lock` before its process exits; Sol review of #28503), so it
/// writes nothing then: a turn whose answer came after is cut, and the next daemon continues it.
#[tokio::test]
async fn a_turn_answered_after_the_shutdown_writes_nothing_and_is_continued() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.finish_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let opts = PromptOptions { prompt_id: Some("p-late".to_owned()), ..PromptOptions::default() };
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    let turn = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    hub.shutdown_all_with_auto_resume(true).await;
    let _ = release.send(());
    let answer = tokio::time::timeout(WAIT, turn).await.unwrap().unwrap();
    assert!(answer.is_ok(), "{answer:?}");
    let late = records(&hub, &s, "turn_result");
    assert!(late.is_empty(), "the old daemon wrote after its shutdown: {late:?}");
    let started = records(&hub, &s, "turn_started");
    let cut = started.last().expect("the turn started")["turnId"].clone();
    let id = s.id.clone();
    drop(s);
    drop(hub);

    let hub = hub_in(&dir);
    let s = hub.resolve(&id).unwrap();
    hub.session_log(&s).await;
    let queued = records(&hub, &s, "queued");
    assert!(
        queued.iter().any(|m| m["promptId"] == "p-late~resume-1"),
        "the cut turn's continuation was not queued: {queued:?}"
    );
    // The next daemon settles the cut turn as of unknown outcome; nothing says it completed.
    let ends = records(&hub, &s, "turn_result");
    let completed = ends.iter().filter(|m| m["turnId"] == cut && m["status"] == "completed");
    assert_eq!(completed.count(), 0, "the cut turn reads completed: {ends:?}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Every path that ends an agent between turns (a route switch, an update's restart, an adopted
/// agent's `restart_unproven`) goes through `detach_child`, which leaves the agent a shutdown
/// handed to the next daemon alone, also when it was called before the shutdown began.
#[tokio::test]
async fn a_detach_after_a_handing_off_shutdown_leaves_the_kept_agent() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await.unwrap();
    let child = s.child.lock().await.clone().expect("the chat's agent");
    let held = s.child.lock().await;
    // A detach waits for the child lock, as one that began just before the shutdown would.
    let detach = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.detach_child(&s).await })
    };
    // The shutdown cannot reach this child: it keeps it for the next daemon.
    hub.shutdown_all().await;
    drop(held);
    tokio::time::timeout(WAIT, detach).await.unwrap().unwrap();
    let kept = s.child.lock().await.clone();
    assert!(kept.is_some_and(|c| Arc::ptr_eq(&c, &child)), "the detach took the kept agent");
    assert!(child.is_alive().await, "the detach killed the agent the shutdown kept");
    child.kill().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A turn of agent messages a restart cuts goes on in the next daemon with every message's words
/// (its `user_message` holds all that joined it, `restart_resume.rs`): the old daemon puts none of
/// them back in its queue, or the next one would run them twice (Sol review of #28503).
#[tokio::test]
async fn a_cut_turn_of_agent_messages_puts_none_of_them_back() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = queue_hub_in(&dir, json!({"FAKE_UNTIL_CANCEL_IN": "hang-here"}));
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let send = |text: &str, opts: PromptOptions| {
        let (hub, s) = (hub.clone(), s.clone());
        let blocks = vec![json!({"type": "text", "text": text})];
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    let busy = send("until-cancel", PromptOptions::default());
    until("the busy turn runs", || s.turn().is_some()).await;
    let from = |id: &str| PromptOptions {
        prompt_id: Some(id.to_owned()),
        agent: Some("lane-a".to_owned()),
        ..PromptOptions::default()
    };
    let a = send("from a, hang-here", from("p-a"));
    until("a waits", || s.queued() == 1).await;
    let b = send("from b", from("p-b"));
    until("b waits", || s.queued() == 2).await;
    hub.cancel(&s, crate::hub::stop_origin::StopOrigin::Person).await.unwrap();
    until("a's turn takes b", || s.queued() == 0 && s.turn().is_some_and(|t| t.prompt_id == "p-a"))
        .await;
    hub.shutdown_all().await;
    for task in [busy, a, b] {
        let _ = tokio::time::timeout(WAIT, task).await.unwrap().unwrap();
    }
    let queue: Vec<String> = s.queue.lock().unwrap().iter().map(|q| q.prompt_id.clone()).collect();
    assert!(queue.is_empty(), "the old daemon put the cut turn's messages back: {queue:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Quit Everything (`endAgents`) ends every turn in progress as cancelled, also one whose end was
/// under way and held past the shutdown's grace (Sol review of #28503): the shutdown found no turn
/// to take, and the held end lands after the seal. The log holds that turn's one end, cancelled,
/// and nothing retries it.
#[tokio::test]
async fn quit_everything_ends_a_turn_whose_end_was_under_way_as_cancelled() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.finish_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let opts = PromptOptions { prompt_id: Some("p-quit".to_owned()), ..PromptOptions::default() };
    let blocks = vec![json!({"type": "text", "text": "die-later: gone"})];
    let turn = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    hub.end_agents_at_shutdown(Default::default()).unwrap();
    hub.shutdown_all().await;
    let _ = release.send(());
    let _ = tokio::time::timeout(WAIT, turn).await.unwrap().unwrap();
    let ends = records(&hub, &s, "turn_result");
    assert_eq!(ends.len(), 1, "the turn's ends: {ends:?}");
    assert_eq!((&ends[0]["status"], &ends[0]["detail"]), (&json!("cancelled"), &json!("quit")));
    let retries = records(&hub, &s, "auto_resume_scheduled");
    assert!(retries.is_empty(), "a turn Quit Everything ended was retried: {retries:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// An answer that comes in while a restart's shutdown drains (its end under way when the
/// shutdown began, held a moment) is the turn's end: the old daemon writes it whole, the
/// shutdown hands nothing on, and the next daemon continues nothing (router review of #28503).
/// Never a handed-on turn with an end, nor one with half of one.
#[tokio::test]
async fn an_answer_that_lands_while_the_shutdown_drains_ends_the_turn_once() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.finish_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let opts = PromptOptions { prompt_id: Some("p-drain".to_owned()), ..PromptOptions::default() };
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    let turn = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    let mut shutdown = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.shutdown_all().await })
    };
    until("the shutdown began", || hub.shutting_down()).await;
    // The answer lands while the shutdown drains: a shutdown that does not wait for it is done
    // by now, one that does is still waiting.
    let _ = tokio::time::timeout(Duration::from_millis(500), &mut shutdown).await;
    let _ = release.send(());
    let answer = tokio::time::timeout(WAIT, turn).await.unwrap().unwrap();
    assert!(answer.is_ok(), "{answer:?}");
    let _ = tokio::time::timeout(WAIT, shutdown).await.unwrap();
    let ends = records(&hub, &s, "turn_result");
    let started = records(&hub, &s, "turn_started");
    let cut = started.last().expect("the turn started")["turnId"].clone();
    let id = s.id.clone();
    drop(s);
    drop(hub);

    let hub = hub_in(&dir);
    let s = hub.resolve(&id).unwrap();
    hub.session_log(&s).await;
    let mine: Vec<_> = ends.iter().filter(|m| m["turnId"] == cut).collect();
    assert_eq!(mine.len(), 1, "the turn's ends: {ends:?}");
    assert_eq!(mine[0]["status"], "completed", "{mine:?}");
    let queued = records(&hub, &s, "queued");
    assert!(
        !queued.iter().any(|m| m["promptId"] == "p-drain~resume-1"),
        "a turn that ended was continued: {queued:?}"
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Shutdown fences starts before waiting for the peer notice loop's final cache write. A start
/// admitted during that bounded drain would miss the shutdown session snapshot and leave its
/// agent behind in the old daemon.
#[tokio::test]
async fn a_start_during_notice_drain_is_refused_before_the_agent_can_outlive_shutdown() {
    let dir = std::env::temp_dir().join(format!("acpmux-shutdown-start-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let peer =
        crate::peer::Peer::new("builder", "ws://127.0.0.1:9", None, None, hub.peer_notices.clone());
    hub.peers.lock().unwrap().insert(peer.name.clone(), peer.clone());
    peer.cache_dirty_seq.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    hub.cache_test_write_started.store(false, std::sync::atomic::Ordering::SeqCst);
    hub.cache_test_write_delay_ms.store(500, std::sync::atomic::Ordering::SeqCst);

    let shutting = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.shutdown_all().await })
    };
    until("the final peer cache write started", || {
        hub.cache_test_write_started.load(std::sync::atomic::Ordering::Acquire)
    })
    .await;

    let request = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    assert!(
        hub.new_session(request).await.is_err(),
        "a session started while shutdown drained the notice loop"
    );
    tokio::time::timeout(WAIT, shutting).await.unwrap().unwrap();
    hub.cache_test_write_delay_ms.store(0, std::sync::atomic::Ordering::SeqCst);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A shutdown that meets a detach ending its agent waits for that end (router review of #28503):
/// the agent's kill takes up to its grace (`KILL_GRACE`), longer than the shutdown waits for the
/// child lock, and a shutdown that gave up counted the agent kept while the detach ended it.
#[tokio::test]
async fn a_shutdown_waits_for_a_detach_that_is_ending_its_agent() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = queue_hub_in(&dir, json!({"FAKE_IGNORE_TERM": "1"}));
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await.unwrap();
    let child = s.child.lock().await.clone().expect("the chat's agent");
    let detach = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.detach_child(&s).await })
    };
    until("the detach holds the child lock", || s.child.try_lock().is_err()).await;
    hub.shutdown_all().await;
    assert!(detach.is_finished(), "the shutdown went on while a detach ended the agent");
    assert!(!child.is_alive().await, "the detach did not end its agent");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A retry whose turn was cut before a shutdown began sets no wait once it began, however late
/// its task gets there (router review of #28503): a cut handed on is the next daemon's to
/// continue, Quit Everything continues nothing, and the wait is what the next daemon restores.
#[tokio::test]
async fn a_retry_set_after_a_shutdown_began_waits_for_nothing() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    hub.config.write().await.auto_resume_delays_ms = Some(vec![120_000]);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.retry_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let blocks = vec![json!({"type": "text", "text": "die-later: gone"})];
    let answer = hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await;
    assert!(answer.is_err(), "{answer:?}");
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    hub.end_agents_at_shutdown(Default::default()).unwrap();
    hub.shutdown_all().await;
    let _ = release.send(());
    until("the retry's task settled", || {
        hub.retry_row(&s, None).0.is_some() || !hub.continuation_pending(&s)
    })
    .await;
    let waits = hub.retry_row(&s, None).0;
    assert!(waits.is_none(), "a retry waits after the shutdown began: {waits:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Cloud chaos fault `daemon-restart-session-new` (staging, e0a62c8d7, probe 42356980295): the
/// daemon got SIGTERM while a chat's first prompt was checked against the folder-trust gate
/// (`server/trust_gate.rs`), the read found no answer, and the prompt was answered
/// `trust.pending`, which the CLI types as a non-retryable `agent_error`. The next daemon ran the
/// next prompt in that folder with no question. A trust check with no answer once the shutdown
/// began is no answer from the person: the prompt hears that the daemon restarts, and nothing
/// settles it, so the next daemon checks the folder again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_trust_check_with_no_answer_during_a_restart_answers_that_the_daemon_restarts() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let folder = dir.join("folder");
    std::fs::create_dir_all(&folder).unwrap();
    let hub = hub_in(&dir.join("store"));
    // Gate files nobody wrote: no folder has an answer.
    hub.set_trust_gate(Some(crate::trust::Paths {
        claude_json: dir.join("claude.json"),
        codex_config: dir.join("config.toml"),
        record: dir.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let req = NewRequest { cwd: Some(folder.clone()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let prompt = |id: &str| {
        let opts = PromptOptions {
            prompt_id: Some(id.to_owned()),
            trust_gate: true,
            ..Default::default()
        };
        let blocks = vec![json!({"type": "text", "text": "hello"})];
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    let refused_for = |id: &str| -> Vec<Value> {
        records(&hub, &s, "prompt_refused").into_iter().filter(|m| m["promptId"] == id).collect()
    };
    // The gate is on: before any shutdown, the folder's open question refuses the prompt.
    let before = tokio::time::timeout(WAIT, prompt("p-before")).await.unwrap().unwrap();
    let e = before.expect_err("a prompt in a folder with no answer was run");
    assert_eq!(e.data.as_ref().map(|d| d["reason"].clone()), Some(json!("trust.pending")));
    assert_eq!(refused_for("p-before").len(), 1);
    // The next prompt holds before its dispatch check; the shutdown begins there.
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let run = prompt("p-restart");
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    hub.begin_shutdown();
    release.send(()).unwrap();
    let answer = tokio::time::timeout(WAIT, run).await.expect("the prompt never ended").unwrap();
    let e = answer.expect_err("a prompt was run under the shutdown");
    assert_eq!(e.message, crate::hub::SHUTTING_DOWN, "{e:?}");
    // Not settled here: the next daemon's gate answers it.
    let refused = refused_for("p-restart");
    assert!(refused.is_empty(), "the shutdown's trust read refused the prompt: {refused:?}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Review finding (F1 of #37665): the dispatch check read the shutdown's flag, and a shutdown
/// that began after that read, before `prompt_refused` was written, still left the prompt
/// answered `trust.pending` and settled though the shutdown had begun. The check decides and
/// writes under the shutdown's lock, which the shutdown begins under (`start_shutdown`): the
/// refusal is written wholly before the shutdown began, or the prompt hears it restarts.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_shutdown_cannot_begin_between_the_trust_check_and_its_refusal() {
    let dir = std::env::temp_dir().join(format!("acpmux-handoff-{}", uuid::Uuid::now_v7()));
    let folder = dir.join("folder");
    std::fs::create_dir_all(&folder).unwrap();
    let hub = hub_in(&dir.join("store"));
    // Gate files nobody wrote: no folder has an answer.
    hub.set_trust_gate(Some(crate::trust::Paths {
        claude_json: dir.join("claude.json"),
        codex_config: dir.join("config.toml"),
        record: dir.join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let req = NewRequest { cwd: Some(folder.clone()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    // The prompt's refusal holds between its shutdown check and its write.
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel::<()>();
    *hub.refuse_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let run = {
        let opts =
            PromptOptions { prompt_id: Some("p".into()), trust_gate: true, ..Default::default() };
        let blocks = vec![json!({"type": "text", "text": "hello"})];
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.prompt_with(&s, blocks, "test", false, opts).await })
    };
    tokio::time::timeout(WAIT, arrived).await.expect("the refusal never reached its write").ok();
    // The shutdown begins now, from another thread, while the refusal holds before its write.
    let (began_tx, began) = std::sync::mpsc::channel();
    let shutting = {
        let hub = hub.clone();
        std::thread::spawn(move || {
            hub.begin_shutdown();
            let _ = began_tx.send(());
        })
    };
    let began_first = began.recv_timeout(Duration::from_secs(1)).is_ok();
    release.send(()).unwrap();
    let answer = tokio::time::timeout(WAIT, run).await.expect("the prompt never ended").unwrap();
    shutting.join().unwrap();
    assert!(!began_first, "the shutdown began between the trust check and its refusal's write");
    // Checked before the shutdown began: the refusal is the folder's, written before it.
    let e = answer.expect_err("a prompt in a folder with no answer was run");
    assert_eq!(e.data.as_ref().map(|d| d["reason"].clone()), Some(json!("trust.pending")));
    let refused: Vec<Value> =
        records(&hub, &s, "prompt_refused").into_iter().filter(|m| m["promptId"] == "p").collect();
    assert_eq!(refused.len(), 1, "{refused:?}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A stop while a peer cache write does not finish (a disk that does not answer) waits for the
/// notice loop's final save at most its bound (2 s, `wait_peer_notice_loop`), so an update's
/// handoff, which waits for this daemon to stop, is not held by it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_during_a_cache_write_that_does_not_finish_ends_within_its_bound() {
    let dir = std::env::temp_dir().join(format!("acpmux-shutdown-slow-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let peer =
        crate::peer::Peer::new("builder", "ws://127.0.0.1:9", None, None, hub.peer_notices.clone());
    hub.peers.lock().unwrap().insert(peer.name.clone(), peer.clone());
    peer.cache_dirty_seq.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    hub.cache_test_write_started.store(false, std::sync::atomic::Ordering::SeqCst);
    hub.cache_test_write_delay_ms.store(8_000, std::sync::atomic::Ordering::SeqCst);
    let started = tokio::time::Instant::now();
    let shutting = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.shutdown_all().await })
    };
    until("the final peer cache write started", || {
        hub.cache_test_write_started.load(std::sync::atomic::Ordering::Acquire)
    })
    .await;
    tokio::time::timeout(Duration::from_secs(6), shutting)
        .await
        .expect("the stop waited on a cache write that does not finish")
        .unwrap();
    let took = started.elapsed();
    assert!(took < Duration::from_secs(6), "the stop took {took:?}");
    hub.cache_test_write_delay_ms.store(0, std::sync::atomic::Ordering::SeqCst);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A handover with many peers: the shutdown stops every peer at once, and each one's last-known
/// sessions are saved once more. Those saves ran one after another on the notice loop, so with
/// forty peers on Leo's NIGHTLY Mac every handover waited out the agents' whole budget ("agents
/// did not stop within 1s") with its socket dark. They run at once now: eight peers whose save
/// takes 150 ms each cost the shutdown about one save, not eight, and every one is written.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_handover_saves_every_peers_cache_at_once() {
    const PEERS: u64 = 8;
    let dir = std::env::temp_dir().join(format!("acpmux-shutdown-peers-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    for n in 0..PEERS {
        let peer = crate::peer::Peer::new(
            &format!("builder-{n}"),
            "ws://127.0.0.1:9",
            None,
            None,
            hub.peer_notices.clone(),
        );
        hub.peers.lock().unwrap().insert(peer.name.clone(), peer.clone());
        peer.cache_dirty_seq.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
    let writes = hub.cache_test_writes.load(std::sync::atomic::Ordering::SeqCst);
    hub.cache_test_write_delay_ms.store(150, std::sync::atomic::Ordering::SeqCst);
    let started = tokio::time::Instant::now();
    hub.shutdown_all().await;
    let took = started.elapsed();
    eprintln!("a_handover_saves_every_peers_cache_at_once: {PEERS} peer saves took {took:?}");
    hub.cache_test_write_delay_ms.store(0, std::sync::atomic::Ordering::SeqCst);
    let wrote = hub.cache_test_writes.load(std::sync::atomic::Ordering::SeqCst) - writes;
    assert!(wrote >= PEERS, "{wrote} of {PEERS} peers' last saves ran");
    assert!(took < Duration::from_millis(700), "the shutdown took {took:?} for {PEERS} saves");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Twenty-two hub tasks once ignored cancellation and serialized Restart to Update behind their
/// remote work. The owner aborts all of them at one absolute one-second deadline, so a peer count
/// cannot turn the handoff into one wait per task.
#[tokio::test(start_paused = true)]
async fn hub_tasks_that_ignore_cancellation_are_cut_at_one_shared_deadline() {
    let dir = std::env::temp_dir().join(format!("acpmux-shutdown-bound-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    for _ in 0..22 {
        hub.scope.spawn_named("shutdown-stubborn", std::future::pending::<()>());
    }
    hub.begin_shutdown();
    let started = tokio::time::Instant::now();
    let reports = hub.close_owned_tasks().await;
    assert!(started.elapsed() <= super::shutdown::OWNED_TASKS_CLOSE);
    let report = reports.iter().find(|report| report.owner == "acpmux hub").expect("hub report");
    assert_eq!(report.still_running.len(), 22, "{report}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A blocking store seal must not prevent the runtime from enforcing the handoff deadline;
/// the worker still fences late writes and drains the audit once its disk is released.
#[tokio::test]
async fn handoff_persistence_does_not_block_the_runtime_and_still_seals_the_store() {
    use crate::store::{EventRecord, SessionMeta, Store};

    struct HeldSeal {
        inner: Box<dyn Store>,
        entered: Arc<Notify>,
        release: StdMutex<std::sync::mpsc::Receiver<()>>,
    }
    impl Store for HeldSeal {
        fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
            self.inner.list()
        }
        fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
            self.inner.load(id)
        }
        fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
            self.inner.save(meta)
        }
        fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
            self.inner.append(id, record)
        }
        fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
            self.inner.events(id, after, limit)
        }
        fn delete(&self, id: &str) -> anyhow::Result<()> {
            self.inner.delete(id)
        }
        fn seal(&self) {
            self.entered.notify_one();
            let _ = self.release.lock().unwrap().recv_timeout(Duration::from_secs(2));
            self.inner.seal();
        }
        fn flush(&self) -> anyhow::Result<()> {
            self.inner.flush()
        }
        fn audit_dir(&self) -> Option<PathBuf> {
            self.inner.audit_dir()
        }
        fn peer_cache_dir(&self) -> Option<PathBuf> {
            self.inner.peer_cache_dir()
        }
    }

    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let config = Config::default();
    let store = crate::store::open(&config.store, dir.path()).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "kept", "name": "kept",
        "harness": "fake", "family": "fake", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1, "lastSeq": 0
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let record = EventRecord {
        seq: 1,
        at: 1,
        dir: "mux".into(),
        kind: "queued".into(),
        msg: json!({"text": "kept across shutdown"}),
        host_seq: None,
    };
    store.append("kept", &record).unwrap();
    let entered = Arc::new(Notify::new());
    let (release, released) = std::sync::mpsc::channel();
    let hub = Hub::new(
        config,
        Box::new(HeldSeal {
            inner: store,
            entered: entered.clone(),
            release: StdMutex::new(released),
        }),
    );
    hub.audit.record(json!({"at": 1, "sessionId": "kept", "kind": "approval",
        "decision": {"kind": "allow"}, "answeredBy": {"person": true}}));
    // An async loader was cancelled while its blocking worker still owned a chat's
    // restore. Its recovered record must land before persistence seals the store.
    let (restoring, restore_started) = tokio::sync::oneshot::channel();
    let (finish_restore, restore_released) = std::sync::mpsc::channel();
    let restored = {
        let hub = hub.clone();
        let mut recovered = record.clone();
        recovered.seq = 2;
        tokio::task::spawn_blocking(move || {
            let session = hub.sessions().into_iter().find(|s| s.id == "kept").unwrap();
            let _loading = session.log_load.lock().unwrap();
            let _ = restoring.send(());
            restore_released.recv_timeout(Duration::from_secs(2)).unwrap();
            hub.store.append("kept", &recovered).unwrap();
        })
    };
    restore_started.await.unwrap();
    hub.begin_shutdown();
    let deadline = tokio::time::Instant::now() + Duration::from_millis(100);
    let mut persistence = tokio::spawn(hub.clone().persist_for_handoff(deadline));
    let sealed_early =
        tokio::time::timeout(Duration::from_millis(30), entered.notified()).await.is_ok();
    let _ = finish_restore.send(());
    restored.await.unwrap();
    assert!(!sealed_early, "the store sealed ahead of an in-flight log restore");
    tokio::time::timeout(Duration::from_secs(3), entered.notified()).await.unwrap();
    let started = std::time::Instant::now();
    let timed_out = tokio::time::timeout_at(deadline, &mut persistence).await.is_err();
    let elapsed = started.elapsed();
    let _ = release.send(());
    assert!(timed_out, "the held seal should still be running");
    assert!(elapsed < Duration::from_secs(1), "the seal blocked the runtime for {elapsed:?}");
    tokio::time::timeout(Duration::from_secs(5), persistence).await.unwrap().unwrap();
    assert!(hub.store.append("kept", &record).is_err(), "late writes were not fenced");
    assert_eq!(hub.audit.all().unwrap().len(), 1, "shutdown lost the pending approval");
    let reopened = crate::store::open(&Default::default(), dir.path()).unwrap();
    assert_eq!(reopened.events("kept", 0, 10).unwrap().len(), 2);
    reopened.seal();
}

/// The daemon cuts its session cleanup at its deadline, which can drop an agent's terminate
/// inside its grace, after the SIGTERM and before the SIGKILL (Codex review of #42296). An agent
/// that ignores SIGTERM still gets its SIGKILL then, not a life past the daemon.
#[cfg(unix)]
#[tokio::test]
async fn a_cut_terminate_still_kills_an_agent_that_ignores_sigterm() {
    let dir = std::env::temp_dir().join(format!("acpmux-cut-kill-{}", uuid::Uuid::now_v7()));
    let hub = queue_hub_in(&dir, json!({"FAKE_IGNORE_TERM": "1"}));
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await.unwrap();
    let child = s.child.lock().await.clone().expect("the chat's agent");
    let grace = super::shutdown::SHUTDOWN_GRACE;
    let cut = tokio::time::timeout(Duration::from_millis(300), child.terminate(grace)).await;
    assert!(cut.is_err(), "the agent that ignores SIGTERM ended inside the cut");
    let group = child.pid.expect("a direct agent's pid") as i32;
    until_group_gone(group, "the agent's group outlived its cut terminate").await;
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Waits, bounded by `WAIT`, for every process of the agent's group `group` to be gone (no
/// signal reaches the group): the agent's own process, and any it started under it. A killed
/// agent stays in its group as a zombie until its exit watcher reaps it, and that watcher reaps
/// only after the agent's stdout closes and its stderr drains (up to `STDERR_DRAIN`, a second),
/// so a one-second bound here failed under a loaded full suite with the SIGKILL already sent.
/// Nothing else kills the group inside the wait, so it still proves the agent's end.
#[cfg(unix)]
async fn until_group_gone(group: i32, what: &str) {
    let by = tokio::time::Instant::now() + WAIT;
    loop {
        let gone = unsafe { libc::killpg(group, 0) } != 0
            && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
        if gone {
            return;
        }
        assert!(tokio::time::Instant::now() < by, "{what}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Quit Everything's ends do not wait behind the peer notice loop's last cache write, which may
/// take its whole bound (`OWNED_TASKS_CLOSE`), longer than the daemon's 750 ms restart cutoff:
/// a cleanup cut there sent no agent its end (Codex review of #42296). On the daemon's
/// multi-thread runtime, as the cache write blocks its thread.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quit_everything_ends_its_agents_beside_a_slow_peer_cache_write() {
    let dir = std::env::temp_dir().join(format!("acpmux-quit-peer-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await.unwrap();
    let child = s.child.lock().await.clone().expect("the chat's agent");
    let peer =
        crate::peer::Peer::new("builder", "ws://127.0.0.1:9", None, None, hub.peer_notices.clone());
    hub.peers.lock().unwrap().insert(peer.name.clone(), peer.clone());
    peer.cache_dirty_seq.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    hub.cache_test_write_delay_ms.store(1_500, std::sync::atomic::Ordering::SeqCst);
    hub.end_agents_at_shutdown(Default::default()).unwrap();
    // The daemon's restart cutoff: SHUTDOWN_BUDGET less the writers' 250 ms.
    let _ = tokio::time::timeout(Duration::from_millis(750), hub.shutdown_for_handoff(false)).await;
    let group = child.pid.expect("a direct agent's pid") as i32;
    until_group_gone(group, "Quit Everything left its agent running").await;
    hub.cache_test_write_delay_ms.store(0, std::sync::atomic::Ordering::SeqCst);
    let _ = std::fs::remove_dir_all(&dir);
}
