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

    /// A message waits for this peer ([`Peer::wake`]): the platform starts its machine if cmux
    /// paused it, beside the reconnects, which start nothing. One ask while one is fresh, however
    /// many keystrokes come ([`crate::hub_carrier::HubCarrier::wake`]).
    pub(super) fn wake_over_hub(&self) {
        let Some((slot, daemon)) = self.hub_carrier.get() else { return };
        let Some(carrier) = slot.get() else { return };
        let Some(daemon) =
            daemon.clone().or_else(|| hub_daemon(&carrier, slot.by_name(), &self.name))
        else {
            return;
        };
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        let peer = self.name.clone();
        self.scope.spawn_named("peer-hub-wake", async move {
            let lane =
                crate::hub_carrier::CircuitLane::of(crate::hub_carrier::CircuitService::Acpmux);
            if let Err(why) = carrier.wake(&daemon, lane).await {
                tracing::info!(peer = %peer, "its machine was not started for a message: {why}");
            }
        });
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
