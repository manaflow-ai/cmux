//! The machine-state sockets: re-exported from `cmux_tui_hosts::machine_state_push`
//! with the `MuxHost` adapter bridging `Mux` leases and app supervisor forwarding.

use std::sync::Weak;

use cmux_cloud_machine::push;
use serde_json::Value;
use zeroize::Zeroizing;

use crate::mux::Mux;

pub use cmux_tui_hosts::machine_state_push::*;

/// The daemon behind the sockets: the lease the app gave it, and the Cloud app server.
pub(crate) struct MuxHost(pub(crate) Weak<Mux>);

impl Host for MuxHost {
    fn bearer(&self) -> Result<(Zeroizing<String>, u64), ()> {
        let mux = self.0.upgrade().ok_or(())?;
        let bearer = mux.cloud_conversations().ok_or(())?.lease_bearer().map_err(|_| ())?;
        Ok((bearer.token, bearer.generation))
    }

    fn unauthenticated(&self, generation: u64) {
        if let Some(cloud) = self.0.upgrade().and_then(|mux| mux.cloud_conversations().cloned()) {
            cloud.report_unauthenticated(generation);
        }
    }

    fn forward(&self, data: &Value) -> bool {
        let Some(mux) = self.0.upgrade() else { return false };
        let supervisor = mux.apps.get_or_init(&mux);
        push::handed_off(supervisor.team_event("cloud.machine.state", data).ok().as_ref())
    }

    fn current(&self, generation: u64) -> bool {
        self.0.upgrade().is_some_and(|mux| {
            mux.cloud_conversations().is_some_and(|cloud| cloud.lease_generation() == generation)
        })
    }
}
