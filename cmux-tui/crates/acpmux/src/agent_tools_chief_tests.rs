//! Chief server selection, per-app routing and restored MCP launches.

use super::*;

/// A restored route describes the destination. It cannot replace
/// the probed server with an incompatible CLI next to acpmux.
#[cfg(acpmux_tests_rest)]
#[test]
fn a_chief_route_preserves_the_probed_mcp_command() {
    use std::path::Path;
    let cli = Path::new("/tools/override/cmux");
    let tools = super::super::AgentTools {
        servers: vec![super::super::cmux_server(cli, false, Path::new("/a/settings.json"))],
        cmux_for_agents: true,
        ..Default::default()
    };
    let env = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        (crate::login_env::BUNDLED_CLI_ENV.to_owned(), "/legacy/cmux".to_owned()),
        ("CMUX_CHIEF_OWNER_SOCKET".to_owned(), "/a/optchat/owner.sock".to_owned()),
    ]);
    let scoped = tools.scoped(&env);
    let server = scoped.servers.first().expect("cmux server");
    assert_eq!(server.command, cli);
    assert!(
        server
            .env
            .iter()
            .any(|(k, v)| k == "CMUX_CHIEF_OWNER_SOCKET" && v == "/a/optchat/owner.sock")
    );
}

#[cfg(acpmux_tests_rest)]
#[test]
fn a_chief_route_overrides_only_its_own_nested_utility_sockets() {
    let computer = crate::computer_use::mcp::SERVER_NAME;
    let repo = crate::cloud_repo_mcp::SERVER_NAME;
    let server = |name: &str, key: &str| super::super::McpServer {
        name: name.into(),
        command: "x".into(),
        args: vec![],
        env: vec![(key.into(), "/unrelated".into())],
    };
    let tools = super::super::AgentTools {
        servers: vec![
            server("cmux", "CMUX_TUI_SOCKET"),
            server(computer, "CMUX_TUI_SOCKET"),
            server(repo, "CMUX_SOCKET_PATH"),
        ],
        cmux_for_agents: true,
        ..Default::default()
    };
    let env = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        ("CMUX_TUI_SOCKET".to_owned(), "/owned/daemon".to_owned()),
        ("CMUX_SOCKET_PATH".to_owned(), "/owned/control".to_owned()),
    ]);
    let folded = tools.scoped(&env).for_session("s").folded();
    let env = &folded.servers[0].env;
    let encoded = &env.iter().find(|(k, _)| k == super::super::UPSTREAMS_ENV).unwrap().1;
    let nested: serde_json::Value = serde_json::from_str(encoded).unwrap();
    let route =
        |name: &str| &nested.as_array().unwrap().iter().find(|s| s["name"] == name).unwrap()["env"];
    assert_eq!(route(computer)["CMUX_TUI_SOCKET"], "/owned/daemon");
    assert_eq!(route(repo)["CMUX_SOCKET_PATH"], "/owned/control");
    assert!(route(computer).get("CMUX_SOCKET_PATH").is_none());
    assert!(route(repo).get("CMUX_TUI_SOCKET").is_none());
}

#[cfg(all(unix, acpmux_tests_rest))]
#[test]
fn a_chief_route_uses_a_valid_original_bundle_with_external_acpmux() {
    let root = cmux_unix_socket::short_test_dir("ccb");
    let supplied = root.path().join("app-cli");
    crate::test_exec::write_executable(&supplied, "#!/bin/sh\n");
    let original = supplied.to_str();
    assert_eq!(super::super::chief_cli(None, original), Some(supplied.clone()));
    let configured = root.path().join("override");
    assert_eq!(super::super::chief_cli(Some(configured.clone()), original), Some(configured));
    assert_eq!(super::super::chief_cli(None, Some("/missing/cmux")), None);
    assert_eq!(super::super::chief_cli(None, None), None);
}

#[cfg(acpmux_tests_rest)]
#[tokio::test]
async fn a_chief_route_survives_a_standalone_hosted_gateway() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let cmux = root.join("cmux");
    std::fs::create_dir_all(root.join("tui")).unwrap();
    std::fs::write(root.join("tui/build-space"), "dev:owned").unwrap();
    crate::test_exec::write_executable(
        &cmux,
        r#"#!/bin/sh
[ "$*" = "--app-socket /owned/state/app.sock --json auth token" ] || exit 8
[ "$CMUX_SOCKET_PATH" = "/owned/state/app.sock" ] || exit 9
[ "$CMUX_TUI_SOCKET" = "/owned/daemon.sock" ] || exit 10
[ "$CMUX_CHIEF_OWNER_SOCKET" = "/owned/optchat/owner.sock" ] || exit 12
[ "$CMUX_CHIEF_HOME" = "$(dirname "$0")" ] || exit 13
[ "$CMUX_BUILD_SPACE" = "dev:owned" ] || exit 14
[ -z "$CMUX_CLOUD_ACCESS_TOKEN$CMUX_VM_API_KEY$CMUX_CLOUD_V2_TOKEN$CMUX_TOKEN" ] || exit 15
[ "$CMUX_TAG" = "" ] && [ "$CMUX_BUNDLE_ID" = "" ] || exit 11
printf '%s\n' '{"access_token":"fixture","token_type":"Bearer","team":"team_x","expires_in":540,"api_origin":"https://cmux-api-development.debussy.workers.dev"}'
"#,
    );
    let inputs = super::super::Inputs {
        acpmux: Some(crate::self_command::SelfCommand::new(root.join("acpmux"), Vec::new())),
        hosted: true,
        ..memory_inputs(root, Some(r#"{"agents":{"cmuxMcp":"off"}}"#))
    };
    let home = root.join("home");
    let gateway = crate::mcp_gateway::bind(
        &home,
        crate::mcp_gateway::IDLE_STOP,
        std::time::Duration::from_secs(60),
    )
    .await
    .unwrap();
    let session = "chief-standalone";
    let route = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        ("CMUX_BIN".into(), "/wrong/cli".into()),
        ("CMUX_CHIEF_HOME".into(), root.display().to_string()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
        ("CMUX_SOCKET_PATH".into(), "/owned/state/app.sock".into()),
        ("CMUX_TUI_SOCKET".into(), "/owned/daemon.sock".into()),
        ("CMUX_TAG".into(), String::new()),
        ("CMUX_BUNDLE_ID".into(), String::new()),
    ]);
    let standalone = resolve(&inputs).scoped(&route).for_session(session).folded();
    assert!(standalone.servers.iter().all(|s| s.name != super::super::CMUX_SERVER));
    let server =
        standalone.servers.iter().find(|s| s.name == crate::hosted_mcp::SERVER_NAME).unwrap();
    let stdio: std::collections::HashMap<_, _> = server.env.iter().cloned().collect();
    let config = standalone.via_gateway_on(Some(&gateway), session, root).mcp_config().unwrap();
    assert_eq!(config["mcpServers"][crate::hosted_mcp::SERVER_NAME]["type"], "http");
    let kept: serde_json::Value = serde_json::from_slice(
        &std::fs::read(crate::mcp_gateway::launch_path(&home, session)).unwrap(),
    )
    .unwrap();
    let launch: crate::mcp_gateway::Launch =
        serde_json::from_value(kept["launch"].clone()).unwrap();
    for env in [launch.env.into_iter().collect(), stdio] {
        assert_eq!(env["CMUX_BIN"], cmux.to_string_lossy());
        assert_eq!(env.get("CMUX_TAG").map(String::as_str), Some(""));
        assert_eq!(env.get("CMUX_BUNDLE_ID").map(String::as_str), Some(""));
        let platform =
            crate::tool_env::scope(env, crate::hosted_mcp::signed_in_platform(cmux.as_os_str()))
                .await;
        assert!(platform.is_ok(), "the mint did not reach the Chief app");
    }
}

#[cfg(acpmux_tests_rest)]
#[tokio::test]
async fn a_chief_route_reaches_machine_tools_on_their_own() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let cli = root.join("cmux");
    // A CLI that lacks mcp serve leaves the machine tools standalone.
    // The Chief tool allowlist alone overrides agents.cmuxMcp=off.
    crate::test_exec::write_executable(&cli, "#!/bin/sh\n[ \"$*\" != \"help mcp\" ]\n");
    let inputs = super::super::Inputs {
        acpmux: Some(crate::self_command::SelfCommand::new(root.join("acpmux"), Vec::new())),
        hosted: false,
        ..memory_inputs(root, Some(r#"{"agents":{"cmuxMcp":"off"}}"#))
    };
    let home = root.join("home");
    let gateway = crate::mcp_gateway::bind(
        &home,
        crate::mcp_gateway::IDLE_STOP,
        std::time::Duration::from_secs(60),
    )
    .await
    .unwrap();
    let acpmux = crate::acpmux_mcp_names::SERVER_NAME;
    let route = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        (super::super::MCP_TOOLS_ENV.into(), "pr_state".into()),
        ("CMUX_BIN".into(), cli.display().to_string()),
        ("CMUX_CHIEF_HOME".into(), "/owned".into()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
        ("CMUX_SOCKET_PATH".into(), "/owned/state/app.sock".into()),
        ("CMUX_TUI_SOCKET".into(), "/owned/daemon.sock".into()),
        ("CMUX_TAG".into(), String::new()),
        ("CMUX_BUNDLE_ID".into(), String::new()),
    ]);
    let session = "chief-standalone-machine";
    let standalone = resolve(&inputs).scoped(&route).for_session(session).folded();
    assert!(
        standalone.servers.iter().all(
            |s| s.name != super::super::CMUX_SERVER && s.name != crate::hosted_mcp::SERVER_NAME
        )
    );
    let stdio: std::collections::HashMap<_, _> =
        standalone.servers.iter().find(|s| s.name == acpmux).unwrap().env.iter().cloned().collect();
    let config = standalone.via_gateway_on(Some(&gateway), session, root).mcp_config().unwrap();
    assert_eq!(config["mcpServers"][acpmux]["type"], "http");
    let kept: serde_json::Value = serde_json::from_slice(
        &std::fs::read(crate::mcp_gateway::launch_path(&home, session)).unwrap(),
    )
    .unwrap();
    let launch: crate::mcp_gateway::Launch =
        serde_json::from_value(kept["launch"].clone()).unwrap();
    for env in [launch.env.into_iter().collect(), stdio] {
        for (key, value) in &route {
            if key != crate::config::chief_builtins::APP_ROUTE {
                assert_eq!(env.get(key), Some(value), "missing the {key} binding");
            }
        }
        assert!(!env.contains_key(crate::config::chief_builtins::APP_ROUTE));
    }
}

#[cfg(acpmux_tests_rest)]
#[test]
fn a_standalone_chief_server_knows_its_own_agent_socket() {
    let cli = std::path::Path::new("/opt/cmux");
    let tools = super::super::AgentTools {
        servers: vec![super::super::cmux_server(
            cli,
            false,
            std::path::Path::new("/home/settings.json"),
        )],
        cmux_for_agents: true,
        ..Default::default()
    };
    let env = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        ("ACPMUX_SOCKET".into(), "/wrong/acpmux".into()),
        ("ACPMUX_HOME".into(), "/wrong/home".into()),
    ]);
    let scoped = tools.scoped(&env).for_session("s1").folded();
    let values: std::collections::HashMap<_, _> = scoped.servers[0].env.iter().cloned().collect();
    assert_eq!(values.get("ACPMUX_HOME"), Some(&super::super::home_env()));
    assert_eq!(
        values.get("ACPMUX_SOCKET"),
        Some(&crate::config::socket_path().display().to_string())
    );
}

#[cfg(acpmux_tests_rest)]
#[test]
fn a_chief_route_reaches_the_standalone_subsession_move_alias() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let cli = root.join("cmux");
    crate::test_exec::write_executable(&cli, "#!/bin/sh\nexit 2\n");
    let inputs = super::super::Inputs {
        acpmux: Some(crate::self_command::SelfCommand::new(root.join("acpmux"), Vec::new())),
        subsessions: true,
        ..memory_inputs(root, None)
    };
    let route = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.into(), "1".into()),
        ("CMUX_BIN".into(), cli.display().to_string()),
        ("CMUX_TUI_SOCKET".into(), "/owned/daemon.sock".into()),
        ("CMUX_SOCKET_PATH".into(), "/owned/state/app.sock".into()),
        ("CMUX_CHIEF_HOME".into(), "/owned".into()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
    ]);
    let servers = resolve(&inputs).scoped(&route).for_session("s1").folded().servers;
    let sub = servers.iter().find(|s| s.name == crate::subsession_mcp::SERVER_NAME).unwrap();
    let env: std::collections::HashMap<_, _> = sub.env.iter().cloned().collect();
    assert_eq!(env[crate::subsession_mcp::SESSION_ENV], "s1");
    for (k, v) in &route {
        if k != crate::config::chief_builtins::APP_ROUTE {
            assert_eq!(env.get(k), Some(v), "the subsession move lost {k}");
        }
    }
    assert!(!env.contains_key(crate::config::chief_builtins::APP_ROUTE));
}

/// The Chief's engine file reaches only the `cmux` server (its `cloud_computer` default machine),
/// and a daemon's own value never does.
#[cfg(acpmux_tests_rest)]
#[test]
fn the_chief_engine_file_reaches_only_the_cmux_server() {
    let server = |name: &str, env: Vec<(String, String)>| super::super::McpServer {
        name: name.to_owned(),
        command: "x".into(),
        args: vec![],
        env,
    };
    let stale = vec![(super::super::CHIEF_ENGINE_ENV.to_owned(), "/stale/engine.json".to_owned())];
    let tools = super::super::AgentTools {
        servers: vec![server("cmux", stale.clone()), server("cmux-cua", stale)],
        cmux_for_agents: true,
        ..Default::default()
    };
    let env = std::collections::BTreeMap::from([(
        super::super::CHIEF_ENGINE_ENV.to_owned(),
        "/chief/optchat/engine.json".to_owned(),
    )]);
    let scoped = tools.clone().scoped(&env);
    let engine = |s: &super::super::McpServer| {
        s.env
            .iter()
            .filter(|(k, _)| k == super::super::CHIEF_ENGINE_ENV)
            .map(|(_, v)| v.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(engine(&scoped.servers[0]), ["/chief/optchat/engine.json"]);
    assert!(engine(&scoped.servers[1]).is_empty());
    let unset = tools.scoped(&std::collections::BTreeMap::new());
    assert!(unset.servers.iter().all(|s| engine(s).is_empty()));
}

#[cfg(acpmux_tests_rest)]
#[test]
fn a_chief_route_reaches_a_hosted_only_server_after_a_cloud_daemon_restart() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let inputs = super::super::Inputs {
        acpmux: Some(crate::self_command::SelfCommand::new(root.join("acpmux"), Vec::new())),
        hosted: true,
        hosted_cloud: true,
        ..memory_inputs(root, None)
    };
    let mut tools = resolve(&inputs);
    tools.servers.retain(|s| s.name == crate::hosted_mcp::SERVER_NAME);
    assert_eq!(tools.servers.len(), 1);
    assert!(tools.servers[0].env.is_empty());
    let route = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        ("CMUX_BIN".into(), "/owned/cmux".into()),
        ("CMUX_CHIEF_HOME".into(), "/owned".into()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
        ("CMUX_SOCKET_PATH".into(), "/owned/state/app.sock".into()),
    ]);
    let scoped = tools.scoped(&route).for_session("chief-hosted-only").folded();
    let env: std::collections::HashMap<_, _> = scoped.servers[0].env.iter().cloned().collect();
    for key in ["CMUX_CHIEF_OWNER_SOCKET", "CMUX_CHIEF_HOME", "CMUX_SOCKET_PATH", "CMUX_BIN"] {
        assert_eq!(env.get(key), route.get(key), "{key}");
    }
}

#[cfg(acpmux_tests_rest)]
#[test]
fn a_chief_route_gives_the_browser_its_subagents_workspace() {
    use std::path::Path;
    let workspace = "39CD8983-228F-4E0F-9121-1658180FABC9";
    let mut server = super::super::cmux_server(
        Path::new("/tools/override/cmux"),
        false,
        Path::new("/a/settings.json"),
    );
    server.env.push(("CMUX_WORKSPACE_ID".into(), "old".into()));
    server.env.push(("CMUX_TUI_TERMINAL_ID".into(), "old".into()));
    let tools = super::super::AgentTools {
        servers: vec![server],
        cmux_for_agents: true,
        ..Default::default()
    };
    let mut env = std::collections::BTreeMap::from([
        (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        ("CMUX_CHIEF_OWNER_SOCKET".to_owned(), "/a/optchat/owner.sock".to_owned()),
        ("CMUX_CHIEF_HOME".to_owned(), "/a".to_owned()),
        ("CMUX_SOCKET_PATH".to_owned(), "/a/state/app.sock".to_owned()),
    ]);
    for expected in [None, Some(workspace)] {
        if let Some(value) = expected {
            env.insert("CMUX_WORKSPACE_ID".into(), value.into());
        }
        let scoped = tools.clone().scoped(&env);
        let vars = &scoped.servers[0].env;
        assert_eq!(
            vars.iter()
                .filter(|(key, _)| key == "CMUX_WORKSPACE_ID")
                .map(|(_, v)| v.as_str())
                .collect::<Vec<_>>(),
            expected.into_iter().collect::<Vec<_>>()
        );
        assert!(vars.iter().all(|(key, _)| key != "CMUX_TUI_TERMINAL_ID"));
    }
}
