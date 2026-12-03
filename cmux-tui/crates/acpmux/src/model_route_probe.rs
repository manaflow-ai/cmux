//! A create refuses up front when the model route its harness would use is a loopback address
//! that answers nothing. A session started on a host whose local model route was down died at
//! its first turn (about 8 s in, "model route isn't answering"), and whatever started it took
//! the created session for a started one. A cheap TCP connect to the route's loopback address
//! (1 s) tells the person at once, with the route and the next step.
//!
//! Only a loopback route is probed: a remote route is not this host's to vouch for, and a
//! request that names no route, or one that cannot be read, is never refused. The route is the
//! request's `ANTHROPIC_BASE_URL`, else the daemon's, else Claude's `settings.json` `env`.

use std::collections::BTreeMap;
use std::time::Duration;

/// How long the probe waits for the connect.
pub const PROBE_MS: u64 = 1000;

/// `host:port` when `url` is a loopback address with a port.
pub(crate) fn loopback_addr(url: &str) -> Option<String> {
    let rest = url.trim().split_once("://").map_or(url.trim(), |(_, r)| r);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let (name, port) = host.rsplit_once(':')?;
    let loopback = matches!(name, "127.0.0.1" | "localhost" | "[::1]");
    (loopback && port.parse::<u16>().is_ok()).then(|| host.to_owned())
}

/// The route's base URL for a create whose own env is `env`.
pub(crate) fn base_url(env: &BTreeMap<String, String>) -> Option<String> {
    const KEY: &str = "ANTHROPIC_BASE_URL";
    let set = |v: String| Some(v).filter(|v| !v.trim().is_empty());
    if let Some(v) = env.get(KEY).cloned().and_then(set) {
        return Some(v);
    }
    if let Some(v) = std::env::var(KEY).ok().and_then(set) {
        return Some(v);
    }
    let dir = std::env::var_os("CLAUDE_CONFIG_DIR")
        .filter(|d| !d.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| dirs::home_dir().map(|h| h.join(".claude")))?;
    let text = std::fs::read_to_string(dir.join("settings.json")).ok()?;
    let v: serde_json::Value = serde_json::from_str(&text).ok()?;
    v.get("env")?.get(KEY)?.as_str().map(str::to_owned).and_then(set)
}

/// Why a create is refused: the loopback route in `base` takes no connection. `None` when it
/// does, or when `base` is not a loopback address.
pub(crate) async fn down(base: &str) -> Option<String> {
    let addr = loopback_addr(base)?;
    let connect = tokio::net::TcpStream::connect(addr.clone());
    match tokio::time::timeout(Duration::from_millis(PROBE_MS), connect).await {
        Ok(Ok(_)) => None,
        Ok(Err(e)) => Some(format!("{addr}: {e}")),
        Err(_) => Some(format!("{addr}: no answer in {PROBE_MS} ms")),
    }
}

/// The refusal for a create on this host, `None` to go on.
pub(crate) async fn refusal(
    env: &BTreeMap<String, String>,
    harness: Option<&str>,
) -> Option<crate::rpc::RpcError> {
    if !harness.is_none_or(|h| h.contains("claude")) {
        return None;
    }
    let base = base_url(env)?;
    let why = down(&base).await?;
    Some(
        crate::rpc::RpcError::invalid_params(format!(
            "model_route_down: this machine's model route does not answer ({why}), so a session started here would fail at its first turn. Start its model route here (or pick another machine), then try again"
        ))
        .with_data(serde_json::json!({"reason": "model_route_down", "route": base})),
    )
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn only_a_loopback_address_with_a_port_is_probed() {
        assert_eq!(loopback_addr("http://127.0.0.1:4026").as_deref(), Some("127.0.0.1:4026"));
        assert_eq!(loopback_addr("http://localhost:9/v1/").as_deref(), Some("localhost:9"));
        assert_eq!(loopback_addr("https://api.anthropic.com"), None);
        assert_eq!(loopback_addr("http://10.0.0.5:4026"), None);
        assert_eq!(loopback_addr("http://127.0.0.1"), None);
    }

    #[tokio::test]
    async fn a_route_with_no_listener_is_down_and_one_with_a_listener_is_not() {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        assert!(down(&format!("http://127.0.0.1:{port}")).await.is_none());
        drop(l);
        assert!(down(&format!("http://127.0.0.1:{port}")).await.is_some());
        assert!(down("https://api.anthropic.com").await.is_none());
    }

    #[tokio::test]
    async fn a_request_env_route_that_is_down_refuses_a_claude_create_only() {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        drop(l);
        let env = BTreeMap::from([(
            "ANTHROPIC_BASE_URL".to_owned(),
            format!("http://127.0.0.1:{port}"),
        )]);
        let e = refusal(&env, Some("claude")).await.expect("refused");
        assert!(e.message.starts_with("model_route_down"));
        assert!(refusal(&env, Some("codex")).await.is_none());
    }
}
