use serde::{Deserialize, Serialize};

/// A role address a session claimed: `goal:SLUG`, `area:NAME` or `topic:NAME`. The hub sends a
/// message for the address to the session with the latest claim.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RoleClaim {
    pub address: String,
    /// Ms since the epoch.
    pub claimed_at: u64,
}
