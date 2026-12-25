//! A per-run model route to the Cloud's model gateway (agent.start
//! `model_route: {kind: "anthropic", token, expires_at}`).
//!
//! The Cloud sends only a short-lived run token. The hand decides the rest:
//! the gateway URL is its own API origin (`<api>/v1/model-gateway`, the
//! origin it paired with), never a URL from the request; the token goes to an
//! owner-only file; and an acpmux route of this run reads that file at each
//! spawn (`secret = "file:<path>"`), so the token is never in a route file,
//! the session's recorded env, an argument list or a log. The route is bound
//! to the new chat before its harness starts and removed with the session.

use super::HandError;
use crate::client::Client;
use crate::rpc::method;
use serde_json::{Value, json};
use std::path::PathBuf;

/// Longest run token accepted.
const MAX_TOKEN: usize = 4096;
// timeout: Conn::settle_prove parks an unmatched person_prove until close; bound cleanup so
// sweep/remove_fresh against a daemon with another key never hang.
const PROVE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

#[derive(Debug, Clone)]
pub struct ModelRoute {
    pub token: String,
    /// Unix seconds (milliseconds are taken too); a token past it is refused
    /// before anything is written.
    pub expires_at: u64,
}

pub fn parse(v: &Value) -> Result<ModelRoute, HandError> {
    let bad = |m: &str| HandError::new("agent.bad_route", m);
    if v.get("kind").and_then(Value::as_str) != Some("anthropic") {
        return Err(bad("model_route.kind must be \"anthropic\""));
    }
    let token = v
        .get("token")
        .and_then(Value::as_str)
        .ok_or_else(|| bad("model_route.token is required"))?;
    // A JWT (or any bearer) in URL-safe characters: nothing that could break a header or a file.
    if token.is_empty()
        || token.len() > MAX_TOKEN
        || !token.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err(bad("model_route.token is not a bearer token"));
    }
    let expires_at = v
        .get("expires_at")
        .and_then(Value::as_u64)
        .ok_or_else(|| bad("model_route.expires_at is required"))?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    if expires_at <= now {
        return Err(bad("model_route.token has expired"));
    }
    Ok(ModelRoute { token: token.to_owned(), expires_at })
}

fn dir() -> PathBuf {
    super::config::home().join("gateway")
}

fn token_path(id: &str) -> PathBuf {
    dir().join(format!("{id}.token"))
}

/// When the run's token expires (unix seconds), kept beside it for the sweep.
fn expiry_path(id: &str) -> PathBuf {
    dir().join(format!("{id}.expires"))
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Removes every one-run route whose token expired (a minute of slack), its
/// token and its chat bindings, over a new daemon connection. Runs when the
/// hand starts and before each new route, so nothing outlives its token.
pub async fn sweep() {
    sweep_in(&dir(), super::daemon::key(), || crate::daemon::connect(false)).await;
}

async fn sweep_in<F, Fut>(gateway_dir: &std::path::Path, key: &str, connect: F)
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<std::sync::Arc<Client>>>,
{
    let Ok(rd) = std::fs::read_dir(gateway_dir) else { return };
    let now = now_secs();
    let mut stale = Vec::new();
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let Some(id) = name.strip_suffix(".expires") else { continue };
        let at = std::fs::read_to_string(e.path())
            .ok()
            .and_then(|t| t.trim().parse::<u64>().ok())
            .unwrap_or(0);
        if at + 60 < now && id.starts_with(crate::routes::ONE_RUN_PREFIX) {
            stale.push(id.to_owned());
        }
    }
    if stale.is_empty() {
        return;
    }
    let Ok(client) = connect().await else {
        // No daemon: no session can use them; the files go, the route files stay until next time.
        for id in &stale {
            let _ = crate::home_fs::remove_file(gateway_dir.join(format!("{id}.token")));
        }
        return;
    };
    let _ = tokio::time::timeout(PROVE_TIMEOUT, client.prove_person(key)).await;
    for id in stale {
        remove_in(gateway_dir, &client, &id).await;
    }
}

/// A new token for a run's route (a long chat outlives one token): the route
/// reads the file at each spawn, so the next harness start uses it.
pub fn renew(id: &str, route: &ModelRoute) -> Result<(), HandError> {
    let path = token_path(id);
    if !path.exists() {
        // Swept after its token expired: the chat stays bound to the gone route, so it
        // never falls back to another route; a new session gets a new one.
        return Err(HandError::new(
            "agent.route_expired",
            format!("{id} expired; start a new agent session"),
        ));
    }
    // Written beside it and renamed over it: a spawn reading it sees the old or the
    // new token, never a half-written file.
    let tmp = dir().join(format!(".{id}.token.tmp"));
    super::config::write_private(&tmp, route.token.as_bytes())
        .and_then(|()| crate::home_fs::rename(&tmp, &path).map_err(Into::into))
        .and_then(|()| {
            super::config::write_private(&expiry_path(id), route.expires_at.to_string().as_bytes())
        })
        .map_err(|e| {
            let _ = crate::home_fs::remove_file(&tmp);
            HandError::new("agent.bad_route", format!("{e:#}"))
        })
}

/// Writes the token file and the run's route; returns the route id.
pub async fn prepare(client: &Client, api: &str, route: &ModelRoute) -> Result<String, HandError> {
    sweep().await;
    let api = super::pair::check_api(api)
        .map_err(|e| HandError::new("agent.bad_route", e.to_string()))?;
    let id = format!("cmux-gateway-{}", &uuid::Uuid::now_v7().simple().to_string()[20..]);
    let path = token_path(&id);
    let dir = path.parent().map(PathBuf::from).unwrap_or_default();
    crate::home_fs::create_dirs(&dir).map_err(|e| HandError::io(&dir, e))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = crate::home_fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    }
    super::config::write_private(&path, route.token.as_bytes())
        .and_then(|()| {
            super::config::write_private(&expiry_path(&id), route.expires_at.to_string().as_bytes())
        })
        .map_err(|e| HandError::new("agent.bad_route", format!("{e:#}")))?;
    let added = client
        .request(
            method::MUX_ROUTE_ADD,
            json!({
                "id": id,
                "name": "cmux model gateway (one run)",
                "kind": "custom-anthropic",
                "families": ["claude"],
                "anthropicBaseUrl": format!("{api}/v1/model-gateway"),
                "auth": "bearer",
                "secret": format!("file:{}", path.display()),
                "notes": format!("made by cmux-hand for one agent session; token expires at {}", route.expires_at),
            }),
        )
        .await;
    if let Err(e) = added {
        let _ = crate::home_fs::remove_file(&path);
        let _ = crate::home_fs::remove_file(expiry_path(&id));
        return Err(HandError::new("agent.route_failed", format!("{e:#}")));
    }
    Ok(id)
}

/// Removes the run's route (and its chat bindings) and its token file.
pub async fn remove(client: &Client, id: &str) {
    remove_in(&dir(), client, id).await;
}

async fn remove_in(gateway_dir: &std::path::Path, client: &Client, id: &str) {
    let _ = crate::home_fs::remove_file(gateway_dir.join(format!("{id}.token")));
    let _ = crate::home_fs::remove_file(gateway_dir.join(format!("{id}.expires")));
    let _ = client.request(method::MUX_ROUTE_REMOVE, json!({ "id": id })).await;
}

/// [`remove`] over a new daemon connection (the session's own may be gone).
pub async fn remove_fresh(id: &str) {
    match crate::daemon::connect(false).await {
        Ok(client) => {
            let _ = tokio::time::timeout(PROVE_TIMEOUT, client.prove_person(super::daemon::key()))
                .await;
            remove(&client, id).await;
        }
        Err(_) => {
            let _ = crate::home_fs::remove_file(token_path(id));
            let _ = crate::home_fs::remove_file(expiry_path(id));
        }
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod tests {
    use super::*;
    use crate::config::{Config, StoreMode};
    use crate::hub::Hub;
    use std::time::Duration;
    use tokio::net::UnixListener;

    const KEY: &str = "5e1f0c2a9b8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f";

    #[tokio::test]
    async fn sweep_proves_person_and_removes_expired_route() {
        let root = tempfile::tempdir().unwrap();
        let gateway_dir = root.path().join("gateway");
        std::fs::create_dir_all(&gateway_dir).unwrap();

        let mut config = Config::default();
        config.path = Some(root.path().join("config.json"));
        config.profile_sources = crate::config::ProfileSources::none();
        config.profile_sources.cmux_json = Some(root.path().join("cmux.json"));
        config.store.mode = StoreMode::Memory;
        let (routes_dir, _) = crate::routes::places(&config);
        let dir = routes_dir.as_deref();
        std::fs::create_dir_all(dir.unwrap()).unwrap();

        let id = "cmux-gateway-expired";
        let token_file = gateway_dir.join(format!("{id}.token"));
        let expiry_file = gateway_dir.join(format!("{id}.expires"));
        std::fs::write(&token_file, "run-token").unwrap();
        std::fs::write(&expiry_file, "1").unwrap();

        let route = crate::routes::file_from_json(&json!({
            "kind": "custom-anthropic",
            "families": ["claude"],
            "anthropicBaseUrl": "http://127.0.0.1:9/gw",
            "auth": "bearer",
            "secret": format!("file:{}", token_file.display()),
        }))
        .unwrap();
        crate::routes::add(dir, id, &route, false).unwrap();
        assert!(crate::routes::find(dir, id).is_ok());

        let store =
            crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
        let hub = Hub::new(config, store);
        hub.person.install_spawn_key(KEY).unwrap();
        let socket = root.path().join("acpmux.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = tokio::spawn(crate::server::serve_unix(hub, listener));

        // timeout: test-only bound so a broken socket never hangs the test runner.
        let bound = Duration::from_secs(15);

        // Unproven sweep (empty key skips person_prove): person gate refuses MUX_ROUTE_REMOVE.
        tokio::time::timeout(bound, sweep_in(&gateway_dir, "", || Client::connect(&socket)))
            .await
            .expect("unproven sweep completed");
        assert!(crate::routes::find(dir, id).is_ok());

        // Re-seed expiry marker and sweep with the daemon's person key: route is removed.
        std::fs::write(&token_file, "run-token").unwrap();
        std::fs::write(&expiry_file, "1").unwrap();
        tokio::time::timeout(bound, sweep_in(&gateway_dir, KEY, || Client::connect(&socket)))
            .await
            .expect("proven sweep completed");
        assert!(crate::routes::find(dir, id).is_err());
        assert!(!token_file.exists());
        assert!(!expiry_file.exists());

        server.abort();
    }
}
