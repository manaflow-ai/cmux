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
/// How long the hold waits for the relay to answer each registration's pausing Ping.
#[cfg(feature = "hub-carrier")]
const REGISTRATION_PAUSING_BOUND: std::time::Duration = std::time::Duration::from_secs(2);

pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    #[cfg(feature = "hub-carrier")]
    let told = crate::hub_carrier::mux::announce_pausing().await;
    #[cfg(not(feature = "hub-carrier"))]
    let told = 0usize;
    // This machine's relay registrations: a heartbeat's Pong, or the relay's 45 s idle close of a
    // silent one, resumed the paused VM (census `wake_sockets`, `established:443:cmux:relay`).
    #[cfg(feature = "hub-carrier")]
    let registrations =
        cmux_remote::provider::announce_registrations_pausing(REGISTRATION_PAUSING_BOUND).await;
    #[cfg(not(feature = "hub-carrier"))]
    let registrations = 0usize;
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
        "relay_registrations_told": registrations,
        "cloud_agent_told": agent_told,
        "hub_links_quiet": pools,
    })
}
