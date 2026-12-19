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
    discovered_bridge: bool,
    expand: impl FnOnce(&str) -> String,
) -> Result<(), RpcError> {
    p.env.remove(crate::config::chief_builtins::APP_ROUTE);
    if !meta.remote_origin
        && let Some(name) = &meta.preset
    {
        crate::config::chief_builtins::restore_app_route(name, &mut p.env);
        if discovered_bridge
            && p.env.contains_key(crate::config::chief_builtins::APP_ROUTE)
            && p.argv == profile.argv
        {
            crate::config::chief_builtins::cloud::sign_in_bridge(&mut p.env)
                .map_err(RpcError::invalid_params)?;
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
