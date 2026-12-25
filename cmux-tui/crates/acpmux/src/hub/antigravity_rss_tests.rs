use super::super::super::*;
use crate::config::{Config, StoreMode};
use std::path::Path;
use std::sync::atomic::AtomicU64;
use std::time::Duration;

const MIB: u64 = 1 << 20;

fn text_prompt(text: &str) -> Vec<Value> {
    vec![json!({"type": "text", "text": text})]
}

async fn antigravity_chat(
    harness: &str,
) -> (Arc<Hub>, Arc<Session>, Arc<crate::clock::ManualClock>) {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            harness: {"argv": ["python3", fake]},
            "other": {"argv": ["python3", fake]},
        },
        "defaultHarness": harness,
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let clock = crate::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    hub.set_idle_child(Some(Duration::from_secs(300)));
    let req = NewRequest {
        harness: Some(harness.to_owned()),
        cwd: Some(std::env::temp_dir()),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    (hub, session, clock)
}

async fn wait_until(pred: impl Fn() -> bool) -> bool {
    for _ in 0..200 {
        if pred() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    pred()
}

#[cfg(unix)]
#[tokio::test]
async fn bloated_idle_antigravity_recycles_after_quiet_period_and_resumes_losslessly() {
    let (hub, session, clock) = antigravity_chat("antigravity").await;
    let rss = Arc::new(AtomicU64::new(2500 * MIB));
    let rss_probe = Arc::clone(&rss);
    hub.set_antigravity_rss_threshold(Some(2048 * MIB));
    hub.set_rss_probe(move |_| Some(rss_probe.load(Ordering::SeqCst)));

    hub.prompt(&session, text_prompt("turn 1"), "test", false).await.unwrap();
    let original_sid =
        session.meta().agent_session_id.clone().expect("agent_session_id saved after turn 1");
    let first_pid = session.child.lock().await.as_ref().and_then(|c| c.pid).expect("live child");

    // Even when slow-resume retention would keep this session warm for 10 min, RSS recycle
    // overrides the idle window down to `quiet_respawn()` (30 s).
    session.idle_rhythm.lock().unwrap().record_resume_ms(5_000);
    assert!(hub.rss_recycle_armed(&session), "turn end armed rss_recycle");
    assert_eq!(
        hub.idle_period_for(&session, Duration::from_secs(300)),
        super::super::quiet_respawn(),
        "bloated antigravity overrides SLOW_RESUME_IDLE to quiet_respawn"
    );

    clock.advance(super::super::quiet_respawn() + Duration::from_secs(1));
    assert!(
        wait_until(|| session.child.try_lock().is_ok_and(|c| c.is_none())).await,
        "bloated idle antigravity child must hibernate after quiet_respawn"
    );
    assert!(!hub.rss_recycle_armed(&session), "hibernation clears rss_recycle");
    assert_ne!(session.meta().hibernated_ms, 0, "hibernated_ms recorded");
    assert_eq!(
        session.meta().agent_session_id.as_deref(),
        Some(original_sid.as_str()),
        "conversation id preserved for lossless resume"
    );

    // Next prompt spawns a fresh process and resumes the same conversation ID.
    rss.store(400 * MIB, Ordering::SeqCst);
    hub.prompt(&session, text_prompt("turn 2"), "test", false).await.unwrap();
    let second_pid =
        session.child.lock().await.as_ref().and_then(|c| c.pid).expect("resumed child");
    assert_ne!(second_pid, first_pid, "resumed on a fresh harness process");
    assert_eq!(
        session.meta().agent_session_id.as_deref(),
        Some(original_sid.as_str()),
        "resumed the exact conversation id"
    );
    assert!(!hub.rss_recycle_armed(&session), "healthy resumed child not marked");
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn bloated_antigravity_never_recycles_while_subagent_is_running() {
    let (hub, session, clock) = antigravity_chat("antigravity").await;
    hub.set_antigravity_rss_threshold(Some(2048 * MIB));
    hub.set_rss_probe(|_| Some(3000 * MIB));

    hub.prompt(&session, text_prompt("spawn subagent"), "test", false).await.unwrap();
    assert!(hub.rss_recycle_armed(&session));

    // Register an active Antigravity background subagent (`invoke_subagent`).
    let mut invoke = json!({
        "sessionId": session.meta().agent_session_id.clone().unwrap_or_default(),
        "update": {
            "sessionUpdate": "tool_call",
            "toolCallId": "call-sub-1",
            "name": "invoke_subagent",
            "title": "Run invoke_subagent",
            "kind": "other",
            "status": "in_progress",
            "rawInput": {"TypeName": "self", "Role": "Worker", "Prompt": "work"}
        }
    });
    session.subagents.lock().unwrap().annotate(&mut invoke);
    assert_eq!(session.subagents.lock().unwrap().background_running(), 1);

    // Advancing past quiet_respawn AND normal idle must NOT kill the process while subagent runs.
    clock.advance(Duration::from_secs(600));
    tokio::time::sleep(Duration::from_millis(80)).await;
    assert!(
        session.child.lock().await.is_some(),
        "must not hibernate antigravity while background subagent is active"
    );
    assert!(hub.rss_recycle_armed(&session), "rss_recycle remains armed until work finishes");

    // Once the subagent completes, the bloated process hibernates cleanly after quiet_respawn.
    session.subagents.lock().unwrap().end_background();
    assert_eq!(session.subagents.lock().unwrap().background_running(), 0);
    clock.advance(super::super::quiet_respawn() + Duration::from_secs(1));
    assert!(
        wait_until(|| session.child.try_lock().is_ok_and(|c| c.is_none())).await,
        "bloated antigravity must hibernate once background subagent finishes"
    );
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn rss_recycle_spares_recovered_healthy_or_non_antigravity_and_recycles_on_prompt_boundary() {
    // 1. Non-antigravity harness with high RSS is unaffected.
    let (hub, other, _clock) = antigravity_chat("other").await;
    hub.set_antigravity_rss_threshold(Some(1024 * MIB));
    hub.set_rss_probe(|_| Some(4096 * MIB));
    hub.prompt(&other, text_prompt("hello"), "test", false).await.unwrap();
    assert!(!hub.rss_recycle_armed(&other), "non-antigravity never marked");
    hub.shutdown_all().await;

    // 2. Antigravity whose RSS drops below threshold before quiet window stays warm.
    let (hub, session, clock) = antigravity_chat("antigravity").await;
    let rss = Arc::new(AtomicU64::new(2500 * MIB));
    let probe = Arc::clone(&rss);
    hub.set_antigravity_rss_threshold(Some(2048 * MIB));
    hub.set_rss_probe(move |_| Some(probe.load(Ordering::SeqCst)));

    hub.prompt(&session, text_prompt("spike"), "test", false).await.unwrap();
    assert!(hub.rss_recycle_armed(&session));
    // Go's scavenger brings RSS back below threshold before the 30 s window expires.
    rss.store(900 * MIB, Ordering::SeqCst);
    clock.advance(super::super::quiet_respawn() + Duration::from_secs(1));
    assert!(
        wait_until(|| !hub.rss_recycle_armed(&session)).await,
        "rss_recycle clears when RSS drops below threshold"
    );
    assert!(
        session.child.lock().await.is_some(),
        "recovered antigravity stays warm instead of cold-restarting"
    );

    // 3. Back-to-back prompt while bloated recycles at the turn boundary (`turns.rs`).
    rss.store(2600 * MIB, Ordering::SeqCst);
    hub.prompt(&session, text_prompt("bloat again"), "test", false).await.unwrap();
    assert!(hub.rss_recycle_armed(&session));
    let bloated_pid = session.child.lock().await.as_ref().and_then(|c| c.pid).expect("bloated pid");

    // Next prompt arrives immediately (before 30 s idle timeout) -> recycles at turn boundary.
    hub.prompt(&session, text_prompt("immediate follow-up"), "test", false).await.unwrap();
    let fresh_pid = session.child.lock().await.as_ref().and_then(|c| c.pid).expect("fresh pid");
    assert_ne!(fresh_pid, bloated_pid, "bloated antigravity recycled at prompt turn boundary");
    hub.shutdown_all().await;
}
