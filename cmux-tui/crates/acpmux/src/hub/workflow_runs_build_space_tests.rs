/// A workflow runner (`acpmux workflow __run`) calls the daemon's Cloud in the daemon's
/// build space.
#[test]
fn a_workflow_runner_keeps_the_build_space() {
    assert!(super::RUNNER_ENV.contains(&"CMUX_BUILD_SPACE"));
}

#[cfg(unix)]
#[test]
fn a_workflow_runner_recovers_its_owning_app_without_inheriting_other_credentials() {
    use super::*;
    const CASE: &str = "ACPMUX_TEST_WORKFLOW_OWNER";
    let Some(home) = std::env::var_os(CASE) else {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let links = cmux_home_rules::chief_home::acpmux::links(home.to_str().unwrap());
        std::fs::create_dir_all(home.join("tui")).unwrap();
        std::fs::write(home.join("tui/build-space"), "").unwrap();
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "a_workflow_runner_recovers_its_owning_app_without_inheriting_other_credentials",
                "--nocapture",
                "--test-threads=1",
            ])
            .envs(links.host_environment)
            .env(CASE, home)
            .env("ACPMUX_HOME", home.join("acpmux"))
            .env("ACPMUX_CHIEF_MUX_HOME", home)
            .env("CMUX_BUILD_SPACE", "wrong-daemon")
            .env("CMUX_AGENT_TOOLS_BIN_DIR", home)
            .env("HOME", home)
            .env_remove("XDG_CONFIG_HOME")
            .output()
            .unwrap();
        assert!(
            child.status.success() && String::from_utf8_lossy(&child.stdout).contains("1 passed"),
            "{} {}",
            String::from_utf8_lossy(&child.stdout),
            String::from_utf8_lossy(&child.stderr)
        );
        return;
    };
    let home = std::path::PathBuf::from(home);
    let hash = home
        .as_os_str()
        .as_encoded_bytes()
        .iter()
        .fold(0x811c9dc5u32, |h, b| (h ^ u32::from(*b)).wrapping_mul(0x01000193));
    let preset = format!("optchat-sub-{hash:08x}-codex");
    let inputs = BTreeMap::from([
        ("MUX_HOME".into(), home.display().to_string()),
        ("CMUX_TUI_SOCKET".into(), "injected".into()),
        ("PRIVATE_TOKEN".into(), "fake".into()),
    ]);
    let kept = crate::config::chief_builtins::kept_route;
    let mut route = kept(Some(&preset), false, &inputs).unwrap().expect("local Chief subagent");
    assert_ne!(route["CMUX_TUI_SOCKET"], "injected");
    assert!(!route.contains_key("PRIVATE_TOKEN"));
    route.insert("PRIVATE_TOKEN".into(), "fixture".into());
    let inspect = |route: Option<&BTreeMap<String, String>>| {
        let mut cmd = tokio::process::Command::new("dummy");
        super::runner_environment(&mut cmd, route);
        cmd.as_std()
            .get_envs()
            .filter_map(|(key, value)| {
                value
                    .map(|v| (key.to_string_lossy().into_owned(), v.to_string_lossy().into_owned()))
            })
            .collect::<BTreeMap<_, _>>()
    };
    let env = inspect(Some(&route));
    assert_eq!(env.get("CMUX_TUI_SOCKET"), route.get("CMUX_TUI_SOCKET"));
    assert_eq!(env.get("CMUX_CHIEF_OWNER_SOCKET"), route.get("CMUX_CHIEF_OWNER_SOCKET"));
    assert_eq!(env.get("CMUX_BUILD_SPACE"), route.get("CMUX_BUILD_SPACE"));
    assert!(!env.contains_key("PRIVATE_TOKEN"));
    assert!(!env.contains_key("MUX_HOME"));
    assert!(!env.contains_key(crate::config::chief_builtins::APP_ROUTE));
    route.insert("CMUX_BUILD_SPACE".into(), "right-app".into());
    assert_eq!(inspect(Some(&route))["CMUX_BUILD_SPACE"], "right-app");
    for (p, remote) in [(None, false), (Some(preset.as_str()), true), (Some("non-chief"), false)] {
        let route = kept(p, remote, &inputs).unwrap();
        assert!(route.is_none());
        let env = inspect(route.as_ref());
        assert!(!env.contains_key("CMUX_TUI_SOCKET"));
        assert_eq!(env["CMUX_BUILD_SPACE"], "wrong-daemon");
    }
}
