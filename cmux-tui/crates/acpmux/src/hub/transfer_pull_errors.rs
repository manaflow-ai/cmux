//! The errors a hub move's pull gives (`transfer_pull.rs`), as the client reads them.

use super::*;

pub(crate) fn pull_error(what: &str, message: impl std::fmt::Display) -> RpcError {
    RpcError::new(-32000, format!("transfer.{what}: {message}"))
}

/// The target's refusal of a move, in its words: the client gives the chat back.
pub(crate) fn refused(why: &str) -> RpcError {
    pull_error("refused", format!("the target refused the move: {why}"))
        .with_data(json!({"refused": true, "detail": why}))
}

/// The hub listed no `daemon` for the whole of [`crate::mesh_retry::UNLISTED_RIDE`], and holds
/// nothing of its `op`: refused, so the client gives the chat back at once.
pub(crate) fn unlisted_refusal(daemon: &str, op: &str, e: &crate::mesh::HubError) -> RpcError {
    pull_error(
        "hub",
        format!(
            "the hub has not listed {daemon} for {}s, so it never took the {op}: {}",
            crate::mesh_retry::UNLISTED_RIDE.as_secs(),
            e.message
        ),
    )
    .with_data(json!({"refused": true, "code": e.code, "reason": "transfer.hub_unlisted"}))
}

/// No answer from `daemon` to its `op`: the move stays frozen, its watch ends it.
pub(crate) fn unanswered(daemon: &str, op: &str) -> RpcError {
    pull_error("unanswered", format!("{daemon} did not answer the {op} in time"))
        .with_data(json!({"reason": "mesh.move_unanswered", "unknown": true}))
}

/// The error a source gives for a target that refused a version-2 body (`why`, its refusal):
/// `Some` when the target is too old to pull a manifest, `None` for any other refusal.
pub(crate) fn too_old(why: &str, host: &str, body_bytes: usize) -> Option<RpcError> {
    (why.trim() == OLD_VERSION_REFUSAL).then(|| {
        pull_error(
            "target_too_old",
            format!(
                "the target's acpmux is too old to take a move manifest over 64 KiB ({} KiB); \
                 update it (`acpmux machine update {host}`) or move a smaller chat",
                body_bytes.div_ceil(1024)
            ),
        )
        .with_data(json!({"refused": true, "reason": "transfer.target_too_old", "detail": why}))
    })
}
