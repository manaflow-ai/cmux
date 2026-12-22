//! Account and team constraints checked at launch.

use super::*;

pub(in crate::hub) fn launch_requires_claude_machine_login(meta: &SessionMeta) -> bool {
    !launch_requires_claude_team(meta)
        && (crate::hub::credentials::uses_claude_machine_login(meta)
            || meta.session_env.get("CMUX_CLAUDE_AUTH").is_some_and(|auth| auth == "own"))
}

pub(in crate::hub) fn launch_requires_claude_team(meta: &SessionMeta) -> bool {
    meta.session_env.contains_key(crate::claude_cloud_auth::REQUIRED_TEAM)
}

/// `gate`: which check refused, so a failed start names it; every site once shared the bare
/// `route.unavailable` (production probe, 2026-11-29 00:52Z, could not say which).
pub(in crate::hub) fn claude_route_unavailable(gate: &'static str) -> RpcError {
    RpcError::invalid_params("The selected Claude model route is unavailable.")
        .with_data(json!({"reason": "route.unavailable", "gate": gate}))
}

pub(super) fn require_launch_credential(
    meta: &SessionMeta,
    credential: Option<&crate::agent_credentials::AgentCredential>,
) -> Result<(), RpcError> {
    if meta.credential_withdrawn || (meta.credential_connection.is_some() && credential.is_none()) {
        return Err(crate::hub::credentials::credential_needed());
    }
    Ok(())
}

/// Bind the approved profile to its owner after applying all session
/// overrides. Neither a preset nor a caller can set the private marker.
#[cfg(unix)]
pub(super) fn restore_chief(
    meta: &SessionMeta,
    p: &mut HarnessProfile,
    profile: &HarnessProfile,
    discovered: bool,
    expand: impl Fn(&str) -> String,
) -> Result<(), RpcError> {
    p.env.remove(crate::config::chief_builtins::APP_ROUTE);
    p.env.remove(crate::config::chief_builtins::COMPACTOR);
    // Bind before crossing the process boundary. The durable host
    // deliberately does not inherit the daemon environment.
    if !meta.remote_origin
        && discovered
        && meta.harness == crate::config::CHIEF_PROFILE
        && profile.family.as_deref() == Some(crate::config::CHIEF_FAMILY)
        && profile.argv == p.argv
        && meta.preset.is_none()
    {
        let inbox = meta.session_env.contains_key("CMUX_CHIEF_PARTICIPANT")
            || meta.tags.contains_key("cmux.chief.inbox");
        if let Some(root) =
            crate::config::chief_builtins::relay_home(inbox).map_err(RpcError::invalid_params)?
        {
            p.env.insert("CMUX_CHIEF_HOME".into(), root.display().to_string());
        }
    }
    if !meta.remote_origin
        && let Some(name) = &meta.preset
    {
        crate::config::chief_builtins::restore_app_route(name, &mut p.env)
            .map_err(RpcError::invalid_params)?;
        if !discovered
            && (meta.harness == crate::config::CLOUD_V2_PROFILE
                || profile.family.as_deref() == Some(crate::config::CLOUD_V2_PROFILE))
            && p.env.contains_key(crate::config::chief_builtins::APP_ROUTE)
        {
            // A person-created profile owns its endpoint and auth. Never
            // recover these from a session, default, preset or launcher.
            for &key in crate::config::chief_builtins::cloud::LAUNCHER_KEYS {
                if key.starts_with("CMUX_CLOUD_V2_")
                    && let Some(value) = profile.env.get(key)
                {
                    p.env.insert(key.into(), expand(value));
                }
            }
            // An explicit endpoint and credential also own the build
            // space. Absence means unscoped. Neither an unknown owner
            // sentinel nor a valid but unrelated app space may win.
            let configured = |key: &str| p.env.get(key).is_some_and(|v| !v.trim().is_empty());
            // A token command can supply its own endpoint.
            if configured("CMUX_CLOUD_V2_TOKEN_COMMAND")
                || (configured("CMUX_CLOUD_V2_URL") && configured("CMUX_CLOUD_V2_TOKEN"))
            {
                for key in [cmux_build_space::ENV, cmux_build_space::MOBILE_ENV] {
                    p.env.remove(key);
                    if let Some(value) = profile.env.get(key) {
                        p.env.insert(key.into(), expand(value));
                    }
                }
            }
        }
        // A built-in subagent preset snapshots the launching
        // daemon's PATH. The live app's CLI goes first at exec.
        // Retain tools configured on the actual harness too.
        if p.env.contains_key(crate::config::chief_builtins::APP_ROUTE)
            && p.env.contains_key("OPTCHAT_SUBAGENT")
            && let Some(path) = profile.env.get("PATH")
        {
            let path = expand(path);
            p.env.insert("PATH".into(), path);
        }
    }
    Ok(())
}

/// Only after the complete profile and the person's global settings
/// have been merged may this launch choose an owner endpoint.
#[cfg(unix)]
pub(super) async fn prepare_chief_route(
    meta: &SessionMeta,
    p: &mut HarnessProfile,
    profile: &HarnessProfile,
    discovered: bool,
    root: &std::path::Path,
) -> Result<(), RpcError> {
    use crate::config::chief_builtins::{APP_ROUTE, COMPACTOR, cloud, compactor_route};
    p.env.remove(cloud::OWNER_MODEL);
    let model = cloud::account_model(profile)
        || (discovered
            && meta.harness == crate::config::CMUX_MODELS_PROFILE
            && profile.kind == crate::config::HarnessKind::ClaudeStdio
            && profile.env.contains_key(crate::byo_endpoint::CMUX_HELPER_TTL_ENV)
            && profile.env.contains_key(crate::byo_endpoint::OWN_ENDPOINT_KEY));
    if model && (p.env.contains_key(COMPACTOR) || p.env.contains_key(APP_ROUTE)) {
        cloud::check_model_route(&p.env).map_err(RpcError::invalid_params)?;
        if crate::claude_cloud_auth::managed_model_override(root, &p.env, &meta.cwd) {
            return Err(RpcError::invalid_params(
                "Chief cannot use the app's model credentials with managed Claude provider settings",
            ));
        }
        p.env.insert(cloud::OWNER_MODEL.into(), "1".into());
    }
    if model && p.env.contains_key(COMPACTOR) {
        let mut launch = p.clone();
        launch.env = compactor_route(meta.preset.as_deref().unwrap_or_default())
            .map_err(RpcError::invalid_params)?;
        if let Some(exclude) = p.env.get(crate::agent_env::EXCLUDE_MARKER) {
            launch.env.insert(crate::agent_env::EXCLUDE_MARKER.into(), exclude.clone());
        }
        cloud::prepare_models(&mut launch, profile).await.map_err(RpcError::invalid_params)?;
        p.argv = launch.argv;
        let key = "ANTHROPIC_BASE_URL";
        if let Some(base) = launch.env.remove(key) {
            p.env.insert(key.into(), base);
        }
        return Ok(());
    }
    if !p.env.contains_key(APP_ROUTE) {
        return Ok(());
    }
    let bridge = meta.harness == crate::config::CLOUD_V2_PROFILE;
    // A named custom bridge owns its configuration. Only the
    // discovered built-in may ask the app for a credential.
    let bundled = bridge && discovered && crate::config::bundled_cloud_v2(&profile.argv);
    cloud::check_exclusions(&p.env, bundled).map_err(RpcError::invalid_params)?;
    if model {
        cloud::prepare_models(p, profile).await.map_err(RpcError::invalid_params)?;
    }
    if bridge || profile.family.as_deref() == Some(crate::config::CLOUD_V2_PROFILE) {
        if bundled && p.argv != profile.argv {
            return Err(RpcError::invalid_params("Chief Cloud bridge arguments changed"));
        }
        cloud::prepare_bridge(&mut p.env, bundled).await.map_err(RpcError::invalid_params)?;
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_hub, unix))]
#[test]
fn the_local_chief_relay_keeps_only_its_daemons_bound_home() -> anyhow::Result<()> {
    const FLAG: &str = "ACPMUX_TEST_RELAY_HOME";
    if std::env::var_os(FLAG).is_none() {
        let dir = tempfile::tempdir()?;
        let root = dir.path().join("profile a");
        std::fs::create_dir_all(&root)?;
        let result = std::process::Command::new(std::env::current_exe()?)
            .args(["the_local_chief_relay_keeps_only_its_daemons_bound_home", "--nocapture"])
            .env_clear()
            .env("HOME", dir.path())
            .env("PATH", "/usr/bin:/bin")
            .env(FLAG, &root)
            .env("ACPMUX_CHIEF_MUX_HOME", &root)
            .env("CMUX_CHIEF_HOME", dir.path().join("other"))
            .env("CMUX_CHIEF_OWNER_SOCKET", "/other.sock")
            .output()?;
        assert!(result.status.success(), "{}", String::from_utf8_lossy(&result.stderr));
        return Ok(());
    }
    let root = std::env::var(FLAG)?;
    let mut found = std::collections::BTreeMap::new();
    crate::config::add_chief(&mut found, Some(("/bin/cmux-tui".into(), true)), &|_| true);
    let profile = &found[crate::config::CHIEF_PROFILE];
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema":crate::store::META_SCHEMA,"id":"relay","name":"chief","harness":"chief",
        "cwd":"/tmp","status":"idle","createdAt":1,"updatedAt":1
    }))?;
    meta.family = Some("chief".into());
    for (discovered, remote) in [(true, false), (true, true), (false, false)] {
        meta.remote_origin = remote;
        let mut p = profile.clone();
        restore_chief(&meta, &mut p, profile, discovered, str::to_owned)
            .map_err(|error| anyhow::anyhow!(error.message))?;
        assert_eq!(p.env.get("CMUX_CHIEF_HOME"), (discovered && !remote).then_some(&root));
        assert!(!p.env.contains_key("CMUX_CHIEF_OWNER_SOCKET"));
        assert!(!p.env.contains_key(crate::config::chief_builtins::APP_ROUTE));
    }
    Ok(())
}
