//! The request a connection line becomes once the origin gate admitted it
//! (`validate_resource_envelope`): what every resource operation reads.

use serde_json::{Map, Value};

use crate::ResourceSelectors;
use crate::resource::RequestEnvelope;

#[derive(Debug)]
pub(crate) struct ParsedResourceRequest {
    pub envelope: RequestEnvelope,
    pub selectors: ResourceSelectors,
    pub fields: Map<String, Value>,
    /// Who sends it, set by the daemon (never from the envelope).
    pub actor: crate::workspace_registry::Actor,
    /// The paired phone whose daemon lane sent it, set by the daemon from the Mac's mobile host's
    /// mark on the connection (never from the envelope): what it hands an acpmux chat goes on a
    /// link that names that phone, so acpmux applies the phone's own Full access
    /// (`server/agent_session_link.rs` `AcpmuxSocket`).
    pub phone_lane: Option<String>,
}

impl ParsedResourceRequest {
    /// The durable mutation of this catalog-validated request, caused by its actor.
    pub(crate) fn mutation(&self) -> anyhow::Result<crate::WorkspaceMutation> {
        let key = self.envelope.idempotency_key.clone();
        let key = key.expect("catalog-validated mutations have an idempotency key");
        crate::WorkspaceMutation::new(key, "resource-api", self.actor.clone())
    }
}
