//! A peer's hub path (`Via::Hub`, `hub_carrier.rs`): the daemon's one carrier dials the peer's
//! machine through the platform's relay, and the link speaks the same authenticated WebSocket
//! over the stream it returns, so `serve_heard`, its liveness and its `afterSeq` replay run
//! unchanged. It is one more of the peer's paths (`peer_carriers.rs`), in the relayed class
//! (`peer_paths.rs`): relay first, it is dialed at once beside the remembered path and carries
//! the link until a direct path proved itself on its probes.

use super::*;

impl Peer {
    /// Use the daemon's hub carrier (once it starts) for this peer, at `daemon`, the hub
    /// `daemonId` its config names; without one, a route the carrier was given by name.
    pub(crate) fn set_hub_carrier(
        &self,
        slot: crate::hub_carrier::HubCarrierSlot,
        daemon: Option<String>,
    ) {
        let _ = self.hub_carrier.set((slot, daemon));
    }

    /// Whether this peer has a hub path: the daemon runs the carrier or may start it (joined,
    /// and the node key is not the cmux link's: `HubCarrierSlot::for_daemon`), and
    /// the peer names a hub `daemonId` or the running carrier has a route for it. With
    /// `hubByName`, a saved peer also has one while the carrier is not up yet (its name is
    /// resolved at the dial) or once it is and the hub lists a machine by that name.
    pub(crate) fn has_hub_path(&self) -> bool {
        self.hub_carrier.get().is_some_and(|(slot, daemon)| {
            slot.expected()
                && (daemon.is_some()
                    || match slot.get() {
                        Some(carrier) => hub_daemon(&carrier, slot.by_name(), &self.name).is_some(),
                        None => slot.by_name(),
                    })
        })
    }

    /// A raw stream to the peer's listener over the hub carrier. The far end bridges to its own
    /// loopback listener, as a WireGuard stream does.
    pub(crate) async fn hub_stream(&self) -> Result<crate::hub_carrier::HubStream, String> {
        let (slot, daemon) = self.hub_carrier.get().ok_or_else(|| "no hub route".to_owned())?;
        let carrier = slot.get().ok_or_else(|| "the hub carrier is off".to_owned())?;
        let daemon = daemon
            .clone()
            .or_else(|| hub_daemon(&carrier, slot.by_name(), &self.name))
            .ok_or_else(|| "no hub route".to_owned())?;
        match super::runtime_io::REPLACING_SILENT.try_with(|silent| *silent) {
            Ok(silent) => carrier.dial_past_silent(&daemon, silent).await,
            Err(_) => carrier.dial(&daemon).await,
        }
    }

    /// The carrier's word on this peer's machine ([`crate::far_rest`]).
    pub(super) fn hub_far_rest(&self) -> Option<Arc<crate::far_rest::FarRest>> {
        let (slot, daemon) = self.hub_carrier.get()?;
        let carrier = slot.get()?;
        let daemon = daemon.clone().or_else(|| hub_daemon(&carrier, slot.by_name(), &self.name))?;
        Some(carrier.far_rest(&daemon))
    }

    /// This peer's link over the hub carrier ended after `silent` with no byte in: the carrier
    /// closes the kept circuit it rode if that circuit heard nothing either
    /// (`HubCarrier::close_kept_silent_for`), so the redial does not wait on a dead one.
    pub(crate) async fn hub_link_ended_silent(&self, silent: std::time::Duration) {
        let Some((slot, daemon)) = self.hub_carrier.get() else { return };
        let Some(carrier) = slot.get() else { return };
        let Some(daemon) =
            daemon.clone().or_else(|| hub_daemon(&carrier, slot.by_name(), &self.name))
        else {
            return;
        };
        carrier.close_kept_silent_for(&daemon, silent).await;
    }
}

/// The hub `daemonId` a peer named `name` with no configured one is reached at: a route the
/// carrier was given by name, else, with `by_name` (`hubByName`), the one machine the hub lists
/// under that name ([`crate::hub_carrier::HubCarrier::lent_machine`]).
fn hub_daemon(
    carrier: &crate::hub_carrier::HubCarrier,
    by_name: bool,
    name: &str,
) -> Option<String> {
    carrier.route(name).or_else(|| by_name.then(|| carrier.lent_machine(name)).flatten())
}
