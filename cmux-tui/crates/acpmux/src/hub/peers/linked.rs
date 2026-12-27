//! Part of `hub/peers.rs`: the peers whose link is up, and which of them a list may ask.

use crate::hub::Hub;
use std::sync::Arc;

impl Hub {
    pub fn connected_peers(&self) -> Vec<Arc<crate::peer::Peer>> {
        self.peers
            .load()
            .values()
            .filter(|p| p.connected.load(std::sync::atomic::Ordering::SeqCst))
            .cloned()
            .collect()
    }

    /// [`Self::connected_peers`] but the paused ones: what a list over every machine asks. One
    /// asked anyway would wake each machine a person paused.
    pub(crate) fn awake_peers(&self) -> Vec<Arc<crate::peer::Peer>> {
        self.connected_peers().into_iter().filter(|peer| !peer.far_resting()).collect()
    }
}
