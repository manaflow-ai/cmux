use super::{
    Auth, Channel, HarnessHealth, HealthService, Subject, auth_failure, codex_login_in_file,
    codex_project_config,
};
use super::{channel, latest};
use serde_json::json;
use std::collections::BTreeMap;

/// `local_with` with no other subject to share a `--version` answer with.
fn local(s: Subject, home: &std::path::Path) -> HarnessHealth {
    super::local_with(s, home, &super::Versions::default())
}

/// Hermes keeps its provider and model in ~/.hermes: `hermes model` picks
/// them (an API key or a provider sign-in), which is the sign-in a Chief on
/// Hermes needs.
#[test]
fn hermes_signs_in_with_hermes_model() {
    assert_eq!(super::builtin_login("hermes"), Some("hermes model"));
}

#[test]
fn muse_signs_in_with_the_official_cli() {
    assert_eq!(super::builtin_login("muse"), Some("muse login"));
}

#[test]
fn deepseek_opens_dsh_web_sign_in() {
    assert_eq!(super::builtin_login("deepseek"), Some("dsh web --port 0"));
}

/// Cursor found on PATH (no profile) still shows a Sign In: its CLI's own login.
#[test]
fn cursor_signs_in_with_its_cli() {
    assert_eq!(super::builtin_login("cursor"), Some("cursor-agent login"));
}

/// UniiChat signs in through the CLI cmux bundles (first-run finding 2): a clean Mac has
/// no `unii`, and every Sign In (picker, Harnesses page, Settings) types this line.
#[test]
fn unii_signs_in_with_the_bundled_cli() {
    assert_eq!(super::builtin_login("unii"), Some("cmux harness login unii"));
}

#[test]
fn expired_login_probe_is_not_just_signed_out() {
    assert_eq!(auth_failure("OAuth token has expired"), Auth::Expired);
    assert_eq!(auth_failure("Not logged in"), Auth::SignedOut);
    assert_eq!(auth_failure("check failed"), Auth::SignedOut);
    assert_eq!(auth_failure("HTTP 503"), Auth::Unknown);
    assert_eq!(auth_failure("HTTP 502: authentication_failed"), Auth::Unknown);
    assert_eq!(auth_failure("Not logged in? HTTP 503: authentication_failed"), Auth::Unknown);
    assert_eq!(auth_failure("token expired? connection refused"), Auth::Unknown);
    assert_eq!(auth_failure("Your refresh token has expired; run codex login"), Auth::Expired);
    assert_eq!(auth_failure("the MCP session expired"), Auth::SignedOut);
    assert_eq!(auth_failure("Provided authentication token is expired."), Auth::Expired);
    assert_eq!(auth_failure("credential expired"), Auth::Expired);
    // Only a statement that a credential expired: not its expiry field, not a future one.
    assert_eq!(auth_failure("HTTP 400: invalid token expiry value"), Auth::SignedOut);
    assert_eq!(auth_failure("Not logged in; the credential expires in 30 days"), Auth::SignedOut);
    assert_eq!(serde_json::to_value(Auth::Expired).unwrap(), json!("expired"));
}

/// A profile whose CLI keeps its login in an account home of its own (`CODEX_HOME`,
/// `CLAUDE_CONFIG_DIR`) is checked there, so its Log In signs in there too, not the
/// default home.
#[test]
fn log_in_signs_in_the_account_home_the_check_reads() {
    let subject =
        |id: &str, family: &str, env: &[(&str, &str)], login: Option<&str>| super::Subject {
            copilot_cli: false,
            codex_cli: false,
            id: id.into(),
            program: format!("/nonexistent/{family}"),
            family: family.into(),
            check: vec![],
            env: env.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
            login: login.map(str::to_owned),
            unresolved: vec![],
            probe_error: None,
            connection: None,
        };
    let home = std::path::Path::new("/nonexistent-home");
    let login = |s| local(s, home).login;
    assert_eq!(
        login(subject("codex-work", "codex", &[("CODEX_HOME", "/Users/me/.codex-work")], None)),
        Some("CODEX_HOME=/Users/me/.codex-work codex login".into())
    );
    assert_eq!(
        login(subject(
            "claude-two",
            "claude",
            &[("CLAUDE_CONFIG_DIR", "/Users/me/claude two")],
            None
        )),
        Some("CLAUDE_CONFIG_DIR='/Users/me/claude two' claude auth login".into())
    );
    assert_eq!(
        login(subject("agy-work", "antigravity", &[("GEMINI_HOME", "/Users/me/agy work")], None)),
        Some(
            "GEMINI_HOME='/Users/me/agy work' AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 agy acp --login \
             --gemini-dir '/Users/me/agy work'"
                .into()
        )
    );
    // A profile's own login, in the same home.
    assert_eq!(
        login(subject("codex-sr", "codex", &[("CODEX_HOME", "~/.codex-sr")], Some("sr login"))),
        Some("CODEX_HOME=~/.codex-sr sr login".into())
    );
    assert_eq!(login(subject("copilot", "copilot", &[], None)), Some("copilot login".into()));
    // GitHub Copilot (OpenCode) signs in in OpenCode, never with the native CLI's `copilot login`.
    assert_eq!(
        login(subject("github-copilot", "github-copilot", &[], None)),
        Some("opencode auth login --provider github-copilot".into())
    );
    // No account home: unchanged.
    assert_eq!(login(subject("codex", "codex", &[], None)), Some("codex login".into()));
    assert_eq!(
        login(subject("gemini", "gemini", &[("CODEX_HOME", "/elsewhere")], None)),
        Some("gemini".into())
    );
}

#[tokio::test]
async fn first_check_rebinds_a_cached_login_to_the_current_profile_home() {
    let service = HealthService::new();
    service.replace_rows(vec![HarnessHealth {
        id: "codex-sr".into(),
        program: "codex".into(),
        path: None,
        channel: Channel::Standalone,
        package: None,
        version: None,
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth: Auth::SignedOut,
        auth_detail: None,
        login: Some("codex login".into()),
        update: None,
        problem: None,
        checked_at: 1,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    }]);
    let subject = Subject {
        copilot_cli: false,
        codex_cli: false,
        id: "codex-sr".into(),
        program: "codex".into(),
        family: "codex".into(),
        check: vec![],
        env: BTreeMap::from([(String::from("CODEX_HOME"), String::from("/tmp/codex-sr"))]),
        login: Some("codex login".into()),
        unresolved: vec![],
        probe_error: None,
        connection: None,
    };
    let rows = service.first_check(vec![subject]).await;
    assert_eq!(rows[0].login.as_deref(), Some("CODEX_HOME=/tmp/codex-sr codex login"));
}

#[test]
fn successful_acp_auth_updates_health_without_a_cli_probe() {
    let service = HealthService::new();
    service.replace_rows(vec![HarnessHealth {
        id: "muse".into(),
        program: "muse-acp".into(),
        path: Some("/tmp/muse-acp".into()),
        channel: Channel::Standalone,
        package: None,
        version: None,
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth: Auth::Unknown,
        auth_detail: None,
        login: Some("muse login".into()),
        update: None,
        problem: None,
        checked_at: 1,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    }]);
    let feed = service.inventory_changes();
    service.record_acp_auth_success("muse", "ACP session/new authenticated the harness");
    let row = service.rows().pop().expect("muse health row");
    assert_eq!(row.auth, Auth::SignedIn);
    assert_eq!(row.auth_detail.as_deref(), Some("ACP session/new authenticated the harness"));
    assert!(feed.has_changed().unwrap(), "the inventory feed sees the new sign-in");

    // A later check that reads the harness signed out drops the evidence.
    let mut checked = service.rows();
    checked[0].auth = Auth::SignedOut;
    service.apply_acp_auth(&mut checked);
    assert_eq!(checked[0].auth, Auth::SignedOut);
    checked[0].auth = Auth::Unknown;
    service.apply_acp_auth(&mut checked);
    assert_eq!(checked[0].auth, Auth::Unknown, "the logout's evidence is gone");

    // An id that now runs another program does not inherit the evidence.
    service.record_acp_auth_success("muse", "ACP session/new authenticated the harness");
    let mut moved = service.rows();
    moved[0].auth = Auth::Unknown;
    moved[0].path = Some("/elsewhere/muse-acp".into());
    service.apply_acp_auth(&mut moved);
    assert_eq!(moved[0].auth, Auth::Unknown, "a repointed id is not signed in");
}

/// A chat on Ollama's local models proves no ollama.com sign-in: read as one, Settings stopped
/// offering the sign-in that adds the cloud models.
#[test]
fn an_ollama_chat_is_no_sign_in() {
    let service = HealthService::new();
    service.record_acp_auth_success("ollama", "ACP session/new authenticated the harness");
    assert!(service.acp_auth.lock().unwrap().is_empty());
    service.record_acp_auth_success("muse", "ACP session/new authenticated the harness");
    assert!(service.acp_auth.lock().unwrap().contains_key("muse"));
}

fn home_with(n: usize, config: Option<&str>) -> (std::path::PathBuf, BTreeMap<String, String>) {
    let dir = std::env::temp_dir().join(format!("amx-codex-store-{}-{n}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    if let Some(text) = config {
        std::fs::write(dir.join("config.toml"), text).unwrap();
    }
    let env = BTreeMap::from([("CODEX_HOME".to_owned(), dir.display().to_string())]);
    (dir, env)
}

/// `codex login status` runs only when Codex keeps its login in a file
/// (cx-hh0vu): never when it may read the keychain.
#[test]
fn codex_login_status_runs_only_for_a_file_login() {
    for (n, (config, file)) in [
        (None, true),
        (Some("model = \"o3\"\n"), true),
        (Some("cli_auth_credentials_store = \"file\"\n"), true),
        (Some("cli_auth_credentials_store = \"keyring\"\n"), false),
        (Some("cli_auth_credentials_store = \"auto\"\n"), false),
        (Some("cli_auth_credentials_store = 1\n"), false),
        (Some("not toml ["), false),
    ]
    .into_iter()
    .enumerate()
    {
        let (dir, env) = home_with(n, config);
        assert_eq!(codex_login_in_file(&env), file, "{config:?}");
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[test]
fn codex_project_config_checks_ancestors_of_the_launch_directory() {
    let root = std::env::temp_dir().join(format!(
        "amx-codex-project-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let project = root.join("project");
    let nested = project.join("src/deep");
    std::fs::create_dir_all(project.join(".codex")).unwrap();
    std::fs::create_dir_all(&nested).unwrap();
    std::fs::write(project.join(".codex/config.toml"), "model_provider = \"local\"\n").unwrap();
    let env = BTreeMap::from([("HOME".to_owned(), root.display().to_string())]);

    assert_eq!(codex_project_config(&nested, &env), Some(true));

    let _ = std::fs::remove_dir_all(root);
}

#[cfg(unix)]
#[test]
fn codex_project_config_resolves_symlinked_directories_and_unknown_paths() {
    use std::os::unix::fs::symlink;

    let root = std::env::temp_dir().join(format!(
        "amx-codex-project-symlink-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let project = root.join("project");
    let source = project.join("src/deep");
    let alias = root.join("alias");
    std::fs::create_dir_all(project.join(".codex")).unwrap();
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(project.join(".codex/config.toml"), "model_provider = \"local\"\n").unwrap();
    symlink(project.join("src"), &alias).unwrap();
    let env = BTreeMap::from([("HOME".to_owned(), root.display().to_string())]);

    assert_eq!(codex_project_config(&alias.join("deep"), &env), Some(true));
    assert_eq!(codex_project_config(&root.join("missing"), &env), None);

    let home_codex = root.join(".codex");
    std::fs::create_dir_all(&home_codex).unwrap();
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::write(home_codex.join("config.toml"), "model_provider = \"local\"\n").unwrap();
    assert_eq!(codex_project_config(&root.join("src"), &env), Some(false));

    let custom_home = root.join("custom-codex");
    let custom_cwd = custom_home.join("src/deep");
    std::fs::create_dir_all(&custom_cwd).unwrap();
    std::fs::write(custom_home.join("config.toml"), "model_provider = \"local\"\n").unwrap();
    let env = BTreeMap::from([
        ("HOME".to_owned(), root.display().to_string()),
        ("CODEX_HOME".to_owned(), custom_home.display().to_string()),
    ]);
    assert_eq!(codex_project_config(&custom_cwd, &env), Some(false));

    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn codex_launch_overrides_do_not_produce_a_subscription_refusal() {
    for args in [
        vec!["-p", "local", "app-server"],
        vec!["--profile=local", "app-server"],
        vec!["-c", "model_provider=\"local\"", "app-server"],
        vec!["-c", "cli_auth_credentials_store=\"keyring\"", "app-server"],
    ] {
        let argv: Vec<_> = std::iter::once("codex").chain(args).collect();
        let profile = serde_json::from_value(json!({"argv": argv})).unwrap();
        let result = super::fresh_auth("codex", &profile, None);
        assert!(result.is_err(), "launch overrides require inconclusive evidence: {result:?}");
    }
}

/// A harness whose start may read the keychain is named, so a caller
/// that asks a harness its sign-in does not start it (cx-hh0vu).
#[test]
fn keychain_sign_in_names_keychain_references_and_a_codex_keychain_login() {
    let (keyring, keyring_env) = home_with(10, Some("cli_auth_credentials_store = \"keyring\"\n"));
    let (file, file_env) = home_with(11, None);
    for (argv, env, keychain) in [
        ("gemini", json!({"API_KEY": "${keychain:cmux-harness/gemini/API_KEY}"}), true),
        ("gemini", json!({"API_KEY": "${env:API_KEY}"}), false),
        ("claude-agent-acp", json!({}), true),
        ("codex-acp", json!({"CODEX_HOME": keyring_env["CODEX_HOME"]}), true),
        ("codex-acp", json!({"CODEX_HOME": file_env["CODEX_HOME"]}), false),
        ("codex-acp", json!({"CODEX_HOME": "${env:SOME_CODEX_HOME}"}), true),
    ] {
        let profile: crate::config::HarnessProfile =
            serde_json::from_value(json!({"argv": [argv], "env": env})).unwrap();
        let why = super::keychain_sign_in(argv, &profile);
        assert_eq!(why.is_some(), keychain, "{argv} {env}: {why:?}");
    }
    let _ = std::fs::remove_dir_all(keyring);
    let _ = std::fs::remove_dir_all(file);
}

/// A check starts every subject's CLI: with 8 subjects and 2 slots, never more than 2 run at
/// once, and the answers keep their order.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_check_runs_its_subjects_a_few_at_a_time() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    let (running, most) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    // Each job holds its thread 50 ms, so an unbounded run overlaps them all.
    let jobs = (0..8).map(|i| {
        let (running, most) = (running.clone(), most.clone());
        move || {
            let now = running.fetch_add(1, Ordering::SeqCst) + 1;
            most.fetch_max(now, Ordering::SeqCst);
            std::thread::sleep(std::time::Duration::from_millis(50));
            running.fetch_sub(1, Ordering::SeqCst);
            i
        }
    });
    let person = crate::background_cli::PersonWaits::default();
    let out: Vec<usize> =
        super::run_bounded(jobs, 2, crate::background_cli::Asker::Person, &person)
            .await
            .into_iter()
            .map(Result::unwrap)
            .collect();
    assert_eq!(out, (0..8).collect::<Vec<_>>());
    assert_eq!(most.load(Ordering::SeqCst), 2, "at most 2 at once, and the slots are used");
}

/// A background check's subjects share the daemon's background CLI budget
/// (`background_cli::GATE`) whatever its own pool allows, each job is marked background (its
/// CLIs start at background priority), and every one completes in order.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_background_check_runs_within_the_daemons_background_cli_budget() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    let (running, most) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let jobs = (0..8).map(|i| {
        let (running, most) = (running.clone(), most.clone());
        move || {
            let now = running.fetch_add(1, Ordering::SeqCst) + 1;
            most.fetch_max(now, Ordering::SeqCst);
            let marked = crate::background_cli::on_background_thread();
            // Long enough for the others to try to get in.
            for _ in 0..1000 {
                std::thread::yield_now();
            }
            running.fetch_sub(1, Ordering::SeqCst);
            (i, marked)
        }
    });
    let person = crate::background_cli::PersonWaits::default();
    let out: Vec<(usize, bool)> =
        super::run_bounded(jobs, 4, crate::background_cli::Asker::Background, &person)
            .await
            .into_iter()
            .map(Result::unwrap)
            .collect();
    assert_eq!(out, (0..8).map(|i| (i, true)).collect::<Vec<_>>());
    assert!(most.load(Ordering::SeqCst) <= crate::background_cli::budget());
}

/// Three profiles on one CLI ask its `--version` once per check.
#[test]
fn profiles_on_one_program_share_its_version_answer() {
    let versions = super::Versions::default();
    let asked = std::sync::atomic::AtomicUsize::new(0);
    let ask = |_: &str| {
        asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok::<_, String>("1.2.3".to_owned())
    };
    for _ in 0..3 {
        assert_eq!(versions.of("/usr/bin/opencode", ask), Ok("1.2.3".to_owned()));
    }
    assert_eq!(versions.of("/usr/bin/claude", ask), Ok("1.2.3".to_owned()));
    assert_eq!(asked.load(std::sync::atomic::Ordering::SeqCst), 2);
}

/// A native Claude Code asks its installer's bucket, not npm (whose `latest` is another channel).
#[test]
fn native_claude_asks_its_own_release_bucket() {
    let sources = latest::Sources::public();
    let native = channel::Install {
        channel: channel::Channel::Native,
        package: Some(channel::CLAUDE_PACKAGE.into()),
        writes: None,
    };
    let url = latest::url(&native, &sources).unwrap();
    assert!(url.starts_with(&sources.claude), "{url}");
    assert!(url.ends_with("/latest") || url.ends_with("/stable"), "{url}");
    let npm = channel::Install { channel: channel::Channel::Npm, ..native };
    assert!(latest::url(&npm, &sources).unwrap().starts_with(&sources.npm));
    let body = latest::plain_version(b"2.1.339\n").unwrap();
    assert_eq!(latest::parse(channel::Channel::Native, &body).as_deref(), Some("2.1.339"));
    assert!(latest::plain_version(b"<html>nope</html>").is_none());
}

/// cmux#79890: no `auth.json` and no `model_provider` in config.toml, but the `codex` the harness
/// runs is a wrapper that routes Codex itself. The picker and a chat start read it signed in, not
/// "`codex login status`: not logged in".
#[cfg(unix)]
#[test]
fn a_routing_codex_wrapper_is_signed_in_without_a_chatgpt_login() {
    use std::os::unix::fs::PermissionsExt;
    let (home, env) = home_with(30, None);
    assert!(!home.join("auth.json").exists());
    let bin = home.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let codex = bin.join("codex");
    std::fs::write(
        &codex,
        "#!/bin/sh\nexec /opt/codex/bin/codex -c model_provider=router \"$@\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&codex, std::fs::Permissions::from_mode(0o755)).unwrap();
    let program = codex.display().to_string();
    let profile = serde_json::from_value(json!({
        "argv": [program, "app-server"],
        "env": env,
    }))
    .unwrap();

    let (auth, detail) = super::fresh_auth("codex", &profile, None).expect("the route answers");
    assert_eq!(auth, Auth::SignedIn, "{detail}");
    assert!(detail.contains("model_provider"), "{detail}");
    // The account readiness (first run, Chief) reads the same rule.
    let route = super::codex_route(&program, &env);
    assert_eq!(route.as_deref(), Some(detail.as_str()));

    let _ = std::fs::remove_dir_all(home);
}

#[test]
fn discovered_harnesses_have_terminal_sign_in_commands() {
    for (family, command) in [
        ("grok", "grok login --device-auth"),
        ("pi", "pi-acp --terminal-login"),
        ("opencode", "opencode auth login"),
        ("opencode-v2", "opencode2 auth login"),
        ("antigravity", "agy acp --login"),
        ("kiro", "kiro-cli login"),
        ("openclaw", "openclaw onboard"),
        ("gemini", "gemini"),
        ("copilot", "copilot login"),
        // Prime Agent signs in from its own app's /login (it names no login command).
        ("prime", "prime-agent"),
    ] {
        assert_eq!(super::builtin_login(family), Some(command), "{family}");
    }
    // GitHub Copilot (OpenCode) and OpenRouter: the commands the picker's own table runs
    // (`localAccountSignIn.ts` `terminalLogins`), so their health rows name a Log In too
    // (the person's Nightly, 2026-12-14: both read `login: null`).
    assert_eq!(
        super::builtin_login("github-copilot"),
        Some("opencode auth login --provider github-copilot")
    );
    assert_eq!(super::builtin_login("openrouter"), Some("cmux openrouter login"));
}

/// A chat's sign-in check sees no cmux connection, so a GitHub Copilot (OpenCode) or OpenRouter
/// chat with no key of its own is inconclusive there, never signed out: the launch may use a
/// connection saved in Models (`route_switch.rs`), which only the health check reads.
#[test]
fn an_opencode_provider_without_its_own_key_is_not_signed_out_to_a_chat_check() {
    let home = tempfile::tempdir().unwrap();
    for family in ["openrouter", "github-copilot"] {
        let profile: crate::config::HarnessProfile = serde_json::from_value(json!({
            "argv": ["opencode", "acp"],
            "family": family,
            "env": {"HOME": home.path(), "XDG_DATA_HOME": home.path().join("data")},
        }))
        .unwrap();
        let verdict = super::fresh_auth(family, &profile, None);
        assert!(!matches!(verdict, Ok((Auth::SignedOut, _))), "{family}: {verdict:?}");
    }
}

#[test]
fn an_update_needs_a_newer_version_on_the_rescan() {
    let old = Some("1.2.3");
    for after in [None, Some(""), Some("0.0.0"), Some("1.2.3"), Some("1.2.2")] {
        assert!(!super::probe::advanced(old, after));
    }
    assert!(super::probe::advanced(old, Some("1.2.4")));
}

#[test]
fn opencode_updates_stay_in_the_installed_generation() {
    for package in ["opencode-ai", "@opencode/cli", "opencode"] {
        assert!(!super::probe::compatible_update(Some(package), Some("1.19.6"), Some("2.5.1")));
        assert!(super::probe::compatible_update(Some(package), Some("2.5.0"), Some("2.5.1")));
    }
    assert!(super::probe::compatible_update(Some("openclaw"), Some("1.9"), Some("2.0")));
}

#[cfg(unix)]
#[test]
fn cursor_login_uses_only_its_verified_agent_symlink() {
    use std::os::unix::fs::symlink;
    let temp = tempfile::tempdir().unwrap();
    let agent = temp.path().join("agent");
    let target = temp.path().join("cursor-agent");
    std::fs::write(&target, "").unwrap();
    let profile = serde_json::from_value(json!({"argv": [agent, "acp"]})).unwrap();
    assert_eq!(Subject::of("cursor", &profile, None).unwrap().login, None);
    symlink(&target, &agent).unwrap();
    let login = Subject::of("cursor", &profile, None).unwrap().login.unwrap();
    assert_eq!(login, format!("'{}' login", agent.display()));
}

#[cfg(unix)]
#[test]
fn pi_checks_the_cli_behind_the_adapter() {
    use std::os::unix::fs::PermissionsExt as _;
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let adapter = dir.join("pi-acp");
    let cli = dir.join("pi");
    for (file, script) in [(&adapter, "exit 1"), (&cli, "echo 1.10.0")] {
        std::fs::write(file, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let profile = serde_json::from_value(json!({"argv": [adapter], "env":{"PATH":dir}})).unwrap();
    let row = local(Subject::of("pi", &profile, None).unwrap(), dir);
    assert_eq!(row.version.as_deref(), Some("1.10.0"));
    assert_eq!(row.path.as_deref(), cli.to_str());
    assert_eq!(row.program, adapter.to_string_lossy());
}

/// Official Codex standalone installs (`~/.codex/packages/standalone/...`, including when
/// `~/.codex` symlinks to `~/.codex.noindex`) are detected as `Channel::Native`, query
/// OpenAI's release channel (`channels/latest`), and plan `codex update`.
#[cfg(unix)]
#[test]
fn native_codex_standalone_detects_symlinked_home_and_parses_release_channel() {
    use std::os::unix::fs::symlink;

    let root = std::env::temp_dir().join(format!(
        "amx-codex-native-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let home = root.join("home");
    let noindex =
        home.join(".codex.noindex/packages/standalone/releases/0.171.0-aarch64-apple-darwin/bin");
    std::fs::create_dir_all(&noindex).unwrap();
    let real = noindex.join("codex");
    std::fs::write(&real, "#!/bin/sh\necho 'codex-cli 0.171.0'\n").unwrap();
    symlink(".codex.noindex", home.join(".codex")).unwrap();
    let link = home.join(".local/bin/codex");
    std::fs::create_dir_all(link.parent().unwrap()).unwrap();
    symlink(&real, &link).unwrap();

    let canonical_real = std::fs::canonicalize(&link).unwrap();
    let install = channel::detect(link.to_str().unwrap(), Some(&canonical_real), &home);
    assert_eq!(install.channel, Channel::Native);
    assert_eq!(install.package.as_deref(), Some(channel::CODEX_PACKAGE));

    let plan = channel::update_plan(&install, Some(&link), Some(&canonical_real), &home)
        .expect("native codex update plan");
    assert_eq!(plan.argv, vec![link.display().to_string(), "update".into()]);
    assert!(!plan.elevated);

    let sources = latest::Sources::public();
    let url = latest::url(&install, &sources).unwrap();
    assert_eq!(url, format!("{}/channels/latest", sources.codex));
    let body = json!({"tag_name": "rust-v0.177.3", "assets": []});
    assert_eq!(latest::parse(Channel::Native, &body).as_deref(), Some("0.177.3"));
    let null_ver = json!({"version": null, "tag_name": "rust-v0.177.3"});
    assert_eq!(latest::parse(Channel::Native, &null_ver).as_deref(), Some("0.177.3"));
    let numeric_ver = json!({"version": 1, "tag_name": "rust-v0.177.3"});
    assert_eq!(latest::parse(Channel::Native, &numeric_ver).as_deref(), Some("0.177.3"));

    // A symlinked file at ~/.local/bin/agy pointing to an npm package must keep its npm channel,
    // not be misclassified as a native standalone file.
    let npm_agy = root.join("prefix/lib/node_modules/some-agy/bin/agy");
    std::fs::create_dir_all(npm_agy.parent().unwrap()).unwrap();
    std::fs::write(&npm_agy, "#!/bin/sh\n").unwrap();
    let agy_link = home.join(".local/bin/agy");
    symlink(&npm_agy, &agy_link).unwrap();
    let canonical_agy = std::fs::canonicalize(&agy_link).unwrap();
    let agy_install = channel::detect(agy_link.to_str().unwrap(), Some(&canonical_agy), &home);
    assert_eq!(agy_install.channel, Channel::Npm);
    assert_eq!(agy_install.package.as_deref(), Some("some-agy"));

    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn subject_marks_direct_codex_cli_and_wrappers_but_not_acp_adapters() {
    let mk = |id: &str, argv: &[&str]| {
        let profile: crate::config::HarnessProfile =
            serde_json::from_value(json!({"family": "codex", "argv": argv})).unwrap();
        Subject::of(id, &profile, None).unwrap()
    };
    assert!(mk("codex", &["/Users/me/.local/bin/codex", "app-server"]).codex_cli);
    assert!(mk("codex", &["/Users/me/.local/bin/codex-wrapper", "app-server"]).codex_cli);
    assert!(mk("codex", &["codex"]).codex_cli);
    assert!(!mk("codex-acp", &["codex-acp"]).codex_cli);
    assert!(!mk("codex-launcher", &["/usr/bin/env", "codex", "app-server"]).codex_cli);
}

#[test]
fn live_models_cache_version_and_version_change_detection() {
    let dir = std::env::temp_dir().join(format!(
        "amx-live-cache-ver-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let bin = dir.join("codex-wrapper");
    std::fs::write(&bin, "#!/bin/sh\n").unwrap();
    let key = crate::live_models::CacheKey::of(&bin).unwrap();
    let cache = crate::live_models::Cache::new(dir.join("live-models"));
    let model = crate::live_models::LiveModel {
        id: "gpt-6.2-sol".into(),
        name: "GPT-6.2-Sol".into(),
        efforts: vec![],
        default_effort: None,
        fast: None,
        service_tiers: vec![],
        upgrade: None,
        is_default: true,
    };
    cache.store_with_version("codex", &key, &[model], Some("0.171.0")).unwrap();
    assert_eq!(cache.recorded_version("codex").as_deref(), Some("0.171.0"));
    assert_eq!(cache.recorded_version("missing"), None);

    let row = |id: &str, version: Option<&str>| HarnessHealth {
        id: id.into(),
        program: "codex".into(),
        path: None,
        channel: Channel::Standalone,
        package: None,
        version: version.map(str::to_owned),
        latest: None,
        latest_checked_at: None,
        outdated: false,
        new_codex_models: None,
        auth: Auth::Unknown,
        auth_detail: None,
        login: None,
        update: None,
        problem: None,
        checked_at: 1,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    };
    let before = vec![row("codex", Some("0.171.0")), row("claude", Some("2.1.0"))];
    let after = vec![row("codex", Some("0.177.3")), row("claude", Some("2.1.0"))];
    let changed = super::codex_releases::version_changed_harnesses(&before, &after);
    assert_eq!(changed.into_iter().collect::<Vec<_>>(), vec!["codex"]);

    // Version refresh claiming deduplicates per `(harness, version)` so a failing probe never loops.
    let service = HealthService::new();
    service.record_version_changes(&before, &after);
    assert_eq!(service.claim_version_refreshes([]).into_iter().collect::<Vec<_>>(), vec!["codex"]);
    assert!(
        service.claim_version_refreshes([("codex".to_owned(), "0.177.3".to_owned())]).is_empty(),
        "same (harness, version) must not re-trigger"
    );
    assert_eq!(
        service
            .claim_version_refreshes([("codex".to_owned(), "0.178.0".to_owned())])
            .into_iter()
            .collect::<Vec<_>>(),
        vec!["codex"],
        "a newer version triggers again"
    );

    let _ = std::fs::remove_dir_all(dir);
}

/// A fresh OpenClaw install cannot start a chat: `openclaw acp` only bridges to a local Gateway,
/// which nothing starts until `openclaw onboard` runs, so it exits at once and logs `ACP bridge
/// failed: connect ECONNREFUSED 127.0.0.1:18789` (install sweep, 2026-12-13). That is setup the
/// person still owes, not a broken install or a network drop: the row reads signed out and offers
/// the onboarding.
#[cfg(unix)]
#[test]
fn openclaw_without_its_gateway_reads_as_setup_to_finish() {
    let root = std::env::temp_dir().join(format!("cmux-openclaw-setup-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    for name in ["openclaw", "opencode"] {
        let program = bin.join(name);
        std::fs::write(&program, "#!/bin/sh\necho 2026.12.10\n").unwrap();
        let mut perms = std::fs::metadata(&program).unwrap().permissions();
        std::os::unix::fs::PermissionsExt::set_mode(&mut perms, 0o755);
        std::fs::set_permissions(&program, perms).unwrap();
    }
    let home = root.join("home");
    std::fs::create_dir_all(home.join(".openclaw/logs")).unwrap();
    let subject = |family: &str, error: Option<&str>| Subject {
        copilot_cli: false,
        codex_cli: false,
        id: family.into(),
        program: bin.join(family).display().to_string(),
        family: family.into(),
        check: vec![],
        env: BTreeMap::from([("HOME".to_owned(), home.display().to_string())]),
        login: None,
        unresolved: vec![],
        probe_error: error.map(str::to_owned),
        connection: None,
    };
    let refused = "ACP bridge failed: connect ECONNREFUSED 127.0.0.1:18789";
    // Fresh install: no openclaw.json yet. Signed out, whatever the probe said.
    for error in [None, Some("the harness exited before it answered initialize")] {
        let row = local(subject("openclaw", error), &home);
        assert_eq!(row.auth, Auth::SignedOut, "{error:?}");
        assert_eq!(row.login.as_deref(), Some("openclaw onboard"));
        assert!(row.auth_detail.as_deref().is_some_and(|d| d.contains("openclaw onboard")));
    }
    // Onboarded, but its Gateway is not running (`onboard --skip-daemon`): the bridge's refusal.
    std::fs::write(home.join(".openclaw/openclaw.json"), "{}").unwrap();
    let row = local(subject("openclaw", Some(refused)), &home);
    assert_eq!(row.auth, Auth::SignedOut);
    assert!(row.auth_detail.as_deref().is_some_and(|d| d.contains("openclaw onboard")));
    // Onboarded with no error: nothing says it is signed out.
    assert_ne!(local(subject("openclaw", None), &home).auth, Auth::SignedOut);
    // OpenClaw's own model provider refusing a turn is a provider failure, never setup.
    let provider = "API Error: Connection refused (ECONNREFUSED)";
    assert_ne!(local(subject("openclaw", Some(provider)), &home).auth, Auth::SignedOut);
    // Another harness's refused connection is a network failure, never a sign-in.
    assert_ne!(local(subject("opencode", Some(refused)), &home).auth, Auth::SignedOut);
    let _ = std::fs::remove_dir_all(&root);
}
