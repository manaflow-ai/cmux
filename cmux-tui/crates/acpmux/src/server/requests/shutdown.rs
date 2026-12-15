use super::*;

pub(super) fn check_target(hub: &Hub, conn: &Conn, params: &Value) -> Result<(), RpcError> {
    // Stopping the daemon ends what runs at the VM boundary too: the owner's call only
    // (`hub/vm_boundary.rs`).
    let control = super::super::remote_guard::control_of(conn.origin, conn.auth, params);
    if !crate::hub::vm_boundary::owner(conn.auth, control, params) && hub.any_at_vm_boundary() {
        return Err(RpcError::new(
            -32000,
            "a chat here runs without the sandbox on its owner's own VM; only the owner's own devices stop this daemon",
        )
        .with_data(json!({"reason": "remote.unsandboxed_agent"})));
    }
    // The person's own daemon is never stopped by a test runner or a client from a
    // runner's `_work` or a temp folder (`exe_path::shutdown_refusal`). Only the daemon's
    // own environment can allow those; nothing a client sends does.
    let allow = crate::daemon::exe_path::allowed_by_env();
    if let Some(why) = crate::daemon::exe_path::peer_shutdown_refusal(conn.peer.as_ref(), allow) {
        tracing::warn!("{why}");
        return Err(
            RpcError::new(-32000, why).with_data(json!({"reason": "shutdown.refused_client"}))
        );
    }
    if let Some(expected) = params.get("expectedPid")
        && expected.as_u64() != Some(u64::from(std::process::id()))
    {
        return Err(RpcError::new(-32000, "the daemon targeted for shutdown changed")
            .with_data(json!({"reason": "shutdown.stale_daemon"})));
    }
    Ok(())
}
