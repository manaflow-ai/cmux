use super::*;

#[tokio::test]
async fn a_restart_keeps_a_legacy_apps_unpublished_links_out_of_nightly() {
    restarted_codex("old", true, false).await;
}

#[tokio::test]
async fn a_restart_keeps_a_personal_cloud_profile_without_an_app_record() {
    restarted_codex("own", false, false).await;
}

pub(super) async fn offline(chief: &mut Rpc, user: &Path, preset: &str) {
    let made = chief
        .call(
            "session/new",
            json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":{"harness":"fother","preset":preset}}}),
        )
        .await;
    assert!(
        made["error"]["message"].as_str().is_some_and(|s| s.contains("Chief app links")),
        "undetermined pre-upgrade owner used the launcher: {made}"
    );
}

/// The successor still needs the home for Codex. A standalone
/// launch must never turn into an app launch by directory layout.
#[tokio::test]
async fn a_restart_keeps_standalone_socket_pins_out_of_app_handoffs() {
    use std::os::unix::fs::PermissionsExt;
    let temp = cmux_unix_socket::short_test_dir("solo");
    let user = temp.path().canonicalize().unwrap();
    let root = user.join("chief");
    let home = root.join("acpmux");
    let socket = home.join("acpmux.sock");
    for dir in [&root, &home, &root.join("optchat")] {
        std::fs::create_dir_all(dir).unwrap();
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(
        home.join("config.json"),
        json!({"harnesses":{"fcodex":{"argv":["python3",FAKE],"family":"codex"}}}).to_string(),
    )
    .unwrap();
    let wrong = user.join("wrong.sock");
    let listener = tokio::net::UnixListener::bind(&wrong).unwrap();
    let foreign = tokio::spawn(async move {
        if let Ok((stream, _)) = listener.accept().await {
            drop(stream);
        }
    });
    let id = home_id(&root);
    let sub = format!("optchat-sub-{id}-codex");
    let turn = format!("optchat-chief-codex-{id}");
    for (index, first) in [true, false, false, false].into_iter().enumerate() {
        let missing = index == 3;
        if missing {
            // No source of the predecessor's pins remains. A persisted
            // home alone is never authority to use the launcher.
            let config = home.join("config.json");
            let mut data: Value = serde_json::from_slice(&std::fs::read(&config).unwrap()).unwrap();
            data.as_object_mut().unwrap().remove("presets");
            std::fs::write(config, data.to_string()).unwrap();
        }
        let mut cmd = daemon_env::command(&user, daemon_env::Agents::StandIn, &[]);
        cmd.args(["daemon", "run", "--memory", "--ready-fd", "1", "--log", "warn"])
            .env("HOME", &user)
            .env("ACPMUX_HOME", &home)
            .env("ACPMUX_SOCKET", &socket)
            .env_remove("ACPMUX_CHIEF_MUX_HOME")
            .env_remove("CMUX_APP_DAEMON_SOCKET")
            .env_remove("CMUX_SOCKET_PATH")
            .env("CMUX_TUI_SOCKET", &wrong)
            .env("CMUX_CHIEF_OWNER_SOCKET", "/tmp/wrong-owner.sock")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null());
        if first {
            cmd.env("ACPMUX_CHIEF_MUX_HOME", &root)
                .env("CMUX_TUI_SOCKET", "/tmp/solo-tui.sock")
                .env("CMUX_CHIEF_OWNER_SOCKET", "/tmp/solo-owner.sock");
        }
        let mut child = tokio::process::Command::from(cmd).kill_on_drop(true).spawn().unwrap();
        let mut stdout = tokio::io::BufReader::new(child.stdout.take().unwrap()).lines();
        tokio::time::timeout(Duration::from_secs(30), async {
            while let Some(line) = stdout.next_line().await.unwrap() {
                if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["ready"] == true) {
                    return;
                }
            }
            panic!("standalone daemon exited before ready");
        })
        .await
        .unwrap();
        let mut client = Rpc::connect(&socket).await;
        if missing {
            let set = client
                .call("_acpmux/presets", json!({"name":turn,"set":{"harness":"fcodex"}}))
                .await;
            assert!(set.get("error").is_none(), "{set}");
            let made = client.call("session/new",json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":{"harness":"fcodex","preset":turn}}})).await;
            assert!(
                made["error"]["message"]
                    .as_str()
                    .is_some_and(|s| s.contains("original standalone sockets")),
                "{made}"
            );
        } else {
            for name in [&turn, &sub] {
                let set = client
                    .call("_acpmux/presets", json!({"name":name,"set":{"harness":"fcodex"}}))
                    .await;
                assert!(set.get("error").is_none(), "standalone first={first}: {set}");
            }
            let env = stored_env(&mut client, &turn).await;
            assert_eq!(env["CODEX_HOME"], json!(root.join("optchat/turn-codex")));
            let env = stored_env(&mut client, &sub).await;
            assert_eq!(env["CMUX_TUI_SOCKET"], "/tmp/solo-tui.sock");
            assert_eq!(env["CMUX_CHIEF_OWNER_SOCKET"], "/tmp/solo-owner.sock");
            for preset in [&sub, &turn] {
                let made = client.call("session/new",json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":{"harness":"fcodex","preset":preset}}})).await;
                let sid = made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
                assert_eq!(
                    client.prompt_text(sid, "env: CMUX_CHIEF_OWNER_SOCKET").await,
                    "CMUX_CHIEF_OWNER_SOCKET=/tmp/solo-owner.sock",
                    "first={first} preset={preset}"
                );
                assert_eq!(
                    client.prompt_text(sid, "env: CMUX_CHIEF_HOME").await,
                    format!("CMUX_CHIEF_HOME={}", root.display())
                );
                assert_eq!(
                    client.prompt_text(sid, "env: CMUX_TUI_SOCKET").await,
                    "CMUX_TUI_SOCKET=/tmp/solo-tui.sock"
                );
                client.call("_acpmux/kill", json!({"sessionId":sid})).await;
            }
        }
        let stop = client.call("_acpmux/shutdown", json!({"endAgents":false})).await;
        assert!(stop.get("error").is_none(), "{stop}");
        assert!(
            tokio::time::timeout(Duration::from_secs(30), child.wait())
                .await
                .unwrap()
                .unwrap()
                .success()
        );
    }
    assert!(!foreign.is_finished(), "a Chief launch contacted the unrelated TUI");
    foreign.abort();
}

pub(super) fn drop_home(home: &Path, name: &str) {
    let config = home.join("config.json");
    let mut data: Value = serde_json::from_slice(&std::fs::read(&config).unwrap()).unwrap();
    let env = data["presets"][name]["env"].as_object_mut().unwrap();
    assert!(env.remove("MUX_HOME").is_some());
    std::fs::write(config, data.to_string()).unwrap();
}

pub(super) async fn check_saved(
    client: &mut Rpc,
    user: &Path,
    name: &str,
    mux: &Path,
    daemon: &Path,
    owner: bool,
) {
    let made = client
        .call(
            "session/new",
            json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":{"harness":"fcodex","preset":name}}}),
        )
        .await;
    if owner {
        let sid = made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
        for (key, path) in [("CMUX_TUI_SOCKET", daemon), ("MUX_HOME", mux)] {
            assert_eq!(
                client.prompt_text(sid, &format!("env: {key}")).await,
                format!("{key}={}", path.display())
            );
        }
        client.call("_acpmux/kill", json!({"sessionId":sid})).await;
    } else {
        assert!(
            made["error"]["message"]
                .as_str()
                .is_some_and(|s| s.contains("Chief home") || s.contains("not installed")),
            "saved turn without an owner: {made}"
        );
    }
}

pub(super) async fn refresh_unbound(chief: &mut Rpc, user: &Path, id: &str) {
    // The host reinstalls its presets on reconnect, before session/new.
    // An install may refuse. A launch may never inherit the restart.
    let mut launched = Vec::new();
    for preset in [format!("optchat-chief-other-{id}"), format!("optchat-sub-{id}-other")] {
        let set =
            chief.call("_acpmux/presets", json!({"name":preset,"set":{"harness":"fother"}})).await;
        let made = chief
            .call(
                "session/new",
                json!({"cwd":user,"mcpServers":[],
            "_meta":{"acpmux":{"harness":"fother","preset":preset}}}),
            )
            .await;
        if let Some(session) = made["result"]["sessionId"].as_str() {
            let target = chief.prompt_text(session, "env: CMUX_TUI_SOCKET").await;
            launched.push((preset, target));
        } else {
            assert!(
                made["error"]["message"].as_str().is_some_and(|v| v.contains("Chief home")),
                "{set}, {made}"
            );
        }
    }
    assert!(launched.is_empty(), "lost owner after refresh: {launched:?}");
}

pub(super) async fn private_compactor(chief: &mut Rpc, user: &Path, id: &str) {
    let wrong = user.join("unrelated.sock");
    let listener = tokio::net::UnixListener::bind(&wrong).unwrap();
    let (stop, stopped) = tokio::sync::oneshot::channel();
    let mint = tokio::spawn(async move {
        tokio::select! {
            biased;
            request = listener.accept() => {
                let (stream, _) = request.unwrap();
                drop(stream);
                true
            }
            _ = stopped => false,
        }
    });
    let preset = format!("optchat-compact-{id}-slot-0");
    let set =
        chief.call("_acpmux/presets", json!({"name":preset,"set":{"harness":"fcodex"}})).await;
    assert!(set.get("error").is_none(), "{set}");
    let made = chief
        .call(
            "session/new",
            json!({"cwd":user,"mcpServers":[],
        "_meta":{"acpmux":{"harness":"fcodex","preset":preset}}}),
        )
        .await;
    let session = made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
    let _ = stop.send(());
    let contacted = mint.await.unwrap();
    std::fs::remove_file(wrong).unwrap();
    assert!(!contacted, "compactor contacted the restart daemon");
    for k in [
        "CMUX_TUI_SOCKET",
        "CMUX_CHIEF_OWNER_SOCKET",
        "CMUX_LAUNCH_CREDENTIAL",
        "CMUX_CLOUD_V2_TOKEN",
        "CMUX_CLOUD_V2_TOKEN_COMMAND",
        "CMUX_CLOUD_V2_TOKEN_SEED",
        "CMUX_CLOUD_V2_CREDENTIALS_COMMAND",
        "CMUX_CLOUD_V2_URL",
        "CMUX_CLOUD_V2_TEAM",
        "CMUX_CLOUD_ACCESS_TOKEN",
        "CMUX_TOKEN",
        "CMUX_VM_API_KEY",
        "CMUX_CLOUD_API_URL",
        "CMUX_CLOUD_TEAM",
        "CMUX_BUILD_SPACE",
        "CMUX_MOBILE_BUILD_SPACE",
    ] {
        assert_eq!(chief.prompt_text(session, &format!("env: {k}")).await, format!("{k}="));
    }
    assert_eq!(chief.prompt_text(session, "env: ACPMUX_AGENT_TOOLS").await, "ACPMUX_AGENT_TOOLS=0");
}
