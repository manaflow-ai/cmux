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
    let mut env: Vec<_> = inherited
        .into_iter()
        .filter(|(key, _)| !DAEMON_ONLY_SERVER_ENV.iter().any(|only| key == *only))
        .filter(|(key, _)| !own.iter().any(|(k, _)| key == k.as_str()))
        .collect();
    env.extend(own.iter().map(|(k, v)| (k.into(), v.into())));
    env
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

#[cfg(test)]
mod tests {
    use std::path::PathBuf;
    use std::time::{Duration, Instant};

    use serde_json::{Value, json};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::*;
    use crate::mcp_gateway::{Holder, Listener, bind_at, encode_hex};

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
        let mut stream = TcpStream::connect(("127.0.0.1", stranded)).await.expect("connects");
        let req = format!(
            "POST /mcp/s-unknown HTTP/1.1\r\nHost: 127.0.0.1:{stranded}\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
        );
        stream.write_all(req.as_bytes()).await.unwrap();
        let mut resp = String::new();
        stream.read_to_string(&mut resp).await.unwrap();
        assert!(
            resp.starts_with("HTTP/1.1 404") || resp.starts_with("HTTP/1.1 401"),
            "recovered earlier port should serve HTTP gateway (not 403/EOF): {resp}"
        );
    }
}
