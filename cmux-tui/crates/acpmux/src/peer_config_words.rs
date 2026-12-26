//! Part of `Peer` (`peer.rs`): what this person's config says about the machine.

use super::Peer;
use std::sync::atomic::Ordering;

impl Peer {
    /// Set before the peer runs (`Hub::spawn_peer`), from its config or lease. A boundary peer
    /// is dialed and kept (`peer_demand.rs` `closes_idle`), so a parked one wakes.
    pub fn set_vm_boundary(&self, on: bool) {
        self.vm_boundary.store(on, Ordering::SeqCst);
        self.demand_changed();
    }

    /// From its config (`Hub::spawn_peer`, a reload): the person's own `group` for this machine.
    pub fn set_group_override(&self, group: Option<String>) {
        *self.group_override.lock().unwrap_or_else(|e| e.into_inner()) = group;
    }

    pub fn group_override(&self) -> Option<String> {
        self.group_override.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Whether this caller opts its remote chains on the peer out of the sandbox.
    pub fn vm_boundary(&self) -> bool {
        self.vm_boundary.load(Ordering::SeqCst)
    }
}
