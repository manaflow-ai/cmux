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
        /// Replies on this stream pass through the take-over replay filter.
        filtered: bool,
    },
    /// A paired phone's daemon lane on the unix socket (`phone_lane.rs`): served by the phone's
    /// own pairing record as `served` read it, and only while the store still says so
    /// (`pairing::device_refusal`).
    PhoneLane {
        name: String,
        served: crate::pairing::PhoneLane,
        /// The store the lane's phone is read from on each request ([`Transport::lane_device`]).
        pairing: Arc<crate::pairing::Pairing>,
    },
}

impl Transport {
    /// The verified root peer of a Cloud VM's non-root daemon (`daemon/provision.rs`).
    pub(super) fn provisioner(&self) -> bool {
        matches!(self, Transport::LocalStream { provisioner: true, .. })
    }

    /// The phone a daemon lane names to the rules now (`remote_guard::sending_device`): its
    /// record's live id, read from the store on each request, so a credential the Mac app issued
    /// it since the lane opened, however many, is the same phone; once the record is gone, the id
    /// it was served under, which every rule then refuses. None on any other connection.
    pub(super) fn lane_device(&self) -> Option<String> {
        let Transport::PhoneLane { name, served, pairing } = self else { return None };
        if let crate::pairing::PhoneLane::Phone { id, .. } = pairing.phone_lane(name) {
            return Some(id);
        }
        match served {
            crate::pairing::PhoneLane::Phone { id, .. } => Some(id.clone()),
            _ => None,
        }
    }
}
