//! Unit tests for `_acpmux/handoff_prepare` target rollback on persistence failure.

use super::*;
use crate::config::{Config, PermissionPolicy, StoreMode};
use std::path::PathBuf;

struct TempDir(PathBuf);

impl TempDir {
    fn new(prefix: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::now_v7()));
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn handoff_hub(dir: &Path) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "fake": {"argv": ["python3", &fake]},
            "mirror": {"argv": ["python3", &fake]},
        },
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir).unwrap();
    Hub::new(cfg, store)
}

#[tokio::test]
async fn handoff_prepare_put_failure_keeps_adopted_orphan_and_kills_new_target() {
    let dir = TempDir::new("acpmux-handoff-put-fail");
    let hub = handoff_hub(dir.path());
    let cwd = dir.path().to_path_buf();

    let src = hub
        .new_session(NewRequest {
            harness: Some("fake".into()),
            cwd: Some(cwd.clone()),
            ..NewRequest::default()
        })
        .await
        .unwrap();

    // Pre-create an orphan target tagged with TARGET_TAG that handoff_prepare will adopt.
    let orphan = hub
        .new_session(NewRequest {
            harness: Some("mirror".into()),
            cwd: Some(cwd),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let mut tag = serde_json::Map::new();
    tag.insert(TARGET_TAG.into(), Value::String("k-adopt-fail".into()));
    hub.set_tags(&orphan, Some(&tag), &[], None);

    // Block `handoffs.put` by placing a regular file where the handoffs directory belongs.
    let handoffs_path = dir.path().join("handoffs");
    std::fs::write(&handoffs_path, b"block-handoffs-dir").unwrap();

    // 1. An adopted pre-existing session must survive when `handoffs.put` fails.
    let err = hub
        .handoff_prepare(
            &json!({
                "sessionId": src.id,
                "harness": "mirror",
                "handoffKey": "k-adopt-fail",
            }),
            false,
        )
        .await
        .unwrap_err();
    assert!(err.message.contains("save handoff"), "unexpected error: {err:?}");
    let still_alive = hub
        .resolve(&orphan.id)
        .expect("failed handoffs.put must not kill an adopted pre-existing session");
    assert_ne!(
        still_alive.meta().status,
        SessionStatus::Closed,
        "adopted orphan must remain open after handoffs.put failure"
    );
    assert_eq!(hub.sessions().len(), 2);

    // 2. A newly created target must still be rolled back and killed when `handoffs.put` fails.
    let err = hub
        .handoff_prepare(
            &json!({
                "sessionId": src.id,
                "harness": "mirror",
                "handoffKey": "k-fresh-fail",
            }),
            false,
        )
        .await
        .unwrap_err();
    assert!(err.message.contains("save handoff"), "unexpected error: {err:?}");
    assert_eq!(
        hub.sessions().len(),
        2,
        "newly created target must be rolled back on handoffs.put failure"
    );
    assert!(
        hub.sessions().into_iter().all(|s| {
            s.meta().tags.get(TARGET_TAG).map(|t| t.value.as_str()) != Some("k-fresh-fail")
        }),
        "rolled-back newly created target should not remain registered"
    );

    // 3. Once persistence recovers, retrying prepare adopts the preserved orphan.
    std::fs::remove_file(&handoffs_path).unwrap();
    let ok = hub
        .handoff_prepare(
            &json!({
                "sessionId": src.id,
                "harness": "mirror",
                "handoffKey": "k-adopt-fail",
            }),
            false,
        )
        .await
        .unwrap();
    assert_eq!(ok["target"]["sessionId"], orphan.id);
    assert_eq!(hub.sessions().len(), 2);

    hub.shutdown_all().await;
}
