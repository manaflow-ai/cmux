use super::*;
use crate::agent_login::{Machine, github::GhAccount};

fn dir(tag: &str) -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let d =
        std::env::temp_dir().join(format!("account-sign-in-{tag}-{}-{nanos}", std::process::id()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn row(id: &str, family: &str, name: &str) -> Value {
    json!({"id": id, "family": family, "name": name, "home": null, "builtin": false})
}

#[test]
fn only_this_machine_and_its_app_may_ask() {
    let none = json!({});
    assert!(allowed(Origin::Local, ConnAuth::LocalSocket, &none));
    assert!(allowed(Origin::LocalApp, ConnAuth::LocalApp, &none));
    assert!(!allowed(Origin::Web, ConnAuth::ListenerToken, &none));
    assert!(!allowed(Origin::Web, ConnAuth::WebDevice, &none));
    assert!(!allowed(Origin::Local, ConnAuth::None, &none));
    let e = refused();
    assert_eq!(e.data.as_ref().and_then(|d| d.get("reason")), Some(&json!(REMOTE_REFUSED)));
}

#[test]
fn the_machines_owner_may_ask_over_the_peer_route() {
    // The person's Mac forwarding its card for a chat here, by the peer token or the Cloud
    // carrier's owner header: the same owner rule `agent_login` runs.
    let forwarded = json!({"family": "github", "sessionId": "s-1"});
    for auth in [ConnAuth::PeerToken, ConnAuth::CarrierOwner] {
        assert!(allowed(Origin::Peer, auth, &forwarded), "{auth:?}");
        assert_eq!(
            allowed(Origin::Peer, auth, &forwarded),
            super::super::agent_login::allowed(Origin::Peer, auth, &forwarded)
        );
    }
}

#[test]
fn anyone_but_the_owner_is_refused_over_the_peer_route() {
    let plain = json!({"family": "codex"});
    // A paired machine, an unproven link.
    for auth in
        [ConnAuth::Device, ConnAuth::ReadOnlyDevice, ConnAuth::ListenerToken, ConnAuth::None]
    {
        assert!(!allowed(Origin::Peer, auth, &plain), "{auth:?}");
    }
    // The owner's daemon forwarding for its own Web client or a paired device.
    for via in ["web", "device"] {
        let p = json!({"family": "claude", "_meta": {"acpmux": {"via": via}}});
        assert!(!allowed(Origin::Peer, ConnAuth::PeerToken, &p), "{via}");
        assert!(!allowed(Origin::Peer, ConnAuth::CarrierOwner, &p), "{via}");
    }
}

#[test]
fn a_teammate_on_a_shared_machine_is_refused() {
    // A team machine's other members reach it through the Cloud carrier as `CarrierTeam`, served
    // as Web: never an account sign-in, whatever the request says.
    let p = json!({"family": "github"});
    assert!(!allowed(Origin::Web, ConnAuth::CarrierTeam, &p));
    assert!(!allowed(Origin::Peer, ConnAuth::CarrierTeam, &p));
}

#[tokio::test]
async fn a_shared_machine_refuses_the_owners_sign_in_too() {
    // The owner passes `allowed`, and a team machine still runs no own sign-in: every member runs
    // as the same user there, so it would be everyone's.
    assert!(allowed(Origin::Peer, ConnAuth::PeerToken, &json!({"family": "github"})));
    let root = dir("shared");
    std::fs::create_dir_all(root.join("etc/cmux")).unwrap();
    std::fs::write(root.join("etc/cmux/vm-kind"), "team\n").unwrap();
    let m = Machine { root: root.clone(), home: root.join("home") };
    let cli = Cli { program: root.join("no-such-gh").display().to_string(), ..Cli::default() };
    for agent in [Agent::Github, Agent::Codex, Agent::Claude] {
        let e = login::start_in(&m, &cli, agent, None, None).await.unwrap_err();
        assert_eq!(e.reason, reason::SHARED_MACHINE, "{agent:?}");
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn an_unknown_account_is_refused() {
    let accounts = vec![
        json!({"id": "codex-login", "family": "codex", "name": "ChatGPT", "home": null, "builtin": true}),
        json!({"id": "claude-2", "family": "claude", "name": "Claude 2", "home": "/h/claude-2", "builtin": false}),
        json!({"id": "work-key", "family": "claude", "name": "Key", "home": null, "builtin": false, "key": true}),
    ];
    for id in ["nope", "github:", "github:bad login", "github:-x", "../codex-login"] {
        let e = resolve(id, &accounts).unwrap_err();
        assert_eq!(e.reason, reason::UNKNOWN_ACCOUNT, "{id}");
    }
    assert_eq!(resolve("work-key", &accounts).unwrap_err().reason, reason::UNSUPPORTED);
    assert_eq!(
        resolve("claude-2", &accounts).unwrap(),
        Target::Listed {
            id: "claude-2".into(),
            family: "claude".into(),
            home: Some(PathBuf::from("/h/claude-2")),
            builtin: false
        }
    );
    assert!(matches!(
        resolve("codex-login", &accounts).unwrap(),
        Target::Listed { builtin: true, home: None, .. }
    ));
    assert_eq!(
        resolve("github:octo-cat", &accounts).unwrap(),
        Target::Github { login: "octo-cat".into() }
    );
}

#[test]
fn models_connections_cannot_be_targets_of_cli_account_actions() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("routes");
    let state = root.path().join("state");
    let file: RouteFile =
        serde_json::from_value(json!({"kind": "chatgpt-plan", "families": ["codex"]})).unwrap();
    routes::add(Some(&dir), "chatgpt", &file, false).unwrap();
    let claude = routes::add_claude_token(Some(&dir), "env:FIXTURE_SETUP_TOKEN", None).unwrap();
    let accounts = super::super::accounts::list(Some(&dir), &state, &routes::Bindings::default());
    for id in ["chatgpt", claude.id.as_str()] {
        assert!(routes::find(Some(&dir), id).is_ok());
        assert_eq!(resolve(id, &accounts).unwrap_err().reason, reason::UNKNOWN_ACCOUNT);
    }
    for id in [routes::CODEX_LOGIN_ROUTE_ID, "claude-login"] {
        assert!(matches!(resolve(id, &accounts), Ok(Target::Listed { builtin: true, .. })));
    }
}

#[test]
fn a_new_account_takes_the_macs_id_and_name() {
    let accounts = vec![
        row("codex-login", "codex", "ChatGPT"),
        row("claude-login", "claude", "Claude Code login"),
    ];
    assert_eq!(
        new_account("codex", &accounts, None, |_| false),
        ("codex-2".into(), "ChatGPT 2".into())
    );
    assert_eq!(
        new_account("claude", &accounts, None, |_| false),
        ("claude-2".into(), "Claude 2".into())
    );
    // A name or id in use, or a folder already there, moves to the next number.
    let mut more = accounts.clone();
    more.push(row("codex-2", "codex", "Work"));
    more.push(row("other", "claude", "ChatGPT 3"));
    assert_eq!(new_account("codex", &more, None, |_| false).0, "codex-4");
    assert_eq!(new_account("codex", &accounts, None, |id| id == "codex-2").0, "codex-3");
    // A typed name, trimmed and kept to 128 characters; a blank one is the picked name.
    let long = "x".repeat(200);
    assert_eq!(new_account("claude", &accounts, Some(&long), |_| false).1.len(), NAME_MAX);
    assert_eq!(new_account("claude", &accounts, Some("  Work  "), |_| false).1, "Work");
    assert_eq!(new_account("claude", &accounts, Some("   "), |_| false).1, "Claude 2");
    assert_eq!(
        account_home(Path::new("/u"), "claude-2"),
        PathBuf::from("/u/.cmux/accounts/claude-2")
    );
}

#[test]
fn github_rows_never_carry_a_token() {
    let got = rows(&[
        GhAccount { login: "alice".into(), active: true, signed_in: true },
        GhAccount { login: "bob".into(), active: false, signed_in: false },
    ]);
    assert_eq!(
        got,
        vec![
            json!({"id": "github:alice", "family": "github", "name": "alice", "signedIn": true, "default": true, "builtin": false}),
            json!({"id": "github:bob", "family": "github", "name": "bob", "signedIn": false, "default": false, "builtin": false}),
        ]
    );
}

/// A cancelled add lists nothing and removes only the home it made: a stand-in Claude that
/// never gets its code, a routes folder with nothing in it, and a folder beside the new home
/// that is not the add's.
#[cfg(unix)]
#[tokio::test]
async fn a_cancelled_add_lists_nothing_and_removes_only_its_home() {
    use std::os::unix::fs::PermissionsExt;
    let root = dir("cancel");
    let routes_dir = root.join("routes");
    std::fs::create_dir_all(&routes_dir).unwrap();
    let accounts_dir = root.join(".cmux/accounts");
    let neighbour = accounts_dir.join("claude-9");
    std::fs::create_dir_all(&neighbour).unwrap();
    std::fs::write(neighbour.join("keep"), "x").unwrap();
    let program = root.join("claude");
    std::fs::write(
        &program,
        "#!/bin/sh\necho 'visit: https://claude.com/cai/oauth/authorize?code=true&state=s1 '\nread code\nexit 1\n",
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();

    let before = super::super::accounts::list(
        Some(&routes_dir),
        &root.join("state"),
        &routes::Bindings::default(),
    );
    let (id, name) = new_account("claude", &before, None, |id| account_home(&root, id).exists());
    let home = account_home(&root, &id);
    let file = add_file("claude", &name, &home).expect("a route file");
    let made = make_home(&file).expect("home");
    assert!(made && home.is_dir());

    let m = Machine { root: root.clone(), home: root.clone() };
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());
    let started =
        login::start_in(&m, &cli, Agent::Claude, Some(&home), None).await.expect("started");
    assert!(started.needs_code);
    lock_pending().insert(
        started.login_id.clone(),
        Pending {
            agent: Agent::Claude,
            account: Some(id.clone()),
            route: Some(id.clone()),
            add: Some(Add { id: id.clone(), file, home: home.clone(), made }),
            busy: false,
        },
    );
    assert!(adding(&id));
    assert!(cancel(&started.login_id));
    assert!(!login::running(&started.login_id) && !adding(&id));
    assert!(!home.exists(), "the add's home stayed");
    assert!(neighbour.join("keep").is_file(), "a folder the add did not make went");
    let after = super::super::accounts::list(
        Some(&routes_dir),
        &root.join("state"),
        &routes::Bindings::default(),
    );
    assert_eq!(after.len(), before.len(), "the cancelled add was listed");
    assert!(!after.iter().any(|a| a["id"] == id.as_str()));
    // A home that was there before the add is never removed.
    drop_home(Agent::Claude, &neighbour, false);
    assert!(neighbour.is_dir());
    assert!(!cancel(&started.login_id));
    let _ = std::fs::remove_dir_all(&root);
}

fn signed(id: &str, family: &str, email: Option<&str>, default: bool) -> Value {
    json!({"id": id, "family": family, "name": format!("{id} name"), "email": email,
        "signedIn": true, "default": default, "enabled": true, "builtin": false})
}

#[test]
fn readiness_names_every_family_in_order() {
    let families: Vec<&str> = READINESS_FAMILIES.iter().map(|(f, _)| *f).collect();
    assert_eq!(families, ["github", "codex", "claude", "antigravity", "opencode"]);
    assert!(METHODS.contains(&method::MUX_ACCOUNT_READINESS));
    let names = |p: Value| readiness_families(&p).into_iter().map(|(f, _)| f).collect::<Vec<_>>();
    // The first-run Agents step asks with no families and gets its three, as before.
    assert_eq!(names(json!({})), ["github", "codex", "claude"]);
    // Meet Chief asks for its four, answered in the table's order; an unknown name is skipped.
    assert_eq!(
        names(json!({"families": ["opencode", "claude", "nope", "codex", "antigravity"]})),
        ["codex", "claude", "antigravity", "opencode"]
    );
    assert!(names(json!({"families": []})).is_empty());
}

#[test]
fn every_family_names_its_sign_in_ways_best_first() {
    assert_eq!(ways("github"), ["device"]);
    // Codex: the browser first, as an organization often turns its device codes off.
    assert_eq!(ways("codex"), ["browser", "device", "key"]);
    assert_eq!(ways("claude"), ["browser", "token", "key"]);
    assert_eq!(ways("antigravity"), ["browser", "key"]);
    assert_eq!(ways("opencode"), ["key"]);
    assert!(ways("muse").is_empty());
    for (family, _) in READINESS_FAMILIES {
        assert!(!ways(family).is_empty(), "{family}");
    }
}

#[test]
fn a_one_login_agent_is_decided_by_its_own_store_not_the_rows() {
    // An explicit native store verdict takes precedence over account rows.
    let stray = [signed("antigravity", "antigravity", Some("a@example.com"), true)];
    for family in ["antigravity", "opencode"] {
        let w = ways(family);
        assert_eq!(
            provider(family, false, Some(true), &stray),
            json!({"family": family, "state": "notInstalled", "ways": w})
        );
        assert_eq!(
            provider(family, true, Some(false), &stray),
            json!({"family": family, "state": "signInRequired", "ways": w})
        );
        assert_eq!(
            provider(family, true, Some(true), &[]),
            json!({"family": family, "state": "ready", "ways": w})
        );
    }
    assert!(
        !one_login(Agent::Codex)
            && !one_login(Agent::Claude)
            && !one_login(Agent::Antigravity)
            && one_login(Agent::OpenCode)
            && one_login(Agent::Github)
    );
    assert_eq!(agent_of("antigravity"), Some(Agent::Antigravity));
    assert_eq!(agent_of("opencode"), Some(Agent::OpenCode));
    assert_eq!(agent_of("gemini"), None);
}

/// Antigravity's multi-account sign-in passes `--gemini-dir <home>` to `agy acp --login`,
/// keeps each account's token and email isolated from `~/.gemini`, and signs out only that home.
#[cfg(unix)]
#[tokio::test]
async fn antigravity_add_passes_gemini_dir_and_keeps_accounts_isolated() {
    use std::os::unix::fs::PermissionsExt;
    let root = dir("agy-multi");
    let primary_store = root.join(".gemini");
    std::fs::create_dir_all(primary_store.join("antigravity-cli")).unwrap();
    std::fs::write(
        primary_store.join("antigravity-cli/antigravity-oauth-token"),
        r#"{"token":{"access_token":"p"},"auth_method":"oauth","id_token_email":"primary@example.com"}"#,
    )
    .unwrap();

    let second_home = account_home(&root, "antigravity-2");
    let file = add_file("antigravity", "Antigravity 2", &second_home).expect("route file");
    assert_eq!(file.provider(), "antigravity");
    let made = make_home(&file).expect("make home");
    assert!(made && second_home.is_dir());

    let args_log = root.join("agy.args");
    let program = root.join("agy");
    std::fs::write(
        &program,
        format!(
            "#!/bin/sh\n\
             printf '%s\\n' \"$@\" > '{}'\n\
             dir=''\n\
             prev=''\n\
             for a in \"$@\"; do\n\
               if [ \"$prev\" = '--gemini-dir' ]; then dir=\"$a\"; fi\n\
               prev=\"$a\"\n\
             done\n\
             echo 'Open https://accounts.google.com/o/oauth2/v2/auth?client_id=x&state=s2 to sign in'\n\
             read code\n\
             [ -n \"$dir\" ] || exit 2\n\
             mkdir -p \"$dir/antigravity-cli\"\n\
             printf '{{\"token\":{{\"access_token\":\"s\"}},\"auth_method\":\"oauth\",\"id_token_email\":\"second@example.com\"}}' > \"$dir/antigravity-cli/antigravity-oauth-token\"\n\
             exit 0\n",
            args_log.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();

    let m = Machine { root: root.clone(), home: root.clone() };
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());

    // Before sign-in, the isolated home is signed out (never inherits ~/.gemini's token).
    let before = super::super::accounts::antigravity_login(Some(&second_home));
    assert!(!before.signed_in);
    assert_eq!(before.email, None);

    let started = login::start_in_flow(
        &m,
        &cli,
        Agent::Antigravity,
        Some(&second_home),
        None,
        login::Flow::Default,
    )
    .await
    .expect("started");
    let finished = login::finish(&started.login_id, Some("auth-code-2"), None).await.expect("done");
    assert!(finished.signed_in);
    assert_eq!(finished.store, second_home);

    let argv: Vec<String> =
        std::fs::read_to_string(&args_log).unwrap().lines().map(str::to_owned).collect();
    assert_eq!(argv, vec!["acp", "--login", "--gemini-dir", &second_home.display().to_string()]);

    let second = super::super::accounts::antigravity_login(Some(&second_home));
    assert!(second.signed_in);
    assert_eq!(second.email.as_deref(), Some("second@example.com"));
    let primary = super::super::accounts::antigravity_login(Some(&primary_store));
    assert!(primary.signed_in);
    assert_eq!(primary.email.as_deref(), Some("primary@example.com"));

    // Signing out the secondary account removes only its token, leaving the primary store intact.
    login::sign_out_in(&cli, Agent::Antigravity, Some(&second_home)).await.expect("sign out");
    assert!(!super::super::accounts::antigravity_login(Some(&second_home)).signed_in);
    assert!(super::super::accounts::antigravity_login(Some(&primary_store)).signed_in);

    let _ = std::fs::remove_dir_all(&root);
}

/// Antigravity's start, as `sign_in {family: "antigravity"}` runs it: its own Google page, a
/// code to paste at finish, and that page's hosts for the app to close the tab on.
#[cfg(unix)]
#[tokio::test]
async fn antigravity_starts_its_own_google_sign_in() {
    use std::os::unix::fs::PermissionsExt;
    let root = dir("agy");
    let program = root.join("agy");
    std::fs::write(
        &program,
        "#!/bin/sh\necho 'Open https://accounts.google.com/o/oauth2/v2/auth?client_id=x&state=s1 to sign in'\nread code\nexit 1\n",
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
    let m = Machine { root: root.clone(), home: root.clone() };
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());
    let started =
        login::start_in_flow(&m, &cli, Agent::Antigravity, None, None, login::Flow::Default)
            .await
            .expect("started");
    assert!(started.needs_code);
    assert!(started.url.starts_with("https://accounts.google.com/"), "{}", started.url);
    assert!(!login::parse::page_hosts(Agent::Antigravity, &started.url).is_empty());
    assert!(cancel(&started.login_id));
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_family_without_its_cli_is_not_installed_whatever_it_lists() {
    let rows = [signed("codex-2", "codex", Some("a@example.com"), true)];
    assert_eq!(
        provider("codex", false, None, &rows),
        json!({"family": "codex", "state": "notInstalled", "ways": ways("codex")})
    );
}

#[test]
fn a_family_with_no_signed_in_account_needs_a_sign_in() {
    let mut out = signed("claude-2", "claude", None, true);
    out["signedIn"] = json!(false);
    let mut off = signed("claude-3", "claude", None, false);
    off["enabled"] = json!(false);
    let other = signed("codex-2", "codex", None, true);
    let want = json!({"family": "claude", "state": "signInRequired", "ways": ways("claude")});
    assert_eq!(provider("claude", true, None, &[out, off, other]), want);
    assert_eq!(provider("claude", true, None, &[]), want);
}

#[test]
fn ready_names_the_default_signed_in_account_else_the_first() {
    let rows = [
        signed("codex", "codex", Some("own@example.com"), false),
        signed("codex-2", "codex", Some("work@example.com"), true),
    ];
    assert_eq!(
        provider("codex", true, None, &rows),
        json!({"family": "codex", "state": "ready", "ways": ways("codex"), "account": "codex-2",
            "label": "work@example.com"})
    );
    let first = [signed("codex", "codex", None, false), signed("codex-2", "codex", None, false)];
    assert_eq!(
        provider("codex", true, None, &first),
        json!({"family": "codex", "state": "ready", "ways": ways("codex"), "account": "codex",
            "label": "codex name"})
    );
}

#[test]
fn a_github_row_is_ready_by_its_login_and_says_nothing_else() {
    let gh = rows(&[
        GhAccount { login: "alice".into(), active: false, signed_in: true },
        GhAccount { login: "bob".into(), active: true, signed_in: true },
    ]);
    let got = provider("github", true, None, &gh);
    assert_eq!(
        got,
        json!({"family": "github", "state": "ready", "ways": ways("github"), "account": "github:bob",
            "label": "bob"})
    );
    let text = got.to_string().to_ascii_lowercase();
    assert!(!text.contains("token") && !text.contains("code"));
}

#[test]
fn duplicate_email_account_matches_normalized_signed_in_rows_in_same_family() {
    let mut signed_out = signed("claude-out", "claude", Some("same@cmux.dev"), false);
    signed_out["signedIn"] = json!(false);
    let rows = [
        signed("claude-login", "claude", Some("Alice@Example.com"), true),
        signed("codex-login", "codex", Some("bob@example.com"), true),
        signed_out,
    ];
    assert_eq!(
        duplicate_email_account("claude", Some("  alice@example.com "), None, &rows).as_deref(),
        Some("claude-login")
    );
    assert_eq!(duplicate_email_account("claude", Some("bob@example.com"), None, &rows), None);
    assert_eq!(duplicate_email_account("claude", Some("same@cmux.dev"), None, &rows), None);
    assert_eq!(duplicate_email_account("claude", Some("   "), None, &rows), None);
}

#[test]
fn duplicate_email_account_keeps_an_org_account_of_one_email() {
    let mut plus = signed("codex-login", "codex", Some("alice@example.com"), true);
    plus["plan"] = json!("plus");
    let rows = [plus];
    assert_eq!(
        duplicate_email_account("codex", Some("alice@example.com"), Some("Plus"), &rows).as_deref(),
        Some("codex-login")
    );
    assert_eq!(
        duplicate_email_account("codex", Some("alice@example.com"), Some("pro"), &rows).as_deref(),
        Some("codex-login")
    );
    assert_eq!(
        duplicate_email_account("codex", Some("alice@example.com"), Some("team"), &rows),
        None
    );
    assert_eq!(
        duplicate_email_account("codex", Some("alice@example.com"), None, &rows).as_deref(),
        Some("codex-login")
    );
}

#[test]
fn reserved_id_prevents_concurrent_collision_and_releases_on_drop() {
    let tmp = tempfile::tempdir().unwrap();
    let accounts = [row("claude-login", "claude", "Claude Code login")];
    let (id1, _, guard1) = ReservedId::reserve_new("claude", &accounts, None, tmp.path());
    assert!(adding(&id1));
    let (id2, _, guard2) = ReservedId::reserve_new("claude", &accounts, None, tmp.path());
    assert_ne!(id1, id2);
    assert!(adding(&id2));
    drop(guard1);
    assert!(!adding(&id1));
    let (id3, _, guard3) = ReservedId::reserve_new("claude", &accounts, None, tmp.path());
    assert_eq!(id3, id1);
    drop(guard2);
    drop(guard3);
}

#[test]
fn drop_home_keeps_macos_claude_home_with_oauth_account() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().join("claude-2");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(
        home.join(".claude.json"),
        r#"{"oauthAccount":{"emailAddress":"dev@cmux.dev"}}"#,
    )
    .unwrap();
    drop_home(Agent::Claude, &home, true);
    assert!(home.is_dir(), "home with macOS .claude.json oauthAccount must not be deleted");
}

#[test]
fn fallback_default_ranks_subscriptions_ahead_of_api_keys_skips_unusable_and_clears_global() {
    let root = tempfile::tempdir().unwrap();
    let routes_dir = root.path().join("routes");
    let state = root.path().join("state");
    std::fs::create_dir_all(&routes_dir).unwrap();
    std::fs::create_dir_all(&state).unwrap();

    // Non-app-server codex harness causes ChatgptPlan set_default_binding to fail with
    // ChatgptAppServerRequired, exercising candidate iteration onto the next usable subscription.
    let mut config: crate::config::Config = serde_json::from_value(json!({
        "store": {"mode": "memory"},
        "harnesses": {"codex-acp": {"argv": ["codex-acp"], "family": "codex"}},
    }))
    .unwrap();
    config.path = Some(state.join("config.json"));
    config.profile_sources = crate::config::ProfileSources::none();
    config.profile_sources.cmux_json = Some(root.path().join("cmux.json"));

    let sub_home = root.path().join("codex-sub");
    std::fs::create_dir_all(&sub_home).unwrap();
    std::fs::write(sub_home.join("auth.json"), r#"{"tokens":{"id_token":"tok"}}"#).unwrap();

    let old_home = root.path().join("codex-old");
    std::fs::create_dir_all(&old_home).unwrap();
    routes::add(
        Some(&routes_dir),
        "codex-old",
        &routes::file_from_json(&json!({
            "kind": "direct-subscription",
            "families": ["codex"],
            "accountHome": old_home.display().to_string(),
        }))
        .unwrap(),
        false,
    )
    .unwrap();

    // Add an API key (id sorts alphabetically before subscription!), a ChatgptPlan that cannot
    // bind on codex-acp, and a signed-in DirectSubscription.
    routes::add(
        Some(&routes_dir),
        "a-api-key",
        &routes::file_from_json(&json!({
            "kind": "direct-api-key",
            "families": ["codex"],
            "secret": "env:FIXTURE_OPENAI_KEY",
        }))
        .unwrap(),
        false,
    )
    .unwrap();
    routes::add(
        Some(&routes_dir),
        "b-chatgpt",
        &routes::file_from_json(&json!({
            "kind": "chatgpt-plan",
            "families": ["codex"],
        }))
        .unwrap(),
        false,
    )
    .unwrap();
    crate::chatgpt::store::write(
        &state,
        "b-chatgpt",
        &crate::chatgpt::store::Record {
            client_id: crate::chatgpt::CODEX_CLIENT_ID.into(),
            sub: "sub-1".into(),
            refresh_token: "rt-1".into(),
            ..Default::default()
        },
    )
    .unwrap();
    routes::add(
        Some(&routes_dir),
        "z-codex-sub",
        &routes::file_from_json(&json!({
            "kind": "direct-subscription",
            "families": ["codex"],
            "accountHome": sub_home.display().to_string(),
        }))
        .unwrap(),
        false,
    )
    .unwrap();

    // Point global binding at codex-old (and disable built-in codex-login so host ~/.codex does
    // not interfere with the deterministic candidate order).
    let mut builtin_codex =
        routes::find(Some(&routes_dir), routes::CODEX_LOGIN_ROUTE_ID).unwrap().file;
    builtin_codex.disabled = true;
    routes::add(Some(&routes_dir), routes::CODEX_LOGIN_ROUTE_ID, &builtin_codex, true).unwrap();
    routes::set_binding(&state, "global", Some("codex-old")).unwrap();

    fallback_default_in_config(&config, "codex", "codex-old", false);
    let after = routes::bindings(&state);
    assert_eq!(after.global, None, "global binding pointing at signed-out route must be cleared");
    assert_eq!(
        after.families.get("codex").map(String::as_str),
        Some("z-codex-sub"),
        "subscription must outrank API key and skip unbindable chatgpt-plan"
    );
}

#[test]
fn codex_signs_in_with_chatgpt_in_the_browser_unless_on_a_cloud_image() {
    use crate::agent_login::Flow;
    // A person's own computer: the browser, also when nothing asked (Settings, picker, onboarding).
    assert_eq!(sign_in_flow(None, false), Flow::Browser);
    assert_eq!(sign_in_flow(Some("browser"), false), Flow::Browser);
    // The device code only when asked, or on a Cloud image with no browser of its own.
    assert_eq!(sign_in_flow(Some("device"), false), Flow::Default);
    assert_eq!(sign_in_flow(None, true), Flow::Default);
    assert_eq!(sign_in_flow(Some("browser"), true), Flow::Browser);
}

/// cmux#79890: Codex with no signed-in account (no `auth.json`) but a working route of its own
/// (the sr2 wrapper, a `model_provider` with its credential) is ready, so Chief and first run
/// do not ask for a ChatGPT sign-in. A signed-in account or a missing CLI is answered as before.
#[test]
fn codex_with_a_working_route_is_ready_without_an_account() {
    let route = "`codex` runs Codex through the `sr2` gateway, which routes it";
    let mut out = signed("codex-login", "codex", None, true);
    out["signedIn"] = json!(false);
    assert_eq!(
        routed(provider("codex", true, None, &[out.clone()]), Some(route)),
        json!({"family": "codex", "state": "ready", "ways": ways("codex"), "route": route})
    );
    assert_eq!(
        routed(provider("codex", true, None, &[out]), None),
        json!({"family": "codex", "state": "signInRequired", "ways": ways("codex")})
    );
    assert_eq!(
        routed(provider("codex", false, None, &[]), Some(route)),
        json!({"family": "codex", "state": "notInstalled", "ways": ways("codex")})
    );
    let rows = [signed("codex-2", "codex", Some("work@example.com"), true)];
    let signed_in = provider("codex", true, None, &rows);
    assert_eq!(routed(signed_in.clone(), Some(route)), signed_in);
}

/// Antigravity account adds use independent homes, so signing in a second Google account does
/// not replace the first one. Signing one account out leaves the other account listed and signed
/// in. The fake `agy` records the scoped environment and removes only the selected home.
#[cfg(unix)]
#[tokio::test]
async fn antigravity_adds_two_isolated_accounts_and_signs_out_one() {
    use std::os::unix::fs::PermissionsExt;

    let root = dir("agy-two");
    let routes_dir = root.join("routes");
    let state_dir = root.join("state");
    std::fs::create_dir_all(&routes_dir).unwrap();
    std::fs::create_dir_all(&state_dir).unwrap();
    let log = root.join("agy-env.log");
    let program = root.join("agy");
    std::fs::write(
        &program,
        r#"#!/bin/sh
printf '%s|%s|%s\n' "$HOME" "$GEMINI_HOME" "$*" >> "$TEST_LOG"
case " $* " in
  *" --login "*)
    printf '%s\n' 'Open https://accounts.google.com/o/oauth2/v2/auth?client_id=x&state=s1'
    read code || exit 1
    test "$3" = "--gemini-dir" && test "$4" = "$GEMINI_HOME" || exit 2
    store="$4"
    if [ "$code" = second ]; then
        test -L "$HOME/.gemini" || exit 5
        # Real agy keeps the token in a keychain unless told to use the file.
        test "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1 || exit 6
        store="$HOME/.gemini"
    fi
    mkdir -p "$store/antigravity-cli" || exit 3
    printf '{"id_token_email":"%s@example.com"}' "$code" > "$store/antigravity-cli/antigravity-oauth-token" || exit 4
    exit 0
    ;;
  *)
    rm -f "$GEMINI_HOME/antigravity-acp/acp_token.json"
    rm -f "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
    exit 0
    ;;
esac
"#,
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();

    let machine = Machine { root: root.clone(), home: root.clone() };
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());
    cli.env.insert("TEST_LOG".into(), log.display().to_string());
    let first = root.join(".cmux/accounts/antigravity-2");
    let second = root.join(".cmux/accounts/antigravity-3");
    std::fs::create_dir_all(&first).unwrap();
    std::fs::create_dir_all(&second).unwrap();

    // A profile can supply the store without a separate account-home argument.
    let mut profile = cli.clone();
    profile.env.insert("GEMINI_HOME".into(), first.display().to_string());
    let started_first = login::start_in_flow(
        &machine,
        &profile,
        Agent::Antigravity,
        None,
        None,
        login::Flow::Default,
    )
    .await
    .expect("first account sign-in started");
    assert!(started_first.needs_code);
    let done = login::finish(&started_first.login_id, Some("first"), None).await.unwrap();
    assert!(done.signed_in);
    assert_eq!(done.store, first);

    let started_second = login::start_in_flow(
        &machine,
        &cli,
        Agent::Antigravity,
        Some(&second),
        None,
        login::Flow::Default,
    )
    .await
    .expect("second account sign-in started");
    assert!(started_second.needs_code);
    let done = login::finish(&started_second.login_id, Some("second"), None).await.unwrap();
    assert!(done.signed_in);
    assert_eq!(done.store, second);

    let lines = std::fs::read_to_string(&log).unwrap();
    assert!(lines.contains(&format!("{}|{}|", root.display(), first.display())), "{lines}");
    let private = login::antigravity_home::private_home_of(&second);
    assert!(lines.contains(&format!("{}|{}|", private.display(), second.display())), "{lines}");

    for store in [&first, &second] {
        assert!(lines.contains(&format!("--gemini-dir {}", store.display())), "{lines}");
    }
    for (id, home, name) in
        [("antigravity-2", &first, "Antigravity 2"), ("antigravity-3", &second, "Antigravity 3")]
    {
        let file = routes::file_from_json(&json!({
            "kind": "direct-subscription",
            "families": ["antigravity"],
            "accountHome": home.display().to_string(),
            "name": name,
        }))
        .unwrap();
        routes::add(Some(&routes_dir), id, &file, false).unwrap();
    }
    let listed =
        super::super::accounts::list(Some(&routes_dir), &state_dir, &routes::Bindings::default());
    let antigravity: Vec<_> = listed.iter().filter(|a| a["family"] == "antigravity").collect();
    assert_eq!(antigravity.len(), 2, "{listed:?}");
    assert!(antigravity.iter().any(|a| a["email"] == "first@example.com"));
    assert!(antigravity.iter().any(|a| a["email"] == "second@example.com"));

    login::sign_out_in(&cli, Agent::Antigravity, Some(&first))
        .await
        .expect("first account signs out");
    assert!(!first.join("antigravity-cli/antigravity-oauth-token").exists());
    assert!(second.join("antigravity-cli/antigravity-oauth-token").exists());
    let remaining =
        super::super::accounts::list(Some(&routes_dir), &state_dir, &routes::Bindings::default());
    let first_row = remaining.iter().find(|a| a["id"] == "antigravity-2").unwrap();
    let second_row = remaining.iter().find(|a| a["id"] == "antigravity-3").unwrap();
    assert_eq!(first_row["signedIn"], false);
    assert_eq!(second_row["signedIn"], true);

    let _ = std::fs::remove_dir_all(&root);
}

/// Settings > Models' native sign-ins sign out here too; Antigravity's own login keeps its
/// accounts-list sign-out.
#[test]
fn native_sign_ins_name_their_sign_out() {
    use super::super::connections::{NativeSignOut, native_sign_out};
    assert_eq!(native_sign_out("grok-native-login"), Some(NativeSignOut::Agent(Agent::Grok)));
    assert_eq!(native_sign_out("cursor-native-login"), Some(NativeSignOut::Agent(Agent::Cursor)));
    assert_eq!(native_sign_out("gemini-login"), Some(NativeSignOut::Agent(Agent::Gemini)));
    assert_eq!(native_sign_out("muse-native-login"), Some(NativeSignOut::Muse));
    assert_eq!(native_sign_out("antigravity-login"), None);
    assert_eq!(native_sign_out("codex-login"), None);
    assert_eq!(native_sign_out("claude-2"), None);
}

/// A fake CLI whose `logout` takes `auth.json` off in `$STORE` and records its arguments.
#[cfg(unix)]
fn fake_logout_cli(root: &Path, name: &str) -> Cli {
    use std::os::unix::fs::PermissionsExt;
    let program = root.join(name);
    std::fs::write(
        &program,
        "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$TEST_LOG\"\n[ \"$1\" = logout ] || exit 2\nrm -f \"$STORE/auth.json\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());
    cli.env.insert("TEST_LOG".into(), root.join("log").display().to_string());
    cli
}

/// Grok and Cursor sign out with their CLI's own `logout`, in the store the row was read from.
#[cfg(unix)]
#[tokio::test]
async fn grok_and_cursor_native_sign_out_run_the_cli_logout() {
    let root = dir("native-logout");
    let grok_store = root.join("grok-home");
    let cursor_store = root.join(".config/cursor");
    for (agent, store, var) in
        [(Agent::Grok, &grok_store, "GROK_HOME"), (Agent::Cursor, &cursor_store, "XDG_CONFIG_HOME")]
    {
        std::fs::create_dir_all(store).unwrap();
        std::fs::write(store.join("auth.json"), "{}").unwrap();
        let mut cli = fake_logout_cli(&root, agent.program());
        let value = if agent == Agent::Grok { store.clone() } else { root.join(".config") };
        cli.env.insert(var.into(), value.display().to_string());
        cli.env.insert("STORE".into(), store.display().to_string());
        assert_eq!(&cli.store(agent), store, "{agent:?}");
        login::sign_out_in(&cli, agent, None).await.expect("signed out");
        assert!(!store.join("auth.json").exists(), "{agent:?}");
    }
    assert_eq!(std::fs::read_to_string(root.join("log")).unwrap(), "logout\nlogout\n");
    let _ = std::fs::remove_dir_all(&root);
}

/// A logout that fails or a CLI that is gone answers a reason, and the login stays.
#[cfg(unix)]
#[tokio::test]
async fn a_failed_or_missing_native_logout_says_why() {
    use std::os::unix::fs::PermissionsExt;
    let root = dir("native-logout-fail");
    let program = root.join("grok");
    std::fs::write(&program, "#!/bin/sh\nexit 1\n").unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("GROK_HOME".into(), root.display().to_string());
    let e = login::sign_out_in(&cli, Agent::Grok, None).await.unwrap_err();
    assert_eq!(e.reason, reason::FAILED);
    cli.program = root.join("no-such-grok").display().to_string();
    let e = login::sign_out_in(&cli, Agent::Grok, None).await.unwrap_err();
    assert_eq!(e.reason, reason::CLI_MISSING);
    let _ = std::fs::remove_dir_all(&root);
}

/// Gemini CLI has no logout: its sign-out takes only the Google sign-in file off, and a saved
/// key and its settings stay. A second sign-out finds nothing and is fine.
#[tokio::test]
async fn gemini_native_sign_out_takes_only_its_oauth_file() {
    let root = dir("gemini-logout");
    let store = root.join(".gemini");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::write(store.join("oauth_creds.json"), "{}").unwrap();
    std::fs::write(store.join(".env"), "GEMINI_API_KEY=k\n").unwrap();
    std::fs::write(store.join("settings.json"), "{}").unwrap();
    let mut cli = Cli { program: root.join("no-gemini").display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), root.display().to_string());
    assert_eq!(cli.store(Agent::Gemini), store);
    login::sign_out_in(&cli, Agent::Gemini, None).await.expect("signed out");
    assert!(!store.join("oauth_creds.json").exists());
    assert!(store.join(".env").exists());
    assert!(store.join("settings.json").exists());
    login::sign_out_in(&cli, Agent::Gemini, None).await.expect("nothing left is fine");
    let _ = std::fs::remove_dir_all(&root);
}

/// Muse Code signs out with `muse logout`: the harness's own `muse` when it names one.
#[cfg(unix)]
#[tokio::test]
async fn muse_native_sign_out_runs_muse_logout() {
    let root = dir("muse-logout");
    let store = root.join(".config/muse");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::write(store.join("auth.json"), "{}").unwrap();
    let mut cli = fake_logout_cli(&root, "muse");
    cli.env.insert("STORE".into(), store.display().to_string());
    login::run_logout(&cli, &["logout"], "Muse Code").await.expect("signed out");
    assert!(!store.join("auth.json").exists());

    let mut config = crate::config::Config::default();
    let profile = serde_json::from_value(json!({"argv": [cli.program, "acp"]})).unwrap();
    config.harnesses.insert("muse-code".into(), profile);
    let found = super::super::connections::muse_cli(&config).expect("the harness's muse");
    assert_eq!(found.program, cli.program);
    let _ = std::fs::remove_dir_all(&root);
}
