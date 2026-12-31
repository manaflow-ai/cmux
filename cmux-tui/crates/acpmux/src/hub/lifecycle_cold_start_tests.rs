//! Regression tests for cold-start failure cleanup, cancellation teardown (`ColdStartGuard`),
//! and single-attempt recovery when `session/prompt` returns `-32002 Session not found` on a
//! live child.

use super::*;
use crate::config::{Config, StoreMode};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Self-contained deterministic ACP mock agent controlled by marker files in `MOCK_DIR`:
/// - `auth_down`: `session/resume`, `session/load`, and `session/new` fail with `-32000 Authentication required`
///   while the process stays alive (reproducing `agy acp` waking before OAuth/Wi-Fi is ready).
/// - `resume_auth_down_only`: `session/resume` / `session/load` fail with `-32000 Authentication required`
///   while `session/new` WOULD succeed if called (reproducing OAuth/Wi-Fi recovering milliseconds later).
/// - `resume_auth_in_details`: `session/resume` / `session/load` return `-32603 Internal error` with
///   `data.details: "401 authentication_failed"` while `session/new` WOULD succeed if called.
/// - `fail_init`: `initialize` fails with `-32000 init failed` while the process stays alive.
/// - `fail_resume`: `session/resume` and `session/load` fail with `-32000 resume failed` while the process stays alive.
/// - `fail_new`: `session/new` fails with `-32000 new failed` while the process stays alive.
/// - `missing_session_id`: `session/new` returns `{}` (no `sessionId`) while the process stays alive.
/// - `hang_resume`: `session/resume` writes `resume_entered` and blocks until `release_resume` exists.
/// - `drop_known_once`: the next `session/prompt` clears `known` and consumes the marker, so the
///   live child rejects that prompt with `-32002 Session not found: <sid>` while staying alive.
/// - `always_not_found`: every `session/prompt` returns `-32002 Session not found: <sid>`.
/// - `record_prompts`: appends each prompt's text to `prompts.log`.
const MOCK_AGENT: &str = r#"#!/usr/bin/env python3
import json, os, sys, time

ctrl = os.environ["MOCK_DIR"]
known = set()
counter = 0

def flag(name):
    return os.path.exists(os.path.join(ctrl, name))

def consume_flag(name):
    p = os.path.join(ctrl, name)
    try:
        os.unlink(p)
        return True
    except FileNotFoundError:
        return False

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    rid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}

    if method == "initialize":
        if flag("fail_init"):
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "init failed"}})
            continue
        send({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "mock-acp", "version": "1.0.0"},
                "agentCapabilities": {
                    "loadSession": True,
                    "sessionCapabilities": {"resume": {}},
                },
            },
        })
    elif method in ("session/resume", "session/load"):
        if flag("hang_resume"):
            with open(os.path.join(ctrl, "resume_entered"), "w") as f:
                f.write(str(os.getpid()))
            while not flag("release_resume"):
                time.sleep(0.02)
        if flag("auth_down") or flag("resume_auth_down_only"):
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "Authentication required"}})
            continue
        if flag("resume_auth_in_details"):
            send({
                "jsonrpc": "2.0",
                "id": rid,
                "error": {
                    "code": -32603,
                    "message": "Internal error",
                    "data": {"details": "401 authentication_failed"},
                },
            })
            continue
        if flag("fail_resume"):
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "resume failed"}})
            continue
        sid = params.get("sessionId", "")
        known.add(sid)
        send({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/new":
        with open(os.path.join(ctrl, "session_new.log"), "a") as f:
            f.write(f"{os.getpid()}\n")
        if flag("auth_down"):
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "Authentication required"}})
            continue
        if flag("fail_new"):
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "new failed"}})
            continue
        if flag("missing_session_id"):
            send({"jsonrpc": "2.0", "id": rid, "result": {}})
            continue
        counter += 1
        sid = f"mock-{os.getpid()}-{counter}"
        known.add(sid)
        send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid}})
    elif method == "session/prompt":
        sid = params.get("sessionId", "")
        if consume_flag("drop_known_once"):
            known.clear()
        if flag("always_not_found") or sid not in known:
            send({
                "jsonrpc": "2.0",
                "id": rid,
                "error": {"code": -32002, "message": f"Session not found: {sid}"},
            })
            continue
        text = "\n".join(
            b.get("text", "") for b in params.get("prompt", []) if isinstance(b, dict)
        )
        if flag("record_prompts"):
            with open(os.path.join(ctrl, "prompts.log"), "a") as f:
                f.write(json.dumps({"pid": os.getpid(), "sid": sid, "text": text}) + "\n")
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"ok:{os.getpid()}:{sid}:{text}"},
                },
            },
        })
        send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
    elif rid is not None:
        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "method not found"}})
"#;

struct MockHarness {
    _dir: tempfile::TempDir,
    ctrl: PathBuf,
    hub: Arc<Hub>,
    session: Arc<Session>,
    clock: Arc<crate::clock::ManualClock>,
}

impl MockHarness {
    async fn start(harness_name: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let ctrl = dir.path().join("ctrl");
        std::fs::create_dir_all(&ctrl).unwrap();
        let script = dir.path().join("mock_acp.py");
        std::fs::write(&script, MOCK_AGENT).unwrap();
        let mut cfg: Config = serde_json::from_value(json!({
            "harnesses": {
                harness_name: {
                    "argv": ["python3", script],
                    "env": {"MOCK_DIR": ctrl},
                }
            },
            "defaultHarness": harness_name,
        }))
        .unwrap();
        cfg.store.mode = StoreMode::Memory;
        let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
        let hub = Hub::new(cfg, store);
        let clock = crate::clock::ManualClock::new();
        hub.set_clock(clock.clone());
        hub.set_idle_child(Some(Duration::from_secs(120)));
        let session = hub
            .new_session(NewRequest {
                harness: Some(harness_name.to_owned()),
                cwd: Some(std::env::temp_dir()),
                ..NewRequest::default()
            })
            .await
            .unwrap();
        Self { _dir: dir, ctrl, hub, session, clock }
    }

    fn set_flag(&self, name: &str) {
        std::fs::write(self.ctrl.join(name), b"1").unwrap();
    }

    fn clear_flag(&self, name: &str) {
        let _ = std::fs::remove_file(self.ctrl.join(name));
    }

    async fn hibernate(&self) {
        self.clock.advance(Duration::from_secs(125));
        self.hub.stop_idle_children().await;
        assert!(self.session.child.lock().await.is_none(), "session should be hibernated");
        assert!(self.hub.waking(&self.session), "hibernated_at should be set");
    }

    async fn send(&self, text: &str) -> Result<Value, RpcError> {
        let blocks = vec![json!({"type": "text", "text": text})];
        self.hub.prompt(&self.session, blocks, "test", false).await
    }
}

/// Reproduces a hibernated wake hitting a transient auth failure:
/// 1. Chat hibernates while idle.
/// 2. Wake spawns a fresh child; `session/resume` fails with `-32000 Authentication required`
///    and fallthrough `session/new` also fails with `Authentication required` while the child
///    stays alive.
/// 3. Previously `cold_start` returned `Err` without calling `end_cold_start`, leaving the
///    uninitialized child in `session.child` so every later wake logged `woke took_ms=0` and
///    every prompt failed instantly with `-32002 Session not found`.
/// 4. With the fix, the failed cold start detaches/terminates the child, keeps the session
///    hibernated, and the subsequent prompt once auth recovers resumes the exact session cleanly.
#[tokio::test]
async fn failed_resume_and_new_detaches_child_and_subsequent_prompt_succeeds() {
    let m = MockHarness::start("antigravity").await;
    m.send("turn one").await.unwrap();
    let original_sid = m.session.meta().agent_session_id.expect("initial agent session id");

    m.hibernate().await;

    // Transient auth outage during wake (e.g. Wi-Fi coming back after laptop sleep).
    m.set_flag("auth_down");
    let err = m.hub.child_for(&m.session).await.err().expect("wake should fail while auth is down");
    assert!(
        err.message.to_ascii_lowercase().contains("auth")
            || err.message.to_ascii_lowercase().contains("sign in"),
        "unexpected error: {err:?}"
    );
    assert!(
        m.session.child.lock().await.is_none(),
        "failed cold start must detach and reap session.child"
    );
    assert!(!m.session.loading.load(Ordering::SeqCst), "loading flag must be cleared");
    assert!(m.hub.waking(&m.session), "failed wake must keep session hibernated");

    // Auth recovers 20ms later: the next prompt must spawn fresh, resume the original session,
    // and succeed cleanly (never wedged on -32002 Session not found).
    m.clear_flag("auth_down");
    let answer = m.send("turn two after recovery").await.expect("prompt should recover cleanly");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));
    assert_eq!(
        m.session.meta().agent_session_id.as_deref(),
        Some(original_sid.as_str()),
        "exact agent session id should be preserved and resumed"
    );
    assert!(!m.hub.waking(&m.session), "successful wake should clear hibernation");
    m.hub.shutdown_all().await;
}

/// Reproduces the same missing `end_cold_start` bug on the `cmux-harness` resume-failure path.
#[tokio::test]
async fn cmux_harness_failed_resume_detaches_child_and_next_prompt_recovers() {
    let m = MockHarness::start("cmux-harness").await;
    m.send("turn one").await.unwrap();
    let original_sid = m.session.meta().agent_session_id.expect("initial agent session id");

    m.hibernate().await;

    m.set_flag("fail_resume");
    let err = m
        .hub
        .child_for(&m.session)
        .await
        .err()
        .expect("cmux-harness must fail when session/resume fails");
    assert!(err.message.contains("resume failed"), "unexpected error: {err:?}");
    assert!(
        m.session.child.lock().await.is_none(),
        "cmux-harness resume failure must detach session.child"
    );
    assert!(m.hub.waking(&m.session));

    m.clear_flag("fail_resume");
    let answer = m.send("turn two").await.expect("subsequent prompt must succeed");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));
    assert_eq!(m.session.meta().agent_session_id.as_deref(), Some(original_sid.as_str()));
    m.hub.shutdown_all().await;
}

/// Covers other early-return cold-start error paths: `initialize` returning an error while
/// staying alive, and `session/new` returning a response without `sessionId`.
#[tokio::test]
async fn initialize_failure_and_missing_session_id_detach_child() {
    let m = MockHarness::start("fake-acp").await;
    m.send("turn one").await.unwrap();
    m.hibernate().await;

    // Path 1: initialize fails while child stays alive.
    m.set_flag("fail_init");
    let err = m.hub.child_for(&m.session).await.err().expect("initialize should fail");
    assert!(err.message.contains("init failed"), "unexpected error: {err:?}");
    assert!(m.session.child.lock().await.is_none(), "initialize failure must detach session.child");
    m.clear_flag("fail_init");

    // Path 2: session/resume fails and session/new returns no sessionId while child stays alive.
    m.set_flag("fail_resume");
    m.set_flag("missing_session_id");
    let err = m
        .hub
        .child_for(&m.session)
        .await
        .err()
        .expect("missing sessionId from session/new should fail");
    assert!(err.message.contains("no sessionId"), "unexpected error: {err:?}");
    assert!(
        m.session.child.lock().await.is_none(),
        "missing sessionId failure must detach session.child"
    );
    m.clear_flag("missing_session_id");

    // Path 3: session/resume fails with a non-auth error and fallthrough session/new fails while
    // child stays alive.
    m.set_flag("fail_new");
    let err = m.hub.child_for(&m.session).await.err().expect("session/new error should fail");
    assert!(err.message.contains("new failed"), "unexpected error: {err:?}");
    assert!(
        m.session.child.lock().await.is_none(),
        "session/new failure must detach session.child"
    );

    m.clear_flag("fail_resume");
    m.clear_flag("fail_new");
    let answer = m.send("recovered").await.expect("prompt after failures must succeed");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));
    m.hub.shutdown_all().await;
}

/// An auth failure during `session/resume` must fail fast instead of falling through to
/// `session/new`: even if OAuth/Wi-Fi recovers milliseconds later so `session/new` would succeed,
/// acpmux preserves `agent_session_id`, detaches the child, and lets the next wake resume natively.
#[tokio::test]
async fn resume_auth_failure_does_not_fall_through_to_session_new_and_preserves_session_id() {
    let m = MockHarness::start("antigravity").await;
    m.send("turn one").await.unwrap();
    let original_sid = m.session.meta().agent_session_id.expect("initial agent session id");
    let new_calls_before =
        std::fs::read_to_string(m.ctrl.join("session_new.log")).unwrap().lines().count();
    assert_eq!(new_calls_before, 1);

    m.hibernate().await;

    // `session/resume` fails with Authentication required while `session/new` WOULD succeed.
    m.set_flag("resume_auth_down_only");
    m.set_flag("record_prompts");
    let err = m
        .hub
        .child_for(&m.session)
        .await
        .err()
        .expect("resume auth failure must fail fast without falling through to session/new");
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
        Some(crate::recovery::SIGN_IN_REQUIRED),
        "expected typed sign-in failure: {err:?}"
    );
    assert!(m.session.child.lock().await.is_none(), "failed wake must detach session.child");
    assert_eq!(
        m.session.meta().agent_session_id.as_deref(),
        Some(original_sid.as_str()),
        "agent_session_id must stay intact"
    );
    let new_calls_after =
        std::fs::read_to_string(m.ctrl.join("session_new.log")).unwrap().lines().count();
    assert_eq!(new_calls_after, 1, "session/new must NOT be called after a resume auth failure");

    // Once auth is back, the next prompt resumes the exact original session natively.
    m.clear_flag("resume_auth_down_only");
    let answer = m.send("turn two native resume").await.expect("native resume should succeed");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));
    assert_eq!(m.session.meta().agent_session_id.as_deref(), Some(original_sid.as_str()));
    let logged = std::fs::read_to_string(m.ctrl.join("prompts.log")).unwrap();
    assert!(
        !logged.contains("<restored_transcript"),
        "native resume should not need transcript rehydration; got: {logged}"
    );
    m.hub.shutdown_all().await;
}

/// Adapters such as `codex-acp` place provider auth failures in `data.details` under `"Internal
/// error"`. `session/resume` must still treat them as auth failures and preserve `agent_session_id`.
#[tokio::test]
async fn resume_nested_data_details_auth_failure_preserves_session_id() {
    let m = MockHarness::start("codex").await;
    m.send("turn one").await.unwrap();
    let original_sid = m.session.meta().agent_session_id.expect("initial agent session id");

    m.hibernate().await;

    m.set_flag("resume_auth_in_details");
    let err = m
        .hub
        .child_for(&m.session)
        .await
        .err()
        .expect("nested data.details auth failure must fail fast");
    assert!(err.message.contains("401 authentication_failed"), "unexpected error: {err:?}");
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str),
        Some(crate::recovery::SIGN_IN_REQUIRED),
        "expected typed sign-in failure: {err:?}"
    );
    assert!(m.session.child.lock().await.is_none());
    assert_eq!(m.session.meta().agent_session_id.as_deref(), Some(original_sid.as_str()));
    let new_calls =
        std::fs::read_to_string(m.ctrl.join("session_new.log")).unwrap().lines().count();
    assert_eq!(new_calls, 1, "session/new must NOT be called");

    m.clear_flag("resume_auth_in_details");
    let answer = m.send("turn two").await.expect("native resume should succeed once auth recovers");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));
    assert_eq!(m.session.meta().agent_session_id.as_deref(), Some(original_sid.as_str()));
    m.hub.shutdown_all().await;
}

/// Verifies `ColdStartGuard` when an external caller cancels/drops `child_for` mid-`session/resume`:
/// the half-initialized child is detached immediately on drop and never wedges later prompts.
#[tokio::test]
async fn cancelled_cold_start_detaches_half_initialized_child() {
    let m = MockHarness::start("fake-acp").await;
    m.send("turn one").await.unwrap();
    m.hibernate().await;

    m.set_flag("hang_resume");
    {
        let hub = m.hub.clone();
        let session = m.session.clone();
        let mut wake = Box::pin(async move { hub.child_for(&session).await });
        let entered = m.ctrl.join("resume_entered");
        tokio::select! {
            _ = &mut wake => panic!("wake finished while session/resume was hung"),
            _ = async {
                while !entered.exists() {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            } => {}
        }
        // Dropping `wake` here cancels `reach_or_start` while `session.child` is installed
        // and `session.loading` is true.
    }

    assert!(
        m.session.child.lock().await.is_none(),
        "ColdStartGuard must detach session.child synchronously on cancellation"
    );
    assert!(!m.session.loading.load(Ordering::SeqCst), "ColdStartGuard must clear loading");

    m.set_flag("release_resume");
    m.clear_flag("hang_resume");
    let answer = m.send("after cancel").await.expect("prompt after cancelled wake must succeed");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));
    m.hub.shutdown_all().await;
}

/// If a live child rejects `session/prompt` with `-32002 Session not found` before doing any work,
/// acpmux detaches the stale child, respawns + resumes once, and completes the turn cleanly.
#[tokio::test]
async fn prompt_session_not_found_recovers_once_via_resume() {
    let m = MockHarness::start("antigravity").await;
    m.send("turn one").await.unwrap();
    let original_sid = m.session.meta().agent_session_id.expect("initial agent session id");
    let stale_child = m.session.child.lock().await.clone().expect("live child");

    // Next prompt on the existing child returns `-32002 Session not found: <sid>`.
    m.set_flag("drop_known_once");
    let answer = m
        .send("turn two against stale child")
        .await
        .expect("single-attempt recovery should succeed via resume");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));

    let new_child = m.session.child.lock().await.clone().expect("recovered live child");
    assert!(!Arc::ptr_eq(&stale_child, &new_child), "stale child must be replaced");
    assert_eq!(
        m.session.meta().agent_session_id.as_deref(),
        Some(original_sid.as_str()),
        "recovery should resume the original session id"
    );
    let events = m.hub.events(&m.session.id, 0, 1000).unwrap();
    assert!(
        events.iter().any(|e| e.kind == "stale_session_recovery"),
        "expected stale_session_recovery mux event"
    );
    m.hub.shutdown_all().await;
}

/// When `-32002 Session not found` hits a live child AND the recovered child cannot resume the old
/// session id, recovery falls back to `session/new` + `<restored_transcript>` rehydration.
/// And if the recovered child STILL returns `-32002`, recovery stops after one attempt (no loop).
#[tokio::test]
async fn prompt_session_not_found_rehydrates_on_new_session_and_bounds_retries() {
    let m = MockHarness::start("antigravity").await;
    m.send("remember this earlier turn").await.unwrap();
    let original_sid = m.session.meta().agent_session_id.expect("initial agent session id");

    // Force stale child to return -32002 AND recovered child to reject session/resume so it must
    // create a fresh session via session/new and rehydrate the transcript.
    m.set_flag("drop_known_once");
    m.set_flag("fail_resume");
    m.set_flag("record_prompts");
    let answer = m
        .send("continue after eviction")
        .await
        .expect("recovery should fall back to session/new + rehydrate");
    assert_eq!(answer.get("stopReason").and_then(Value::as_str), Some("end_turn"));

    let new_sid = m.session.meta().agent_session_id.expect("new agent session id");
    assert_ne!(new_sid, original_sid, "should have fallen back to a new agent session id");
    let logged = std::fs::read_to_string(m.ctrl.join("prompts.log")).unwrap();
    assert!(
        logged.contains("<restored_transcript") && logged.contains("remember this earlier turn"),
        "fresh session should receive rehydrated transcript; got: {logged}"
    );

    // Bounded to a single recovery attempt: persistent -32002 fails cleanly instead of looping.
    m.clear_flag("fail_resume");
    m.set_flag("always_not_found");
    let err = m.send("persistent not found").await.expect_err("persistent -32002 must fail");
    assert_eq!(err.code, -32002, "unexpected error: {err:?}");
    let recovery_events = m
        .hub
        .events(&m.session.id, 0, 1000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "stale_session_recovery")
        .count();
    assert_eq!(recovery_events, 2, "one recovery for turn 2 and at most one for turn 3");
    m.hub.shutdown_all().await;
}

#[test]
fn should_skip_unoffered_prompt_suggestions_replay() {
    let without_suggestions = json!([
        {"id": "mode", "currentValue": "default"},
        {"id": "model", "currentValue": "sonnet"}
    ]);
    let with_suggestions = json!([
        {"id": "mode", "currentValue": "default"},
        {"id": "prompt-suggestions", "currentValue": "on"}
    ]);

    assert!(
        super::guard::should_skip_unoffered_replay(
            Some(&without_suggestions),
            "prompt-suggestions"
        ),
        "omitted prompt-suggestions must be skipped during cold-start replay"
    );
    assert!(
        !super::guard::should_skip_unoffered_replay(Some(&with_suggestions), "prompt-suggestions"),
        "advertised prompt-suggestions must still be replayed"
    );
    assert!(
        !super::guard::should_skip_unoffered_replay(None, "prompt-suggestions"),
        "missing live configOptions should not suppress replay"
    );
    assert!(
        !super::guard::should_skip_unoffered_replay(Some(&without_suggestions), "thought_level"),
        "other options are unaffected by the prompt-suggestions guard"
    );
}
