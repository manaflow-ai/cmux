//! What `_acpmux/watchdog_hold` does on a guest just before its VM pauses.
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use serde_json::Value;

/// `_acpmux/watchdog_hold`'s reply, just before a pause: the watchdog held, and each kept circuit
/// this machine serves told it is pausing, so no fleet machine's ping or reopen resumes the paused
/// VM (`hub_carrier_quiet.rs`, `PAUSING_NOTE`).
pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    #[cfg(feature = "hub-carrier")]
    let told = crate::hub_carrier::mux::announce_pausing().await;
    #[cfg(not(feature = "hub-carrier"))]
    let told = 0usize;
    serde_json::json!({"held": held, "until_resume": held, "kept_circuits_told": told})
}
