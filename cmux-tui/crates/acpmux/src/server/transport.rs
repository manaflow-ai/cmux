//! Part of the server; see `server/mod.rs`. How a connection reached this server
//! (`Conn::transport`): what its first line may switch it to, and which rules it keeps after.

use std::sync::Arc;

use super::conn_handover::Movable;

/// Only the local byte stream can switch from JSON-RPC to a pipe on its first line.
pub(super) enum Transport {
    Messages,
    LocalStream {
        /// The verified root peer of a Cloud VM's non-root daemon (daemon/provision.rs).
        provisioner: bool,
        /// What a take-over needs to capture this connection (`conn_capture.rs`).
        movable: Option<Arc<Movable>>,
    },
    /// A paired phone's daemon lane on the unix socket (`phone_lane.rs`): served by the phone's
    /// own pairing record as `served` read it, and only while the store still says so
    /// (`pairing::gate`).
    PhoneLane {
        name: String,
        served: crate::pairing::PhoneLane,
    },
}

impl Transport {
    /// The verified root peer of a Cloud VM's non-root daemon (`daemon/provision.rs`).
    pub(super) fn provisioner(&self) -> bool {
        matches!(self, Transport::LocalStream { provisioner: true, .. })
    }
}
