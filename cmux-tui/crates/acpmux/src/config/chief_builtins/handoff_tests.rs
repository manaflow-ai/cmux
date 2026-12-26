use super::*;
use std::os::unix::fs::{PermissionsExt, symlink};

fn fixture(test: impl FnOnce(&Path, &Path, &Path, &Path)) {
    let dir = cmux_unix_socket::short_test_dir("chh");
    let user = std::fs::canonicalize(dir.path()).unwrap();
    let root = user.join("chief");
    let home = root.join("acpmux");
    let socket = home.join("acpmux.sock");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir(root.join("optchat")).unwrap();
    for folder in [&root, &home, &root.join("optchat")] {
        std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    test(&user, &home, &socket, &root);
}

#[test]
fn consumes_a_recent_binding_once_and_defers_to_any_explicit_setting() {
    fixture(|user, home, socket, root| {
        assert_eq!(take(home, socket, user, false), None);
        let record = home.join(FILE);
        let put =
            || home_fs::write(&record, binding(home, socket, root).unwrap().as_bytes()).unwrap();
        put();
        assert_eq!(take(home, socket, user, false), Some((root.to_owned(), None)));
        assert_eq!(take(home, socket, user, false), None);
        put();
        assert_eq!(take(home, socket, user, true), None);
        assert!(!record.exists());
        put();
        let earlier = std::time::SystemTime::now() - MAX_AGE - Duration::from_secs(1);
        std::fs::File::open(&record).unwrap().set_modified(earlier).unwrap();
        assert_eq!(take(home, socket, user, false), None);
        assert!(!record.exists());
    });
}

#[test]
fn changed_socket_replaced_directory_and_client_selected_path_never_restore() {
    fixture(|user, home, socket, root| {
        let record = home.join(FILE);
        let key = binding(home, socket, root).unwrap();
        home_fs::write(&record, key.as_bytes()).unwrap();
        assert_eq!(take(home, &home.join("other.sock"), user, false), None);
        home_fs::write(&record, user.as_os_str().as_encoded_bytes()).unwrap();
        assert_eq!(take(home, socket, user, false), None);
        home_fs::write(&record, key.as_bytes()).unwrap();
        std::fs::rename(root.join("optchat"), root.join("older")).unwrap();
        std::fs::create_dir(root.join("optchat")).unwrap();
        std::fs::set_permissions(root.join("optchat"), std::fs::Permissions::from_mode(0o700))
            .unwrap();
        assert_eq!(take(home, socket, user, false), None);
        assert!(candidate(&user.join("other"), user).is_none());
        assert!(candidate(&user.join("acpmux"), user).is_none());
        assert!(candidate(Path::new("relative/acpmux"), user).is_none());
    });
}

#[test]
fn replacing_the_acpmux_home_at_the_same_path_invalidates_the_binding() {
    fixture(|user, home, socket, root| {
        let key = binding(home, socket, root).unwrap();
        std::fs::rename(home, root.join("first")).unwrap();
        std::fs::create_dir(home).unwrap();
        std::fs::set_permissions(home, std::fs::Permissions::from_mode(0o700)).unwrap();
        home_fs::write(home.join(FILE), key.as_bytes()).unwrap();
        assert_eq!(take(home, socket, user, false), None);
    });
}

#[test]
fn refuses_redirects_a_writable_parent_and_nonprivate_data() {
    fixture(|user, home, socket, root| {
        let elsewhere = home.join("elsewhere");
        home_fs::write(&elsewhere, binding(home, socket, root).unwrap().as_bytes()).unwrap();
        symlink(&elsewhere, home.join(FILE)).unwrap();
        assert_eq!(take(home, socket, user, false), None);
        assert!(elsewhere.exists());
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(binding(home, socket, root).is_some());
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o775)).unwrap();
        assert!(binding(home, socket, root).is_none());
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(root.join("optchat"), std::fs::Permissions::from_mode(0o755))
            .unwrap();
        assert!(binding(home, socket, root).is_none());
        std::fs::set_permissions(root.join("optchat"), std::fs::Permissions::from_mode(0o700))
            .unwrap();
        std::fs::rename(root.join("optchat"), root.join("older")).unwrap();
        symlink(root.join("older"), root.join("optchat")).unwrap();
        assert!(binding(home, socket, root).is_none());
    });
}

#[test]
fn a_saved_pin_cannot_encode_a_second_key() {
    let together = Pins::from([("CMUX_TUI_SOCKET".into(), "a\0CMUX_MUX_SOCKET\0b".into())]);
    let separate = Pins::from([
        ("CMUX_TUI_SOCKET".into(), "a".into()),
        ("CMUX_MUX_SOCKET".into(), "b".into()),
    ]);
    assert_ne!(direct_marker(&together), direct_marker(&separate));
}

#[tokio::test]
async fn a_cold_chief_daemon_rediscovers_the_owner_model_without_inheriting_platform_env() {
    use crate::config::{CMUX_MODELS_PROFILE, Config, ProfileSources};
    use cmux_cloud_client::backend::Backend;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    const ID: &str = "ACPMUX_TEST_VERIFY_DAEMON_MODELS";
    let Some(root) = std::env::var_os(ID).map(PathBuf::from) else {
        fixture(|user, home, _, root| {
            crate::test_exec::write_executable(&root.join("claude"), "#!/bin/sh\nexit 0\n");
            std::fs::create_dir_all(root.join("state")).unwrap();
            let links = cmux_home_rules::chief_home::acpmux::links(root.to_str().unwrap());
            for mode in ["early", "late", "foreign", "sleeping", "direct", "fresh-direct"] {
                let _ = std::fs::remove_file(&links.control_link);
                let _ = std::fs::remove_file(root.join("own.sock"));
                let result = std::process::Command::new(std::env::current_exe().unwrap())
                    .args(["a_cold_chief_daemon_rediscovers_the_owner_model", "--nocapture"])
                    .env_clear()
                    .env("HOME", user)
                    .env("PATH", format!("{}:/usr/bin:/bin", root.display()))
                    .env("ACPMUX_HOME", home)
                    .env(CHIEF_MUX_HOME_ENV, root)
                    .env(ID, root)
                    .env("TEST_OWNER_LATE", mode)
                    .env(
                        "CMUX_PLATFORM_ORIGIN",
                        if mode == "foreign" { "https://unknown.invalid" } else { "" },
                    )
                    .envs(if mode == "fresh-direct" {
                        Pins::from([
                            (
                                "CMUX_SOCKET_PATH".into(),
                                root.join("own.sock").display().to_string(),
                            ),
                            (
                                "CMUX_CHIEF_OWNER_SOCKET".into(),
                                root.join("owner.sock").display().to_string(),
                            ),
                        ])
                    } else {
                        links.host_environment.clone()
                    })
                    .output()
                    .unwrap();
                assert!(
                    result.status.success(),
                    "{} {}",
                    String::from_utf8_lossy(&result.stdout),
                    String::from_utf8_lossy(&result.stderr)
                );
            }
        });
        return;
    };
    let home = root.join("acpmux");
    let links = cmux_home_rules::chief_home::acpmux::links(root.to_str().unwrap());
    let load =
        || Config::load_from_with(&home.join("config.json"), &ProfileSources::none()).unwrap();
    let mut cfg = load();
    assert!(!cfg.harnesses.contains_key(CMUX_MODELS_PROFILE));
    let late = std::env::var("TEST_OWNER_LATE").unwrap() != "early";
    let mut control = links.control_link;
    if std::env::var("TEST_OWNER_LATE").unwrap() == "fresh-direct" {
        std::fs::create_dir_all(root.join("tui")).unwrap();
        std::fs::write(root.join("tui/build-space"), "").unwrap();
        control = root.join("own.sock").display().to_string();
        assert!(RESTORED.get().is_none());
    }
    if std::env::var("TEST_OWNER_LATE").unwrap() == "direct" {
        std::fs::create_dir_all(root.join("tui")).unwrap();
        std::fs::write(root.join("tui/build-space"), "").unwrap();
        control = root.join("own.sock").display().to_string();
        let pins = Pins::from([
            ("CMUX_SOCKET_PATH".into(), control.clone()),
            ("CMUX_CHIEF_OWNER_SOCKET".into(), root.join("owner.sock").display().to_string()),
        ]);
        assert!(
            RESTORED
                .set(Restored {
                    root: root.clone(),
                    standalone: Some((direct_marker(&pins), pins)),
                    legacy: false,
                    published: OnceLock::new()
                })
                .is_ok()
        );
    }
    if late {
        cfg.store.mode = crate::config::StoreMode::Memory;
        restore(&home, &home.join("acpmux.sock"), &mut cfg).await;
        assert!(!cfg.harnesses.contains_key(CMUX_MODELS_PROFILE));
    }
    let server = tokio::net::UnixListener::bind(&control).unwrap();
    let status = tokio::spawn(async move {
        let (stream, _) = server.accept().await.unwrap();
        let (r, mut w) = stream.into_split();
        let line = BufReader::new(r).lines().next_line().await.unwrap().unwrap();
        let msg: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(msg["method"], "auth.status");
        let reply = serde_json::json!({"id":msg["id"],"ok":true,"result":{"backend":Backend::Staging.owner_api()}});
        w.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
    });
    if late {
        let store = crate::store::open(&cfg.store, &home).unwrap();
        let hub = crate::hub::Hub::new(cfg, store);
        if std::env::var("TEST_OWNER_LATE").unwrap() == "sleeping" {
            let meta = serde_json::from_value(serde_json::json!({
                "schema":crate::store::META_SCHEMA,"id":"sleeping","name":"sleeping",
                "harness":CMUX_MODELS_PROFILE,"cwd":root,"status":"idle","createdAt":1,"updatedAt":1
            }))
            .unwrap();
            let session = hub.insert_test_session(meta);
            hub.cold_prompt_check(&session).await.unwrap();
        } else {
            let _ = hub.harnesses_view().await;
        }
        cfg = hub.config.read().await.clone();
        hub.shutdown_all().await;
    } else {
        restore(&home, &home.join("acpmux.sock"), &mut cfg).await;
    }
    for snapshot in [cfg, load()] {
        let model =
            snapshot.harnesses.get(CMUX_MODELS_PROFILE).expect("cmux disappeared after restart");
        assert!(snapshot.discovered.contains(CMUX_MODELS_PROFILE));
        assert_eq!(
            model.env["ANTHROPIC_BASE_URL"],
            crate::byo_endpoint::cmux_models_base(Backend::Staging.platform())
        );
        let settings = model.argv.last().unwrap();
        assert!(
            settings.contains("--app-socket")
                && settings.contains(&control)
                && settings.contains(Backend::Staging.owner_api()),
            "{settings}"
        );
        check_interactive_model(model, &control);
    }
    status.await.unwrap();
}

fn check_interactive_model(model: &crate::config::HarnessProfile, control: &str) {
    use crate::config::CMUX_MODELS_PROFILE;
    use crate::session_env::inference;
    use cmux_cloud_client::backend::Backend;
    use serde_json::Value;

    let settings: Value = serde_json::from_str(model.argv.last().unwrap()).unwrap();
    let helper = settings["apiKeyHelper"].as_str().unwrap();
    assert!(inference::apply(&BTreeMap::new(), CMUX_MODELS_PROFILE, &mut model.clone()).is_err());
    for mode in ["free", "free_zdr", "zdr"] {
        let mut launch = model.clone();
        let env = inference::for_harness(mode, CMUX_MODELS_PROFILE);
        inference::apply(&env, CMUX_MODELS_PROFILE, &mut launch).unwrap();
        let pinned: Value = serde_json::from_str(launch.argv.last().unwrap()).unwrap();
        assert_eq!(pinned["apiKeyHelper"], format!("{helper} --inference"));
        assert_eq!(
            launch.env["ANTHROPIC_CUSTOM_HEADERS"],
            format!("x-cmux-inference-mode: {mode}")
        );
        assert_eq!(
            launch.env["ANTHROPIC_BASE_URL"],
            format!("{}/pinned", model.env["ANTHROPIC_BASE_URL"])
        );
    }
    let env = inference::for_harness("free", CMUX_MODELS_PROFILE);
    assert!(inference::apply(&env, "cmux-models", &mut model.clone()).is_err());
    let (_, args) = helper.split_once(" --app-socket ").unwrap();
    for changed in [
        format!("'/other/cmux' --app-socket {args}"),
        helper.replace(control, "/other.sock"),
        helper.replace(Backend::Staging.owner_api(), Backend::Production.owner_api()),
        format!("{helper} --team=other"),
    ] {
        let mut launch = model.clone();
        *launch.argv.last_mut().unwrap() = crate::byo_endpoint::cmux_models_settings(&changed);
        assert!(inference::apply(&env, CMUX_MODELS_PROFILE, &mut launch).is_err());
    }
    let mut other = model.clone();
    other.env.insert(
        "ANTHROPIC_BASE_URL".into(),
        crate::byo_endpoint::cmux_models_base(Backend::Production.platform()),
    );
    assert!(inference::apply(&env, CMUX_MODELS_PROFILE, &mut other).is_err());
}
