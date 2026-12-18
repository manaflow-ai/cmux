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

/// Withdrawing an unread mid-turn steer in Antigravity deletes its queued step via the language
/// server (`DeleteQueuedUserInputStep`), logs `steer_withdrawn`, keeps the running turn open
/// across the detached handoff, and lets the user edit and resend (which then finishes the turn).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_withdraws_unread_steer_and_keeps_running_turn_open() {
    let (hub, s, dir) =
        chat_with_env(true, &[("FAKE_AGY_STEER", "1"), ("FAKE_AGY_CHUNKED_STEPS", "1")]).await;
    let base_task = running(&hub, &s).await;
    let summary = hub.session_summary(&s);
    assert_eq!(summary["steering"], true, "Antigravity must advertise steering");
    assert_eq!(
        summary["backgroundsWork"], false,
        "Antigravity must not claim Claude-only backgrounds_work"
    );
    assert!(Hub::takes_steers_back(&s), "Antigravity must support taking unread steers back");

    let steer_opts = PromptOptions { prompt_id: Some("p-steer-1".into()), ..Default::default() };
    let steer1_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "actual video!"})],
                "test",
                true,
                steer_opts,
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            if cancels(&dir).iter().any(|l| l == "steer actual video!") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("steer reached fake_agy");

    // Retract the unread steer back to the composer (`queue_edit` `withdraw`).
    let reply = hub
        .queue_edit(
            &s,
            &json!({"sessionId": s.id, "promptId": "p-steer-1", "op": "withdraw"}),
            Control::Local,
            false,
            None,
        )
        .await
        .unwrap();
    assert_eq!(reply["ok"], true, "unread Antigravity steer must withdraw: {reply}");

    let steer1_res =
        tokio::time::timeout(WAIT, steer1_task).await.expect("steer settled").unwrap().unwrap();
    assert_eq!(steer1_res["stopReason"], "withdrawn");

    // The base turn must remain open after the steer is withdrawn, and `steer_withdrawn` is logged.
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(!base_task.is_finished(), "withdrawing a steer must not close the running turn early");
    assert!(s.turn().is_some(), "session turn must remain open after steer withdraw");
    let withdrawn_logged = hub
        .store
        .events(&s.id, 0, 1000)
        .unwrap()
        .into_iter()
        .any(|e| e.kind == "steer_withdrawn" && e.msg["promptId"] == "p-steer-1");
    assert!(withdrawn_logged, "steer_withdrawn must be recorded in the session log");

    // Sending the edited replacement steer completes the turn without the withdrawn text.
    let edited = tokio::time::timeout(
        WAIT,
        hub.prompt(&s, vec![json!({"type": "text", "text": "edited video FINISH"})], "test", true),
    )
    .await
    .expect("edited steer finished")
    .unwrap();
    assert_eq!(edited["stopReason"], "end_turn");
    let base_res =
        tokio::time::timeout(WAIT, base_task).await.expect("base settled").unwrap().unwrap();
    assert_eq!(base_res["stopReason"], "end_turn");
    assert!(
        cancels(&dir).iter().any(|l| l == "delete_queued actual video!"),
        "fake_agy must record DeleteQueuedUserInputStep: {:?}",
        cancels(&dir),
    );
    let reply_text: String = hub
        .store
        .events(&s.id, 0, 1000)
        .unwrap()
        .into_iter()
        .filter_map(|e| {
            e.msg.pointer("/params/update/content/text").and_then(Value::as_str).map(str::to_owned)
        })
        .collect::<Vec<_>>()
        .join("");
    assert!(
        reply_text.contains("edited video FINISH"),
        "missing edited steer in reply: {reply_text}"
    );
    assert!(
        !reply_text.contains("actual video!"),
        "withdrawn steer must not reach model: {reply_text}"
    );
}

/// With two unread steers queued in Antigravity, withdrawing the older one (which already handed
/// off to the newer prompt and waits in `WaitForNewer`) succeeds while leaving the newer steer and
/// running turn open.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_withdraws_older_unread_steer_while_newer_waits() {
    let (hub, s, dir) = chat_with_steer(true, true).await;
    let base_task = running(&hub, &s).await;

    let s1_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            let opts = PromptOptions { prompt_id: Some("p-older".into()), ..Default::default() };
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "older steer"})],
                "test",
                true,
                opts,
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            if cancels(&dir).iter().any(|l| l == "steer older steer") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("older steer reached fake_agy");

    let s2_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            let opts = PromptOptions { prompt_id: Some("p-newer".into()), ..Default::default() };
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "newer steer"})],
                "test",
                true,
                opts,
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            if cancels(&dir).iter().any(|l| l == "steer newer steer") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("newer steer reached fake_agy");

    let reply = hub
        .queue_edit(
            &s,
            &json!({"sessionId": s.id, "promptId": "p-older", "op": "withdraw"}),
            Control::Local,
            false,
            None,
        )
        .await
        .unwrap();
    assert_eq!(reply["ok"], true, "older unread steer must withdraw: {reply}");
    let s1_res =
        tokio::time::timeout(WAIT, s1_task).await.expect("older settled").unwrap().unwrap();
    assert_eq!(s1_res["stopReason"], "withdrawn");
    assert!(!s2_task.is_finished(), "newer steer must remain open");
    assert!(!base_task.is_finished(), "base turn must remain open");

    // Finish the turn with a final steer; both base and newer steer settle as end_turn.
    let done = tokio::time::timeout(
        WAIT,
        hub.prompt(&s, vec![json!({"type": "text", "text": "FINISH"})], "test", true),
    )
    .await
    .expect("final steer finished")
    .unwrap();
    assert_eq!(done["stopReason"], "end_turn");
    assert_eq!(
        tokio::time::timeout(WAIT, s2_task).await.unwrap().unwrap().unwrap()["stopReason"],
        "end_turn"
    );
    assert_eq!(
        tokio::time::timeout(WAIT, base_task).await.unwrap().unwrap().unwrap()["stopReason"],
        "end_turn"
    );
}

/// Once the model has already read a steer (`CORTEX_STEP_STATUS_DONE`), Antigravity withdrawal
/// returns `ok: false` and leaves the steer intact.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn antigravity_refuses_withdraw_once_model_read_steer() {
    let (hub, s, dir) =
        chat_with_env(true, &[("FAKE_AGY_STEER", "1"), ("FAKE_AGY_STEER_ALREADY_READ", "1")]).await;
    let base_task = running(&hub, &s).await;
    let steer_task = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            let opts = PromptOptions { prompt_id: Some("p-read".into()), ..Default::default() };
            hub.prompt_with(
                &s,
                vec![json!({"type": "text", "text": "already read"})],
                "test",
                true,
                opts,
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            if cancels(&dir).iter().any(|l| l == "steer already read") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("steer reached fake_agy");

    let reply = hub
        .queue_edit(
            &s,
            &json!({"sessionId": s.id, "promptId": "p-read", "op": "withdraw"}),
            Control::Local,
            false,
            None,
        )
        .await
        .unwrap();
    assert_eq!(reply["ok"], false, "already-read steer must not withdraw: {reply}");
    assert!(!steer_task.is_finished(), "refused withdraw must leave steer open");
    hub.cancel(&s).await.unwrap();
    let _ = tokio::time::timeout(WAIT, steer_task).await.unwrap();
    let _ = tokio::time::timeout(WAIT, base_task).await.unwrap();
}
