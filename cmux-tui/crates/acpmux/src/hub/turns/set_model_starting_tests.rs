#![cfg(acpmux_tests_hub)]
//! A model switch on a harness that takes its model at spawn, while the agent is still starting
//! (a fork's priming prompt holds `spawn_lock`, not the turn lock), never ends the starting agent:
//! a Fable fork of an Opus chat failed its start with "claude did not start: agent process
//! closed" when a switch came during the priming prompt's rate-limit retries (2026-12-03). The
//! agent restarts on the new model once quiet, and the next prompt waits for that restart.

use super::*;
use crate::hub::NewRequest;
use std::sync::atomic::Ordering;

#[tokio::test]
async fn a_switch_while_the_agent_starts_waits_for_the_start() {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake], "env": {"MODEL": "${model}"}}},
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
    hub.prompt(&session, vec![json!({"type": "text", "text": "hello"})], "test", false)
        .await
        .unwrap();
    let child = session.child.lock().await.clone().expect("the agent runs");

    // A start under way: no turn, the turn lock free, `spawn_lock` held.
    let starting = session.spawn_lock.clone().lock_owned().await;
    let answer = hub.set_model(&session, "claude-opus-5-5").await.unwrap();
    assert_eq!(answer["applied"], "whenQuiet", "{answer}");
    assert_eq!(session.meta().model_request.as_deref(), Some("claude-opus-5-5"));
    assert!(session.respawn_required.load(Ordering::SeqCst));
    assert!(session.respawn_when_quiet.load(Ordering::SeqCst));
    // The starting agent was not ended.
    let still = session.child.lock().await.clone().expect("the starting agent is kept");
    assert!(Arc::ptr_eq(&child, &still));
    drop(starting);

    // Between turns with nothing starting, the switch applies at once, as before.
    session.respawn_required.store(false, Ordering::SeqCst);
    session.respawn_when_quiet.store(false, Ordering::SeqCst);
    let answer = hub.set_model(&session, "claude-fable-5-2").await.unwrap();
    assert_eq!(answer["applied"], "now", "{answer}");
    assert!(session.child.lock().await.is_none());
    hub.shutdown_all().await;
}
