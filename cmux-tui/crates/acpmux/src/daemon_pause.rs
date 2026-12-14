//! What `_acpmux/watchdog_hold` and the `/run/cmux-pausing` mark do on a guest just before its
//! VM pauses.
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use serde_json::Value;

/// How long the hold waits for the relay to answer each registration's pausing Ping.
#[cfg(feature = "hub-carrier")]
const REGISTRATION_PAUSING_BOUND: std::time::Duration = std::time::Duration::from_secs(2);

/// `_acpmux/watchdog_hold`'s reply, just before a pause: the watchdog held, this daemon's own hub
/// links quiet until the resume (`pause_quiet.rs`), each kept circuit this machine serves told it
/// is pausing (`hub_carrier_quiet.rs`, `PAUSING_NOTE`), each idle outbound dialer circuit closed
/// so remote peers/relays cannot wake the frozen VM (cmux#77188), and each relay registration told
/// so its Standbys close and its heartbeat holds.
pub(crate) async fn watchdog_hold_reply() -> Value {
    let held = crate::daemon::watchdog_hold();
    // Enter pause_quiet first so hub_carrier reopen loops cannot race with closing idle dialer
    // circuits, and so HTTP hub pool closes drain in parallel with carrier quiet steps.
    let pools = crate::pause_quiet::enter();
    #[cfg(feature = "hub-carrier")]
    let (told, dialer_closed, registrations) = tokio::join!(
        crate::hub_carrier::mux::announce_pausing(),
        crate::hub_carrier::mux::close_idle_dialer_circuits(),
        cmux_remote::provider::announce_registrations_pausing(REGISTRATION_PAUSING_BOUND),
    );
    #[cfg(not(feature = "hub-carrier"))]
    let (told, dialer_closed, registrations) = (0usize, 0usize, 0usize);
    let agent_told = false;
    tokio::time::sleep(crate::pause_quiet::CLOSE_SETTLE).await;
    serde_json::json!({
        "held": held,
        "until_resume": held,
        "kept_circuits_told": told,
        "dialer_circuits_closed": dialer_closed,
        "relay_registrations_told": registrations,
        "cloud_agent_told": agent_told,
        "hub_links_quiet": pools,
    })
}

/// Watches `/run/cmux-pausing` on Linux daemons so even when `_acpmux/watchdog_hold` is not called
/// (or times out), touching the platform's pausing mark still holds the watchdog, quiets outbound
/// HTTP pools, announces pausing on served circuits, and closes idle dialer circuits (relay
/// registrations have their own watcher in `cmux-remote::relay_pausing_mark`).
#[cfg(target_os = "linux")]
pub(crate) fn watch_pausing_mark_once() {
    use std::path::Path;
    use std::time::{Duration, SystemTime};

    const PAUSING_FILE: &str = "/run/cmux-pausing";
    const LOOK_EVERY: Duration = Duration::from_millis(50);
    const FRESH: Duration = Duration::from_secs(30);

    fn mark_at(path: &Path) -> Option<SystemTime> {
        std::fs::metadata(path).and_then(|m| m.modified()).ok()
    }

    // test-hook-allow: not a test hook; one watcher per daemon process
    static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    STARTED.get_or_init(|| {
        runtime.spawn(async {
            let path = Path::new(PAUSING_FILE);
            let mut seen = mark_at(path);
            loop {
                tokio::time::sleep(LOOK_EVERY).await;
                let Some(mark) = mark_at(path) else { continue };
                if seen.is_some_and(|prev| mark <= prev) {
                    continue;
                }
                seen = Some(mark);
                if SystemTime::now().duration_since(mark).is_ok_and(|age| age > FRESH) {
                    continue;
                }
                let held = crate::daemon::watchdog_hold();
                let pools = crate::pause_quiet::enter();
                #[cfg(feature = "hub-carrier")]
                let (told, dialer_closed) = tokio::join!(
                    crate::hub_carrier::mux::announce_pausing(),
                    crate::hub_carrier::mux::close_idle_dialer_circuits(),
                );
                #[cfg(not(feature = "hub-carrier"))]
                let (told, dialer_closed) = (0usize, 0usize);
                tracing::info!(
                    held,
                    pools,
                    told,
                    dialer_closed,
                    "acpmux: pausing mark seen; quieted daemon links for VM pause"
                );
            }
        });
    });
}
