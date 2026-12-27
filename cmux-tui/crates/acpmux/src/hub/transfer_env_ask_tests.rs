use super::*;

fn hub(dir: &std::path::Path) -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    let profile = json!({"argv": ["true"], "env": {"ANTHROPIC_BASE_URL": "http://x"}});
    cfg.harnesses.insert("claude".into(), serde_json::from_value(profile).unwrap());
    let preset = json!({"harness": "claude", "env": {"OPENAI_API_KEY": "k"}});
    cfg.presets.insert("fast".into(), serde_json::from_value(preset).unwrap());
    cfg.store.mode = crate::config::StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

#[tokio::test]
async fn a_target_names_the_recorded_env_a_start_there_would_lack() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let asked = |preset: Value| {
        json!({"sessionId": "s1", "session": {"harness": "claude"}, "preset": preset,
               "env": ["ANTHROPIC_BASE_URL", "OPENAI_API_KEY", "GITHUB_TOKEN", "CLAUDE_CONFIG_DIR"]})
    };
    let before = crate::session_manifest::env_lacking_at_move();
    // Its preset there adds one; the profile has another; no one has the third. The store
    // home is set by each start, never asked.
    assert_eq!(hub.env_lacking_with(true, &asked(json!("fast")), None).await, ["GITHUB_TOKEN"]);
    assert_eq!(
        hub.env_lacking_with(true, &asked(Value::Null), None).await,
        ["GITHUB_TOKEN", "OPENAI_API_KEY"]
    );
    assert!(crate::session_manifest::env_lacking_at_move() >= before + 2);
    // Off here: nothing is built or said.
    assert!(hub.env_lacking_with(false, &asked(json!("fast")), None).await.is_empty());
    // A harness this daemon has no profile for: the admission refuses it, nothing is said here.
    assert!(hub.env_lacking_with(true, &asked(Value::Null), Some("nope")).await.is_empty());
    // Nothing recorded: nothing asked.
    let none = json!({"sessionId": "s1", "session": {"harness": "claude"}});
    assert!(hub.env_lacking_with(true, &none, None).await.is_empty());
}

#[tokio::test]
async fn a_hub_move_names_the_recorded_env_its_target_lacks_in_its_answer() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let manifest = json!({"sessionId": "s1", "session": {"harness": "claude", "name": "lane"}});
    let body = |preset: Value| json!({"envAsk": {"names": ["OPENAI_API_KEY", "GITHUB_TOKEN"], "preset": preset}});
    let ask = hub_ask(&body(json!("fast")), &manifest).unwrap();
    assert_eq!(ask["session"]["harness"], "claude");
    assert_eq!(ask["env"], json!(["OPENAI_API_KEY", "GITHUB_TOKEN"]));
    // Asked under the switch, as a preflight is: the preset there adds one, no one has the other.
    assert_eq!(hub.env_lacking_with(true, &ask, None).await, ["GITHUB_TOKEN"]);
    let bare = hub_ask(&body(Value::Null), &manifest).unwrap();
    assert_eq!(hub.env_lacking_with(true, &bare, None).await, ["GITHUB_TOKEN", "OPENAI_API_KEY"]);
    // A source older than the question sends no names: nothing is asked.
    assert!(hub_ask(&json!({}), &manifest).is_none());
    assert!(hub.env_lacking_for_move(&json!({}), &manifest).await.is_empty());
}

#[tokio::test]
async fn preflight_auth_check_refuses_signed_out_or_expired_and_allows_signed_in() {
    use crate::harness_health::{Auth, HarnessHealth, channel::Channel};
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let manifest = json!({
        "schema": crate::transfer_preflight::TRANSFER_SCHEMA,
        "sessionId": "s-auth-1",
        "session": {"harness": "claude"},
        "files": [],
    });
    let row = |id: &str, auth: Auth, login: Option<&str>| HarnessHealth {
        id: id.into(),
        program: id.into(),
        path: Some("/usr/bin/true".into()),
        channel: Channel::Native,
        package: None,
        version: Some("1.0.0".into()),
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth,
        auth_detail: None,
        login: login.map(str::to_owned),
        update: None,
        problem: None,
        checked_at: 1,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    };

    // Unprobed health does not block.
    let unprobed = hub.transfer_preflight(&json!({"manifest": manifest})).await.unwrap();
    assert_eq!(unprobed["takes"], true);
    assert!(unprobed.get("auth").is_none());

    // Signed out fails closed with `transfer.auth` and login hint (never cloning tokens).
    hub.health.set_rows_for_test(vec![row("claude", Auth::SignedOut, Some("claude login"))]);
    let err = hub.transfer_preflight(&json!({"manifest": manifest})).await.unwrap_err();
    assert!(err.message.starts_with("transfer.auth:"), "{}", err.message);
    assert!(err.message.contains("claude login"), "{}", err.message);
    assert!(err.message.contains("never copies OAuth tokens"), "{}", err.message);

    // Expired also fails closed.
    hub.health.set_rows_for_test(vec![row("claude", Auth::Expired, Some("claude login"))]);
    let err = hub.transfer_preflight(&json!({"manifest": manifest})).await.unwrap_err();
    assert!(err.message.starts_with("transfer.auth:"), "{}", err.message);
    assert!(err.message.contains("expired"), "{}", err.message);

    // Unknown does not block.
    hub.health.set_rows_for_test(vec![row("claude", Auth::Unknown, None)]);
    let unknown = hub.transfer_preflight(&json!({"manifest": manifest})).await.unwrap();
    assert_eq!(unknown["takes"], true);

    // Signed in passes and reports `"auth": "signedIn"`.
    hub.health.set_rows_for_test(vec![row("claude", Auth::SignedIn, None)]);
    let signed = hub.transfer_preflight(&json!({"manifest": manifest})).await.unwrap();
    assert_eq!(signed["takes"], true);
    assert_eq!(signed["auth"], "signedIn");
}

#[tokio::test]
async fn a_numbered_antigravity_move_needs_its_own_sign_in_on_the_target()
-> Result<(), Box<dyn std::error::Error>> {
    for mine in ["antigravity-6", "work", "antigravity-work"] {
        check_numbered_move(mine).await?;
    }
    Ok(())
}

async fn check_numbered_move(mine: &str) -> Result<(), Box<dyn std::error::Error>> {
    use crate::harness_health::{Auth, HarnessHealth};
    const FAMILY: &str = "antigravity-6";
    const OTHER: &str = "antigravity-2";
    let dir = tempfile::tempdir()?;
    let hub = hub(dir.path());
    let row = |id: &str, auth: Auth| -> serde_json::Result<HarnessHealth> {
        serde_json::from_value(json!({
            "id": id, "auth": auth, "program": "agy", "channel": "native",
            "outdated": false, "checkedAt": 1,
        }))
    };
    // The preview only has the chat info. The real manifest also names the agent.
    let preview =
        crate::transfer_preflight::manifest("s-agy", &json!({"harness": mine, "family": FAMILY}));
    let params = json!({"manifest": preview});
    let manifest = json!({
        "schema": crate::transfer_preflight::TRANSFER_SCHEMA, "sessionId": "s-agy",
        "session": {"harness": mine}, "harnessFamily": FAMILY, "harnessAgent": "antigravity", "files": [],
    });
    for (id, family) in [(mine, FAMILY), (OTHER, OTHER), ("antigravity", "antigravity")] {
        let profile = serde_json::from_value(json!({"argv": ["true"], "family": family}))?;
        hub.config.write().await.harnesses.insert(id.into(), profile);
    }
    let other = row(OTHER, Auth::SignedIn)?;
    hub.health.set_rows_for_test(vec![other.clone(), row(mine, Auth::SignedIn)?]);
    let ok = hub.transfer_preflight(&params).await.map_err(|err| err.message)?;
    assert_eq!(ok["auth"], "signedIn");
    assert!(ok.get("landsOn").is_none());
    assert_eq!(
        hub.receive_admission(&manifest, None, None, false).await.map_err(|err| err.message)?,
        None
    );

    // An unprobed default profile cannot borrow the numbered alias's sign-in.
    let default =
        crate::transfer_preflight::manifest("s-default", &json!({"harness": "antigravity"}));
    let answer =
        hub.transfer_preflight(&json!({"manifest": default})).await.map_err(|e| e.message)?;
    assert!(answer.get("auth").is_none());
    // Explicit mapping must check the selected destination, not the source's health.
    let mapped = json!({"manifest": default, "asHarness": mine});
    let ok = hub.transfer_preflight(&mapped).await.map_err(|e| e.message)?;
    assert_eq!(ok["landsOn"], mine);
    assert_eq!(ok["auth"], "signedIn");

    // A positive check on a sibling cannot stand in for a missing or stale observation.
    for state in [None, Some(Auth::Unknown), Some(Auth::Expired), Some(Auth::SignedOut)] {
        let mut rows = vec![other.clone(), row("antigravity", Auth::SignedIn)?];
        if let Some(auth) = state {
            rows.push(row(mine, auth)?);
        }
        hub.health.set_rows_for_test(rows);
        let err = hub.transfer_preflight(&params).await.unwrap_err();
        assert!(err.message.starts_with("transfer.auth:"), "{}", err.message);
        assert!(err.message.contains(mine), "{}", err.message);
        let mapped_err = hub.transfer_preflight(&mapped).await.unwrap_err();
        assert!(mapped_err.message.starts_with("transfer.auth:"));
        assert!(mapped_err.message.contains(mine));
        // The state may have changed since the preview.
        assert!(hub.receive_admission(&manifest, None, None, false).await.is_err());
    }

    hub.health.set_rows_for_test(vec![other, row(mine, Auth::SignedIn)?]);
    hub.config.write().await.unavailable.insert(mine.into(), "unavailable".into());
    assert!(hub.transfer_preflight(&params).await.is_err());
    assert!(hub.receive_admission(&manifest, None, None, false).await.is_err());
    hub.config.write().await.unavailable.remove(mine);
    hub.config.write().await.harnesses.remove(mine);
    // The health snapshot still contains the removed profile until the next check.
    let answer =
        hub.transfer_preflight(&json!({"manifest": default})).await.map_err(|e| e.message)?;
    assert!(answer.get("auth").is_none(), "borrowed health from removed {mine}");
    let err = hub.transfer_preflight(&params).await.unwrap_err();
    assert!(err.message.starts_with("transfer.harness:"), "{}", err.message);
    assert!(err.message.contains(mine));
    assert!(hub.receive_admission(&manifest, None, None, false).await.is_err());
    Ok(())
}
