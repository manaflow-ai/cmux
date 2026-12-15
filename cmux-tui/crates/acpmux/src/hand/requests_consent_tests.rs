use super::*;
use std::sync::atomic::{AtomicBool, Ordering};

#[tokio::test]
async fn revocation_during_owner_approval_prevents_execution() {
    let root = tempfile::tempdir().unwrap();
    let destination = root.path().join("must-not-exist");
    let cfg = HandConfig {
        api: "https://example.com".into(),
        hand: "test".into(),
        key: "test".into(),
        profile: super::super::config::Profile::Mac,
        roots: vec![root.path().to_owned()],
        allow: vec![],
        agent_policy: "ask".into(),
    };
    let agents = Agents::default();
    let ctx = Ctx { cfg: &cfg, agents: &agents, sink: tokio::sync::mpsc::channel(1).0 };
    let granted = AtomicBool::new(true);
    let result = handle_with_consent(
        &ctx,
        "fs.write",
        &json!({"path":destination,"text":"forbidden","_level":"ask"}),
        |_| async {
            tokio::task::yield_now().await;
            granted.store(false, Ordering::SeqCst);
            Ok(true)
        },
        || {
            if granted.load(Ordering::SeqCst) {
                Ok(())
            } else {
                Err(HandError::new("consent_required", "revoked"))
            }
        },
    )
    .await;
    assert_eq!(result.unwrap_err().code, "consent_required");
    assert!(!destination.exists());
}

#[cfg(unix)]
#[tokio::test]
async fn symlink_swap_during_owner_approval_is_refused() {
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let approved = root.path().join("approved");
    std::fs::create_dir(&approved).unwrap();
    let link = root.path().join("grant");
    symlink(&approved, &link).unwrap();
    let destination = link.join("marker");
    let escaped = outside.path().join("marker");
    let cfg = HandConfig {
        api: "https://example.com".into(),
        hand: "test".into(),
        key: "test".into(),
        profile: super::super::config::Profile::Mac,
        roots: vec![root.path().to_owned()],
        allow: vec![],
        agent_policy: "ask".into(),
    };
    let agents = Agents::default();
    let ctx = Ctx { cfg: &cfg, agents: &agents, sink: tokio::sync::mpsc::channel(1).0 };
    let result = handle_with_consent(
        &ctx,
        "fs.write",
        &json!({"path":destination,"text":"escaped","_level":"ask"}),
        |_| async {
            std::fs::remove_file(&link).unwrap();
            symlink(outside.path(), &link).unwrap();
            Ok(true)
        },
        || Ok(()),
    )
    .await;
    assert_eq!(result.unwrap_err().code, "policy.path_changed");
    assert!(!escaped.exists());
}
