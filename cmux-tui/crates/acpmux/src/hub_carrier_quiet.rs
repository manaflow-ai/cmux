//! What keeps a kept circuit quiet toward a paused far machine (`hub_carrier_mux.rs`): every
//! packet resumes a paused Freestyle VM. The dialer pings an idle circuit only every
//! [`IDLE_KEEPALIVE`] (cmux#65854), and a serving machine about to pause tells its dialers to send
//! nothing more ([`announce_pausing`]).
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use super::{Mux, PONG};

/// The payload of the PONG a serving machine sends on each kept circuit just before it pauses.
pub(crate) const PAUSING_NOTE: &[u8] = b"pausing";
/// How long [`announce_pausing`] waits on each circuit's send: the pause waits on the hold.
pub(crate) const PAUSING_SEND_BOUND: Duration = Duration::from_secs(1);

/// How often the dialer pings a kept circuit with no stream: just under the relay's 10 min
/// circuit idle close (`relays/cloudflare-do/src/abuse.rs` `CIRCUIT_IDLE_TIMEOUT_MS`), so the
/// circuit stays open. Freestyle resumes a paused VM on any inbound packet; the 30 s ping every
/// fleet machine's kept circuit sent woke a paused machine every 30 s (hq#38778: one machine
/// woken and repaused 188 times in 93 min, `person_pause_rewoken` about 31 s apart). A dial on an
/// idle circuit whose far end went away meanwhile hedges onto a fresh one in [`KEPT_HEDGE`]
/// (`hub_carrier_kept_hedge.rs`), so the slow ping costs a dead link 0.5 s, not a whole timeout.
///
/// [`KEPT_HEDGE`]: super::super::kept_hedge::KEPT_HEDGE
pub(crate) const IDLE_KEEPALIVE: Duration = Duration::from_secs(9 * 60);

/// What one tick of a kept circuit's keepalive does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum KeepaliveTick {
    /// Send a PING.
    Ping,
    /// Send nothing: an idle circuit between its slow pings.
    Wait,
    /// Close it: its last ping went unanswered for two periods.
    Dead,
}

/// One keepalive tick, every `every`. `busy`: a stream rides the circuit or ended under two
/// periods ago. `heard`: since any record came in. `pinged`: since the dialer's last PING (or the
/// circuit opened). A circuit is dead when nothing came back for two periods after a ping; an idle
/// one is pinged only every [`IDLE_KEEPALIVE`], since every packet wakes a paused far machine.
pub(crate) fn keepalive_tick(
    busy: bool,
    heard: Duration,
    pinged: Duration,
    every: Duration,
) -> KeepaliveTick {
    let ping_unanswered = heard > pinged;
    if heard >= every * 2 && (busy || (ping_unanswered && pinged >= every * 2)) {
        return KeepaliveTick::Dead;
    }
    if busy || pinged + every > IDLE_KEEPALIVE { KeepaliveTick::Ping } else { KeepaliveTick::Wait }
}

/// The kept circuits this machine serves, for [`announce_pausing`].
fn served() -> &'static Mutex<Vec<Weak<Mux>>> {
    // test-hook-allow: holds no hook; the circuits this process serves, each added by its own serve, none replaced
    // test-hook-allow: not a test hook; the kept circuits this process serves, each held weakly
    static SERVED: std::sync::OnceLock<Mutex<Vec<Weak<Mux>>>> = std::sync::OnceLock::new();
    SERVED.get_or_init(|| Mutex::new(Vec::new()))
}

pub(super) fn serving(mux: &Arc<Mux>) {
    let mut served = served().lock().unwrap_or_else(|e| e.into_inner());
    served.retain(|mux| mux.upgrade().is_some_and(|mux| !mux.is_closed()));
    served.push(Arc::downgrade(mux));
}

/// Tell every kept circuit this machine serves that it is about to pause (`_acpmux/watchdog_hold`,
/// run on the guest just before the VM pauses): each dialer then sends nothing on it and does not
/// reopen it, so no fleet machine's keepalive or reopen resumes the paused VM. Before, every
/// dialer pinged each idle kept circuit every 9 min (every 30 s before cmux#65854) and reopened
/// one the relay idle-closed, and each packet woke the VM (hq#38778). How many circuits heard it.
pub(crate) async fn announce_pausing() -> usize {
    let live: Vec<Arc<Mux>> = {
        let mut served = served().lock().unwrap_or_else(|e| e.into_inner());
        served.retain(|mux| mux.upgrade().is_some_and(|mux| !mux.is_closed()));
        served.iter().filter_map(Weak::upgrade).collect()
    };
    let told = futures::future::join_all(live.iter().map(|mux| async move {
        tokio::time::timeout(PAUSING_SEND_BOUND, mux.send(PONG, 0, PAUSING_NOTE))
            .await
            .is_ok_and(|sent| sent.is_ok())
    }))
    .await;
    let told = told.into_iter().filter(|told| *told).count();
    tracing::info!(told, of = live.len(), "hub carrier: told kept circuits this machine pauses");
    told
}
