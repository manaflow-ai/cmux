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
    // Antigravity and OpenCode list no accounts: a signed-in row of theirs (there are none
    // today) never makes them ready, and their store verdict does.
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
    assert!(one_login(Agent::OpenCode) && one_login(Agent::Github) && one_login(Agent::Gemini));
    // Antigravity adds accounts in folders of their own once its own login is in.
    assert!(!one_login(Agent::Antigravity));
    assert!(!one_login(Agent::Codex) && !one_login(Agent::Claude));
    assert_eq!(agent_of("antigravity"), Some(Agent::Antigravity));
    assert_eq!(agent_of("opencode"), Some(Agent::OpenCode));
    assert_eq!(agent_of("gemini"), Some(Agent::Gemini));
    assert_eq!(agent_of("muse"), None);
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

/// Antigravity signs in in place (Leo, 2026-12-08: "there's no thing that pops up and it takes me
/// to a terminal"): its own login and a second Google account each in a folder of their own.
#[test]
fn antigravity_accounts_sign_in_in_place_and_a_second_one_gets_its_own_folder() {
    let accounts = vec![
        json!({"id": "antigravity-login", "family": "antigravity", "name": "Antigravity login",
               "home": null, "builtin": true, "signedIn": true}),
        json!({"id": "antigravity-2", "family": "antigravity", "name": "Antigravity 2",
               "home": "/h/.cmux/accounts/antigravity-2", "builtin": false}),
    ];
    assert!(matches!(
        resolve("antigravity-login", &accounts).unwrap(),
        Target::Listed { builtin: true, home: None, .. }
    ));
    assert_eq!(
        resolve("antigravity-2", &accounts).unwrap(),
        Target::Listed {
            id: "antigravity-2".into(),
            family: "antigravity".into(),
            home: Some(PathBuf::from("/h/.cmux/accounts/antigravity-2")),
            builtin: false
        }
    );
    assert_eq!(agent_of("antigravity"), Some(Agent::Antigravity));
    assert_eq!(
        new_account("antigravity", &accounts, None, |_| false),
        ("antigravity-3".into(), "Antigravity 3".into())
    );
    let file =
        add_file("antigravity", "Antigravity 3", Path::new("/h/.cmux/accounts/antigravity-3"))
            .unwrap();
    assert_eq!(file.families, vec!["antigravity".to_owned()]);
    assert!(file.shadow_of.is_none(), "only Codex shares a shadow");
}

#[test]
fn connect_signs_antigravitys_own_login_in_first_then_adds_another() {
    let signed_out = vec![json!({"id": "antigravity-login", "family": "antigravity",
                                  "builtin": true, "signedIn": false})];
    assert!(!own_signed_in(&signed_out, "antigravity"));
    assert!(!own_signed_in(&[], "antigravity"), "no agy folder yet: its own login first");
    let signed_in = vec![json!({"id": "antigravity-login", "family": "antigravity",
                                 "builtin": true, "signedIn": true})];
    assert!(own_signed_in(&signed_in, "antigravity"));
    // A signed-in added account is not the own login.
    let added = vec![json!({"id": "antigravity-2", "family": "antigravity",
                             "builtin": false, "signedIn": true})];
    assert!(!own_signed_in(&added, "antigravity"));
}

#[test]
fn single_login_clis_sign_in_in_place_and_are_never_added() {
    for family in ["gemini", "grok", "cursor"] {
        let agent = agent_of(family).unwrap();
        assert!(SINGLE_LOGIN.contains(&agent), "{family}");
        assert!(agent.signs_in_by_link(), "{family}");
    }
    // OpenCode signs in with a key: main maps its family, and its sign-in refuses a link.
    assert!(!agent_of("opencode").unwrap().signs_in_by_link());
    assert_eq!(agent_of("pi"), None);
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
