//! What `_acpmux/watchdog_hold` does on a guest just before its VM pauses.
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use serde_json::Value;

/// `_acpmux/watchdog_hold`'s reply, just before a pause: the watchdog held, each kept circuit
/// this machine serves told it is pausing, so no fleet machine's ping or reopen resumes the paused
/// VM (`hub_carrier_quiet.rs`, `PAUSING_NOTE`), the Cloud agent told, so it ends the Auto mode
/// `assignments` wait it holds at the store and sends none until the resume (cmux-host
/// `auto_session_server.rs`, "A pause"), and then this daemon's own hub links quiet until the
/// resume (`pause_quiet.rs`).
pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    #[cfg(feature = "hub-carrier")]
    let told = crate::hub_carrier::mux::announce_pausing().await;
    #[cfg(not(feature = "hub-carrier"))]
    let told = 0usize;
    // The Cloud agent's held `assignments` wait: the store answers it mid-pause otherwise. Told
    // before the pools close, so its own call is not cut off by `pause_quiet::enter`.
    #[cfg(unix)]
    let agent = crate::auto_session::machine::MachineCloud::here().pausing().await;
    #[cfg(not(unix))]
    let agent: Option<Value> = None;
    let agent_told = agent.as_ref().is_some_and(|reply| reply["ok"] == Value::Bool(true));
    // This daemon's own hub calls and pooled connections close, so the hub has nothing to answer
    // on mid-pause (`pause_quiet.rs`); the closes' own replies land before the pause.
    let pools = crate::pause_quiet::enter();
    tokio::time::sleep(crate::pause_quiet::CLOSE_SETTLE).await;
    serde_json::json!({
        "held": held,
        "until_resume": held,
        "kept_circuits_told": told,
        "cloud_agent_told": agent_told,
        "hub_links_quiet": pools,
    })
}
