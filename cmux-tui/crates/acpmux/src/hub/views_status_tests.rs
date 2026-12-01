//! `_acpmux/status` answers while a chat's agent starts or ends (cmuxterm-hq#8489): every pane's
//! handshake asks it, so a status that waited on one chat's child lock drew "Waiting for the agent
//! service" in every pane.

use super::super::*;
use std::time::Duration;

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

/// A chat whose child lock is held (a detach ending its agent, a start placing one) neither holds
/// up status nor drops out of `liveAgents`.
#[tokio::test]
async fn status_answers_while_a_chat_holds_its_child_lock() {
    let dir = std::env::temp_dir().join(format!("acpmux-status-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let blocks = vec![json!({"type": "text", "text": "hi"})];
    hub.prompt_with(&s, blocks, "test", false, PromptOptions::default()).await.unwrap();
    let held = s.child.lock().await;
    assert!(held.is_some(), "the chat's agent did not start");
    let status = tokio::time::timeout(Duration::from_secs(5), hub.status())
        .await
        .expect("status waited on a chat's child lock");
    assert_eq!(status["liveAgents"], 1, "{status}");
    drop(held);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Asks within `STATUS_REUSE` share one build, asks at once wait for the one being built, and
/// `fresh` builds anew: status costs one build per window whatever the number of callers (Leo's
/// Mac, 2026-11-29: one pane asked 548 times in 10 min, 358 s of daemon time).
#[tokio::test]
async fn status_asks_share_one_build_until_fresh() {
    let dir = std::env::temp_dir().join(format!("acpmux-status-share-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let asks: Vec<_> = (0..8).map(|_| hub.status_shared(false)).collect();
    let answers = futures::future::join_all(asks).await;
    let last = &answers.last().unwrap()["statusShare"];
    assert_eq!(last["builds"], 1, "asks at once built more than once: {last}");
    assert_eq!(last["shared"], 7, "{last}");
    assert_eq!(answers[0]["pid"], answers[7]["pid"]);
    let fresh = hub.status_shared(true).await;
    assert_eq!(fresh["statusShare"]["builds"], 2, "fresh reused a build: {}", fresh["statusShare"]);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A session that starts or closes inside `STATUS_REUSE` builds anew: a shared build is reused
/// only beside the session counts it read, so a list asked right after a close never shows the
/// closed chat as live (`status_reads_the_live_sessions_and_says_the_same`).
#[tokio::test]
async fn a_session_that_starts_or_closes_builds_status_anew() {
    let dir = std::env::temp_dir().join(format!("acpmux-status-counts-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let first = hub.status_shared(false).await;
    assert_eq!(first["statusShare"]["builds"], 1);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let started = hub.status_shared(false).await;
    assert_eq!(
        started["statusShare"]["builds"], 2,
        "a start reused a build: {}",
        started["statusShare"]
    );
    assert_eq!(started["sessions"], 1, "{started}");
    let again = hub.status_shared(false).await;
    assert_eq!(
        again["statusShare"]["builds"], 2,
        "no change and still built: {}",
        again["statusShare"]
    );
    hub.kill(&s, false).await.unwrap();
    let closed = hub.status_shared(false).await;
    assert_eq!(
        closed["statusShare"]["builds"], 3,
        "a close reused a build: {}",
        closed["statusShare"]
    );
    assert_eq!(closed["closedListed"], 1, "{closed}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}
