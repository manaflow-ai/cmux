//! Typed input of the local, cache-only inventory subscription.

#[cfg(any(test, feature = "protocol-ir"))]
use schemars::JsonSchema;
use serde::Deserialize;

#[derive(Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
// skew: strict schema only: keeps the web param type closed; serde ignores new fields
#[cfg_attr(any(test, feature = "protocol-ir"), schemars(deny_unknown_fields))]
pub struct InventoryWatchParams {
    pub enabled: bool,
}

// Only the owner's fixed cached-install registry lookup is accepted.
#[derive(Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
// skew: strict local install control: a selector it ignored would refresh the wrong target
#[serde(deny_unknown_fields)]
pub struct InventoryRefreshParams {}

// CLI family evidence, never a profile, machine, session or command selector.
#[derive(Deserialize)]
#[cfg_attr(any(test, feature = "protocol-ir"), derive(JsonSchema))]
// skew: strict local update control: an ignored machine or session selector plans the wrong target
#[serde(deny_unknown_fields)]
pub struct HarnessUpdatePlanParams {
    pub cli: String,
}
