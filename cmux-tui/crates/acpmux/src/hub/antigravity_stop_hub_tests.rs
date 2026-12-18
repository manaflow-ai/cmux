//! An Antigravity chat's interrupt reaches only its main agent on both of acpmux's own paths:
//! the person's Stop (`cancel.rs`) and the end of a turn acpmux reads as stalled
//! (`stalled_turn.rs`), with a stand-in agy (`tests/fake_agy.py`) that serves the language
//! server's cancel and records every cancel it gets. An agy acpmux cannot reach that way still
//! gets `session/cancel`, as before.

use super::super::super::*;
use std::path::{Path, PathBuf};
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(40);

/// The one log folder every stand-in agy of this process writes to; each names its own pid.
fn logs() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-fake-agy-logs-{}", std::process::id()));
    let mut seam = super::AGY_LOGS_FOR_TEST.lock().unwrap();
    seam.get_or_insert_with(|| dir.clone());
    dir
}

/// A hub with one open chat on a stand-in agy, and the file its cancels are recorded in.
async fn chat(reachable: bool) -> (Arc<Hub>, Arc<Session>, tempfile::TempDir) {
    chat_with_env(reachable, &[]).await
}

/// A chat on a stand-in agy that steers as `agy acp` does (`FAKE_AGY_STEER`).
async fn chat_with_steer(
    reachable: bool,
    steer_mode: bool,
) -> (Arc<Hub>, Arc<Session>, tempfile::TempDir) {
    chat_with_env(reachable, &[("FAKE_AGY_STEER", if steer_mode { "1" } else { "0" })]).await
}

async fn chat_with_env(
    reachable: bool,
    extra_env: &[(&str, &str)],
) -> (Arc<Hub>, Arc<Session>, tempfile::TempDir) {
    use crate::config::{Config, StoreMode};
    let dir = tempfile::tempdir().unwrap();
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agy.py");
    let mut argv = vec![
        "/usr/bin/env".to_owned(),
        format!("FAKE_AGY_RECORD={}", dir.path().join("record").display()),
        format!("FAKE_AGY_LOGS={}", logs().display()),
        format!("FAKE_AGY_NO_LOG={}", if reachable { "0" } else { "1" }),
    ];
    for (k, v) in extra_env {
        argv.push(format!("{k}={v}"));
    }
    argv.push("python3".to_owned());
    argv.push(fake.to_owned());
    let cfg = json!({"harnesses": {"fakeagy": {"argv": argv}}, "defaultHarness": "fakeagy"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session, dir)
}

/// Starts a prompt the stand-in holds open, once it says it works; the prompt's own task.
async fn running(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let mut events = hub.subscribe();
    let task = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type": "text", "text": "go"})], "test", false).await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["content"]["text"] == "working" {
                break;
            }
        }
    })
    .await
    .expect("the prompt reached the stand-in agy");
    task
}

/// The cancels the stand-in got, in order.
fn cancels(dir: &tempfile::TempDir) -> Vec<String> {
    let text = std::fs::read_to_string(dir.path().join("record")).unwrap_or_default();
    text.lines().map(str::to_owned).collect()
}

fn main_only_of_its_conversation(line: &str) {
    let body: Value = serde_json::from_str(line.strip_prefix("main_only ").expect(line)).unwrap();
    assert_eq!(body, json!({"cascadeId": "agy-1", "killBackgroundTasks": false}));
}

/// A turn acpmux ended as stalled answers its prompt with the `stalled` error.
fn ended_stalled(r: Result<Value, RpcError>) {
    let e = r.expect_err("a stalled turn answers with its error");
    assert_eq!(e.data.as_ref().map(|d| d["detail"].clone()), Some(json!("stalled")), "{e:?}");
}

fn escalation_steps(hub: &Hub, session: &Session) -> Vec<Value> {
    let records = hub.events(&session.id, 0, 100_000).unwrap();
    let steps = records.into_iter().filter(|r| r.dir == "mux" && r.kind == "stop_escalated");
    steps.map(|r| json!([r.msg["step"], r.msg["reason"]])).collect()
}

/// The person's Stop: agy gets the main-only cancel and never `session/cancel`; agy keeps the
/// prompt open (its subagents run), so the escalation ends only acpmux's turn and keeps the
/// process that runs them.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_cancels_only_the_main_agent_and_keeps_its_process() {
    let (hub, s, dir) = chat(true).await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    hub.cancel(&s).await.unwrap();
    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let got = cancels(&dir);
    assert!(!got.is_empty() && got.iter().all(|c| c.starts_with("main_only ")), "{got:?}");
    main_only_of_its_conversation(&got[0]);
    assert!(escalation_steps(&hub, &s).contains(&json!(["spared", "main_only"])));
    assert_eq!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid, "never restarted");
}

/// The end of a turn acpmux reads as stalled (agy waiting on its subagents sends nothing): the
/// main-only cancel too, and the agent is not marked to restart once quiet, which would end
/// the subagents later.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stalled_turn_end_cancels_only_the_main_agent_and_never_restarts_it() {
    let (hub, s, dir) = chat(true).await;
    let task = running(&hub, &s).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    hub.settle_stalled_turns(Duration::from_millis(1));
    ended_stalled(tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap());
    let got = cancels(&dir);
    assert_eq!(got.len(), 1, "{got:?}");
    main_only_of_its_conversation(&got[0]);
    assert!(!s.respawn_when_quiet.load(Ordering::SeqCst), "marked to restart");
}

/// An agy acpmux cannot reach on its language server (no log): both paths send
/// `session/cancel`, as before, and the stalled end marks the agent to restart once quiet.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unreachable_agy_gets_session_cancel_on_both_paths() {
    let (hub, s, dir) = chat(false).await;
    let task = running(&hub, &s).await;
    hub.cancel(&s).await.unwrap();
    tokio::time::timeout(WAIT, task).await.expect("the Stop ended the turn").unwrap().unwrap();
    assert_eq!(cancels(&dir), ["session/cancel"]);
    let task = running(&hub, &s).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    hub.settle_stalled_turns(Duration::from_millis(1));
    ended_stalled(
        tokio::time::timeout(WAIT, task).await.expect("the stall ended the turn").unwrap(),
    );
    assert_eq!(cancels(&dir), ["session/cancel", "session/cancel"]);
    assert!(s.respawn_when_quiet.load(Ordering::SeqCst));
}

/// Real `agy` refuses a second `CancelCascadeInvocation` with "executor is already canceling".
/// Once the first Stop succeeded main-only, escalation must never fall back to `session/cancel`
/// (`ForceStopCascadeTree`) or kill the process that runs its subagents.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_whose_first_main_only_cancel_succeeded_never_falls_back_or_restarts() {
    let (hub, s, dir) = chat_with_env(true, &[("FAKE_AGY_REFUSE_SECOND_MAIN_ONLY", "1")]).await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    hub.cancel(&s).await.unwrap();
    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let got = cancels(&dir);
    assert_eq!(got.len(), 1, "should not resend main-only or fall back to session/cancel: {got:?}");
    main_only_of_its_conversation(&got[0]);
    let steps = escalation_steps(&hub, &s);
    assert!(steps.contains(&json!(["spared", "main_only"])), "{steps:?}");
    assert!(!steps.iter().any(|st| st[0] == "restart"), "{steps:?}");
    assert_eq!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid, "never restarted");
}

/// Even when `CancelCascadeInvocation` directly replies "executor is already canceling" (e.g. a
/// second Stop or race), acpmux recognizes it as main-only, spares subagents, and keeps the pid.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn already_canceling_main_only_reply_spares_subagents_and_process() {
    let (hub, s, dir) = chat_with_env(true, &[("FAKE_AGY_ALREADY_CANCELING", "1")]).await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    hub.cancel(&s).await.unwrap();
    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let got = cancels(&dir);
    assert!(!got.is_empty() && got.iter().all(|c| c.starts_with("main_only ")), "{got:?}");
    let steps = escalation_steps(&hub, &s);
    assert!(steps.contains(&json!(["spared", "main_only"])), "{steps:?}");
    assert!(!steps.iter().any(|st| st[0] == "restart"), "{steps:?}");
    assert_eq!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid, "never restarted");
}

/// When `escalate_stop` falls back from a refused main-only probe to `session/cancel` for the
/// FIRST time on this turn, the fallback gets a full `CANCEL_GRACE` (10s) after the main-only
/// probe finishes rather than a truncated `INTERRUPT_GRACE` (5s minus probe time), so an agent
/// unwinding a tool call (~6.5s) finishes cleanly without being killed.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn escalated_fallback_to_session_cancel_gets_full_grace_without_killing_process() {
    let (hub, s, dir) = chat_with_env(
        true,
        &[
            ("FAKE_AGY_REFUSE_MAIN_ONLY", "1"),
            ("FAKE_AGY_MAIN_ONLY_DELAY_MS", "1500"),
            ("FAKE_AGY_SESSION_CANCEL_DELAY_MS", "6500"),
        ],
    )
    .await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    // Hold the first Stop right after `take_stop` so `escalate_stop` is the first path to try
    // `cancel_main_only` and fall back to `session/cancel`.
    let (arrived_tx, arrived_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    *hub.cancel_write_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let cancel_call = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move { hub.cancel(&s).await })
    };
    tokio::time::timeout(WAIT, arrived_rx).await.expect("first cancel reached seam").unwrap();

    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let _ = release_tx.send(());
    let _ = tokio::time::timeout(WAIT, cancel_call).await;

    let got = cancels(&dir);
    assert!(got.iter().any(|c| c == "session/cancel"), "{got:?}");
    let steps = escalation_steps(&hub, &s);
    assert!(!steps.iter().any(|st| st[0] == "restart"), "killed during unwind: {steps:?}");
    assert_eq!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid, "never restarted");
}

/// A genuinely hung Antigravity agent whose first main-only stop failed (so Stop #1 fell back to
/// `session/cancel`) and that never answers `session/cancel`: escalation must NOT re-probe
/// `cancel_main_only` (which could answer "executor is already canceling" and spare a wedged
/// process forever), must send a second `session/cancel`, and must restart the process.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hung_agy_after_session_cancel_is_still_restarted_without_reprobing_main_only() {
    let (hub, s, dir) = chat_with_env(
        true,
        &[
            ("FAKE_AGY_REFUSE_FIRST_THEN_ALREADY_CANCELING", "1"),
            ("FAKE_AGY_IGNORE_SESSION_CANCEL", "1"),
        ],
    )
    .await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    hub.cancel(&s).await.unwrap();
    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let got = cancels(&dir);
    let main_only_count = got.iter().filter(|c| c.starts_with("main_only ")).count();
    let session_cancel_count = got.iter().filter(|c| c.as_str() == "session/cancel").count();
    assert_eq!(
        main_only_count, 1,
        "escalation must not re-probe main-only after session/cancel: {got:?}"
    );
    assert_eq!(session_cancel_count, 2, "must send first + second session/cancel: {got:?}");
    let steps = escalation_steps(&hub, &s);
    assert!(steps.iter().any(|st| st[0] == "restart"), "hung agy must be restarted: {steps:?}");
    assert_ne!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid, "must restart hung pid");
}

/// A duplicate `hub.cancel()` arriving after the first Stop already succeeded main-only must
/// short-circuit without re-probing `cancel_main_only` or falling back to `session/cancel`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn duplicate_stop_after_main_only_never_falls_back_to_session_cancel() {
    let (hub, s, dir) = chat_with_env(true, &[("FAKE_AGY_FAIL_SECOND_MAIN_ONLY", "1")]).await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    hub.cancel(&s).await.unwrap();
    hub.cancel(&s).await.unwrap();
    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let got = cancels(&dir);
    assert_eq!(got.len(), 1, "duplicate Stop must not re-probe or send session/cancel: {got:?}");
    main_only_of_its_conversation(&got[0]);
    let steps = escalation_steps(&hub, &s);
    assert!(steps.contains(&json!(["spared", "main_only"])), "{steps:?}");
    assert!(!steps.iter().any(|st| st[0] == "restart"), "{steps:?}");
    assert_eq!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid, "never restarted");
}

/// `agy acp` ("Antigravity ACP Server") steers mid-turn by sending another `session/prompt`:
/// `agy acp` immediately resolves the earlier prompt with `end_turn` and keeps the running turn
/// open under the newest prompt. acpmux must advertise `steering: true`, keep the turn open across
/// one or more handoffs, and settle every prompt together when the final steer completes.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_steers_mid_turn_across_two_handoffs_without_closing_early() {
    let (hub, s, dir) = chat_with_steer(true, true).await;
    let base_task = running(&hub, &s).await;
    assert!(s.steering.load(Ordering::SeqCst), "Antigravity ACP Server must advertise steering");
    assert!(
        !s.backgrounds_work.load(Ordering::SeqCst),
        "Antigravity must not claim Claude-only backgrounds_work",
    );

    // First mid-turn steer: fake_agy resolves `base_task` immediately with end_turn and holds
    // steer_1 open. Neither `base_task` nor `steer_1` may finish yet.
    let steer1_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt(&s, vec![json!({"type": "text", "text": "steer-one"})], "test", true).await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            if cancels(&dir).iter().any(|l| l == "steer steer-one") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("first steer reached fake_agy");
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(!base_task.is_finished(), "base turn closed early on agy handoff");
    assert!(!steer1_task.is_finished(), "first steer finished before turn ended");
    assert!(s.turn().is_some(), "session turn must stay open across handoff");

    // Second mid-turn steer with FINISH: fake_agy resolves steer_1 immediately, then completes
    // the combined turn on steer_2. All three tasks must settle cleanly as end_turn.
    let steer2 = tokio::time::timeout(
        WAIT,
        hub.prompt(&s, vec![json!({"type": "text", "text": "steer-two FINISH"})], "test", true),
    )
    .await
    .expect("second steer finished")
    .unwrap();
    assert_eq!(steer2["stopReason"], "end_turn");
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    let steer1_res =
        tokio::time::timeout(WAIT, steer1_task).await.expect("steer1 settled").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(steer1_res["stopReason"], "end_turn");
    assert_eq!(cancels(&dir), ["steer steer-one", "steer steer-two FINISH"]);
    assert!(s.turn().is_none(), "turn must close once final steer completes");
}

/// Stopping an Antigravity turn after a mid-turn steer handoff still settles both the original
/// prompt and the active steer cleanly without hanging.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_stop_after_steer_handoff_settles_both_prompts() {
    let (hub, s, dir) = chat_with_steer(true, true).await;
    let base_task = running(&hub, &s).await;
    let steer_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt(&s, vec![json!({"type": "text", "text": "steer-open"})], "test", true).await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            if cancels(&dir).iter().any(|l| l == "steer steer-open") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("steer reached fake_agy");
    hub.cancel(&s).await.unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base cancelled").unwrap().unwrap();
    let steer_res =
        tokio::time::timeout(WAIT, steer_task).await.expect("steer cancelled").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "cancelled");
    assert_eq!(steer_res["stopReason"], "cancelled");
}

/// Starts a prompt that opens an in-flight tool call (`TOOL_STEP`) or thinking chunk (`THINK_STEP`)
/// on the stand-in agy and waits until acpmux has observed that active step.
async fn running_step(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    prompt: &str,
    expected_update: &str,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    let mut events = hub.subscribe();
    let prompt = prompt.to_owned();
    let task = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type": "text", "text": prompt})], "test", false).await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["sessionUpdate"] == expected_update {
                break;
            }
        }
    })
    .await
    .expect("the active step reached acpmux");
    task
}

/// Waits until `prompt_id` appears in `session.steer_now.waiting`.
async fn wait_steer_waiting(session: &Session, prompt_id: &str) {
    tokio::time::timeout(WAIT, async {
        loop {
            if session
                .steer_now
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .waiting
                .contains_key(prompt_id)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("steer registered as waiting");
}

/// Antigravity advertises `steerWithdraw: true` on its session summary without claiming
/// Claude-only `backgroundsWork`, so the webview renders the X cancel-and-edit control.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_advertises_steer_withdraw_without_backgrounds_work() {
    let (hub, s, _dir) = chat_with_steer(true, true).await;
    let base_task = running(&hub, &s).await;
    let summary = hub.session_summary(&s);
    assert_eq!(summary["steering"], true, "Antigravity must advertise steering: {summary}");
    assert_eq!(
        summary["backgroundsWork"], false,
        "Antigravity must not claim Claude-only backgroundsWork: {summary}",
    );
    assert_eq!(
        summary["steerWithdraw"], true,
        "Antigravity must advertise steerWithdraw: {summary}",
    );
    hub.cancel(&s).await.unwrap();
    let _ = tokio::time::timeout(WAIT, base_task).await.unwrap();
}

/// Clicking X (cancel & edit -> `_acpmux/queue_edit { op: "withdraw" }`) on an Antigravity steer
/// sent while a tool call is running genuinely drops it before `session/prompt` ever reaches
/// `agy`, records `steer_withdrawn`, and does not send it when the tool and turn finish.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_held_steer_withdraws_during_tool_call_and_never_reaches_agent() {
    let dir = tempfile::tempdir().unwrap();
    let tool_done = dir.path().join("tool_done");
    let finish = dir.path().join("finish");
    let tool_done_s = tool_done.display().to_string();
    let finish_s = finish.display().to_string();
    let (hub, s, rec_dir) = chat_with_env(
        true,
        &[
            ("FAKE_AGY_STEER", "1"),
            ("FAKE_AGY_TOOL_DONE_FILE", &tool_done_s),
            ("FAKE_AGY_FINISH_FILE", &finish_s),
        ],
    )
    .await;
    let base_task = running_step(&hub, &s, "TOOL_STEP", "tool_call").await;

    let prompt_id = "agy-withdraw-1";
    let steer_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "cancel-me-steer"})],
                "test",
                true,
                PromptOptions { prompt_id: Some(prompt_id.to_owned()), ..PromptOptions::default() },
            )
            .await
        })
    };
    wait_steer_waiting(&s, prompt_id).await;
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert!(
        !cancels(&rec_dir).iter().any(|l| l.contains("cancel-me-steer")),
        "held steer must not reach agy while tool call is in flight: {:?}",
        cancels(&rec_dir),
    );

    // Withdraw via `_acpmux/queue_edit` (the X cancel-and-edit button).
    let res = hub
        .queue_edit(
            &s,
            &json!({"promptId": prompt_id, "op": "withdraw"}),
            Control::Local,
            false,
            None,
        )
        .await
        .unwrap();
    assert_eq!(res["ok"], true, "withdraw must succeed for held Antigravity steer: {res}");

    let steer_res =
        tokio::time::timeout(WAIT, steer_task).await.expect("steer settled").unwrap().unwrap();
    assert_eq!(steer_res["stopReason"], "withdrawn");

    // `steer_withdrawn` must already be in the session log.
    let events = hub.events(&s.id, 0, 100_000).unwrap();
    assert!(
        events.iter().any(|e| e.kind == "steer_withdrawn" && e.msg["promptId"] == prompt_id),
        "steer_withdrawn event must be recorded",
    );

    // Complete tool and finish turn 1: the withdrawn steer must NEVER have reached agy.
    std::fs::write(&tool_done, "1").unwrap();
    tokio::time::sleep(Duration::from_millis(80)).await;
    std::fs::write(&finish, "1").unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base finished").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert!(
        !cancels(&rec_dir).iter().any(|l| l.contains("cancel-me-steer")),
        "withdrawn steer must never be sent to agy: {:?}",
        cancels(&rec_dir),
    );
}

/// Clicking Send now (`_acpmux/queue_edit { op: "send_now" }`) on a held Antigravity steer
/// immediately flushes it into `agy acp` during the running tool call.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_held_steer_send_now_flushes_immediately_during_tool_call() {
    let (hub, s, rec_dir) = chat_with_steer(true, true).await;
    let base_task = running_step(&hub, &s, "TOOL_STEP", "tool_call").await;

    let prompt_id = "agy-send-now-1";
    let steer_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "hurry-now FINISH"})],
                "test",
                true,
                PromptOptions { prompt_id: Some(prompt_id.to_owned()), ..PromptOptions::default() },
            )
            .await
        })
    };
    wait_steer_waiting(&s, prompt_id).await;
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert!(
        !cancels(&rec_dir).iter().any(|l| l.contains("hurry-now")),
        "steer should stay held until Send now or tool completion",
    );

    let res = hub
        .queue_edit(
            &s,
            &json!({"promptId": prompt_id, "op": "send_now"}),
            Control::Local,
            false,
            None,
        )
        .await
        .unwrap();
    assert_eq!(res["ok"], true, "{res}");
    assert_eq!(res["sent"], "now", "{res}");

    let steer_res =
        tokio::time::timeout(WAIT, steer_task).await.expect("steer finished").unwrap().unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base finished").unwrap().unwrap();
    assert_eq!(steer_res["stopReason"], "end_turn");
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(cancels(&rec_dir), ["steer hurry-now FINISH"]);
}

/// When the running tool call completes without withdrawal, a held Antigravity steer flushes
/// automatically into `agy acp` and completes cleanly.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_held_steer_flushes_automatically_when_tool_call_completes() {
    let dir = tempfile::tempdir().unwrap();
    let tool_done = dir.path().join("tool_done");
    let tool_done_s = tool_done.display().to_string();
    let (hub, s, rec_dir) =
        chat_with_env(true, &[("FAKE_AGY_STEER", "1"), ("FAKE_AGY_TOOL_DONE_FILE", &tool_done_s)])
            .await;
    let base_task = running_step(&hub, &s, "TOOL_STEP", "tool_call").await;

    let prompt_id = "agy-auto-flush-1";
    let steer_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "after-tool FINISH"})],
                "test",
                true,
                PromptOptions { prompt_id: Some(prompt_id.to_owned()), ..PromptOptions::default() },
            )
            .await
        })
    };
    wait_steer_waiting(&s, prompt_id).await;
    std::fs::write(&tool_done, "1").unwrap();

    let steer_res =
        tokio::time::timeout(WAIT, steer_task).await.expect("steer flushed").unwrap().unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    assert_eq!(steer_res["stopReason"], "end_turn");
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(cancels(&rec_dir), ["steer after-tool FINISH"]);
}

/// A steer sent while Antigravity is actively thinking (`agent_thought_chunk`) is also held
/// until the step yields, so clicking X cancels it cleanly before it reaches `agy`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_held_steer_withdraws_during_thinking_step() {
    let (hub, s, rec_dir) = chat_with_steer(true, true).await;
    let base_task = running_step(&hub, &s, "THINK_STEP", "agent_thought_chunk").await;

    let prompt_id = "agy-think-withdraw-1";
    let steer_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "cancel-while-thinking"})],
                "test",
                true,
                PromptOptions { prompt_id: Some(prompt_id.to_owned()), ..PromptOptions::default() },
            )
            .await
        })
    };
    wait_steer_waiting(&s, prompt_id).await;

    let res = hub
        .queue_edit(
            &s,
            &json!({"promptId": prompt_id, "op": "withdraw"}),
            Control::Local,
            false,
            None,
        )
        .await
        .unwrap();
    assert_eq!(res["ok"], true, "withdraw must succeed during thinking step: {res}");
    let steer_res =
        tokio::time::timeout(WAIT, steer_task).await.expect("steer withdrawn").unwrap().unwrap();
    assert_eq!(steer_res["stopReason"], "withdrawn");
    assert!(!cancels(&rec_dir).iter().any(|l| l.contains("cancel-while-thinking")));

    hub.cancel(&s).await.unwrap();
    let _ = tokio::time::timeout(WAIT, base_task).await.unwrap();
}
