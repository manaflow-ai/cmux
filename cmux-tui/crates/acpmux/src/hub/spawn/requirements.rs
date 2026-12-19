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
