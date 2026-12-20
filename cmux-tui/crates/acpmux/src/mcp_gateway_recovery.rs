//! Gateway server environment sanitization, stale upstream URL refresh, and background recovery
//! of `earlier` loopback ports that were still busy during daemon startup/handover.

use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};

use serde_json::Value;
use tokio::net::TcpListener;

use super::{BIND_RETRY_EVERY, Endpoint, Gateway, Launch, serve};

/// Longest backoff between retries for unbound `earlier` ports.
const EARLIER_RETRY_MAX: Duration = Duration::from_secs(5);
/// How long the gateway keeps retrying unbound `earlier` ports after startup so a predecessor
/// daemon that finishes draining after `bind_at` still hands back its port.
const EARLIER_RECOVERY_WINDOW: Duration = Duration::from_secs(5 * 60);

/// The daemon's own values of these are never a chat's server's: a chat's own value comes in its
/// launch (`AgentTools::scoped` puts a preset's tool list and engine there, and the fold its
/// upstreams). A harness's stdio launch never saw them (`agent/command.rs` removes them before
/// the harness starts); the gateway runs the server from the daemon itself, so it inherited them.
/// A daemon restarted from a Chief turn's shell carried that turn's `CMUX_MCP_TOOLS`, and every
/// chat of the machine (the person's own, and the Chief's subagents) then listed only the
/// Chief's 39 tools: no `cmux_exec`, so no `bg_stop` for the tasks they started (2026-12-03).
pub(crate) const DAEMON_ONLY_SERVER_ENV: [&str; 4] = crate::config::CHIEF_TOOL_SCOPE_ENV;

/// A chat's server's environment: the daemon's (`inherited`) without
/// [`DAEMON_ONLY_SERVER_ENV`], then the launch's own (`own`) over it.
pub(crate) fn server_env(
    inherited: impl IntoIterator<Item = (std::ffi::OsString, std::ffi::OsString)>,
    own: &[(String, String)],
) -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
    let chief =
        own.iter().any(|(key, value)| key == "CMUX_CHIEF_OWNER_SOCKET" && !value.is_empty());
    let mut env: Vec<_> = inherited
        .into_iter()
        .filter(|(key, _)| key != "CMUX_CHIEF_OWNER_SOCKET" && key != "CMUX_CHIEF_HOME")
        .filter(|(key, _)| {
            key != crate::config::chief_builtins::BROWSER_WORKSPACE
                && (!chief || (key != "CMUX_WORKSPACE_ID" && key != "CMUX_TUI_TERMINAL_ID"))
        })
        .filter(|(key, _)| !DAEMON_ONLY_SERVER_ENV.iter().any(|only| key == *only))
        .filter(|(key, _)| !own.iter().any(|(k, _)| key == k.as_str()))
        .collect();
    env.extend(own.iter().map(|(k, v)| (k.into(), v.into())));
    // A gateway can outlive the app that launched it. Resolve the
    // owner's space at spawn, including for a saved tools-mcp launch.
    use crate::config::chief_builtins::cloud;
    if let Some(app) =
        cloud::App::from_env(|key| own.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.clone()))
    {
        env.retain(|(k, _)| !cloud::LAUNCHER_KEYS.iter().any(|key| k == *key));
        if let Some(space) = app.child_space() {
            env.push((cmux_build_space::ENV.into(), space.into()));
        }
    }
    env
}

/// A pre-upgrade gateway launch may never pass through spawn again.
/// Reconstruct its missing app route from the same local preset binding
/// as a fresh launch. Do not trust client-supplied session environment.
#[cfg(unix)]
pub(super) fn restore_chief(
    launch: &mut Launch,
    meta: &crate::store::SessionMeta,
    home: &std::path::Path,
    socket: &std::path::Path,
) -> Result<bool, String> {
    if launch.env.iter().any(|(k, v)| k == "CMUX_CHIEF_OWNER_SOCKET" && !v.is_empty())
        && launch.env.iter().any(|(k, v)| k == "CMUX_CHIEF_HOME" && !v.is_empty())
    {
        // A gateway from an earlier build can already carry the app
        // sockets and still lack the subagent's workspace.
        if !meta.remote_origin {
            let before = launch.env.clone();
            crate::config::chief_builtins::bind_workspace(&mut launch.env, &meta.session_env);
            return Ok(launch.env != before);
        }
        return Ok(false);
    }
    let Some(route) = crate::config::chief_builtins::kept_route(
        meta.preset.as_deref(),
        meta.remote_origin,
        &meta.session_env,
    )?
    else {
        return Ok(false);
    };
    bind_chief(launch, &route, home, socket)?;
    crate::config::chief_builtins::bind_workspace(&mut launch.env, &meta.session_env);
    Ok(true)
}

#[cfg(unix)]
fn bind_chief(
    launch: &mut Launch,
    route: &std::collections::BTreeMap<String, String>,
    home: &std::path::Path,
    socket: &std::path::Path,
) -> Result<(), String> {
    use crate::config::chief_builtins::ROUTE_KEYS;
    let mut keys: std::collections::BTreeMap<String, String> = ROUTE_KEYS
        .iter()
        .filter_map(|&k| route.get(k).map(|v| (k.to_owned(), v.clone())))
        .collect();
    keys.insert("ACPMUX_HOME".into(), home.display().to_string());
    keys.insert("ACPMUX_SOCKET".into(), socket.display().to_string());
    // Standalone tools-mcp keeps its executable. A cmux command
    // from the last launch may belong to a different app.
    if launch.args.first().is_some_and(|arg| arg == "mcp") {
        let cli = route
            .get("CMUX_BIN")
            .map(std::path::PathBuf::from)
            .filter(|p| crate::agent_tools::gateway_cli(p))
            .or_else(|| {
                crate::agent_tools::gateway_cli(&launch.command).then(|| launch.command.clone())
            })
            .ok_or("no MCP-capable CLI for the owning Chief")?;
        for key in ["CMUX_BIN", "CMUX_TUI_CLI", "CMUX_BUNDLED_CLI_PATH"] {
            keys.insert(key.to_owned(), cli.display().to_string());
        }
        launch.command = cli;
    } else if keys.get("CMUX_BIN").is_none_or(|v| v.is_empty()) {
        // Standalone tools-mcp does not require an MCP-capable cmux.
        // Keep its verified absolute executable for hosted tools. An
        // empty override here would pick the launching shell's PATH.
        let saved = launch.env.iter().rev().find(|(k, _)| k == "CMUX_BIN").map(|(_, v)| v.as_str());
        if let Some(cli) = crate::agent_tools::chief_cli(None, saved) {
            for key in ["CMUX_BIN", "CMUX_TUI_CLI", "CMUX_BUNDLED_CLI_PATH"] {
                keys.insert(key.to_owned(), cli.display().to_string());
            }
        } else if saved.is_some_and(|v| !v.is_empty()) {
            return Err("the owning Chief's hosted CLI is unavailable".to_owned());
        }
    }
    for (_, text) in launch.env.iter_mut().filter(|(k, _)| k == crate::agent_tools::UPSTREAMS_ENV) {
        let mut specs: Vec<Value> =
            serde_json::from_str(text).map_err(|e| format!("reading kept tool servers: {e}"))?;
        for spec in &mut specs {
            let name = spec["name"].as_str().unwrap_or_default();
            let args: Vec<_> = spec["args"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            if !crate::tools_mcp::owns(name, &args) {
                continue;
            }
            // Nested server values override the parent's. Only replace
            // keys it already owns. Its identity and tool list stay put.
            for pointer in ["/env", "/shared/env"] {
                if let Some(env) = spec.pointer_mut(pointer).and_then(Value::as_object_mut) {
                    for (k, value) in env {
                        if let Some(v) = keys.get(k) {
                            *value = Value::String(v.clone())
                        }
                    }
                }
            }
        }
        *text = serde_json::to_string(&specs).map_err(|e| e.to_string())?;
    }
    launch.env.retain(|(k, _)| !keys.contains_key(k));
    launch.env.extend(keys);
    crate::agent_tools::pin_chief_mcp(&mut launch.args, &mut launch.env);
    Ok(())
}

/// Rewrites any loopback gateway `/mcp/<session>/tools` (or `/tools/<server>`) `http` upstream
/// inside `CMUX_MCP_UPSTREAMS` to this gateway's live `tools` endpoint (port and `Authorization`
/// header), so an adopted chat whose launch file was saved before a daemon port move never dials a
/// stale port for `cmux-computer-use` or other in-process tool servers.
pub(crate) fn refresh_gateway_upstreams(
    launch: &Launch,
    session: &str,
    tools: &Endpoint,
) -> Launch {
    let mut refreshed = launch.clone();
    let expected_prefix = format!("/mcp/{session}/tools");
    for (key, value) in &mut refreshed.env {
        if key != crate::agent_tools::UPSTREAMS_ENV {
            continue;
        }
        let Ok(Value::Array(mut specs)) = serde_json::from_str::<Value>(value) else {
            continue;
        };
        let mut changed = false;
        for spec in &mut specs {
            let Some(http) = spec.get_mut("http").and_then(Value::as_object_mut) else {
                continue;
            };
            let Some(url) = http.get("url").and_then(Value::as_str) else {
                continue;
            };
            let Some(rest) = url.strip_prefix("http://") else {
                continue;
            };
            let Some(path_at) = rest.find('/') else {
                continue;
            };
            let (authority, path) = rest.split_at(path_at);
            let is_loopback = authority.starts_with("127.0.0.1:")
                || authority.starts_with("localhost:")
                || authority.starts_with("[::1]:");
            if !is_loopback {
                continue;
            }
            let Some(suffix) = path.strip_prefix(&expected_prefix) else {
                continue;
            };
            if !suffix.is_empty() && !suffix.starts_with('/') {
                continue;
            }
            let next_url = format!("{}{suffix}", tools.url);
            if http.get("url").and_then(Value::as_str) != Some(next_url.as_str()) {
                http.insert("url".to_owned(), Value::String(next_url));
                changed = true;
            }
            let headers = http
                .entry("headers".to_owned())
                .or_insert_with(|| Value::Object(serde_json::Map::new()));
            if let Some(map) = headers.as_object_mut() {
                let auth_key = map
                    .keys()
                    .find(|k| k.eq_ignore_ascii_case("authorization"))
                    .cloned()
                    .unwrap_or_else(|| "Authorization".to_owned());
                if map.get(&auth_key).and_then(Value::as_str) != Some(tools.authorization.as_str())
                {
                    map.insert(auth_key, Value::String(tools.authorization.clone()));
                    changed = true;
                }
            }
        }
        if changed {
            *value = Value::Array(specs).to_string();
        }
    }
    refreshed
}

/// Spawns [`recover_earlier`] on `gateway.scope` if any `earlier` ports were still busy at startup.
pub(super) fn spawn_earlier_recovery(gateway: &Arc<Gateway>, pending: Vec<u16>) {
    if !pending.is_empty() {
        gateway.scope.spawn_named(
            "mcp gateway earlier port recovery",
            recover_earlier(gateway.clone(), pending),
        );
    }
}

/// Retries binding `earlier` ports that were still held during `bind_at` (e.g., by a predecessor
/// daemon draining past handover or holding a previously recovered port) and begins serving each
/// port as soon as the OS releases it.
async fn recover_earlier(gateway: Arc<Gateway>, mut pending: Vec<u16>) {
    let deadline = Instant::now() + EARLIER_RECOVERY_WINDOW;
    let mut delay = BIND_RETRY_EVERY;
    let mut fast_tries = 0u32;
    while !pending.is_empty() && Instant::now() < deadline {
        tokio::time::sleep(delay).await;
        let mut still_busy = Vec::new();
        for port in pending {
            match TcpListener::bind(("127.0.0.1", port)).await {
                Ok(listener) => {
                    {
                        let mut recovered =
                            gateway.recovered.lock().unwrap_or_else(PoisonError::into_inner);
                        if !recovered.contains(&port) {
                            recovered.push(port);
                        }
                    }
                    gateway
                        .scope
                        .spawn_named("mcp gateway listener", serve(gateway.clone(), listener));
                    tracing::info!("mcp gateway: recovered earlier port {port}");
                }
                Err(_) => still_busy.push(port),
            }
        }
        pending = still_busy;
        fast_tries = fast_tries.saturating_add(1);
        if fast_tries >= 50 {
            delay = delay.saturating_mul(2).min(EARLIER_RETRY_MAX);
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use std::path::PathBuf;

    use serde_json::json;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;

    use super::super::{Holder, Listener, bind_at, encode_hex};
    use super::*;

    #[test]
    fn stale_gateway_upstreams_are_refreshed_to_live_port_and_token() {
        let stale_specs = json!([
            {
                "name": "cmux-computer-use",
                "command": "acpmux",
                "args": ["computer-use-mcp"],
                "http": {
                    "url": "http://127.0.0.1:41111/mcp/s-adopt/tools",
                    "headers": {"Authorization": "Bearer stale-token", "X-Keep": "1"}
                }
            },
            {
                "name": "cmux-forum",
                "command": "acpmux",
                "args": ["forum-mcp"],
                "http": {
                    "url": "http://127.0.0.1:41111/mcp/s-adopt/tools/cmux-forum",
                    "headers": {"authorization": "Bearer stale-token"}
                }
            },
            {
                "name": "third-party",
                "command": "other",
                "args": [],
                "http": {
                    "url": "http://127.0.0.1:9999/custom",
                    "headers": {"Authorization": "Bearer user-secret"}
                }
            }
        ]);
        let launch = Launch {
            command: PathBuf::from("cmux"),
            args: vec!["mcp".into(), "serve".into()],
            env: vec![(crate::agent_tools::UPSTREAMS_ENV.into(), stale_specs.to_string())],
            cwd: None,
        };
        let live = Endpoint {
            url: "http://127.0.0.1:52222/mcp/s-adopt/tools".into(),
            authorization: "Bearer live-token".into(),
        };
        let refreshed = refresh_gateway_upstreams(&launch, "s-adopt", &live);
        let raw = refreshed
            .env
            .iter()
            .find(|(k, _)| k == crate::agent_tools::UPSTREAMS_ENV)
            .map(|(_, v)| v.as_str())
            .unwrap();
        let specs: Value = serde_json::from_str(raw).unwrap();
        assert_eq!(
            specs.pointer("/0/http/url"),
            Some(&json!("http://127.0.0.1:52222/mcp/s-adopt/tools"))
        );
        assert_eq!(
            specs.pointer("/0/http/headers/Authorization"),
            Some(&json!("Bearer live-token"))
        );
        assert_eq!(specs.pointer("/0/http/headers/X-Keep"), Some(&json!("1")));
        assert_eq!(
            specs.pointer("/1/http/url"),
            Some(&json!("http://127.0.0.1:52222/mcp/s-adopt/tools/cmux-forum"))
        );
        assert_eq!(
            specs.pointer("/1/http/headers/authorization"),
            Some(&json!("Bearer live-token"))
        );
        assert_eq!(specs.pointer("/2/http/url"), Some(&json!("http://127.0.0.1:9999/custom")));
        assert_eq!(
            specs.pointer("/2/http/headers/Authorization"),
            Some(&json!("Bearer user-secret"))
        );
    }

    #[tokio::test]
    async fn an_earlier_port_busy_at_start_is_recovered_once_free() {
        let home = tempfile::tempdir().unwrap();
        let stranded =
            TcpListener::bind(("127.0.0.1", 0)).await.unwrap().local_addr().unwrap().port();
        let record_path = home.path().join("run").join("mcp-gateway.json");
        let record = Listener {
            port: stranded,
            key: encode_hex(&[7u8; 32]),
            earlier: vec![],
            holder: Holder::of_self(home.path()),
        };
        crate::agent_tools::write_private(&record_path, &serde_json::to_vec(&record).unwrap())
            .unwrap();

        let holder = TcpListener::bind(("127.0.0.1", stranded)).await.expect("holds earlier port");
        let g = bind_at(
            home.path(),
            home.path().join("daemon.sock"),
            Duration::from_secs(60),
            Duration::from_secs(60),
            Duration::ZERO,
        )
        .await
        .unwrap();
        assert_ne!(g.port(), stranded);
        assert!(g.recovered_ports().is_empty(), "still busy at startup");
        drop(holder);

        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if g.recovered_ports().contains(&stranded) {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "earlier port {stranded} was never recovered after release: {:?}",
                g.recovered_ports()
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }

        // Verify the late-recovered port actually accepts HTTP requests and validates Host.
        // timeout: a stalled listener must fail this local recovery check within the same budget as the port wait.
        let resp=tokio::time::timeout(Duration::from_secs(5), async {
            let mut stream = TcpStream::connect(("127.0.0.1", stranded)).await.expect("connects");
            let req = format!(
                "POST /mcp/s-unknown HTTP/1.1\r\nHost: 127.0.0.1:{stranded}\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
            );
            stream.write_all(req.as_bytes()).await.unwrap();
            let mut resp = String::new();
            stream.read_to_string(&mut resp).await.unwrap();
            resp
        }).await.expect("the recovered gateway answers on loopback");
        assert!(
            resp.starts_with("HTTP/1.1 404") || resp.starts_with("HTTP/1.1 401"),
            "recovered earlier port should serve HTTP gateway (not 403/EOF): {resp}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_chief_route_only_exports_the_owner_space_to_the_mcp_child() {
        use crate::config::chief_builtins::cloud::LAUNCHER_KEYS;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir_all(root.join("tui")).unwrap();
        let record = root.join("tui/build-space");
        let route = [
            ("CMUX_CHIEF_HOME".into(), root.display().to_string()),
            ("CMUX_CHIEF_OWNER_SOCKET".into(), "/direct/owner.sock".into()),
            ("CMUX_SOCKET_PATH".into(), "/direct/control.sock".into()),
        ];
        let ambient = || LAUNCHER_KEYS.iter().map(|&k| (k.into(), "launcher".into()));
        let get = |expected: Option<&str>| {
            let env = super::server_env(ambient(), &route);
            for &key in LAUNCHER_KEYS {
                let value = env.iter().find(|(k, _)| k == key).and_then(|(_, v)| v.to_str());
                assert_eq!(
                    value,
                    if key == cmux_build_space::ENV { expected } else { None },
                    "{key}"
                );
            }
        };
        std::fs::write(&record, "dev:owner").unwrap();
        get(Some("dev:owner"));
        std::fs::write(&record, "").unwrap();
        get(None);
        std::fs::remove_file(&record).unwrap();
        get(Some("unavailable"));
        let normal = super::server_env(ambient(), &[]);
        assert_eq!(normal.len(), LAUNCHER_KEYS.len());
    }

    #[test]
    fn a_chief_route_never_reuses_the_gateway_launchers_terminal_or_workspace() {
        let mut route = vec![
            ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
            ("CMUX_CHIEF_HOME".into(), "/owned".into()),
            ("CMUX_SOCKET_PATH".into(), "/owned/state/app.sock".into()),
        ];
        let ambient = || {
            ["CMUX_WORKSPACE_ID", "CMUX_TUI_TERMINAL_ID"]
                .into_iter()
                .map(|name| (name.into(), "other".into()))
        };
        for expected in [None, Some("39CD8983-228F-4E0F-9121-1658180FABC9")] {
            if let Some(value) = expected {
                route.push(("CMUX_WORKSPACE_ID".into(), value.into()));
            }
            let env = super::server_env(ambient(), &route);
            assert_eq!(
                env.iter()
                    .find(|(key, _)| key == "CMUX_WORKSPACE_ID")
                    .and_then(|(_, v)| v.to_str()),
                expected
            );
            assert!(!env.iter().any(|(k, _)| k == "CMUX_TUI_TERMINAL_ID"));
        }
        assert_eq!(super::server_env(ambient(), &[]).len(), 2);
    }

    #[test]
    fn a_chief_route_rebinds_a_pre_upgrade_launch_and_its_own_tools_only() {
        let owned = tempfile::tempdir().unwrap();
        let cli = owned.path().join("cmux-owner");
        crate::test_exec::write_executable(&cli, "#!/bin/sh\n[ \"$*\" = 'help mcp' ]\n");
        let route = std::collections::BTreeMap::from([
            ("CMUX_BIN".to_owned(), cli.display().to_string()),
            ("CMUX_SOCKET_PATH".to_owned(), "/owned/state/app.sock".to_owned()),
            ("CMUX_TUI_SOCKET".to_owned(), "/owned/state/app-daemon.sock".to_owned()),
            ("CMUX_CHIEF_OWNER_SOCKET".to_owned(), "/owned/optchat/owner.sock".to_owned()),
            ("CMUX_CHIEF_HOME".to_owned(), "/owned".to_owned()),
            (crate::config::chief_builtins::APP_ROUTE.to_owned(), "1".to_owned()),
        ]);
        let specs = json!([
            {"name":"acpmux","args":["acpmux-mcp"],"env":{"CMUX_BIN":"/other","ACPMUX_SOCKET":"/other.sock","CMUX_MCP_TOOLS":"pr_state"},"shared":{"env":{"CMUX_BIN":"/other"}}},
            {"name":"unrelated","args":[],"env":{"CMUX_BIN":"/custom"}}
        ]);
        for standalone in [false, true] {
            let mut launch = Launch {
                command: if standalone { "/tools/acpmux" } else { "/other/cmux" }.into(),
                args: if standalone {
                    vec!["tools-mcp".into()]
                } else {
                    vec!["mcp".into(), "serve".into()]
                },
                env: vec![
                    (crate::agent_tools::UPSTREAMS_ENV.to_owned(), specs.to_string()),
                    ("CMUX_MCP_TOOLS".into(), "pr_state".into()),
                ],
                cwd: None,
            };
            bind_chief(
                &mut launch,
                &route,
                std::path::Path::new("/owned/acpmux"),
                std::path::Path::new("/owned/acpmux.sock"),
            )
            .unwrap();
            assert_eq!(
                launch.command,
                if standalone { std::path::Path::new("/tools/acpmux") } else { cli.as_path() }
            );
            let env: std::collections::HashMap<_, _> = launch.env.into_iter().collect();
            assert_eq!(env["CMUX_CHIEF_OWNER_SOCKET"], "/owned/optchat/owner.sock");
            assert_eq!(env["CMUX_SOCKET_PATH"], "/owned/state/app.sock");
            assert_eq!(env["CMUX_MCP_TOOLS"], "pr_state");
            assert!(!env.contains_key(crate::config::chief_builtins::APP_ROUTE));
            let p: Value = serde_json::from_str(&env[crate::agent_tools::UPSTREAMS_ENV]).unwrap();
            assert_eq!(p[0]["env"]["CMUX_BIN"], cli.display().to_string());
            assert_eq!(p[0]["env"]["ACPMUX_SOCKET"], "/owned/acpmux.sock");
            assert_eq!(p[0]["env"]["CMUX_MCP_TOOLS"], "pr_state");
            assert_eq!(p[0]["shared"]["env"]["CMUX_BIN"], cli.display().to_string());
            assert_eq!(p[1], specs[1]);
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_chief_route_reads_the_saved_preset_before_serving_a_kept_gateway() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let g = super::super::bind_inner(
            home,
            home.join("socket"),
            Duration::from_secs(30),
            Duration::from_secs(30),
            Duration::ZERO,
            true,
        )
        .await
        .unwrap();
        let cfg:crate::config::Config=serde_json::from_value(json!({
        "harnesses":{"claude":{"argv":["claude"]}},"defaultHarness":"claude","store":{"mode":"memory"}
    })).unwrap();
        let store = crate::store::open(&cfg.store, home).unwrap();
        let session = "chat-b";
        let mut meta: crate::store::SessionMeta = serde_json::from_value(json!({
            "schema":crate::store::META_SCHEMA,"id":session,"name":session,
            "harness":"claude","family":"claude","cwd":"/","status":"idle",
            "createdAt":1,"updatedAt":1
        }))
        .unwrap();
        let kept = Launch {
            command: "/legacy/cmux".into(),
            args: vec!["mcp".into(), "serve".into()],
            env: vec![("CMUX_TAG".into(), "private".into())],
            cwd: None,
        };
        let file = super::super::launch_path(home, session);
        crate::agent_tools::write_private(
            &file,
            &serde_json::to_vec(&json!({"launch":kept})).unwrap(),
        )
        .unwrap();
        assert!(g.chat(session).is_none(), "pre-boot request must not install inherited routes");
        let valid = "chat-preboot";
        let mut prior = meta.clone();
        prior.id = valid.into();
        prior.name = valid.into();
        // A standalone non-Codex preset never had an app owner.
        prior.preset = Some("optchat-chief-other-2e448bc2".into());
        store.save(&prior).unwrap();
        crate::agent_tools::write_private(
            &super::super::launch_path(home, valid),
            &serde_json::to_vec(&json!({"launch":kept})).unwrap(),
        )
        .unwrap();
        let request = g.for_request(valid);
        tokio::pin!(request);
        assert!(
            tokio::time::timeout(Duration::from_millis(50), &mut request).await.is_err(),
            "returned no such chat during handoff"
        );
        let hub = crate::hub::Hub::new(cfg, store);
        g.sessions.as_ref().unwrap().send_replace(Some(Arc::downgrade(&hub)));
        let ready = tokio::time::timeout(Duration::from_secs(2), request)
            .await
            .unwrap()
            .expect("already authenticated request");
        assert_eq!(ready.kept.lock().unwrap().launch, kept);
        assert!(g.for_request(session).await.is_none(), "unregistered session");
        meta.preset = Some("optchat-chief-codex-2e448bc2".into());
        meta.session_env.insert("MUX_HOME".into(), "/other/chief".into());
        hub.store.save(&meta).unwrap();
        assert!(g.for_request(session).await.is_none(), "an unknown home was rebound");
        meta.preset = None;
        hub.store.save(&meta).unwrap();
        let chat = g.for_request(session).await.expect("ordinary session");
        assert_eq!(chat.kept.lock().unwrap().launch, kept);
        assert!(Arc::ptr_eq(&chat, &g.for_request(session).await.unwrap()));
    }

    #[cfg(unix)]
    #[test]
    fn a_chief_route_keeps_a_working_carrier_when_the_sibling_is_static() {
        let root = tempfile::tempdir().unwrap();
        let original = root.path().join("cmux-original");
        let sibling = root.path().join("static");
        crate::test_exec::write_executable(&original, "#!/bin/sh\n[ \"$*\" = 'help mcp' ]\n");
        crate::test_exec::write_executable(&sibling, "#!/bin/sh\n[ \"$*\" != 'help mcp' ]\n");
        for candidate in [sibling.display().to_string(), String::new()] {
            let mut launch = Launch {
                command: original.clone(),
                args: vec!["mcp".into(), "serve".into()],
                env: vec![],
                cwd: None,
            };
            let route = std::collections::BTreeMap::from([
                ("CMUX_BIN".to_owned(), candidate),
                ("CMUX_SOCKET_PATH".to_owned(), "/owned/state/app.sock".to_owned()),
            ]);
            bind_chief(&mut launch, &route, root.path(), &root.path().join("socket")).unwrap();
            assert_eq!(launch.command, original);
            let env: std::collections::HashMap<_, _> = launch.env.into_iter().collect();
            assert_eq!(env["CMUX_BIN"], original.display().to_string());
            assert_eq!(env["CMUX_SOCKET_PATH"], "/owned/state/app.sock");
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_chief_route_keeps_the_standalone_hosted_cli_without_a_sibling() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let saved = home.join("owner");
        crate::test_exec::write_executable(
            &saved,
            r#"#!/bin/sh
[ "$*" = "--app-socket $CMUX_CHIEF_HOME/state/app.sock --json auth token" ] || exit 21
[ -z "$CMUX_CLOUD_V2_TOKEN" ] && [ -z "$CMUX_CLOUD_V2_TEAM" ] || exit 22
[ "$CMUX_BUILD_SPACE" = "dev:running" ] || exit 23
printf '%s\n' '{"access_token":"fixture","token_type":"Bearer","team":"team_x","expires_in":540,"api_origin":"https://cmux-api-development.debussy.workers.dev"}'
"#,
        );
        let bin = saved.display().to_string();
        let gateway =
            crate::mcp_gateway::bind(home, Duration::from_secs(5), Duration::from_secs(60))
                .await
                .unwrap();
        let specs = json!([{"name":"cmux-hosted","args":["hosted-mcp"],"env":{"CMUX_BIN":bin},"shared":{"env":{"CMUX_BIN":bin}}}]);
        let route = std::collections::BTreeMap::from([
            ("CMUX_CHIEF_HOME".to_owned(), home.display().to_string()),
            ("CMUX_CHIEF_OWNER_SOCKET".to_owned(), "/direct/owner.sock".to_owned()),
            ("CMUX_SOCKET_PATH".to_owned(), home.join("state/app.sock").display().to_string()),
            ("CMUX_BIN".to_owned(), String::new()),
        ]);
        let mut launch = Launch {
            command: home.join("acpmux"),
            args: vec!["tools-mcp".into()],
            env: vec![
                ("CMUX_BIN".into(), bin.clone()),
                (crate::agent_tools::UPSTREAMS_ENV.into(), specs.to_string()),
            ],
            cwd: None,
        };
        bind_chief(&mut launch, &route, home, &home.join("socket")).unwrap();
        let env = gateway.tools_env("owned", &launch);
        assert_eq!(env["CMUX_BIN"], bin);
        let specs: Value = serde_json::from_str(
            &launch.env.iter().find(|(k, _)| k == crate::agent_tools::UPSTREAMS_ENV).unwrap().1,
        )
        .unwrap();
        assert_eq!(specs[0]["shared"]["env"]["CMUX_BIN"], bin);
        crate::tool_env::scope(env, async {
            assert_eq!(
                crate::tool_env::var("CMUX_CHIEF_HOME").as_deref().map(std::path::Path::new),
                Some(home)
            );
            assert!(
                crate::hosted_mcp::Bridge::from_env().is_err(),
                "unknown deployment must not mint"
            );
            std::fs::create_dir_all(home.join("tui")).unwrap();
            std::fs::write(home.join("tui/build-space"), "dev:running").unwrap();
            let bridge = crate::hosted_mcp::Bridge::from_env().unwrap();
            let _ = bridge;
            let command = crate::login_env::cmux_cli_or(crate::tool_env::var("CMUX_BIN"));
            assert_eq!(std::path::PathBuf::from(&command), saved);
            crate::hosted_mcp::signed_in_platform(&command).await.unwrap();
        })
        .await;
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn a_sibling_gateway_never_runs_as_the_chief_that_started_the_daemon() {
    let inherited = || {
        vec![
            ("CMUX_CHIEF_OWNER_SOCKET".into(), "/other/owner.sock".into()),
            ("CMUX_CHIEF_HOME".into(), "/other".into()),
        ]
    };
    assert!(server_env(inherited(), &[]).is_empty());
    let env =
        server_env(inherited(), &[("CMUX_CHIEF_OWNER_SOCKET".into(), "/own/owner.sock".into())]);
    assert_eq!(
        env,
        vec![(
            std::ffi::OsString::from("CMUX_CHIEF_OWNER_SOCKET"),
            std::ffi::OsString::from("/own/owner.sock")
        )]
    );
}
