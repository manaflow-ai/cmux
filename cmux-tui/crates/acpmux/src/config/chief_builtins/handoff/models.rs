//! On cold startup the daemon may inherit no platform at all. Read only
//! the active app's local status. Reuse its verified public origin for
//! discovery on reload, and pin the helper to the exact same control link.
//! No credential is requested at startup or stored in the configuration.

use crate::config::{CMUX_MODELS_PROFILE, Config, HarnessProfile};
use cmux_cloud_client::backend::Backend;
use std::{collections::BTreeMap, path::Path, sync::OnceLock};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

struct Owner {
    control: String,
    backend: Backend,
}

impl Owner {
    fn model_helper(&self, cli: &str) -> String {
        use crate::run_elsewhere::shell_quote;
        format!(
            "{} --app-socket {} auth token --expect-api-origin={}",
            shell_quote(cli),
            shell_quote(&self.control),
            shell_quote(self.backend.owner_api())
        )
    }
}

static OWNER: OnceLock<Owner> = OnceLock::new();
static BINDING: OnceLock<(std::path::PathBuf, std::path::PathBuf)> = OnceLock::new();

pub(super) async fn discover(cfg: &mut Config, home: &Path, user: &Path) {
    if crate::harness_fixture::active().is_some() {
        return;
    }
    if super::candidate(home, user).is_none() {
        return;
    }
    let _ = BINDING.set((home.to_owned(), user.to_owned()));
    retry(cfg).await;
}

fn missing(cfg: &Config) -> bool {
    !cfg.harnesses.contains_key(CMUX_MODELS_PROFILE)
        && !cfg.harnesses.values().any(|p| {
            p.env
                .get("ANTHROPIC_BASE_URL")
                .is_some_and(|url| crate::byo_endpoint::is_cmux_models_url(url))
        })
}

/// Both a late app publication and an early timeout are recoverable.
/// A launcher-supplied origin is never evidence of the owning app.
async fn identify() {
    let Some((home, user)) = BINDING.get() else { return };
    if OWNER.get().is_some() || super::check_owner().is_err() {
        return;
    }
    let Some(root) = super::super::chief_home() else { return };
    if super::candidate(home, user).as_ref() != Some(&root) {
        return;
    }
    let Some(path) = root.to_str() else { return };
    let links = cmux_home_rules::chief_home::acpmux::links(path);
    let ctx = super::super::Context::current();
    let direct =
        super::restored().is_none() && !super::super::app_launch(&root, &ctx.pinned, &links);
    // An explicit standalone launch supplies its own pins before the
    // first handoff too. Only an owner socket makes this a Chief route.
    let control = if let Some(pins) = super::standalone().or(direct.then_some(&ctx.pinned)) {
        if !pins.get("CMUX_CHIEF_OWNER_SOCKET").is_some_and(|s| Path::new(s).is_absolute())
            || super::super::cloud::recorded_space(&root).is_err()
        {
            return;
        }
        let Some(control) = pins.get("CMUX_SOCKET_PATH").filter(|s| Path::new(s).is_absolute())
        else {
            return;
        };
        control.clone()
    } else {
        links.control_link
    };
    let Some(backend) = backend_at(&control).await else { return };
    let _ = OWNER.set(Owner { control, backend });
}

fn join(cfg: &mut Config) {
    let mut found = BTreeMap::new();
    restore_model(&mut found);
    cfg.join_discovered(found);
}

pub(crate) async fn retry(cfg: &mut Config) {
    if BINDING.get().is_some() && missing(cfg) {
        identify().await;
        join(cfg);
    }
}

impl crate::hub::Hub {
    /// No config lock across a callback to a starting app. A custom
    /// profile loaded while it answered must still take precedence.
    pub(crate) async fn retry_chief_model(&self) {
        if BINDING.get().is_none() || !missing(&*self.config.read().await) {
            return;
        }
        identify().await;
        if OWNER.get().is_some() {
            let mut cfg = self.config.write().await;
            if missing(&cfg) {
                join(&mut cfg);
            }
        }
    }
}

async fn backend_at(control: &str) -> Option<Backend> {
    // timeout: discovery is on the cold start path. A busy owner may retry on the next lookup.
    tokio::time::timeout(std::time::Duration::from_millis(350), async {
        let mut stream = tokio::net::UnixStream::connect(control).await.ok()?;
        // SAFETY: geteuid takes no arguments and has no preconditions.
        let uid = unsafe { libc::geteuid() };
        if crate::server::stream_peer_uid(&stream) != Some(uid) {
            return None;
        }
        stream.write_all(b"{\"id\":1,\"method\":\"auth.status\",\"params\":{}}\n").await.ok()?;
        let mut reply = String::new();
        BufReader::new(stream.take(64 * 1024)).read_line(&mut reply).await.ok()?;
        if !reply.ends_with('\n') {
            return None;
        }
        let value: serde_json::Value = serde_json::from_str(&reply).ok()?;
        if value.get("id")?.as_u64()? != 1 || !value.get("ok")?.as_bool()? {
            return None;
        }
        Backend::of_owner_api(value.pointer("/result/backend")?.as_str()?)
    })
    .await
    .ok()
    .flatten()
}

/// Interactive chats can use the recovered route only with the exact command and platform
/// this daemon derived from the owning app. Never parse a socket or issuer out of a profile.
pub(crate) fn matches_restored_model(base: &str, helper: &str) -> bool {
    let Some(owner) = OWNER.get() else { return false };
    base == crate::byo_endpoint::cmux_models_base(owner.backend.platform())
        && helper == owner.model_helper(&crate::login_env::cmux_cli().to_string_lossy())
}

pub(crate) fn restore_model(found: &mut BTreeMap<String, HarnessProfile>) {
    let Some(owner) = OWNER.get() else { return };
    if found.contains_key(CMUX_MODELS_PROFILE) {
        return;
    }
    let cli = crate::login_env::cmux_cli().to_string_lossy().into_owned();
    crate::config::add_cmux_models(
        found,
        crate::config::which("claude"),
        &cli,
        Some(owner.backend.platform().into()),
    );
    if let Some(profile) = found.get_mut(CMUX_MODELS_PROFILE)
        && let Some(settings) = profile.argv.last_mut()
    {
        *settings = crate::byo_endpoint::cmux_models_settings(&owner.model_helper(&cli));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn owner_model_lookup_bounds_the_entire_exchange_then_can_retry() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("owner.sock");
        let server = tokio::net::UnixListener::bind(&path).unwrap();
        let request = backend_at(path.to_str().unwrap());
        let stall = async {
            let (mut first, _) = server.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert!(first.read(&mut buf).await.unwrap() > 0);
            first.write_all(b"{").await.unwrap();
            // Connection drops when the whole exchange times out.
            assert_eq!(first.read(&mut buf).await.unwrap(), 0);
        };
        let (backend, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(request, stall)
        })
        .await
        .unwrap();
        assert!(backend.is_none());
        let respond = async {
            let (mut next, _) = server.accept().await.unwrap();
            let _ = BufReader::new(&mut next).lines().next_line().await.unwrap();
            let reply = serde_json::json!({"id":1, "ok":true,"result":{"backend":Backend::Staging.owner_api()}});
            next.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
        };
        let (retry, ()) = tokio::join!(backend_at(path.to_str().unwrap()), respond);
        assert!(matches!(retry, Some(Backend::Staging)));
    }
}
