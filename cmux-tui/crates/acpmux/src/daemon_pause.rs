//! What `_acpmux/watchdog_hold` does on a guest just before its VM pauses.
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use serde_json::Value;

/// `_acpmux/watchdog_hold`'s reply, just before a pause: the watchdog held, each kept circuit
/// this machine serves told it is pausing, so no fleet machine's ping or reopen resumes the paused
/// VM (`hub_carrier_quiet.rs`, `PAUSING_NOTE`), and this daemon's own hub links quiet until the
/// resume (`pause_quiet.rs`).
pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    #[cfg(feature = "hub-carrier")]
    let told = crate::hub_carrier::mux::announce_pausing().await;
    #[cfg(not(feature = "hub-carrier"))]
    let told = 0usize;
    // This daemon's own hub calls and pooled connections close, so the hub has nothing to answer
    // on mid-pause (`pause_quiet.rs`); the closes' own replies land before the pause.
    let pools = crate::pause_quiet::enter();
    tokio::time::sleep(crate::pause_quiet::CLOSE_SETTLE).await;
    serde_json::json!({
        "held": held,
        "until_resume": held,
        "kept_circuits_told": told,
        "hub_links_quiet": pools,
    })
}
