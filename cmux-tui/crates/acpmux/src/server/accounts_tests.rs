use super::*;
use crate::routes::RouteFile;
use std::collections::BTreeMap;

#[test]
fn the_default_is_the_family_binding_then_the_global_one_then_the_cli_login() {
    let mut b = routes::Bindings::default();
    assert!(is_default(&b, "claude", "claude-login", true));
    assert!(!is_default(&b, "claude", "claude-2", false));
    b.global = Some("claude-2".into());
    assert!(is_default(&b, "claude", "claude-2", false));
    assert!(!is_default(&b, "claude", "claude-login", true));
    b.families.insert("claude".into(), "claude-3".into());
    assert!(is_default(&b, "claude", "claude-3", false));
    assert!(!is_default(&b, "claude", "claude-2", false));
}

#[test]
fn turning_off_the_default_account_clears_its_defaults_but_not_a_chats_binding() {
    let root = std::env::temp_dir().join(format!("acpmux-accounts-off-{}", std::process::id()));
    let (dir, state) = (root.join("routes"), root.join("state"));
    std::fs::create_dir_all(&dir).unwrap();
    let file = RouteFile {
        credential_instance: None,
        name: Some("Work key".into()),
        kind: RouteKind::DirectApiKey,
        families: vec!["claude".into()],
        anthropic_base_url: None,
        openai_base_url: None,
        auth: None,
        secret: Some("env:ANTHROPIC_WORK_KEY".into()),
        claude_token_expires_at: None,
        cloud_enabled: None,
        headers: BTreeMap::new(),
        health_url: None,
        fallback: vec![],
        auto_fallback: false,
        notes: None,
        account_home: None,
        shadow_of: None,
        disabled: false,
        provider: None,
    };
    let route = routes::add(Some(&dir), "claude-key", &file, false).unwrap();
    let revision = super::super::connections::key_revision(&route.file).unwrap();
    let instance = Some(route.file.credential_instance);
    routes::update_bindings(&state, |b| {
        b.families.insert("claude".into(), "claude-key".into());
        b.families.insert("codex".into(), "codex-2".into());
        b.global = Some("claude-key".into());
        b.workspaces.insert("ws-1".into(), "claude-key".into());
        b.chats.insert("chat-1".into(), "claude-key".into());
    })
    .unwrap();
    set(
        Some(&dir),
        &state,
        "claude-key",
        None,
        None,
        Some((false, revision.clone())),
        instance.clone(),
    )
    .unwrap();
    let saved = routes::find(Some(&dir), "claude-key").unwrap();
    assert_eq!(saved.file.cloud_enabled, Some(false));
    assert_eq!(saved.file.secret, file.secret);
    assert_eq!(saved.file.disabled, file.disabled);
    set(Some(&dir), &state, "claude-key", None, None, Some((true, revision)), instance).unwrap();
    assert_eq!(routes::find(Some(&dir), "claude-key").unwrap().file.cloud_enabled, Some(true));

    set(Some(&dir), &state, "claude-key", Some(true), None, None, None).unwrap();
    assert_eq!(
        routes::bindings(&state).families.get("claude").map(String::as_str),
        Some("claude-key")
    );
    set(Some(&dir), &state, "claude-key", Some(false), None, None, None).unwrap();
    let b = routes::bindings(&state);
    assert_eq!(b.families.get("claude"), None, "a turned-off account still picks new chats");
    assert_eq!(b.global, None);
    assert_eq!(b.workspaces.get("ws-1"), None, "a workspace default moves new chats onto it too");
    assert_eq!(
        b.chats.get("chat-1").map(String::as_str),
        Some("claude-key"),
        "a bound chat keeps it"
    );
    assert_eq!(
        b.families.get("codex").map(String::as_str),
        Some("codex-2"),
        "another family's default stays"
    );
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_codex_login_names_its_plan_and_email_from_the_id_token() {
    let dir = std::env::temp_dir().join(format!("acpmux-accounts-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let claims = json!({"email": "alex@example.com",
                        "https://api.openai.com/auth": {"chatgpt_plan_type": "pro",
                            "chatgpt_account_id": "acct-1",
                            "organizations": [{"title": "Other", "is_default": false},
                                              {"title": "Acme", "is_default": true}]}});
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(claims.to_string());
    let auth = json!({"tokens": {"id_token": format!("h.{payload}.s"), "refresh_token": "x"}});
    std::fs::write(dir.join("auth.json"), auth.to_string()).unwrap();
    let login = codex_login(&dir);
    assert!(login.signed_in);
    assert_eq!(login.plan.as_deref(), Some("pro"));
    assert_eq!(login.email.as_deref(), Some("alex@example.com"));
    assert_eq!(login.org.as_deref(), Some("Acme"));
    assert_eq!(login.org_id.as_deref(), Some("acct-1"));
    std::fs::write(dir.join("auth.json"), "{}").unwrap();
    assert!(!codex_login(&dir).signed_in, "an empty login file is not a login");
    std::fs::remove_file(dir.join("auth.json")).unwrap();
    assert!(!codex_login(&dir).signed_in);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_claude_login_names_its_org_and_a_personal_one_reads_personal() {
    let dir = std::env::temp_dir().join(format!("acpmux-accounts-org-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let write = |org: &str| {
        let account = json!({"oauthAccount": {"emailAddress": "alex@example.com",
            "organizationName": org, "organizationUuid": "org-1"}});
        std::fs::write(dir.join(".claude.json"), account.to_string()).unwrap();
    };
    write("Acme Inc");
    let login = claude_login(Some(&dir));
    assert_eq!(login.org.as_deref(), Some("Acme Inc"));
    assert_eq!(login.org_id.as_deref(), Some("org-1"));
    write("alex@example.com's Organization");
    assert_eq!(claude_login(Some(&dir)).org.as_deref(), Some("Personal"));
    write("Alex\u{2019}s Organization");
    assert_eq!(claude_login(Some(&dir)).org.as_deref(), Some("Personal"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn disabled_codex_login_is_not_reported_as_default() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("routes");
    let state = root.path().join("state");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::create_dir_all(&state).unwrap();

    let mut codex = routes::find(Some(&dir), routes::CODEX_LOGIN_ROUTE_ID).unwrap().file;
    codex.disabled = true;
    routes::add(Some(&dir), routes::CODEX_LOGIN_ROUTE_ID, &codex, true).unwrap();

    let accounts = list(Some(&dir), &state, &routes::Bindings::default());
    let row =
        accounts.iter().find(|a| a["id"] == routes::CODEX_LOGIN_ROUTE_ID).expect("codex-login row");
    assert_eq!(row["enabled"], false);
    assert_eq!(row["default"], false);
    assert!(default_families_for(Some(&dir), &state, routes::CODEX_LOGIN_ROUTE_ID).is_empty());
}

#[cfg(unix)]
#[test]
fn multiple_antigravity_accounts_stay_isolated_and_switch_without_crossing_streams() {
    let root = std::env::temp_dir().join(format!("acpmux-agy-multi-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let user_home = root.join("user-home");
    let routes_dir = root.join("routes");
    let state_dir = root.join("state");
    let acct2 = root.join("accounts/antigravity-2");
    let acct3 = root.join("accounts/antigravity-3");
    let acct_empty = root.join("accounts/antigravity-empty");
    std::fs::create_dir_all(user_home.join(".gemini/antigravity-cli/conversations")).unwrap();
    std::fs::create_dir_all(&routes_dir).unwrap();
    std::fs::write(user_home.join(".gitconfig"), "[user]\nname = Test\n").unwrap();
    std::fs::write(
        user_home.join(".gemini/antigravity-cli/antigravity-oauth-token"),
        r#"{"token":{"access_token":"tok-base"},"auth_method":"oauth","id_token_email":"base@example.com"}"#,
    )
    .unwrap();

    // Prepare isolated Antigravity shadow account homes.
    let make_route = |id: &str, name: &str, home: &Path| {
        let file = routes::file_from_json(&json!({
            "name": name,
            "kind": "direct-subscription",
            "families": ["antigravity"],
            "accountHome": home.display().to_string(),
            "shadowOf": user_home.display().to_string(),
        }))
        .unwrap();
        routes::add(Some(&routes_dir), id, &file, false).unwrap()
    };
    let r2 = make_route("antigravity-2", "Antigravity 2", &acct2);
    let r3 = make_route("antigravity-3", "Antigravity 3", &acct3);
    let _r_empty = make_route("antigravity-empty", "Antigravity Empty", &acct_empty);

    // Each shadow home links safe dotfiles + conversations, NEVER the base OAuth token.
    assert!(acct2.join(".gitconfig").symlink_metadata().unwrap().file_type().is_symlink());
    assert!(
        !acct2.join(".gemini/antigravity-cli/antigravity-oauth-token").exists(),
        "new shadow account must not inherit base OAuth token"
    );
    assert!(
        !antigravity_login(Some(&acct_empty)).signed_in,
        "unsigned account home must never leak base account sign-in"
    );
    assert_eq!(antigravity_login(Some(&acct_empty)).email, None);

    // Sign in distinct accounts in acct2 and acct3 without touching user_home.
    std::fs::write(
        acct2.join(".gemini/antigravity-cli/antigravity-oauth-token"),
        r#"{"token":{"access_token":"tok-2"},"auth_method":"oauth","id_token_email":"work@example.com"}"#,
    )
    .unwrap();
    std::fs::write(
        acct3.join(".gemini/antigravity-cli/antigravity-oauth-token"),
        r#"{"token":{"access_token":"tok-3"},"auth_method":"oauth","id_token_email":"alt@example.com"}"#,
    )
    .unwrap();

    // Verify strict isolation: every account reads ONLY its own email/token.
    let base_login = antigravity_login(Some(&user_home));
    let login2 = antigravity_login(Some(&acct2));
    let login3 = antigravity_login(Some(&acct3));
    assert!(base_login.signed_in);
    assert_eq!(base_login.email.as_deref(), Some("base@example.com"));
    assert!(login2.signed_in);
    assert_eq!(login2.email.as_deref(), Some("work@example.com"));
    assert!(login3.signed_in);
    assert_eq!(login3.email.as_deref(), Some("alt@example.com"));

    // Verify accounts::list surfaces both routes with their distinct emails and default switching.
    routes::update_bindings(&state_dir, |b| {
        b.families.insert("antigravity".into(), "antigravity-2".into());
    })
    .unwrap();
    let rows = list(Some(&routes_dir), &state_dir, &routes::bindings(&state_dir));
    let row2 = rows.iter().find(|r| r["id"] == "antigravity-2").expect("antigravity-2 listed");
    let row3 = rows.iter().find(|r| r["id"] == "antigravity-3").expect("antigravity-3 listed");
    assert_eq!(row2["email"], "work@example.com");
    assert_eq!(row2["signedIn"], true);
    assert_eq!(row2["default"], true);
    assert_eq!(row3["email"], "alt@example.com");
    assert_eq!(row3["signedIn"], true);
    assert_eq!(row3["default"], false);

    // Switching an active Antigravity chat between base, acct2, and acct3 is allowed and sets
    // isolated HOME + GEMINI_HOME without crossing streams.
    assert!(crate::route_account::switch_allowed(Some(&user_home), &r2).is_ok());
    assert!(crate::route_account::switch_allowed(Some(&acct2), &r3).is_ok());
    assert_eq!(
        crate::route_account::moved_home(&r3, "antigravity", Some(&acct2)),
        Some(acct3.clone())
    );
    let mut env2 = BTreeMap::new();
    crate::route_account::set_env(&r2, "antigravity", &mut env2);
    assert_eq!(env2.get("HOME").map(String::as_str), Some(acct2.to_str().unwrap()));
    assert_eq!(
        env2.get("GEMINI_HOME").map(String::as_str),
        Some(acct2.join(".gemini").to_str().unwrap())
    );
    let mut env3 = BTreeMap::new();
    crate::route_account::set_env(&r3, "antigravity", &mut env3);
    assert_eq!(env3.get("HOME").map(String::as_str), Some(acct3.to_str().unwrap()));
    assert_eq!(
        env3.get("GEMINI_HOME").map(String::as_str),
        Some(acct3.join(".gemini").to_str().unwrap())
    );

    // Base token remained completely untouched.
    assert_eq!(antigravity_login(Some(&user_home)).email.as_deref(), Some("base@example.com"));
    let _ = std::fs::remove_dir_all(&root);
}
