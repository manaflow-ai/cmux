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
async fn preflight_auth_check_allows_signed_in_isolated_route_when_default_cli_is_signed_out() {
    use crate::harness_health::{Auth, HarnessHealth, channel::Channel};
    let dir = tempfile::tempdir().unwrap();
    let cfg_dir = dir.path().join("cmux-config");
    let routes_dir = cfg_dir.join("routes");
    let state_dir = dir.path().join("acpmux-state");
    std::fs::create_dir_all(&routes_dir).unwrap();
    std::fs::create_dir_all(state_dir.join("routes")).unwrap();

    // Configure isolated signed-in Claude (default-bound) and Antigravity routes.
    let claude_home = dir.path().join("accounts/claude-work");
    std::fs::create_dir_all(&claude_home).unwrap();
    std::fs::write(
        claude_home.join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"work@example.com"}}"#,
    )
    .unwrap();
    std::fs::write(
        routes_dir.join("claude-work.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Claude Work\"\nfamilies = [\"claude\"]\naccount_home = {:?}\n",
            claude_home.to_string_lossy()
        ),
    )
    .unwrap();
    std::fs::write(
        state_dir.join("routes/bindings.json"),
        r#"{"families":{"claude":"claude-work"}}"#,
    )
    .unwrap();

    let agy_home = dir.path().join("accounts/antigravity-2");
    std::fs::create_dir_all(agy_home.join("antigravity-cli")).unwrap();
    std::fs::write(agy_home.join("antigravity-cli/antigravity-oauth-token"), "ya29.test-token")
        .unwrap();
    std::fs::write(
        routes_dir.join("antigravity-2.toml"),
        format!(
            "kind = \"direct-subscription\"\nname = \"Antigravity 2\"\nfamilies = [\"antigravity\"]\naccount_home = {:?}\n",
            agy_home.to_string_lossy()
        ),
    )
    .unwrap();

    let mut cfg = crate::config::Config {
        path: Some(state_dir.join("config.json")),
        ..crate::config::Config::default()
    };
    cfg.profile_sources.cmux_json = Some(cfg_dir.join("cmux.json"));
    let claude_profile = json!({"argv": ["true"], "env": {"ANTHROPIC_BASE_URL": "http://x"}});
    let agy_profile = json!({"argv": ["true"]});
    cfg.harnesses.insert("claude".into(), serde_json::from_value(claude_profile).unwrap());
    cfg.harnesses.insert("antigravity".into(), serde_json::from_value(agy_profile).unwrap());
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());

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
    // Default CLI logins are signed out / expired, simulating a Cloud V3 / peer machine where
    // the user signed into isolated multi-account homes under ~/.cmux/accounts/.
    hub.health.set_rows_for_test(vec![
        row("claude", Auth::SignedOut, Some("claude login")),
        row("antigravity", Auth::Expired, Some("agy acp --login")),
    ]);

    let claude_manifest = json!({
        "schema": crate::transfer_preflight::TRANSFER_SCHEMA,
        "sessionId": "s-multi-claude",
        "session": {"harness": "claude"},
        "files": [],
    });
    let claude_ok = hub.transfer_preflight(&json!({"manifest": claude_manifest})).await.unwrap();
    assert_eq!(claude_ok["takes"], true);
    assert_eq!(claude_ok["auth"], "signedIn");
    assert_eq!(claude_ok["accountRoute"], "claude-work");
    assert_eq!(claude_ok["accountName"], "Claude Work");
    assert_eq!(claude_ok["accountDefault"], true);

    let agy_manifest = json!({
        "schema": crate::transfer_preflight::TRANSFER_SCHEMA,
        "sessionId": "s-multi-agy",
        "session": {"harness": "antigravity"},
        "files": [],
    });
    let agy_ok = hub.transfer_preflight(&json!({"manifest": agy_manifest})).await.unwrap();
    assert_eq!(agy_ok["takes"], true);
    assert_eq!(agy_ok["auth"], "signedIn");
    assert_eq!(agy_ok["accountRoute"], "antigravity-2");
    assert_eq!(agy_ok["accountName"], "Antigravity 2");
    assert_eq!(agy_ok["accountDefault"], false);

    // Removing the isolated route's sign-in restores the fail-closed `transfer.auth` refusal.
    std::fs::remove_file(claude_home.join(".claude.json")).unwrap();
    let err = hub.transfer_preflight(&json!({"manifest": claude_manifest})).await.unwrap_err();
    assert!(err.message.starts_with("transfer.auth:"), "{}", err.message);
}
