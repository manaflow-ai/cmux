//! The machines that are target only: this person's other machines reach them, and they reach none
//! of this person's machines. A Cloud machine, a guest that a host enrolled and a server joined so
//! are; the platform states it from how the machine was enrolled (`CarrierAnswer::target_peers`),
//! never from what the machine says of itself.
//!
//! The platform gives such a machine no ticket to another one. This machine refuses it too, on
//! every path (relay, direct, iroh) and for every service, whatever the person's consent here: at
//! the end of the handshake, before the first record that names a service is read. A circuit open
//! when a machine is first stated so ends then.
//!
//! A machine stated so once stays so here for as long as this process runs: an answer from an
//! older list, one that also names its key among the machines that may call, one that states
//! nothing, and none at all change nothing. An older platform never states it, and then each
//! machine it lists is let in as before.

use std::collections::HashSet;

use super::{CarrierAnswer, HubCarrier, ServiceRefusal, key_bytes};
use crate::mesh::TARGET_ONLY;

pub(super) fn refusal() -> ServiceRefusal {
    ServiceRefusal::new(
        TARGET_ONLY,
        "the asking machine is target only (a Cloud machine, or a server joined so): the person's \
         other machines reach it, and it reaches none of them",
    )
}

/// The keys an answer stated so, since this process started.
#[derive(Default)]
pub(super) struct Targets(HashSet<[u8; 32]>);

impl Targets {
    pub(super) fn holds(&self, key: &[u8; 32]) -> bool {
        self.0.contains(key)
    }

    /// Keep the ones `answer` states: the keys of those machines.
    pub(super) fn stated<'a>(
        &mut self,
        answer: &'a CarrierAnswer,
    ) -> impl Iterator<Item = [u8; 32]> + use<'a> {
        let stated = answer.target_peers.iter().filter_map(|key| key_bytes(key));
        self.0.extend(stated.clone());
        stated
    }
}

impl HubCarrier {
    /// Whether the machine with `key` may never reach this one.
    pub(super) fn target_only(&self, key: &[u8; 32]) -> bool {
        self.allowed.held().targets.holds(key)
    }

    /// The same for a hub `daemonId`, which is that key in base64.
    pub(crate) fn names_target_only(&self, daemon_id: &str) -> bool {
        key_bytes(daemon_id).is_some_and(|key| self.target_only(&key))
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "hub_carrier_target_only_tests.rs"]
pub(crate) mod tests;
