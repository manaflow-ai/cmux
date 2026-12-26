//! What the sender of a hub control or read may do here, from what the hub proved of it
//! (`mesh_relay.rs`, `mesh_read.rs`).

use crate::hub::Hub;
use crate::mesh::{Ack, InMessage, TARGET_ONLY};
use crate::mesh_relay_config::{MOVE_FORGET_OP, MOVE_OP, MOVE_OUT_OP};

/// The refusal of a control from a target-only machine (`hub/mesh_target_only.rs`), read before
/// `controlFrom`: no grant lets it control or read this machine. A chat move keeps its own
/// grant, which only the owner adds (`MeshControlFrom::allows`).
pub(super) fn target_only_refusal(hub: &Hub, message: &InMessage) -> Option<Ack> {
    let moves = matches!(message.op.as_deref(), Some(MOVE_OP | MOVE_OUT_OP | MOVE_FORGET_OP));
    // Asked for a move too: its mark is kept for the chat it brings.
    let target_only = hub.mesh_target_only_sender(&message.from);
    (target_only && !moves).then(|| Ack::refused(TARGET_ONLY))
}

/// A start's params with `_meta.acpmux.cmuxTools` (the answer of the Mac that sends the start,
/// `hub/cmux_tools_answer.rs`) only when the hub stamped the sending daemon
/// (`message.from.daemon_id`): a start from no daemon carries no daemon's answer, whatever the
/// relay's own sender rules say.
pub(super) fn without_unsent_answer(
    mut params: serde_json::Value,
    message: &InMessage,
) -> serde_json::Value {
    let from_daemon = message.from.daemon_id.as_deref().is_some_and(|id| !id.is_empty());
    if !from_daemon
        && let Some(meta) =
            params.pointer_mut("/_meta/acpmux").and_then(serde_json::Value::as_object_mut)
    {
        meta.remove(crate::hub::cmux_tools_answer::FIELD);
    }
    params
}

#[cfg(feature = "hub-carrier")]
/// Whether this daemon's `controlFrom` grants `read` to machine `from`, the sender a hub read
/// of it would carry: its `daemonId`, and this machine's own person, since the book lists only
/// that person's machines (`mesh_book::mine`).
pub(super) async fn reads_allowed_from(hub: &Hub, from: &str) -> bool {
    let Some(relay) = hub.config.read().await.mesh_relay.clone() else { return false };
    let mut allowed = relay.control_from;
    if relay.credential.as_deref() == Some("join") {
        crate::mesh_relay_config::upgrade_join_entries(&mut allowed);
    }
    let own_user = if allowed.iter().any(|entry| entry.same_user) {
        tokio::task::spawn_blocking(crate::cloud_join::machine_user_id).await.ok().flatten()
    } else {
        None
    };
    let sender = crate::mesh::Sender {
        daemon_id: Some(from.to_owned()),
        user: own_user.clone(),
        ..Default::default()
    };
    allowed.iter().any(|entry| entry.allows(&sender, own_user.as_deref(), "read"))
}

#[cfg(test)]
#[path = "mesh_control_sender_tests.rs"]
mod tests;
