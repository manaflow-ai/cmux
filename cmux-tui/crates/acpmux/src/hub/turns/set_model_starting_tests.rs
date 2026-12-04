#![cfg(acpmux_tests_hub)]
//! A model switch on a harness that takes its model at spawn, while the agent is still starting
//! (a fork's priming prompt holds `spawn_lock`, not the turn lock), never ends the starting agent:
//! a Fable fork of an Opus chat failed its start with "claude did not start: agent process
//! closed" when a switch came during the priming prompt's rate-limit retries (2026-12-03). The
//! start finishes, and the next prompt waits for the agent's restart onto the new model.

use super::*;
use crate::hub::NewRequest;
use std::sync::atomic::Ordering;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(30);

/// A hub whose one chat takes its model at spawn (`${model}` in its env) and whose agent starts
/// only once the returned gate file exists (`FAKE_START_GATE`). The chat's agent is stopped and
/// the gate closed.
async fn gated() -> (Arc<Hub>, Arc<Session>, std::path::PathBuf) {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let gate = std::env::temp_dir().join(format!("acpmux-switch-{}", uuid::Uuid::now_v7()));
    std::fs::write(&gate, b"").unwrap();
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {
            "argv": ["python3", fake],
            "env": {"MODEL": "${model}", "FAKE_START_GATE": gate.display().to_string()},
        }},
        "defaultHarness": "fake"
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    cfg.profile_sources = crate::config::ProfileSources::none();
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    hub.set_model(&session, "claude-fable-5-2").await.unwrap();
    hub.detach_child(&session).await;
    std::fs::remove_file(&gate).unwrap();
    (hub, session, gate)
}

/// Waits until a start holds `spawn_lock`.
async fn until_starting(session: &Session) {
    tokio::time::timeout(WAIT, async {
        while session.spawn_lock.try_lock().is_ok() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the agent's start began");
}

#[tokio::test]
async fn a_switch_while_the_agent_starts_lets_the_start_finish() {
    let (hub, session, gate) = gated().await;
    // A start under way (a fork's start, its priming prompt included): held at the gate.
    let start = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move { hub.child_for(&session).await.map(|_| ()) })
    };
    until_starting(&session).await;

    let answer = hub.set_model(&session, "claude-opus-5-5").await.unwrap();
    assert_eq!(answer["applied"], "whenQuiet", "{answer}");
    assert_eq!(session.meta().model_request.as_deref(), Some("claude-opus-5-5"));
    assert!(session.respawn_required.load(Ordering::SeqCst));

    // The start finishes: its agent was not ended under it ("agent process closed").
    std::fs::write(&gate, b"").unwrap();
    tokio::time::timeout(WAIT, start)
        .await
        .expect("the start ends")
        .unwrap()
        .expect("the start succeeds");
    let started = session.child.lock().await.clone().expect("the started agent runs");
    let events = hub.events(&session.id, 0, 100_000).unwrap();
    assert!(!events.iter().any(|e| e.kind == "fork_start_failed"));

    // The next prompt waits for the restart onto the switched model, then runs there.
    tokio::time::timeout(
        WAIT,
        hub.prompt(&session, vec![json!({"type": "text", "text": "hello"})], "test", false),
    )
    .await
    .expect("the prompt is answered")
    .unwrap();
    assert!(!session.respawn_required.load(Ordering::SeqCst));
    let now = session.child.lock().await.clone().expect("the restarted agent runs");
    assert!(!Arc::ptr_eq(&started, &now), "the agent restarted on the switched model");
    assert_eq!(session.meta().model_request.as_deref(), Some("claude-opus-5-5"));
    let _ = std::fs::remove_file(&gate);
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_switch_between_turns_with_nothing_starting_applies_now() {
    let (hub, session, gate) = gated().await;
    std::fs::write(&gate, b"").unwrap();
    hub.child_for(&session).await.unwrap();
    let answer = hub.set_model(&session, "claude-opus-5-5").await.unwrap();
    assert_eq!(answer["applied"], "now", "{answer}");
    assert!(session.child.lock().await.is_none());
    assert!(!session.respawn_required.load(Ordering::SeqCst));
    let _ = std::fs::remove_file(&gate);
    hub.shutdown_all().await;
}
