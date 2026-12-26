//! The carrier's tickets from the platform.

use super::*;

/// The platform's tickets, by this machine's `cmm_` credential, through the mesh hub's client.
pub(crate) struct PlatformTickets {
    pub(super) hub: crate::mesh_http::HttpHub,
    /// The hub's scheme, host and port (`MeshRelayConfig::shown`), for the log.
    pub(super) shown: String,
}

#[async_trait]
impl Tickets for PlatformTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        self.hub.carrier(None).await
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        self.hub.carrier(Some(peer)).await
    }

    async fn connect_in_use(&self, peer: &str) -> Result<(CarrierAnswer, bool), String> {
        self.hub.carrier_in_use(peer).await
    }

    async fn connects(&self) -> Result<Option<Vec<CarrierAnswer>>, String> {
        self.hub.carrier_connects().await
    }

    fn shown(&self) -> String {
        self.shown.clone()
    }
}
