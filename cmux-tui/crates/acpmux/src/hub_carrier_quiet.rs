//! What keeps a kept circuit quiet toward a paused far machine (`hub_carrier_mux.rs`): every
//! packet resumes a paused Freestyle VM. The dialer pings an idle circuit only every
//! [`IDLE_KEEPALIVE`] (cmux#65854), and a serving machine about to pause tells its dialers to send
//! nothing more ([`announce_pausing`]).
//!
//! Leo: "a paused machine comes back exactly as it was, with the agent, dev server and shell all
//! intact."

use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use super::{Mux, PONG, ServiceRefusal};

impl Mux {
    /// Whether the circuit ended under its dialer, not by the dialer's choice: the carrier opens
    /// it again rather than leave the next dial a whole new handshake.
    /// Not while the far machine is paused ([`Self::far_pausing`]): the reopen would wake it,
    /// and the next real dial opens a circuit anyway.
    pub(crate) fn wants_reopen(&self) -> bool {
        self.is_closed() && self.reopen.load(Ordering::SeqCst) && !self.far_pausing()
    }

    /// Whether the far machine said it is pausing and nothing came from it since.
    pub(crate) fn far_pausing(&self) -> bool {
        self.far_pausing.load(Ordering::SeqCst)
    }

    /// How long the circuit has had no stream (since its last one ended, or it opened); zero
    /// while it is held.
    pub(crate) fn quiet_for(&self) -> Duration {
        if self.streams() > 0 || self.is_held() {
            return Duration::ZERO;
        }
        self.quiet_since().elapsed()
    }

    pub(super) fn quiet_since(&self) -> Instant {
        *self.quiet_since.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Carry forward the previous circuit's idle age onto a reopened, rehomed, or restored
    /// circuit so periodic relay/peer drops do not reset `kept_idle` forever.
    pub(crate) fn preserve_quiet(&self, quiet: Duration) {
        let since = Instant::now().checked_sub(quiet).unwrap_or_else(Instant::now);
        *self.quiet_since.lock().unwrap_or_else(|e| e.into_inner()) = since;
    }

    /// Log a refused stream on this kept circuit: repeated `consent_required` refusals on the
    /// same kept circuit log once at INFO and thereafter at DEBUG so steady-state probes against
    /// a host without remote-control consent do not flood INFO.
    pub(super) fn log_stream_refusal(&self, refusal: &ServiceRefusal) {
        if refusal.reason == crate::machine_record::CONSENT_REQUIRED
            && self.consent_refusal_logged.swap(true, Ordering::Relaxed)
        {
            tracing::debug!("hub carrier: a kept circuit's stream was refused: {refusal}");
        } else {
            tracing::info!("hub carrier: a kept circuit's stream was refused: {refusal}");
        }
    }
}

/// The payload of the PONG a serving machine sends on each kept circuit just before it pauses.
pub(crate) const PAUSING_NOTE: &[u8] = b"pausing";
/// How long [`announce_pausing`] waits on each circuit's send: the pause waits on the hold.
pub(crate) const PAUSING_SEND_BOUND: Duration = Duration::from_secs(1);
/// How long [`close_idle_dialer_circuits`] waits for each idle dialer circuit to close.
pub(crate) const PAUSING_CLOSE_BOUND: Duration = Duration::from_millis(500);

/// How often the dialer pings a kept circuit with no stream: just under the relay's 10 min
/// circuit idle close (cmux-platform `workers/cmux-remote-relay/src/abuse.rs` `CIRCUIT_IDLE_TIMEOUT_MS`), so the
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

/// The kept circuits this machine dialed (`Role::Dialer`), for [`close_idle_dialer_circuits`].
fn dialed() -> &'static Mutex<Vec<Weak<Mux>>> {
    // test-hook-allow: holds no hook; the kept circuits this process dialed, each held weakly
    static DIALED: std::sync::OnceLock<Mutex<Vec<Weak<Mux>>>> = std::sync::OnceLock::new();
    DIALED.get_or_init(|| Mutex::new(Vec::new()))
}

pub(super) fn dialing(mux: &Arc<Mux>) {
    let mut dialed = dialed().lock().unwrap_or_else(|e| e.into_inner());
    dialed.retain(|mux| mux.upgrade().is_some_and(|mux| !mux.is_closed()));
    dialed.push(Arc::downgrade(mux));
}

/// Close each idle dialer circuit in `dialed`, leaving circuits carrying active streams untouched.
/// Non-held circuits do not auto-reopen on resume (the next real dial opens on demand); held
/// circuits reopen once `pause_quiet::awake` fires.
pub(super) async fn close_idle_dialers(dialed: Vec<Arc<Mux>>) -> usize {
    let idle: Vec<Arc<Mux>> =
        dialed.into_iter().filter(|mux| !mux.is_closed() && mux.streams() == 0).collect();
    let closed = futures::future::join_all(idle.iter().map(|mux| async move {
        if mux.streams() > 0 {
            return false;
        }
        if !mux.is_held() {
            mux.reopen.store(false, Ordering::SeqCst);
        }
        crate::timeout(PAUSING_CLOSE_BOUND, mux.close()).await.is_ok()
    }))
    .await;
    let count = closed.into_iter().filter(|closed| *closed).count();
    if !idle.is_empty() {
        tracing::info!(
            closed = count,
            of = idle.len(),
            "hub carrier: closed idle dialer kept circuits for VM pause"
        );
    }
    count
}

/// Close every idle outbound kept circuit this machine dialed (`Role::Dialer`, zero active
/// streams) just before the VM pauses (`_acpmux/watchdog_hold`, `/run/cmux-pausing`): an idle
/// outbound circuit left open to a remote peer or relay receives keepalive replies or relay
/// idle-closes mid-freeze and wakes the paused Freestyle VM (cmux#77188).
pub(crate) async fn close_idle_dialer_circuits() -> usize {
    let live: Vec<Arc<Mux>> = {
        let mut dialed = dialed().lock().unwrap_or_else(|e| e.into_inner());
        dialed.retain(|mux| mux.upgrade().is_some_and(|mux| !mux.is_closed()));
        dialed.iter().filter_map(Weak::upgrade).collect()
    };
    close_idle_dialers(live).await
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
        crate::timeout(PAUSING_SEND_BOUND, mux.send(PONG, 0, PAUSING_NOTE))
            .await
            .is_ok_and(|sent| sent.is_ok())
    }))
    .await;
    let told = told.into_iter().filter(|told| *told).count();
    tracing::info!(told, of = live.len(), "hub carrier: told kept circuits this machine pauses");
    told
}
