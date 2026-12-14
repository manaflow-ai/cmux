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
    chat_with_steer(reachable, false).await
}

async fn chat_with_steer(
    reachable: bool,
    steer_mode: bool,
) -> (Arc<Hub>, Arc<Session>, tempfile::TempDir) {
    use crate::config::{Config, StoreMode};
    let dir = tempfile::tempdir().unwrap();
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agy.py");
    let record = format!("FAKE_AGY_RECORD={}", dir.path().join("record").display());
    let logs = format!("FAKE_AGY_LOGS={}", logs().display());
    let no_log = format!("FAKE_AGY_NO_LOG={}", if reachable { "0" } else { "1" });
    let steer = format!("FAKE_AGY_STEER={}", if steer_mode { "1" } else { "0" });
    let argv = ["/usr/bin/env", &record, &logs, &no_log, &steer, "python3", fake];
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
