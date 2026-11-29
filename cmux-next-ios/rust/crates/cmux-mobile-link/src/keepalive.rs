//! One keepalive clock for the phone (Settings → Transport → Align
//! Keepalives, off by default).
//!
//! Every connection the phone holds sends its own keepalive on its own
//! timer: the link ping, WireGuard's persistent keepalive, the signaling
//! socket's ping, the presence socket's ping, the Cloud Chief socket's
//! ping and the foreground heartbeat's probe. Each timer started when its
//! connection did, so on an idle phone their packets go out at different
//! instants and the radio wakes for each.
//!
//! With alignment on, every one of them waits for a beat of one grid
//! instead: the instants that are a multiple of its period since the Unix
//! epoch. Every period is a multiple of [`BEAT`] (10 s, the WireGuard
//! keepalive's interval, which already holds NAT bindings), or of the
//! foreground probe beat (2.5 s) that divides it, so all of them fall on
//! the same instants. No period is longer than the one it replaces, so no
//! timeout or detection bound gets looser:
//!
//! | keepalive | today | aligned |
//! | --- | --- | --- |
//! | link ping ([`crate::link`]) | 15 s after the last pong | every 10 s beat |
//! | WireGuard persistent keepalive | 10 s, from the tunnel's start | off: the link ping is a tunnel datagram on the same routes every 10 s |
//! | signaling ping ([`crate::signaling`]) | 15 s, from the socket's start | every 10 s beat |
//! | presence ping (Swift `PresenceListener`) | 15 s after the last pong | every 10 s beat |
//! | Cloud Chief ping (Swift `ChiefCloudBackend`) | 25 s after the last pong | every 20 s beat |
//! | foreground probe (Swift `LinkController`) | 2.5 s after the last frame | an idle link: every 2.5 s beat; a link with traffic: as today |
//! | background probe (Swift `LinkController`) | 15 s after the last frame | an idle link: every 10 s beat |
//!
//! The grid is anchored on the wall clock so the Swift timers (which ask
//! [`delay_to_beat`] through the FFI) and the Rust ones share it, and a Mac
//! on the same grid would line up too. Only the phone turns it on
//! ([`set_aligned`]); the Mac host never does.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tokio::time::Instant;

/// The aligned keepalive period of the link and the sockets: the WireGuard
/// keepalive interval (`dial::wireguard`), so NAT bindings are refreshed as
/// often as today.
pub const BEAT: Duration = Duration::from_secs(10);
/// The Cloud Chief socket's aligned period (25 s today): two beats.
pub const CHIEF_PERIOD: Duration = Duration::from_secs(20);

static ALIGNED: AtomicBool = AtomicBool::new(false);

/// Settings → Transport → Align Keepalives. Read by each dial (the link and
/// its tunnel keep what they started with) and by each signaling keepalive
/// tick.
pub fn set_aligned(on: bool) {
    ALIGNED.store(on, Ordering::Relaxed);
}

/// The last value [`set_aligned`] stored; false until the app says.
pub fn aligned() -> bool {
    ALIGNED.load(Ordering::Relaxed)
}

/// Every period here divides this, so one anchor serves them all.
const ANCHOR_SPAN_MS: u128 = 60_000;

/// An instant that is a whole minute since the Unix epoch, on the
/// monotonic clock (taken once; wall-clock steps afterwards do not move it).
fn anchor() -> Instant {
    static ANCHOR: OnceLock<Instant> = OnceLock::new();
    *ANCHOR.get_or_init(|| {
        let now = Instant::now();
        let wall = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let into_minute = Duration::from_millis((wall.as_millis() % ANCHOR_SPAN_MS) as u64);
        now.checked_sub(into_minute).unwrap_or(now)
    })
}

/// The first beat of `period` strictly after `after`: an instant that is a
/// whole number of `period`s from the anchor.
pub fn next_beat(after: Instant, period: Duration) -> Instant {
    next_beat_from(anchor(), after, period)
}

fn next_beat_from(anchor: Instant, after: Instant, period: Duration) -> Instant {
    let period_ns = period.as_nanos().max(1);
    if after < anchor {
        // The grid runs back from the anchor too (an instant taken on another
        // clock base, such as another test runtime's paused clock).
        let behind = anchor.duration_since(after).as_nanos();
        let back =
            anchor - Duration::from_nanos(u64::try_from(behind / period_ns * period_ns).unwrap_or(u64::MAX));
        return if back > after {
            back
        } else {
            back + Duration::from_nanos(u64::try_from(period_ns).unwrap_or(u64::MAX))
        };
    }
    let elapsed = after.duration_since(anchor).as_nanos();
    let beats = elapsed / period_ns + 1;
    anchor + Duration::from_nanos(u64::try_from(beats * period_ns).unwrap_or(u64::MAX))
}

/// How long from now until the next beat of `period` (the FFI's
/// `keepalive_beat_delay_ms`, for the Swift timers).
pub fn delay_to_beat(period: Duration) -> Duration {
    let now = Instant::now();
    next_beat(now, period).duration_since(now)
}

/// When a keepalive with `period` that just fired at `now` fires next: the
/// next beat when aligned, else `period` later (today's timers).
pub fn next_tick(now: Instant, period: Duration, aligned: bool) -> Instant {
    if aligned { next_beat(now, period) } else { now + period }
}

#[cfg(test)]
#[path = "keepalive_tests.rs"]
mod tests;

/// Radio wakes per idle minute: every keepalive of one connected Mac plus
/// presence and Cloud Chief, today and with Align Keepalives on, on virtual
/// time (milliseconds). Each timer follows the rule its code has (cited per
/// source); the periods are the code's own constants. A wake is an outbound
/// packet more than [`WAKE_WINDOW_MS`] after the phone's previous one, so a
/// reply that leaves within a round trip (a `reach` for a pong, a delayed
/// TCP ACK) shares its wake.
#[cfg(test)]
#[path = "keepalive_wake_budget_tests.rs"]
mod wake_budget;
