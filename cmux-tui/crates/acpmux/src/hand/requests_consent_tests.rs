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
async fn symlink_swap_during_owner_approval_is_refused() -> Result<(), String> {
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir().map_err(|error| error.to_string())?;
    let outside = tempfile::tempdir().map_err(|error| error.to_string())?;
    let approved = root.path().join("approved");
    std::fs::create_dir(&approved).map_err(|error| error.to_string())?;
    let link = root.path().join("grant");
    symlink(&approved, &link).map_err(|error| error.to_string())?;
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
            std::fs::remove_file(&link)
                .map_err(|error| HandError::new("test.setup", error.to_string()))?;
            symlink(outside.path(), &link)
                .map_err(|error| HandError::new("test.setup", error.to_string()))?;
            Ok(true)
        },
        || Ok(()),
    )
    .await;
    let error = match result {
        Ok(_) => return Err("request unexpectedly executed".into()),
        Err(error) => error,
    };
    assert_eq!(error.code, "policy.path_changed");
    assert!(!escaped.exists());
    Ok(())
}
