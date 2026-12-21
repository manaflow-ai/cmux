//! Dedicated Linux VM boundary helpers for `remote_guard.rs`.
//!
//! Never relaxed on macOS, for Web/Device/cloud_mobile callers, for non-owner
//! peers, when `vmHost: false`, or while MDM disallows approve-all.

use crate::hub::{Control, Hub, Session};
use crate::store::SessionMeta;
use std::sync::Arc;

/// Whether `settle_web_session_mode` skips forcing an asking mode on a new
/// non-bridge session (such as Antigravity) started at a Linux VM boundary by
/// the owner's peer daemon.
pub(super) async fn settle_skips(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    peer: bool,
    cloud_mobile: bool,
) -> bool {
    !cloud_mobile
        && crate::hub::vm_boundary_peer_approves(
            hub.vm_boundary_unsandboxed(&session.meta()).await,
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
        && crate::hub::vm_boundary_peer_approves(
            hub.vm_boundary_unsandboxed(meta).await,
            cfg!(target_os = "macos"),
            control == Control::Peer,
            hub.approve_all_allowed(),
        )
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "../vm_boundary_guard_tests.rs"]
mod tests;
