use super::*;

#[tokio::test]
async fn antigravity_chat_accepts_its_own_login_and_invalidates_old_failure() {
    let home = tempfile::tempdir().unwrap();
    let agy_store = home.path().join(".gemini");
    let cfg: Config = serde_json::from_value(json!({
        "harnesses": {"antigravity": {"argv": ["agy", "acp"],
            "env": {"GEMINI_HOME": agy_store}}},
        "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = crate::store::open(&cfg.store, home.path()).unwrap();
    let hub = Hub::new(cfg, store);
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "agy-login", "name": "agy-login",
        "harness": "antigravity", "cwd": home.path(), "status": "idle",
        "createdAt": 1, "updatedAt": 1,
        "lastTurn": {"turnId": "failed-turn", "status": "failed", "endedAt": 2,
            "errorKind": "auth.signed_out", "errorText": "Authentication required"}
    }))
    .unwrap();
    hub.install_stored_session(meta, false, false, true);
    let session = hub.resolve("agy-login").unwrap();
    // #69330: Antigravity signs in as itself, to its own store (`GEMINI_HOME`), not as Gemini.
    let (profile, route) = hub.login_profile(&session, "antigravity").await.unwrap();
    assert_eq!(account_home("antigravity", &profile.env), Some(agy_store.clone()));
    assert!(hub.login_profile(&session, "gemini").await.is_err());
    assert!(hub.login_profile(&session, "codex").await.is_err());
    hub.login_changed("antigravity", &agy_store, route.as_deref()).await.unwrap();
    assert!(session.meta().auth_change.is_some());
    assert_eq!(session_evidence(&session.meta()).unwrap().state, State::Unknown);
}

fn turn(status: &str, kind: Option<&str>, text: &str, at: u64) -> Value {
    json!({"status": status, "errorKind": kind, "errorText": text, "endedAt": at})
}

fn facts(probe: Option<&str>, last: Option<Value>, check: Option<Result<Auth, &str>>) -> Facts {
    Facts {
        harness: "claude".into(),
        route_id: probe.map(|_| "proxy".into()),
        probe: probe.map(|s| (5, json!({"status": s, "message": format!("HTTP: {s}")}))),
        turn: last.as_ref().and_then(turn_evidence).map(|t| ("chat-1".into(), t)),
        check: check.map(|c| (9, c.map(|a| (a, "`check` ran".into())).map_err(str::to_owned))),
        login: Some("claude auth login".into()),
        route_kind: None,
        provider: Some("anthropic".into()),
    }
}

/// Each state from the evidence that gives it, with its source and when it was seen.
#[test]
fn each_state_comes_from_its_evidence() {
    let signed_out = turn("failed", Some("auth.signed_out"), "Not logged in", 7);
    let expired = turn("failed", Some("auth.expired"), "OAuth token has expired", 7);
    for (f, state, source, at) in [
        (
            facts(None, Some(turn("completed", None, "", 7)), None),
            State::Ready,
            Source::Turn,
            Some(7),
        ),
        (facts(None, Some(signed_out), None), State::SignedOut, Source::Turn, Some(7)),
        (facts(None, Some(expired), None), State::Expired, Source::Turn, Some(7)),
        (
            facts(Some("auth_needed"), None, None),
            State::RouteAuthNeeded,
            Source::RouteProbe,
            Some(5),
        ),
        (
            facts(Some("unreachable"), None, None),
            State::RouteUnreachable,
            Source::RouteProbe,
            Some(5),
        ),
        (facts(None, None, Some(Ok(Auth::Expired))), State::Expired, Source::AuthCheck, Some(9)),
        (facts(None, None, Some(Ok(Auth::SignedIn))), State::Ready, Source::AuthCheck, Some(9)),
        (
            facts(None, None, Some(Ok(Auth::SignedOut))),
            State::SignedOut,
            Source::AuthCheck,
            Some(9),
        ),
        (facts(None, None, None), State::Unknown, Source::None, None),
        (facts(None, None, Some(Ok(Auth::Unknown))), State::Unknown, Source::AuthCheck, Some(9)),
    ] {
        let out = f.decide();
        assert_eq!((out.state, out.source, out.evidence_at), (state, source, at), "{out:?}");
        let blocks = matches!(state, State::SignedOut | State::Expired | State::RouteAuthNeeded);
        assert_eq!(out.login.is_some(), blocks, "{out:?}");
    }
}

#[test]
fn a_new_refusal_supersedes_an_old_success_but_presence_does_not_clear_a_failure() {
    for auth in [Auth::Expired, Auth::SignedOut] {
        let f = facts(None, Some(turn("completed", None, "", 7)), Some(Ok(auth)));
        assert!(!f.settled(), "an old success permits an explicit fresh check");
        let out = f.decide();
        assert_eq!(out.source, Source::AuthCheck);
        assert!(matches!(out.state, State::Expired | State::SignedOut));
    }
    for check in [Ok(Auth::SignedIn), Ok(Auth::Unknown), Err("network error")] {
        let out =
            facts(None, Some(turn("failed", Some("auth.expired"), "expired", 7)), Some(check))
                .decide();
        assert_eq!((out.state, out.source), (State::Expired, Source::Turn));
    }
    let out =
        facts(None, Some(turn("completed", None, "", 7)), Some(Err("network error"))).decide();
    assert_eq!((out.state, out.source), (State::Ready, Source::Turn));
}

#[test]
fn credential_change_survives_metadata_reload_without_changing_turn_history() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "chat", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    assert!(meta.auth_change.is_none(), "older metadata remains readable");
    let history =
        crate::store::CompactJson::from(turn("failed", Some("auth.expired"), "expired", 7));
    meta.last_turn = Some(history.clone());
    mark_credentials_changed(&mut meta, 9);
    let encoded = serde_json::to_value(&meta).unwrap();
    let mut restored: SessionMeta = serde_json::from_value(encoded).unwrap();
    assert_eq!(restored.last_turn, Some(history));
    assert_eq!(session_evidence(&restored).unwrap().state, State::Unknown);
    restored.last_turn = Some(turn("failed", Some("auth.expired"), "still expired", 10).into());
    assert_eq!(session_evidence(&restored).unwrap().state, State::Expired);
}

/// No evidence, a check that could not answer, a connection error or a cancel: unknown,
/// never signed out.
#[test]
fn no_evidence_and_transport_errors_are_unknown() {
    for last in [
        turn("failed", None, "API Error: Connection error.", 7),
        turn("failed", Some("agent.exited"), "agent process closed", 7),
        turn("cancelled", None, "", 7),
    ] {
        assert_eq!(turn_evidence(&last), None, "{last}");
        assert_eq!(facts(None, Some(last), None).decide().state, State::Unknown);
    }
    let out =
        facts(None, None, Some(Err("Claude Code may keep its login in its keychain"))).decide();
    assert_eq!((out.state, out.source, out.evidence_at), (State::Unknown, Source::None, None));
    assert!(out.detail.contains("keychain"), "{out:?}");
    // A turn recorded before the auth kinds is read by its text.
    let old = turn("failed", None, "Not logged in · Please run /login", 7);
    assert_eq!(turn_evidence(&old).map(|t| t.state), Some(State::SignedOut));
}

/// An agent's error of many lines and sentences is one sentence in `detail`.
#[test]
fn a_detail_is_one_sentence() {
    let text = "API Error: 401 OAuth token has expired. Please run /login\n\nat step 2";
    let out = facts(None, Some(turn("failed", Some("auth.expired"), text, 7)), None).decide();
    assert_eq!(out.detail, "its last turn failed: API Error: 401 OAuth token has expired.");
    assert_eq!(
        one_sentence("not logged in\nrun claude auth login"),
        "not logged in run claude auth login"
    );
    assert_eq!(one_sentence("see e.g. the docs"), "see e.g. the docs");
    assert_eq!(one_sentence("not logged in. run /login"), "not logged in.");
    assert_eq!(
        one_sentence("Claude said: \"OAuth token expired.\" Please run /login"),
        "Claude said: \"OAuth token expired.\""
    );
    assert_eq!(one_sentence("Error! try again"), "Error!");
    assert_eq!(one_sentence("use v2.1 i.e. the new one"), "use v2.1 i.e. the new one");
    let long = one_sentence(&"word ".repeat(100));
    assert!(long.chars().count() <= DETAIL_CHARS && long.ends_with('…'), "{long}");
}

/// Each refusal names whose credential it is (user, Nov 19: "hard to tell if cmux is signed
/// out or the model provider is signed out"): an OpenCode Go key the provider expired is that
/// provider's API key, never a login; Claude's expired OAuth is its login; a 401 on the cmux
/// model router is the cmux account.
#[test]
fn a_refusal_names_whose_credential_it_is() {
    let opencode = "Internal error: This API key has expired. Create a new API key in OpenCode \
                        Console and replace it in your client or secret store. Signing in again \
                        will not renew this key.";
    let mut f = facts(None, Some(turn("failed", Some("auth.expired"), opencode, 7)), None);
    f.harness = "opencode".into();
    f.provider = provider_of(Some("opencode-go/deepseek-v4.1-flash"), "opencode");
    let out = f.decide();
    assert_eq!(out.state, State::Expired);
    assert_eq!(out.credential, Some(Credential::ApiKey), "{out:?}");
    assert_eq!(out.provider.as_deref(), Some("opencode-go"));

    let raw = "Internal error: turn failed: 401: {\"type\":\"authentication_error\",\"code\":\"api_key_expired\"}";
    assert_eq!(credential_of(raw), Credential::ApiKey);
    assert_eq!(credential_of("Invalid API key · Fix external API key"), Credential::ApiKey);
    // Claude Code's own sign-in, though its words name a key: /login renews it.
    assert_eq!(credential_of("Invalid API key · Please run /login"), Credential::Login);
    // Kiro's refusal names its key variable as one way, its own login as the other: Sign In
    // (`kiro-cli login`), never Replace key (Kiro CLI 3.9.0, 2026-12-14).
    assert_eq!(
        credential_of(
            "Authentication required. Not logged in. Set the KIRO_API_KEY environment variable or \
             run `kiro-cli login` first. Then reconnect to start the Kiro agent."
        ),
        Credential::Login
    );
    // Cursor's: "Please run 'agent login' first".
    assert_eq!(
        credential_of(
            "Authentication required. Please run 'agent login' first, then call authenticate() \
             with methodId 'cursor_login'."
        ),
        Credential::Login
    );

    let out = facts(
        None,
        Some(turn("failed", Some("auth.expired"), "API Error: 401 OAuth token has expired", 7)),
        None,
    )
    .decide();
    assert_eq!(
        (out.credential, out.provider.as_deref()),
        (Some(Credential::Login), None),
        "{out:?}"
    );

    // Another route's refusal is that route's, by its id.
    let out = facts(Some("auth_needed"), None, None).decide();
    assert_eq!((out.credential, out.route_id.as_deref()), (None, Some("proxy")));
    // A ready chat names no party.
    assert_eq!(facts(None, Some(turn("completed", None, "", 7)), None).decide().credential, None);
}

#[test]
fn a_provider_comes_from_the_model_else_the_family() {
    assert_eq!(
        provider_of(Some("opencode-go/deepseek-v4.1-flash"), "opencode").as_deref(),
        Some("opencode-go")
    );
    assert_eq!(
        provider_of(Some("openrouter/deepseek/deepseek-v4"), "pi").as_deref(),
        Some("openrouter")
    );
    assert_eq!(provider_of(Some("claude-opus-5-5"), "claude").as_deref(), Some("anthropic"));
    assert_eq!(provider_of(None, "codex").as_deref(), Some("openai"));
    assert_eq!(provider_of(Some("big-pickle"), "opencode"), None);
}

/// A rate-limited or unknown probe says nothing of the sign-in: the turn answers.
#[test]
fn a_rate_limited_probe_falls_through() {
    for status in ["rate_limited", "unknown", "ok"] {
        let out = facts(Some(status), Some(turn("completed", None, "", 7)), None).decide();
        assert_eq!((out.state, out.source), (State::Ready, Source::Turn), "{status}");
        assert_eq!(out.route_id.as_deref(), Some("proxy"));
        let out = facts(Some(status), None, None).decide();
        assert_eq!(out.state, State::Unknown, "{status}");
    }
}

/// A target's account home is the one its spawn would use: a home the profile pins beats
/// a family or global route's, not one picked for the chat or the profile.
#[test]
fn a_target_keeps_the_home_its_profile_pins() {
    let route = |home: &str| routes::Route {
        id: "r".into(),
        file: serde_json::from_value(json!({"kind": "direct-subscription", "account_home": home}))
            .unwrap(),
        path: PathBuf::new(),
    };
    let at = |home: &str| BTreeMap::from([("CODEX_HOME".to_owned(), home.to_owned())]);
    let pinned = at("/accounts/A");
    let plain = BTreeMap::new();
    let b = route("/accounts/B");
    let home = |env: &BTreeMap<_, _>, scope| target_home(env, "codex", Some((&b, scope)), None);
    assert_eq!(home(&pinned, "global"), Some(PathBuf::from("/accounts/A")));
    assert_eq!(home(&pinned, "family"), Some(PathBuf::from("/accounts/A")));
    assert_eq!(home(&pinned, "chat"), Some(PathBuf::from("/accounts/B")));
    assert_eq!(home(&plain, "global"), Some(PathBuf::from("/accounts/B")));
    assert_eq!(target_home(&pinned, "codex", None, None), Some(PathBuf::from("/accounts/A")));
    let templated = BTreeMap::from([("CODEX_HOME".into(), "${cwd}/.codex".into())]);
    assert_eq!(target_home(&templated, "codex", None, None), None);
    assert_eq!(
        target_home(&templated, "codex", None, Some(Path::new("/project"))),
        Some(PathBuf::from("/project/.codex"))
    );
    // A home the defaults pin holds as the profile's does, and the profile's wins over it.
    let defaulted = with_defaults(&at("/accounts/A"), BTreeMap::new());
    assert_eq!(home(&defaulted, "global"), Some(PathBuf::from("/accounts/A")));
    let both = with_defaults(&at("/accounts/A"), at("/accounts/C"));
    assert_eq!(home(&both, "global"), Some(PathBuf::from("/accounts/C")));
}

/// A route a spawn refuses (gone, or named for the chat but not serving the harness) is an
/// error; a family or global one that does not serve it is none.
#[test]
fn a_route_is_taken_as_a_spawn_takes_it() {
    // A Claude-only route of the user's own (the built-in `cmux` route this used went with
    // cmux#57348).
    let routes = tempfile::tempdir().unwrap();
    let dir = Some(routes.path());
    let file = json!({"kind": "direct-api-key", "families": ["claude"], "secret": "keychain:work"});
    routes::add(dir, "relay", &serde_json::from_value(file).unwrap(), false).unwrap();
    let chosen = |id: &str, scope: &'static str| Some((id.to_owned(), scope));
    assert!(spawn_route_for(dir, chosen("gone", "family"), "claude").is_err());
    assert!(spawn_route_for(dir, chosen("relay", "chat"), "codex").is_err());
    assert!(spawn_route_for(dir, chosen("relay", "profile"), "codex").is_err());
    assert!(matches!(spawn_route_for(dir, chosen("relay", "global"), "codex"), Ok(None)));
    let served = spawn_route_for(dir, chosen("relay", "global"), "claude").unwrap();
    assert_eq!(served.map(|(r, scope)| (r.id, scope)), Some(("relay".into(), "global")));
    assert!(matches!(spawn_route_for(dir, None, "claude"), Ok(None)));
}

#[test]
fn a_chat_in_its_own_account_home_signs_in_there() {
    let home = Path::new("/Users/me/claude two");
    assert_eq!(
        route_account::login_command(
            Some("claude auth login".into()),
            Some(("CLAUDE_CONFIG_DIR", home))
        ),
        Some("CLAUDE_CONFIG_DIR='/Users/me/claude two' claude auth login".into())
    );
    assert_eq!(
        route_account::login_command(Some("codex login".into()), None),
        Some("codex login".into())
    );
}

#[test]
fn copilot_login_clears_only_a_prior_sign_out_in_its_own_home() {
    let tmp = tempfile::tempdir().unwrap();
    let env = BTreeMap::from([("COPILOT_HOME".into(), tmp.path().display().to_string())]);
    let config = tmp.path().join("config.json");
    for family in ["copilot", "github-copilot-cli"] {
        let changed =
            |after, state| credential_file_changed(family, &env, None, after, state, None);
        std::fs::write(&config, r#"{"lastLoggedInUser":{}}"#).unwrap();
        assert_eq!(changed(1, State::SignedOut), None);
        std::fs::write(&config, r#"{"loggedInUsers":[{"login":"alice"}]}"#).unwrap();
        let at = changed(1, State::SignedOut).unwrap();
        assert_eq!(changed(at, State::SignedOut), None);
        assert_eq!(changed(1, State::Expired), None);
    }
}

#[test]
fn claude_config_oauth_account_clears_stale_sign_out_on_macos() {
    let tmp = tempfile::tempdir().unwrap();
    let env = BTreeMap::from([("HOME".into(), tmp.path().display().to_string())]);
    let config = tmp.path().join(".claude.json");

    // Unrelated write or empty oauthAccount must not clear a prior auth failure.
    for empty in [
        r#"{"theme":"dark"}"#,
        r#"{"oauthAccount":null}"#,
        r#"{"oauthAccount":{}}"#,
        r#"{"oauthAccount":{"emailAddress":"   ","accountUuid":""}}"#,
    ] {
        std::fs::write(&config, empty).unwrap();
        assert_eq!(
            credential_file_changed("claude", &env, None, 1, State::SignedOut, None),
            None,
            "{empty}"
        );
    }

    // Writing a valid oauthAccount (emailAddress or accountUuid) clears State::SignedOut.
    std::fs::write(&config, r#"{"oauthAccount":{"emailAddress":"dev@cmux.dev"}}"#).unwrap();
    assert!(credential_file_changed("claude", &env, None, 1, State::SignedOut, None).is_some());
    // An empty home path falls back to HOME rather than looking up a relative `.claude.json`.
    assert!(
        credential_file_changed("claude", &env, Some(Path::new("")), 1, State::SignedOut, None)
            .is_some()
    );

    // Routine .claude.json writes must NOT clear State::Expired unless identity actually changed.
    let same = ClaudeConfigIdentity { email: Some("dev@cmux.dev".into()), account_uuid: None };
    assert_eq!(credential_file_changed("claude", &env, None, 1, State::Expired, None), None);
    assert_eq!(credential_file_changed("claude", &env, None, 1, State::Expired, Some(&same)), None);
    let prior = ClaudeConfigIdentity { email: Some("old@cmux.dev".into()), account_uuid: None };
    assert!(
        credential_file_changed("claude", &env, None, 1, State::Expired, Some(&prior)).is_some()
    );

    // Oversized .claude.json files (> MAX_CLAUDE_CONFIG_BYTES) are skipped safely.
    let big = format!(
        r#"{{"oauthAccount":{{"accountUuid":"uuid-1"}},"pad":"{}"}}"#,
        "x".repeat((MAX_CLAUDE_CONFIG_BYTES as usize) + 64)
    );
    std::fs::write(&config, big).unwrap();
    assert_eq!(credential_file_changed("claude", &env, None, 1, State::SignedOut, None), None);

    // Custom CLAUDE_CONFIG_DIR keeps its own .claude.json inside that directory.
    let alt = tmp.path().join("alt-claude");
    std::fs::create_dir_all(&alt).unwrap();
    std::fs::write(alt.join(".claude.json"), r#"{"oauthAccount":{"accountUuid":"acct-alt"}}"#)
        .unwrap();
    assert!(
        credential_file_changed("claude", &env, Some(&alt), 1, State::SignedOut, None).is_some()
    );
}
