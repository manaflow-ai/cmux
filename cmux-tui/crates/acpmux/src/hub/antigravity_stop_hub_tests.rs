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
    running_until(hub, session, |event| {
        event.record.msg["params"]["update"]["content"]["text"] == "working"
    })
    .await
}

/// Starts a `STEER_MODE` prompt and waits until the stand-in transitions from its opening
/// commentary into its in-progress tool call (`work-1`), so `reply_segment` is closed and the
/// turn is in its steerable tool-execution phase.
async fn running_working(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
) -> tokio::task::JoinHandle<Result<Value, RpcError>> {
    running_until(hub, session, |event| {
        event.record.kind == "tool_call"
            && event.record.msg["params"]["update"]["toolCallId"] == "work-1"
    })
    .await
}

async fn running_until(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    pred: impl Fn(&HubEvent) -> bool,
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
            if pred(&event) {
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_recovered_stop_spares_the_antigravity_agent_tree() {
    recovered_agy(false, false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_recovered_stop_followed_by_ordinary_stop_spares_the_antigravity_agent_tree() {
    recovered_agy(true, false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_recovered_stop_retries_only_a_refused_antigravity_main_agent() {
    recovered_agy(false, true).await;
}

async fn recovered_agy(repeat: bool, refuse_first: bool) {
    let env = if refuse_first {
        "FAKE_AGY_REFUSE_FIRST_THEN_ALREADY_CANCELING"
    } else {
        "FAKE_AGY_REFUSE_SECOND_MAIN_ONLY"
    };
    let (hub, s, dir) = chat_with_env(true, &[(env, "1")]).await;
    let task = running(&hub, &s).await;
    let pid = s.child.lock().await.as_ref().and_then(|c| c.pid);
    let id = s.turn().unwrap().prompt_id;
    let params = json!({"_meta":{"acpmux":{"ifRunningPromptId":id}}});
    // "working" can arrive before the opening writer has relinquished
    // its lease. Repeat only a side-effect-free refusal, as Chief does.
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(3);
    loop {
        match hub.conditional_cancel(&s, &params).await {
            Err(e) if e.code == -32030 && tokio::time::Instant::now() < deadline => {
                assert!(cancels(&dir).is_empty());
                assert!(!hub.prompt_is_stopped(&s, &id).unwrap());
                tokio::time::sleep(std::time::Duration::from_millis(15)).await;
            }
            answer => {
                answer.unwrap();
                break;
            }
        }
    }
    if repeat {
        hub.cancel(&s).await.unwrap();
    }
    let answer = tokio::time::timeout(WAIT, task).await.expect("the turn ended").unwrap().unwrap();
    assert_eq!(answer["stopReason"], "cancelled");
    let got = cancels(&dir);
    assert_eq!(
        got.len(),
        if refuse_first { 2 } else { 1 },
        "a main-only Stop cannot escalate to the entire tree: {got:?}"
    );
    for line in &got {
        main_only_of_its_conversation(line);
    }
    assert!(!escalation_steps(&hub, &s).iter().any(|st| st[0] == "restart"));
    assert_eq!(s.child.lock().await.as_ref().and_then(|c| c.pid), pid);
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
    let base_task = running_working(&hub, &s).await;
    assert!(s.steering.load(Ordering::SeqCst), "Antigravity ACP Server must advertise steering");
    assert!(
        !s.backgrounds_work.load(Ordering::SeqCst),
        "Antigravity must not claim Claude-only backgrounds_work",
    );

    // First mid-turn steer: fake_agy resolves `base_task` immediately with end_turn and holds
    // steer_1 open. Neither `base_task` nor `steer_1` may finish yet.
    let mut events = hub.subscribe();
    let steer1_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt(&s, vec![json!({"type": "text", "text": "steer-one"})], "test", true).await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.kind == "tool_call"
                && event.record.msg["params"]["update"]["toolCallId"] == "work-2"
            {
                break;
            }
        }
    })
    .await
    .expect("first steer reached fake_agy and entered tool work");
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

/// On an Antigravity mid-turn steer handoff (`agy acp` resolves the earlier prompt `end_turn`
/// immediately and streams chunks without `messageId`), acpmux must cut the open reply segment and
/// emit `steer_read` before the post-steer `agent_message_chunk` is stamped, so each reply after a
/// steer starts a fresh bubble below the steer instead of gluing onto the pre-steer bubble and
/// letting `lateSteersLast` shoot the steer above the existing assistant message.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_steer_handoff_emits_steer_read_and_splits_reply_segment() {
    let (hub, s, _dir) = chat_with_steer(true, true).await;
    let base_task = running_working(&hub, &s).await;

    let mut events = hub.subscribe();
    let steer1_opts =
        PromptOptions { prompt_id: Some("steer-1".into()), ..PromptOptions::default() };
    let steer1_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "steer-one"})],
                "test",
                true,
                steer1_opts,
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.kind == "tool_call"
                && event.record.msg["params"]["update"]["toolCallId"] == "work-2"
            {
                break;
            }
        }
    })
    .await
    .expect("first steer reached fake_agy and entered tool work");

    let steer2_opts =
        PromptOptions { prompt_id: Some("steer-2".into()), ..PromptOptions::default() };
    let steer2_res = tokio::time::timeout(
        WAIT,
        hub.prompt_with(
            &s,
            vec![json!({"type": "text", "text": "steer-two FINISH"})],
            "test",
            true,
            steer2_opts,
        ),
    )
    .await
    .expect("second steer finished")
    .unwrap();
    assert_eq!(steer2_res["stopReason"], "end_turn");
    tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    tokio::time::timeout(WAIT, steer1_task).await.expect("steer1 settled").unwrap().unwrap();

    let records = hub.events(&s.id, 0, 100_000).unwrap();
    let steer_reads: Vec<(u64, String)> = records
        .iter()
        .filter(|r| r.dir == "mux" && r.kind == "steer_read")
        .map(|r| (r.seq, r.msg["promptId"].as_str().unwrap_or("").to_owned()))
        .collect();
    assert_eq!(
        steer_reads.iter().map(|(_, id)| id.as_str()).collect::<Vec<_>>(),
        vec!["steer-1", "steer-2"],
        "each Antigravity steer handoff must emit steer_read exactly once: {steer_reads:?}",
    );

    let chunks: Vec<(u64, String, String)> = records
        .iter()
        .filter(|r| r.dir == "in" && r.kind == "agent_message_chunk")
        .map(|r| {
            let seg = r
                .msg
                .pointer("/params/_meta/acpmux/segment")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            let text = r
                .msg
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            (r.seq, seg, text)
        })
        .collect();
    assert_eq!(chunks.len(), 3, "expected pre-steer + two post-steer chunks: {chunks:?}");
    assert!(!chunks[0].1.is_empty() && !chunks[1].1.is_empty() && !chunks[2].1.is_empty());
    assert_ne!(chunks[0].1, chunks[1].1, "first steer handoff must start a new reply segment");
    assert_ne!(chunks[1].1, chunks[2].1, "second steer handoff must start a new reply segment");
    assert_ne!(chunks[0].1, chunks[2].1, "all three reply segments must be distinct");

    assert!(
        chunks[0].0 < steer_reads[0].0 && steer_reads[0].0 < chunks[1].0,
        "steer-1 steer_read must land between pre-steer chunk and steer-1 reply: {chunks:?} {steer_reads:?}",
    );
    assert!(
        chunks[1].0 < steer_reads[1].0 && steer_reads[1].0 < chunks[2].0,
        "steer-2 steer_read must land between steer-1 reply and steer-2 reply: {chunks:?} {steer_reads:?}",
    );
}

/// Stopping an Antigravity turn after a mid-turn steer handoff still settles both the original
/// prompt and the active steer cleanly without hanging.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_stop_after_steer_handoff_settles_both_prompts() {
    let (hub, s, dir) = chat_with_steer(true, true).await;
    let base_task = running_working(&hub, &s).await;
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

/// A multi-account Antigravity session launched with an isolated `HOME` writes its ACP server
/// log under `<HOME>/.gemini/antigravity-cli/log`, not the host's default store. Stop must find
/// that isolated log and send the main-only cancel instead of falling back to `session/cancel`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_on_isolated_home_session_finds_log_and_cancels_main_only() {
    use crate::config::{Config, StoreMode};
    let dir = tempfile::tempdir().unwrap();
    let isolated_home = dir.path().join("acct-home");
    let isolated_logs = isolated_home.join(".gemini/antigravity-cli/log");
    let default_store = dir.path().join("default-agy-store");
    std::fs::create_dir_all(&isolated_logs).unwrap();
    std::fs::create_dir_all(default_store.join("log")).unwrap();

    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agy.py");
    let argv = vec![
        "/usr/bin/env".to_owned(),
        format!("FAKE_AGY_RECORD={}", dir.path().join("record").display()),
        format!("FAKE_AGY_LOGS={}", isolated_logs.display()),
        "FAKE_AGY_NO_LOG=0".to_owned(),
        "python3".to_owned(),
        fake.to_owned(),
    ];
    let cfg = json!({
        "harnesses": {
            "fakeagy_iso": {
                "argv": argv,
                "env": {"HOME": isolated_home}
            }
        },
        "defaultHarness": "fakeagy_iso"
    });
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let mut homes = hub.harness_homes();
    homes.antigravity = default_store;
    hub.set_harness_homes(homes);

    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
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

/// When Antigravity is actively streaming reply text (`reply_segment` open), an explicit queued
/// follow-up (`steer: false`) waits behind the turn without splitting Gemini's streaming reply:
/// Gemini finishes its unbroken text in one `reply_segment`, ends turn 1, and the queued message
/// runs cleanly as turn 2 after it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_mid_stream_explicit_queue_waits_for_turn_without_splitting_reply() {
    let gate_dir = tempfile::tempdir().unwrap();
    let gate = gate_dir.path().join("release");
    let gate_str = gate.display().to_string();
    let (hub, s, dir) = chat_with_env(
        true,
        &[
            ("FAKE_AGY_STEER", "1"),
            ("FAKE_AGY_STREAM_MODE", "queue_after_turn"),
            ("FAKE_AGY_STREAM_GATE", gate_str.as_str()),
        ],
    )
    .await;
    let base_task = running_until(&hub, &s, |event| {
        event.record.kind == "agent_message_chunk"
            && event.record.msg["params"]["update"]["content"]["text"]
                .as_str()
                .is_some_and(|t| t.contains("0 µs guest CPU over"))
    })
    .await;

    // Send an explicitly queued follow-up (`steer = false`) while Gemini is mid-sentence streaming.
    let mut events = hub.subscribe();
    let ann_opts = PromptOptions { prompt_id: Some("ann-1".into()), ..PromptOptions::default() };
    let ann_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "Annotation 1"})],
                "test",
                false,
                ann_opts,
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.dir == "mux"
                && event.record.kind == "queued"
                && event.record.msg["promptId"] == "ann-1"
            {
                break;
            }
        }
    })
    .await
    .expect("mid-stream prompt must queue behind the streaming Antigravity turn");

    // Release Gemini to finish streaming its sentence and end turn 1; turn 2 then runs Annotation 1.
    std::fs::write(&gate, "go").unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base turn finished").unwrap().unwrap();
    let ann_res = tokio::time::timeout(WAIT, ann_task)
        .await
        .expect("annotation turn finished")
        .unwrap()
        .unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(ann_res["stopReason"], "end_turn");
    assert_eq!(cancels(&dir), ["turn2 Annotation 1"]);

    let records = hub.events(&s.id, 0, 100_000).unwrap();
    let steer_reads: Vec<_> =
        records.iter().filter(|r| r.dir == "mux" && r.kind == "steer_read").collect();
    assert!(
        steer_reads.is_empty(),
        "queued mid-stream prompt must emit no steer_read: {steer_reads:?}"
    );

    let chunks: Vec<(u64, String, String)> = records
        .iter()
        .filter(|r| r.dir == "in" && r.kind == "agent_message_chunk")
        .map(|r| {
            let seg = r
                .msg
                .pointer("/params/_meta/acpmux/segment")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            let text = r
                .msg
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            (r.seq, seg, text)
        })
        .collect();
    assert_eq!(chunks.len(), 3, "expected 2 base chunks + 1 turn-2 chunk: {chunks:?}");
    assert_eq!(
        chunks[0].1, chunks[1].1,
        "streaming Antigravity sentence must stay in one unbroken reply_segment: {chunks:?}"
    );
    assert_ne!(chunks[1].1, chunks[2].1, "turn-2 reply must have a fresh reply_segment");
    let first_turn_result = records
        .iter()
        .find(|r| r.dir == "mux" && r.kind == "turn_result")
        .expect("turn 1 result")
        .seq;
    let ann_user_seq = records
        .iter()
        .find(|r| r.dir == "mux" && r.kind == "user_message" && r.msg["promptId"] == "ann-1")
        .expect("turn 2 user_message")
        .seq;
    assert!(
        chunks[1].0 < first_turn_result && first_turn_result < ann_user_seq,
        "Annotation 1 must start after turn 1 finishes streaming: {chunks:?} turn1={first_turn_result} ann={ann_user_seq}"
    );
}

/// Default mid-stream steer (`steer: true`, `send_now: false`) on Antigravity must steer
/// immediately into `agy acp` (never silently demote to queue) while `on_steer_handoff_response`
/// keeps `reply_segment` intact for the in-flight sentence tail and defers `steer_read` until
/// `cuts_reply` (thought / tool call) ends the streaming reply.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_mid_stream_default_steer_steers_and_defers_steer_read_until_reply_cut() {
    let (hub, s, dir) = chat_with_env(
        true,
        &[("FAKE_AGY_STEER", "1"), ("FAKE_AGY_STREAM_MODE", "midstream_handoff")],
    )
    .await;
    let base_task = running_until(&hub, &s, |event| {
        event.record.kind == "agent_message_chunk"
            && event.record.msg["params"]["update"]["content"]["text"]
                .as_str()
                .is_some_and(|t| t.contains("0 µs guest CPU over"))
    })
    .await;

    let ann_opts =
        PromptOptions { prompt_id: Some("ann-default".into()), ..PromptOptions::default() };
    let ann_res = tokio::time::timeout(
        WAIT,
        hub.prompt_with(
            &s,
            vec![json!({"type": "text", "text": "Annotation 1"})],
            "test",
            true,
            ann_opts,
        ),
    )
    .await
    .expect("default mid-stream steer finished")
    .unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(ann_res["stopReason"], "end_turn");
    assert_eq!(cancels(&dir), ["steer Annotation 1"]);

    let records = hub.events(&s.id, 0, 100_000).unwrap();
    let queued: Vec<_> = records.iter().filter(|r| r.dir == "mux" && r.kind == "queued").collect();
    assert!(queued.is_empty(), "default mid-stream steer must not queue: {queued:?}");

    let chunks: Vec<(u64, String, String)> = records
        .iter()
        .filter(|r| r.dir == "in" && r.kind == "agent_message_chunk")
        .map(|r| {
            let seg = r
                .msg
                .pointer("/params/_meta/acpmux/segment")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            let text = r
                .msg
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            (r.seq, seg, text)
        })
        .collect();
    let steer_reads: Vec<(u64, String)> = records
        .iter()
        .filter(|r| r.dir == "mux" && r.kind == "steer_read")
        .map(|r| (r.seq, r.msg["promptId"].as_str().unwrap_or("").to_owned()))
        .collect();
    assert_eq!(chunks.len(), 3, "expected 2 pre-cut chunks + 1 post-cut chunk: {chunks:?}");
    assert_eq!(
        chunks[0].1, chunks[1].1,
        "in-flight sentence tail after default mid-stream steer must keep the same reply_segment: {chunks:?}"
    );
    assert_ne!(chunks[1].1, chunks[2].1, "reply after thought cut must start a fresh segment");
    assert_eq!(steer_reads.len(), 1, "expected exactly one deferred steer_read: {steer_reads:?}");
    assert_eq!(steer_reads[0].1, "ann-default");
    assert!(
        chunks[1].0 < steer_reads[0].0 && steer_reads[0].0 < chunks[2].0,
        "deferred steer_read must land after the sentence tail and before the steer reply: {chunks:?} {steer_reads:?}"
    );
}

/// Explicit `send_now` steer mid-stream on Antigravity also keeps `reply_segment` intact for the
/// in-flight sentence tail and flushes `steer_read` when `cuts_reply` (thought / tool call) ends
/// the streaming reply.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_explicit_send_now_mid_stream_defers_steer_read_until_reply_cut() {
    let (hub, s, dir) = chat_with_env(
        true,
        &[("FAKE_AGY_STEER", "1"), ("FAKE_AGY_STREAM_MODE", "midstream_handoff")],
    )
    .await;
    let base_task = running_until(&hub, &s, |event| {
        event.record.kind == "agent_message_chunk"
            && event.record.msg["params"]["update"]["content"]["text"]
                .as_str()
                .is_some_and(|t| t.contains("0 µs guest CPU over"))
    })
    .await;

    let ann_opts = PromptOptions {
        prompt_id: Some("ann-force".into()),
        send_now: true,
        ..PromptOptions::default()
    };
    let ann_res = tokio::time::timeout(
        WAIT,
        hub.prompt_with(
            &s,
            vec![json!({"type": "text", "text": "Annotation 1"})],
            "test",
            true,
            ann_opts,
        ),
    )
    .await
    .expect("forced steer finished")
    .unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(ann_res["stopReason"], "end_turn");
    assert_eq!(cancels(&dir), ["steer Annotation 1"]);

    let records = hub.events(&s.id, 0, 100_000).unwrap();
    let chunks: Vec<(u64, String, String)> = records
        .iter()
        .filter(|r| r.dir == "in" && r.kind == "agent_message_chunk")
        .map(|r| {
            let seg = r
                .msg
                .pointer("/params/_meta/acpmux/segment")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            let text = r
                .msg
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            (r.seq, seg, text)
        })
        .collect();
    let steer_reads: Vec<(u64, String)> = records
        .iter()
        .filter(|r| r.dir == "mux" && r.kind == "steer_read")
        .map(|r| (r.seq, r.msg["promptId"].as_str().unwrap_or("").to_owned()))
        .collect();
    assert_eq!(chunks.len(), 3, "expected 2 pre-cut chunks + 1 post-cut chunk: {chunks:?}");
    assert_eq!(
        chunks[0].1, chunks[1].1,
        "in-flight sentence tail after handoff must keep the same reply_segment: {chunks:?}"
    );
    assert_ne!(chunks[1].1, chunks[2].1, "reply after thought cut must start a fresh segment");
    assert_eq!(steer_reads.len(), 1, "expected exactly one deferred steer_read: {steer_reads:?}");
    assert_eq!(steer_reads[0].1, "ann-force");
    assert!(
        chunks[1].0 < steer_reads[0].0 && steer_reads[0].0 < chunks[2].0,
        "deferred steer_read must land after the sentence tail and before the steer reply: {chunks:?} {steer_reads:?}"
    );
}

/// After Antigravity finishes a progress update with a step-boundary `usage_update` and pauses
/// waiting on background subagents (no foreground `tool_call` / `agent_thought_chunk`), an
/// implicit mid-turn steer (`steer = true, send_now = false`) must steer IMMEDIATELY (not queue)
/// and emit `steer_read` immediately on handoff with a fresh `reply_segment` for the answer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_implicit_steer_after_usage_update_steers_immediately_and_emits_steer_read() {
    let (hub, s, dir) = chat_with_env(
        true,
        &[("FAKE_AGY_STEER", "1"), ("FAKE_AGY_STREAM_MODE", "after_usage_steer")],
    )
    .await;
    let base_task = running_until(&hub, &s, |event| event.record.kind == "usage_update").await;

    let steer_opts =
        PromptOptions { prompt_id: Some("steer-after-usage".into()), ..PromptOptions::default() };
    let steer_res = tokio::time::timeout(
        WAIT,
        hub.prompt_with(
            &s,
            vec![json!({"type": "text", "text": "Follow up while waiting on subagents"})],
            "test",
            true,
            steer_opts,
        ),
    )
    .await
    .expect("steer after usage_update finished")
    .unwrap();
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert_eq!(steer_res["stopReason"], "end_turn");
    assert_eq!(cancels(&dir), ["steer Follow up while waiting on subagents"]);

    let records = hub.events(&s.id, 0, 100_000).unwrap();
    assert!(
        !records.iter().any(|r| r.dir == "mux"
            && r.kind == "queued"
            && r.msg["promptId"] == "steer-after-usage"),
        "steer after usage_update must not queue: {records:?}"
    );
    let usage_seq = records
        .iter()
        .find(|r| r.dir == "in" && r.kind == "usage_update")
        .expect("step-boundary usage_update")
        .seq;
    let steer_user_seq = records
        .iter()
        .find(|r| {
            r.dir == "mux" && r.kind == "user_message" && r.msg["promptId"] == "steer-after-usage"
        })
        .expect("steer user_message")
        .seq;
    let steer_read_seq = records
        .iter()
        .find(|r| {
            r.dir == "mux" && r.kind == "steer_read" && r.msg["promptId"] == "steer-after-usage"
        })
        .expect("immediate steer_read on handoff")
        .seq;
    let chunks: Vec<(u64, String, String)> = records
        .iter()
        .filter(|r| r.dir == "in" && r.kind == "agent_message_chunk")
        .map(|r| {
            let seg = r
                .msg
                .pointer("/params/_meta/acpmux/segment")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            let text = r
                .msg
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            (r.seq, seg, text)
        })
        .collect();
    assert_eq!(chunks.len(), 2, "expected progress update + steer reply chunks: {chunks:?}");
    assert_ne!(
        chunks[0].1, chunks[1].1,
        "steer reply after usage_update handoff must start a fresh reply_segment: {chunks:?}"
    );
    assert!(
        chunks[0].0 < usage_seq
            && usage_seq < steer_user_seq
            && steer_user_seq < steer_read_seq
            && steer_read_seq < chunks[1].0,
        "expected chunk1 < usage_update < steer_user < steer_read < chunk2: chunks={chunks:?} usage={usage_seq} user={steer_user_seq} read={steer_read_seq}"
    );
}
