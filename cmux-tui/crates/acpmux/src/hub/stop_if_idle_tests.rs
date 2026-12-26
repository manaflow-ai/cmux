//! `session stop --if-idle [--expect-revision REV]` (`stop_if_idle.rs`): a turn admitted just
//! before the stop is refused and runs on, a stale revision is refused, an idle session at the
//! expected revision stops, and a stop without `--if-idle` stops as before.

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

/// A hub with one open chat on the stand-in agent.
async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

fn prompt(
    hub: &Arc<Hub>,
    s: &Arc<Session>,
    text: &str,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let (hub, s) = (hub.clone(), s.clone());
    let blocks = vec![json!({"type": "text", "text": text})];
    tokio::spawn(async move { hub.prompt(&s, blocks, "test", false).await })
}

fn reason(e: &RpcError) -> (Value, Value) {
    let data = e.data.clone().unwrap_or_default();
    (data["reason"].clone(), data["busyWith"].clone())
}

fn closed(s: &Session) -> bool {
    s.status() == SessionStatus::Closed
}

/// A prompt that took the turn lock (admitted) but has no turn showing yet: the conditional stop
/// is refused as busy, and the prompt's turn runs to its end on a session that stays open.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_turn_admitted_just_before_the_stop_is_refused_and_runs_on() {
    let (hub, s) = chat().await;
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.prompt_start_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let run = prompt(&hub, &s, "admitted before the stop");
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    assert!(s.turn().is_none(), "the stop must come before the turn is installed");
    let before = Hub::revision(&s);
    let e = hub
        .stop(&s, false, StopCondition { if_idle: true, expect_revision: Some(before) })
        .await
        .expect_err("an admitted prompt's session was stopped");
    assert_eq!(e.code, NOT_IDLE_CODE, "{e:?}");
    assert_eq!(reason(&e), (json!(BUSY), json!("turn")), "{e:?}");
    assert_eq!(e.data.as_ref().unwrap()["revision"], json!(before), "{e:?}");
    assert!(!closed(&s), "a refused stop closed the session");
    release.send(()).unwrap();
    let answer = tokio::time::timeout(WAIT, run).await.unwrap().unwrap().unwrap();
    assert_eq!(answer["stopReason"], "end_turn", "the admitted turn was cut: {answer}");
    // Once the turn ended the session is idle, and a stop at its new revision closes it.
    let now = Hub::revision(&s);
    assert!(now > before, "the turn moved no revision ({before} -> {now})");
    hub.stop(&s, false, StopCondition { if_idle: true, expect_revision: Some(now) }).await.unwrap();
    assert!(closed(&s));
}

/// A running turn makes the conditional stop refuse too, and is not cancelled by it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_running_turn_is_refused_as_busy() {
    let (hub, s) = chat().await;
    let run = prompt(&hub, &s, "slow");
    let opened = async {
        while s.turn().is_none() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(WAIT, opened).await.expect("the turn opens");
    let e = hub
        .stop(&s, false, StopCondition { if_idle: true, expect_revision: None })
        .await
        .expect_err("a running turn's session was stopped");
    assert_eq!(reason(&e), (json!(BUSY), json!("turn")), "{e:?}");
    let answer = tokio::time::timeout(WAIT, run).await.unwrap().unwrap().unwrap();
    assert_eq!(answer["stopReason"], "end_turn", "the running turn was cut: {answer}");
    assert!(!closed(&s));
}

/// A revision read before a turn ran is stale: the stop is refused as `revision_moved` with the
/// current revision, and the session stays open.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stale_revision_is_refused() {
    let (hub, s) = chat().await;
    let read = Hub::revision(&s);
    let answer = tokio::time::timeout(WAIT, prompt(&hub, &s, "hello")).await.unwrap().unwrap();
    assert_eq!(answer.unwrap()["stopReason"], "end_turn");
    let now = Hub::revision(&s);
    assert!(now > read);
    let e = hub
        .stop(&s, false, StopCondition { if_idle: true, expect_revision: Some(read) })
        .await
        .expect_err("a stale revision stopped the session");
    assert_eq!(e.code, NOT_IDLE_CODE, "{e:?}");
    assert_eq!(reason(&e), (json!(REVISION_MOVED), Value::Null), "{e:?}");
    assert_eq!(e.data.as_ref().unwrap()["revision"], json!(now), "{e:?}");
    assert!(!closed(&s), "a refused stop closed the session");
}

/// An idle session at the expected revision stops, with or without a revision to check.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_idle_session_at_the_expected_revision_stops() {
    let (hub, s) = chat().await;
    let answer = tokio::time::timeout(WAIT, prompt(&hub, &s, "hello")).await.unwrap().unwrap();
    assert_eq!(answer.unwrap()["stopReason"], "end_turn");
    let rev = Hub::revision(&s);
    hub.stop(&s, false, StopCondition { if_idle: true, expect_revision: Some(rev) }).await.unwrap();
    assert!(closed(&s));
    assert!(s.child.lock().await.is_none(), "the agent outlived the stop");

    let (hub, s) = chat().await;
    hub.stop(&s, false, StopCondition { if_idle: true, expect_revision: None }).await.unwrap();
    assert!(closed(&s));
}

/// Without `ifIdle` the stop is the plain one: it ends a running turn, as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_without_if_idle_stops_a_busy_session_as_before() {
    let (hub, s) = chat().await;
    let run = prompt(&hub, &s, "until-cancel");
    let opened = async {
        while s.turn().is_none() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(WAIT, opened).await.expect("the turn opens");
    hub.stop(&s, false, StopCondition::default()).await.unwrap();
    assert!(closed(&s));
    let _ = tokio::time::timeout(WAIT, run).await.expect("the stopped turn answers");
}

/// Work the daemon sees outside a turn of its own makes the session busy too: a turn the harness
/// started itself, a background process its harness runs, and a Claude conversation with turns
/// but none stored. Each is refused and the session stays open; once it is gone the stop runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn work_outside_an_acpmux_turn_is_refused_as_busy() {
    let if_idle = StopCondition { if_idle: true, expect_revision: None };
    let refused = |e: RpcError| reason(&e).1;

    let (hub, s) = chat().await;
    // Claude Code's own turn, from its `system/init` to its `result` (`tap.rs`).
    s.harness_turn.store(true, Ordering::SeqCst);
    let e = hub.stop(&s, false, if_idle).await.expect_err("a harness turn's session was stopped");
    assert_eq!(refused(e), json!("turn"));
    assert!(!closed(&s));
    s.harness_turn.store(false, Ordering::SeqCst);

    // A shell the harness runs in the background (`processes.rs`).
    let update = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {"sessionUpdate": "background_task_update", "toolCallId": "bg", "taskId": "bg", "state": "running", "command": "serve"}}});
    let rec = hub.append(&s, "in", "background_task_update", update);
    hub.note_process(&s, &rec, None);
    assert!(hub.any_process_running(&s), "the stand-in process does not run");
    let e = hub.stop(&s, false, if_idle).await.expect_err("a running process was ended");
    assert_eq!(refused(e), json!("process"));
    assert!(!closed(&s));

    let (hub, s) = chat().await;
    {
        let mut m = s.meta.lock().unwrap();
        m.claude_unstored = true;
        m.claude_unstored_work = true;
        m.turn_count = 1;
    }
    let e = hub.stop(&s, false, if_idle).await.expect_err("an unstored conversation was stopped");
    assert_eq!(refused(e), json!("unstored"));
    assert!(!closed(&s));
    s.meta.lock().unwrap().claude_unstored = false;
    hub.stop(&s, false, if_idle).await.unwrap();
    assert!(closed(&s));
}

/// A hand-off to a terminal with the person's word that background work may end
/// (`release_to_watch.rs`, `stopsBackground`) is held by everything but that work: a process the
/// harness runs in the background alone does not hold it, a turn still does.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn background_work_alone_does_not_hold_a_hand_off_that_may_end_it() {
    let (hub, s) = chat().await;
    assert_eq!(hub.busy_with(&s), None);
    // A shell the harness runs in the background (`processes.rs`).
    let update = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "own", "update": {"sessionUpdate": "background_task_update", "toolCallId": "bg", "taskId": "bg", "state": "running", "command": "serve"}}});
    let rec = hub.append(&s, "in", "background_task_update", update);
    hub.note_process(&s, &rec, None);
    assert_eq!(hub.busy_with(&s), Some("process"));
    assert_eq!(hub.busy_beyond_background(&s), None);
    s.harness_turn.store(true, Ordering::SeqCst);
    assert_eq!(hub.busy_beyond_background(&s), Some("turn"));
}

/// A chat flagged unstored whose conversation Claude did store after all stops: the conditional
/// stop confirms the store itself. Red on the base: only the idle pass cleared the flags, and only
/// for a session with a live child, so an unloaded chat refused every `--if-idle` stop as
/// `unstored` (the session closer could not close it). One never stored still refuses.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unstored_chat_claude_stored_after_all_stops() {
    use crate::config::{Config, StoreMode};
    const CHAT: &str = "0199a1b2-0000-7000-8000-00000000c1a2";
    let if_idle = StopCondition { if_idle: true, expect_revision: None };
    let root = std::env::temp_dir().join(format!("acpmux-stop-stored-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let cwd = root.join("work");
    std::fs::create_dir_all(&cwd).unwrap();
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake], "env": {"CLAUDE_CONFIG_DIR": root}}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(cwd.clone()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    {
        let mut m = s.meta.lock().unwrap();
        m.agent_session_id = Some(CHAT.into());
        m.claude_unstored = true;
        m.claude_unstored_work = true;
        m.turn_count = 1;
    }
    let e =
        hub.stop(&s, false, if_idle).await.expect_err("a conversation never stored was stopped");
    assert_eq!(reason(&e).1, json!("unstored"));
    assert!(!closed(&s));

    let dir = root.join("projects").join(crate::adopt::project_dir_name(&cwd));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(format!("{CHAT}.jsonl")), "{\"type\":\"user\"}\n").unwrap();
    hub.stop(&s, false, if_idle).await.expect("a stored conversation was refused");
    assert!(closed(&s));
    assert!(!s.meta().claude_unstored, "the store has it");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// An agent-side failure no automatic continuation picks up (a 503 would be continued first,
/// `auto_resume.rs`; once that gives up, its turn ends the same way).
const ERR: &str = "the agent failed this prompt";

/// An unstored conversation after one failed turn of `text`: what its end marks.
async fn unstored_after(text: &str) -> (Arc<Hub>, Arc<Session>) {
    let (hub, s) = chat().await;
    s.meta.lock().unwrap().claude_unstored = true;
    let e = prompt(&hub, &s, text).await.unwrap().expect_err("the turn did not fail");
    assert!(e.message.contains(ERR), "{}", e.message);
    let m = s.meta();
    assert!(m.claude_unstored, "a failed turn cleared the unstored mark");
    assert!(m.turn_count > 0);
    (hub, s)
}

/// cmux#48917: a Claude chat whose restarted conversation only got agent errors (a 503, no
/// output) is not kept from `--if-idle` or hibernation: waking it starts the same fresh
/// conversation its restart did. A failed turn whose agent did work keeps the refusal, and a
/// streamed copy of the error is not work.
#[tokio::test]
async fn an_unstored_conversation_is_kept_only_when_its_agent_did_work() {
    let if_idle = StopCondition { if_idle: true, expect_revision: None };
    let refused = |e: RpcError| reason(&e).1;
    let err = ERR;

    for no_work in [format!("fail: {err}"), format!("echo-fail: {err}")] {
        let (hub, s) = unstored_after(&no_work).await;
        assert!(!s.meta().claude_unstored_work, "{no_work}: an error-only turn counted as work");
        assert!(hub.idle_eligible(&s), "{no_work}: an error-only unstored chat kept awake");
        hub.stop(&s, false, if_idle).await.expect("an error-only unstored chat was refused");
        assert!(closed(&s));
    }

    let (hub, s) = unstored_after(&format!("work-then-fail: {err}")).await;
    assert!(s.meta().claude_unstored_work, "a turn that called a tool did no work");
    assert!(!hub.idle_eligible(&s), "an unstored chat whose agent worked went idle");
    let e = hub.stop(&s, false, if_idle).await.expect_err("an unstored chat with work was stopped");
    assert_eq!(refused(e), json!("unstored"));
    assert!(!closed(&s));
    // A later error-only turn keeps the work its conversation did.
    let _ = prompt(&hub, &s, &format!("fail: {err}")).await.unwrap();
    assert!(s.meta().claude_unstored_work, "an error-only turn forgot the conversation's work");
    // A turn that ends Ok stores the conversation: both marks go.
    prompt(&hub, &s, "hello").await.unwrap().expect("the turn failed");
    let m = s.meta();
    assert!(!m.claude_unstored && !m.claude_unstored_work);
    hub.stop(&s, false, if_idle).await.unwrap();
    assert!(closed(&s));
}

/// A chat out of usage, whose only work is a rate-limit continuation waiting for the reset, is
/// idle to the conditional stop: it stops, and its continuation with it. A continuation that
/// waits for anything else still makes it busy, and so does the rate-limit one to a release to
/// the terminal (`busy_with`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_out_of_usage_waiting_for_the_reset_stops() {
    use crate::protocol::session::RetryReason;
    let if_idle = StopCondition { if_idle: true, expect_revision: None };
    let reset = now_ms() + 3_600_000;

    let (hub, s) = chat().await;
    hub.wait_to_continue_for_test(&s, "cut", reset, RetryReason::Capacity);
    let e = hub.stop(&s, false, if_idle).await.expect_err("a capacity retry's session was stopped");
    assert_eq!(reason(&e), (json!(BUSY), json!("turn")), "{e:?}");
    assert!(!closed(&s));

    let (hub, s) = chat().await;
    hub.wait_to_continue_for_test(&s, "cut", reset, RetryReason::RateLimit);
    assert!(s.rate_hold.limited());
    assert!(hub.continuation_pending(&s));
    assert_eq!(hub.busy_with(&s), Some("turn"), "a release waits for the continuation");
    let rev = Hub::revision(&s);
    hub.stop(&s, false, StopCondition { if_idle: true, expect_revision: Some(rev) })
        .await
        .expect("a chat out of usage is idle");
    assert!(closed(&s));
    assert!(!hub.continuation_pending(&s), "the stop left its continuation waiting");
}

#[test]
fn the_condition_reads_from_the_request() {
    let read = |v: Value| StopCondition::from_params(&v);
    assert_eq!(read(json!({"sessionId": "s"})).unwrap(), StopCondition::default());
    assert_eq!(
        read(json!({"ifIdle": true, "expectRevision": 7})).unwrap(),
        StopCondition { if_idle: true, expect_revision: Some(7) }
    );
    assert_eq!(
        read(json!({"ifIdle": true})).unwrap(),
        StopCondition { if_idle: true, expect_revision: None }
    );
    assert!(read(json!({"expectRevision": 7})).is_err(), "a revision without ifIdle");
    assert!(read(json!({"ifIdle": true, "expectRevision": -1})).is_err());
    assert!(read(json!({"ifIdle": "yes"})).is_err());
    assert!(StopCondition::asked(&json!({"ifIdle": true})));
    assert!(StopCondition::asked(&json!({"expectRevision": 3})));
    assert!(!StopCondition::asked(&json!({"ifIdle": false, "purge": true})));
    assert!(!StopCondition::asked(&json!({"ifIdle": null, "expectRevision": null})));
    // A malformed condition is never forwarded to a peer as a plain stop.
    assert!(StopCondition::asked(&json!({"ifIdle": "yes"})));
    assert!(StopCondition::asked(&json!({"ifIdle": 1})));
    assert!(StopCondition::asked(&json!({"expectRevision": "7"})));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_text_interrupt_without_a_host_ordering_fence_fails_closed() {
    let (hub, s) = chat().await;
    let before = Hub::revision(&s);
    let epoch = s.cancels.load(std::sync::atomic::Ordering::SeqCst);
    let run = prompt(&hub, &s, "ticking:10:70");
    tokio::time::timeout(WAIT, async {
        while s.turn().is_none() || Hub::revision(&s) <= before + 1 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(hub.interrupt_text(&s, before).await.is_err());
    assert!(!run.is_finished());
    assert!(hub.interrupt_text(&s, Hub::revision(&s)).await.is_err());
    let answer = tokio::time::timeout(WAIT, run).await.unwrap().unwrap().unwrap();
    assert_eq!(answer["stopReason"], "end_turn", "{answer}");
    assert!(!closed(&s));
    assert_eq!(
        s.cancels.load(std::sync::atomic::Ordering::SeqCst),
        epoch,
        "a yield must not withdraw a pending steer"
    );
    assert!(hub.interrupt_text(&s, Hub::revision(&s)).await.is_err());
    let follow = prompt(&hub, &s, "hello").await.unwrap().unwrap();
    assert_eq!(follow["stopReason"], "end_turn");
    hub.kill(&s, true).await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_text_interrupt_refuses_the_current_revision_of_a_quiet_command() {
    let (hub, s) = chat().await;
    let run = prompt(&hub, &s, "tool-hang");
    tokio::time::timeout(WAIT, async {
        while !s.turn().is_some_and(|t| t.doing.tool_in_flight()) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let before = s.cancels.load(std::sync::atomic::Ordering::SeqCst);
    let result = hub.interrupt_text(&s, Hub::revision(&s)).await;
    assert!(result.is_err());
    assert_eq!(s.cancels.load(std::sync::atomic::Ordering::SeqCst), before);
    assert!(!run.is_finished());
    hub.kill(&s, true).await.unwrap();
    let _ = tokio::time::timeout(WAIT, run).await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn text_takeover_refuses_a_visible_unwritten_prompt_on_a_warm_agent() {
    let (hub, s) = chat().await;
    prompt(&hub, &s, "hello").await.unwrap().unwrap();
    let (shown, showing) = tokio::sync::oneshot::channel();
    let (release, released) = tokio::sync::oneshot::channel();
    *hub.turn_shown_seam.lock().unwrap() = Some((shown, released));
    let run = prompt(&hub, &s, "hello");
    tokio::time::timeout(WAIT, showing).await.unwrap().unwrap();
    let turn = s.turn().unwrap();
    let count = s.cancels.load(std::sync::atomic::Ordering::SeqCst);
    let result = hub.interrupt_text(&s, Hub::revision(&s)).await;
    release.send(()).unwrap();
    assert!(result.is_err(), "{}", turn.turn_id);
    assert_eq!(s.cancels.load(std::sync::atomic::Ordering::SeqCst), count);
    assert_eq!(run.await.unwrap().unwrap()["stopReason"], "end_turn");
    hub.kill(&s, true).await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn text_takeover_refuses_incomplete_replay_and_a_tool_waiting_for_publication() {
    use std::sync::atomic::Ordering::SeqCst;
    let (hub, s) = chat().await;
    let run = prompt(&hub, &s, "ticking:60:500");
    tokio::time::timeout(WAIT, async {
        while !s.turn().is_some_and(|t| {
            t.accepted
                && t.turn_seq != 0
                && Hub::revision(&s) > t.turn_seq
                && s.stalled_counted.lock().unwrap().as_ref() == Some(&t.turn_id)
        }) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let count = s.cancels.load(SeqCst);
    let clear = || {
        Hub::text_tools_clear(
            &s.open_tools.lock().unwrap(),
            &s.unclosed_tools.lock().unwrap(),
            s.turn().unwrap().turn_seq,
        )
    };
    assert!(clear());
    let adopting = s.spawn_lock.lock().await;
    let held = hub.interrupt_text(&s, Hub::revision(&s)).await;
    drop(adopting);
    // An update tapped after the recovery fold and before the turn
    // was installed is absent from both of the restored tool sets.
    let revision = Hub::revision(&s);
    s.unclosed_tools.lock().unwrap().insert("after-fold".to_owned(), revision);
    assert!(s.open_tools.lock().unwrap().is_empty());
    assert!(!s.turn().unwrap().doing.tool_in_flight());
    assert!(!clear(), "the recovery gap alone must block a yield");
    let replay = hub.interrupt_text(&s, Hub::revision(&s)).await;
    assert!(replay.is_err(), "interrupted the post-fold command");
    s.unclosed_tools.lock().unwrap().remove("after-fold");
    assert!(clear());
    // At the same point as the agent reader in tap, before append and
    // before the inbound loop has updated TurnInfo.
    hub.note_tool_update(&s,&json!({"sessionUpdate":"tool_call","toolCallId":"prelog","kind":"execute","status":"in_progress"}));
    assert!(s.open_tools.lock().unwrap().contains("prelog"));
    assert!(!s.turn().unwrap().doing.tool_in_flight());
    assert!(!clear(), "a tapped command alone must block a yield");
    let unread = hub.interrupt_text(&s, Hub::revision(&s)).await;
    assert!(held.is_err() && replay.is_err() && unread.is_err(), "{held:?} {replay:?} {unread:?}");
    assert_eq!(s.cancels.load(SeqCst), count);
    assert!(s.stopping.lock().unwrap().is_none());
    assert!(s.stop_cause.lock().unwrap().is_none());
    hub.kill(&s, true).await.unwrap();
    let _ = tokio::time::timeout(WAIT, run).await.unwrap();
}

#[tokio::test]
async fn a_text_interrupt_does_not_claim_that_claude_persisted_a_disconnect() {
    use crate::hub::stop_cause::{StopCause, note_interrupt};
    let (hub, s) = chat().await;
    {
        let mut meta = s.meta.lock().unwrap();
        meta.claude_unstored = true;
        meta.claude_unstored_work = true;
    }
    let run = prompt(&hub, &s, "net-fail-on-cancel");
    tokio::time::timeout(WAIT, async {
        loop {
            if s.child.lock().await.as_ref().is_some()
                && let Some(turn) = s.turn()
                && turn.turn_seq > 0
                && Hub::revision(&s) > turn.turn_seq + 1
            {
                note_interrupt(&s, &turn.turn_id, StopCause::TextYield);
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let child = s.child.lock().await.clone().unwrap();
    let sid = s.meta().agent_session_id.unwrap();
    let _ = child.notify("session/cancel", json!({"sessionId":sid})).await;
    let answer = tokio::time::timeout(WAIT, run).await.unwrap().unwrap().unwrap();
    let meta = s.meta();
    hub.shutdown_all().await;
    assert_eq!(answer.get("stopReason"), Some(&json!("cancelled")));
    assert!(
        meta.claude_unstored && meta.claude_unstored_work,
        "disconnect was treated as a stored turn"
    );
}
