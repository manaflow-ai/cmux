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

static OWNER: OnceLock<Owner> = OnceLock::new();

pub(super) async fn discover(cfg: &mut Config, home: &Path, user: &Path) {
    if cfg.harnesses.contains_key(CMUX_MODELS_PROFILE)
        || crate::harness_fixture::active().is_some()
        || cmux_cloud_client::backend::platform_origin_env().is_some()
        || super::check_owner().is_err()
        || super::standalone().is_some()
    {
        return;
    }
    let Some(root) = super::super::chief_home() else { return };
    if super::candidate(home, user).as_ref() != Some(&root) {
        return;
    }
    let Some(path) = root.to_str() else { return };
    let links = cmux_home_rules::chief_home::acpmux::links(path);
    if super::restored().is_none()
        && !super::super::app_launch(&root, &super::super::Context::current().pinned, &links)
    {
        return;
    }
    let control = links.control_link;
    let Ok(Some(backend)) =
        tokio::time::timeout(std::time::Duration::from_millis(350), backend_at(&control)).await
    else {
        return;
    };
    let _ = OWNER.set(Owner { control, backend });
    let mut found = BTreeMap::new();
    restore_model(&mut found);
    cfg.join_discovered(found);
}

async fn backend_at(control: &str) -> Option<Backend> {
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
}

pub(crate) fn restore_model(found: &mut BTreeMap<String, HarnessProfile>) {
    use crate::run_elsewhere::shell_quote;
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
        *settings = crate::byo_endpoint::cmux_models_settings(&format!(
            "{} --app-socket {} auth token --expect-api-origin={}",
            shell_quote(&cli),
            shell_quote(&owner.control),
            shell_quote(owner.backend.owner_api())
        ));
    }
}
