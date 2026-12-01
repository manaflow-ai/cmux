//! Stubbed acpmux peer bridge (acpmux removed).

#![allow(dead_code)]

pub(super) const GATE: &str = "CMUX_ACPMUX_CLOUD_PEER";

pub(super) struct AcpmuxPeerBridge;

impl AcpmuxPeerBridge {
    pub(super) fn spawn(
        _runtime: &crate::remote_runtime::ClientRuntimeHandle,
        _vm_boundary: bool,
    ) -> Option<Self> {
        None
    }
}
