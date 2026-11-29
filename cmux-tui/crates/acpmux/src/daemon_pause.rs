//! What `_acpmux/watchdog_hold` does on a guest just before its VM pauses.
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use serde_json::Value;

/// `_acpmux/watchdog_hold`'s reply, just before a pause: the watchdog held, and each kept circuit
/// this machine serves told it is pausing, so no fleet machine's ping or reopen resumes the paused
/// VM (`hub_carrier_quiet.rs`, `PAUSING_NOTE`), and the Cloud agent told, so it ends the Auto mode
/// `assignments` wait it holds at the store and sends none until the resume (cmux-host
/// `auto_session_server.rs`, "A pause").
pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    #[cfg(feature = "hub-carrier")]
    let told = crate::hub_carrier::mux::announce_pausing().await;
    #[cfg(not(feature = "hub-carrier"))]
    let told = 0usize;
    // The Cloud agent's held `assignments` wait: the store answers it mid-pause otherwise.
    #[cfg(unix)]
    let agent = crate::auto_session::machine::MachineCloud::here().pausing().await;
    #[cfg(not(unix))]
    let agent: Option<Value> = None;
    let agent_told = agent.as_ref().is_some_and(|reply| reply["ok"] == Value::Bool(true));
    serde_json::json!({
        "held": held,
        "until_resume": held,
        "kept_circuits_told": told,
        "cloud_agent_told": agent_told,
    })
}
