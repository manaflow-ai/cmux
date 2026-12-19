//! Placed relays: relays we run on our own VMs, near the machines that use them (RFD 0060 Weft
//! move 4, slice 2; the platform side is cmux-platform's `MESH_PLACED_RELAYS`).
//!
//! The platform's answer may carry `placed`: one `{relay, ticket, expires_at}` per placed relay,
//! for the answer's own slot and permission, each ticket signed with that relay's own key (never
//! the Cloud carrier's, so a placed VM cannot mint a ticket for any other relay). The carrier:
//! - measures each placed relay's round trip (one TCP connect, at most [`PROBE_WAIT`], kept
//!   [`MEASURED_FOR`]), and ranks them, unreachable ones out ([`rank`]). A relay whose public
//!   name lands on this machine's own address counts as unreachable ([`same_host`]): that connect
//!   never leaves the host, so it says nothing about whether anyone else can reach the relay,
//!   and the carrier registers on the next one (the fleet's gate is its outside check, cmuxterm-hq
//!   docs/design/autocloud-hub.md and RFD 0061);
//! - registers its own slot on the nearest one, beside its registration on the platform's
//!   `relay` (which stays, the fallback and all an older dialer knows);
//! - dials the nearest placed relay first, with that relay's own ticket ([`ticket_on`]), then the
//!   platform's relays in re-homing's order (`Homes`: the one that last carried the machine
//!   first). The nearest relay stays first on every dial: a host not registered there answers
//!   `slot-offline` at once, so a miss costs one round trip to the nearest relay.
//!
//! A dial never waits on a measurement: until one is in, it goes the platform's way and the
//! measurement runs behind it. An answer with no `placed` (every answer while the secret is unset,
//! and every older platform's) changes nothing: no probe runs and every list is what it was.

use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde::Deserialize;
use tokio::time::Instant;

use super::CarrierAnswer;

/// The longest one round-trip probe waits; a relay that does not answer within it is unreachable.
pub(crate) const PROBE_WAIT: Duration = Duration::from_secs(1);
/// How long one measurement stands before the relay is measured again.
pub(crate) const MEASURED_FOR: Duration = Duration::from_secs(600);
/// Probes in a row a relay that answered before must miss before it counts as unreachable. One
/// missed connect (a DNS lookup or a SYN lost on a loaded Mac) used to drop the nearest relay for
/// all of [`MEASURED_FOR`]: every circuit opened in that window went the platform's longer way and
/// stayed there as long as it was kept.
pub(crate) const MISSES_TO_DROP: u32 = 2;
/// After a single miss, how soon the relay is probed again.
pub(crate) const MISS_RETRY: Duration = Duration::from_secs(20);

/// One placed relay's ticket for the answer's slot and permission.
#[derive(Clone, Deserialize)]
pub struct PlacedTicket {
    /// `relay+wss://host[:port]` or `relay+https://host[:port]`.
    pub relay: String,
    pub ticket: String,
    #[serde(default)]
    pub expires_at: u64,
}

impl std::fmt::Debug for PlacedTicket {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PlacedTicket")
            .field("relay", &cmux_remote::provider::sanitized_route_text(&self.relay))
            .finish_non_exhaustive()
    }
}

/// The ticket that authenticates on `relay`: the placed relay's own when the answer names it in
/// `placed`, else the answer's own (the platform's relays share it).
pub(crate) fn ticket_on(answer: &CarrierAnswer, relay: &str) -> String {
    answer
        .placed
        .iter()
        .find(|p| p.relay == relay)
        .map_or_else(|| answer.ticket.clone(), |p| p.ticket.clone())
}

/// The reachable relays in `measured`, nearest first; equal round trips keep their order.
pub(crate) fn rank(measured: Vec<(String, Option<Duration>)>) -> Vec<String> {
    let mut reachable: Vec<(String, Duration)> =
        measured.into_iter().filter_map(|(relay, rtt)| Some((relay, rtt?))).collect();
    reachable.sort_by_key(|(_, rtt)| *rtt);
    reachable.into_iter().map(|(relay, _)| relay).collect()
}

/// `relay`'s host and port: the scheme's port when it names none.
fn address(relay: &str) -> Option<(String, u16)> {
    let url = url::Url::parse(relay).ok()?;
    let default = match url.scheme() {
        "relay+wss" | "relay+https" => 443,
        "relay+ws" => 80,
        _ => return None,
    };
    Some((url.host_str()?.to_owned(), url.port().unwrap_or(default)))
}

/// The connect from `local` to `peer` never left this machine: the relay's address is one of
/// this host's own (the kernel picks the destination itself as the source). A loopback address
/// is a relay named as local on purpose (a test, a dev relay), so it still counts.
///
/// 2026-12-09: the placed relay `hub-lax` ran on the same server as one daemon. Its firewall
/// dropped 80 and 443 from outside, but the daemon's own connect answered at once, so it
/// registered there alone (`daemon_slots` 1) and every Mac's circuit to it went the long way.
pub(crate) fn same_host(local: std::net::SocketAddr, peer: std::net::SocketAddr) -> bool {
    !peer.ip().is_loopback() && local.ip() == peer.ip()
}

/// One round trip to `relay`: a TCP connect, timed. None: no answer within `wait`, a relay
/// this carrier would not dial, or one only this machine can reach ([`same_host`]).
pub(crate) async fn probe(relay: &str, wait: Duration) -> Option<Duration> {
    let (host, port) = address(relay)?;
    let started = Instant::now();
    match tokio::time::timeout(wait, tokio::net::TcpStream::connect((host.as_str(), port))).await {
        Ok(Ok(stream)) => {
            let rtt = started.elapsed();
            match (stream.local_addr(), stream.peer_addr()) {
                (Ok(local), Ok(peer)) if same_host(local, peer) => None,
                _ => Some(rtt),
            }
        }
        _ => None,
    }
}

pub(crate) fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("hub carrier placed relays"))
}

/// Each placed relay's last round trip, and which one is nearest.
#[derive(Default)]
pub(crate) struct Nearest {
    measured: Mutex<HashMap<String, (Instant, Option<Duration>)>>,
    /// Probes each relay missed in a row since it last answered.
    missed: Mutex<HashMap<String, u32>>,
    measuring: AtomicBool,
}

impl Nearest {
    /// The relays in `placed` with no measurement standing.
    fn stale(&self, placed: &[PlacedTicket]) -> Vec<String> {
        let measured = self.measured.lock().unwrap_or_else(|e| e.into_inner());
        let mut out: Vec<String> = Vec::new();
        for p in placed {
            let fresh = measured.get(&p.relay).is_some_and(|(at, _)| at.elapsed() < MEASURED_FOR);
            if !fresh && !out.contains(&p.relay) {
                out.push(p.relay.clone());
            }
        }
        out
    }

    /// The nearest reachable relay in `placed` by the measurements in hand.
    fn best(&self, placed: &[PlacedTicket]) -> Option<String> {
        let measured = self.measured.lock().unwrap_or_else(|e| e.into_inner());
        rank(
            placed
                .iter()
                .map(|p| (p.relay.clone(), measured.get(&p.relay).and_then(|(_, rtt)| *rtt)))
                .collect(),
        )
        .into_iter()
        .next()
    }

    /// Every reachable relay in `placed` by the measurements in hand, nearest first.
    pub(crate) fn ranked(&self, placed: &[PlacedTicket]) -> Vec<String> {
        let measured = self.measured.lock().unwrap_or_else(|e| e.into_inner());
        let mut seen: Vec<String> = Vec::new();
        rank(
            placed
                .iter()
                .filter(|p| {
                    let new = !seen.contains(&p.relay);
                    seen.push(p.relay.clone());
                    new
                })
                .map(|p| (p.relay.clone(), measured.get(&p.relay).and_then(|(_, rtt)| *rtt)))
                .collect(),
        )
    }

    /// Keeps `rtt` as `relay`'s round trip now (a probe's, or a test's). A miss on a relay that
    /// answered before keeps its last round trip and probes it again after [`MISS_RETRY`]; only
    /// [`MISSES_TO_DROP`] misses in a row make it unreachable.
    pub(crate) fn record(&self, relay: &str, rtt: Option<Duration>) {
        let now = Instant::now();
        let mut missed = self.missed.lock().unwrap_or_else(|e| e.into_inner());
        let mut measured = self.measured.lock().unwrap_or_else(|e| e.into_inner());
        if rtt.is_some() {
            missed.remove(relay);
            measured.insert(relay.to_owned(), (now, rtt));
            return;
        }
        let misses = missed.entry(relay.to_owned()).or_insert(0);
        *misses += 1;
        let last = measured.get(relay).and_then(|(_, rtt)| *rtt);
        match last {
            Some(last) if *misses < MISSES_TO_DROP => {
                // Stale again after MISS_RETRY, so the next dial measures it behind itself.
                let at = now.checked_sub(MEASURED_FOR.saturating_sub(MISS_RETRY)).unwrap_or(now);
                measured.insert(relay.to_owned(), (at, Some(last)));
            }
            // A first probe missed (a daemon that just started): unreachable for now, measured
            // again after MISS_RETRY, not after all of MEASURED_FOR.
            None if *misses < MISSES_TO_DROP => {
                let at = now.checked_sub(MEASURED_FOR.saturating_sub(MISS_RETRY)).unwrap_or(now);
                measured.insert(relay.to_owned(), (at, None));
            }
            _ => {
                measured.insert(relay.to_owned(), (now, None));
            }
        }
    }

    /// Whether no relay in `placed` was ever measured (a daemon that just started): a dial then
    /// waits for one probe ([`PROBE_WAIT`]) rather than open a circuit the long way that its
    /// kept slot would hold, since a restart reopens every kept circuit at once.
    pub(crate) fn cold(&self, placed: &[PlacedTicket]) -> bool {
        let measured = self.measured.lock().unwrap_or_else(|e| e.into_inner());
        !placed.is_empty() && placed.iter().all(|p| !measured.contains_key(&p.relay))
    }

    /// The nearest placed relay for a dial: measured now ([`Self::now`]), or, while nothing was
    /// ever measured, after one probe of at most [`PROBE_WAIT`].
    pub(crate) async fn for_dial(
        self: &std::sync::Arc<Self>,
        placed: &[PlacedTicket],
    ) -> Option<String> {
        if self.cold(placed) {
            return self.nearest(placed).await;
        }
        self.now(placed)
    }

    async fn measure(&self, relays: Vec<String>) {
        let rtts = futures::future::join_all(relays.iter().map(|r| probe(r, PROBE_WAIT))).await;
        for (relay, rtt) in relays.iter().zip(rtts) {
            self.record(relay, rtt);
        }
    }

    /// The nearest placed relay, measuring the ones with no standing measurement first (at most
    /// [`PROBE_WAIT`]). For the registration, which is off the dial path.
    pub(crate) async fn nearest(&self, placed: &[PlacedTicket]) -> Option<String> {
        let stale = self.stale(placed);
        if !stale.is_empty() {
            self.measure(stale).await;
        }
        self.best(placed)
    }

    /// The nearest placed relay by what is measured now; never waits. Relays with no standing
    /// measurement are measured behind it, once at a time, for the next dial.
    pub(crate) fn now(self: &std::sync::Arc<Self>, placed: &[PlacedTicket]) -> Option<String> {
        let stale = self.stale(placed);
        if !stale.is_empty() && !self.measuring.swap(true, Ordering::SeqCst) {
            let me = self.clone();
            scope().spawn_named("hub carrier placed relay probe", async move {
                me.measure(stale).await;
                me.measuring.store(false, Ordering::SeqCst);
            });
        }
        self.best(placed)
    }
}

/// The relays a placed hold registers on once its relay gave no ticket: the reachable relays the
/// platform places now, nearest first. None: nothing placed is reachable, and the platform's
/// relay carries this machine alone.
pub(crate) fn replan(nearest: &Nearest, placed: &[PlacedTicket]) -> Option<Vec<String>> {
    let ranked = nearest.ranked(placed);
    (!ranked.is_empty()).then_some(ranked)
}

/// The relays a dial tries, in order: the nearest placed relay, then the platform's.
pub(crate) fn dial_order(nearest: Option<String>, platform: Vec<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::with_capacity(platform.len() + 1);
    out.extend(nearest);
    for relay in platform {
        if !out.contains(&relay) {
            out.push(relay);
        }
    }
    out
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_placed_tests.rs"]
mod tests;
