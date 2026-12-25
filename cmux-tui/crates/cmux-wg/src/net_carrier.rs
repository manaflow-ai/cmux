//! What the driver takes from the carrier under the tunnel between passes:
//! a path that changed, the path's round trip, and a carrier that was
//! replaced.

use super::*;

impl Driver {
    /// What changed on the path since the last pass, told to the TCP stack
    /// and the pacer before the pass runs.
    pub(super) fn read_path(&mut self) {
        // Both are taken every pass, so neither carries over.
        let roamed = self.underlay.take_path_change();
        if std::mem::take(&mut self.resumed) | roamed {
            // Starting over on another route is the carrier's to ask for,
            // change by change: without it a reported change resends at once
            // and keeps the rest.
            let route = roamed && self.underlay.moved_to_new_route();
            self.stack.path_changed(route);
            self.pacer.path_changed(route, Instant::now());
        }
        let path_rtt = self.path_rtt();
        self.stack.set_path_rtt(path_rtt);
        self.pacer.set_lan(self.underlay.on_direct_lan());
    }

    /// The carrier under the tunnel was replaced: Auto reads gaps as the new
    /// one asks ([`Underlay::reorders`]), as the meter under it does.
    pub(super) fn carrier_replaced(&mut self) {
        let reorders = self.underlay.reorders();
        if let Some(auto) = &mut self.auto {
            auto.set_reorders(reorders);
        }
    }
}
