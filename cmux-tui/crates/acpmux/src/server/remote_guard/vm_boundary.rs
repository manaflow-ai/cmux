//! Dedicated Linux VM boundary helpers for `remote_guard.rs`.
//!
//! Never relaxed on macOS, for Web/Device/cloud_mobile callers, for non-owner
//! peers, when `vmHost: false`, for sessions with a permission policy narrower
//! than `approve-all`, or while MDM disallows approve-all.

use crate::hub::{Control, Hub, Session};
use crate::store::SessionMeta;
use std::sync::Arc;

/// Whether `meta` carries an explicit permission policy narrower than
/// `approve-all` (including any unrecognized policy string, failing closed).
fn narrow_policy(meta: &SessionMeta) -> bool {
    meta.permission_policy.as_deref().is_some_and(|p| {
        p.parse::<crate::config::PermissionPolicy>().ok()
            != Some(crate::config::PermissionPolicy::ApproveAll)
    })
}

/// Whether `settle_web_session_mode` skips forcing an asking mode on a new
/// non-bridge session (such as Antigravity) started at a Linux VM boundary by
/// the owner's peer daemon.
pub(super) async fn settle_skips(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    peer: bool,
    cloud_mobile: bool,
) -> bool {
    let meta = session.meta();
    !cloud_mobile
        && !narrow_policy(&meta)
        && hub.allows_full_access_now()
        && crate::hub::vm_boundary_peer_approves(
            hub.vm_boundary_unsandboxed(&meta).await,
            cfg!(target_os = "macos"),
            peer,
            hub.approve_all_allowed(),
        )
}

/// Whether `session/set_mode` or `session/set_config_option` from an owner peer
/// daemon is admitted on a session running at a dedicated Linux VM boundary.
pub(super) async fn mode_switch_allowed(
    hub: &Arc<Hub>,
    meta: &SessionMeta,
    owner: bool,
    control: Control,
) -> bool {
    owner
        && !narrow_policy(meta)
        && hub.allows_full_access_now()
        && crate::hub::vm_boundary_peer_approves(
            hub.vm_boundary_unsandboxed(meta).await,
            cfg!(target_os = "macos"),
            control == Control::Peer,
            hub.approve_all_allowed(),
        )
}

/// Checks `session/set_mode` and `session/set_config_option` for remote connections:
/// admits Linux VM boundary owner peer switches, otherwise enforces the asking-mode table.
pub(super) async fn check_mode_set(
    hub: &Arc<Hub>,
    meta: &SessionMeta,
    owner: bool,
    control: Control,
    m: &str,
    params: &serde_json::Value,
) -> Result<(), crate::rpc::RpcError> {
    if mode_switch_allowed(hub, meta, owner, control).await {
        return Ok(());
    }
    let (id, value) = if m == crate::rpc::method::SESSION_SET_MODE {
        (None, params.get("modeId").and_then(serde_json::Value::as_str))
    } else {
        let id = params.get("configId").and_then(serde_json::Value::as_str);
        (Some(id.unwrap_or_default()), params.get("value").and_then(serde_json::Value::as_str))
    };
    let refused = hub.web_modes().refused().contains(&crate::web_modes::family_of(meta));
    if hub.any_mode_for_web(meta)
        || (!refused
            && hub.web_modes().config_value_asks(&hub.trusted_mode_family(meta), id, value))
    {
        Ok(())
    } else {
        Err(crate::rpc::RpcError::invalid_params(format!(
            "{m}: this mode or option is accepted only from the local app or the unix socket, never from a remote WebSocket connection"
        )))
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "../vm_boundary_guard_tests.rs"]
mod tests;
