//! Peer relays (RFD 0142 T-d): a user's always-on machine with a good path
//! (a Cloud VM, a Mac with a mapped port) relays for that user's other
//! devices, with the same frame and the same sealing as the PoP relay.
//!
//! What a device advertises ([`PeerRelayOffer`], carried in its hub
//! presence), what another device has heard ([`PeerRelayBook`]) and how a
//! link dial picks a relay ([`choose`]). A peer relay carries only
//! sealed datagrams it cannot open, like the PoP, so trusting it adds no
//! key; the dial still prefers the PoP unless a same-user peer is clearly
//! nearer to both ends (by [`MARGIN_MS`] and [`MARGIN_PERCENT`]).
//!
//! Off by default: [`choose`] answers [`RelayChoice::Pop`] unless
//! [`SWITCH_ENV`] is "1" (or a host turns it on with [`set_enabled`]), so a
//! dial with it off is what it was.

use std::sync::LazyLock;
use std::sync::atomic::{AtomicU8, Ordering};

use serde::{Deserialize, Serialize};

/// The switch: "1" lets the dial pick a peer relay. Anything else, or unset,
/// leaves every dial on the PoP.
pub const SWITCH_ENV: &str = "CMUX_MOBILE_PEER_RELAY";
/// A peer must beat the PoP path by at least this many milliseconds...
pub const MARGIN_MS: u32 = 10;
/// ...and by at least this share of the PoP path's round trip.
pub const MARGIN_PERCENT: u32 = 20;
/// The wire capability that gates the `peer_relay` frame and presence's `peerRelay`
/// (`cmux-tui/spec/wire/mobile-link.json`): a Worker before it refuses the frame, and a device
/// before it ignores the field.
pub const CAPABILITY: &str = "peer-relay-v1";
/// The wire names [`CAPABILITY`] gates.
pub const WIRE_NAMES: &[&str] = &[
    "event:peer_relay",
    "field:mac#peerRelay",
    "field:mac.peerRelay#atMs",
    "field:mac.peerRelay#deviceId",
    "field:mac.peerRelay#url",
    "field:mac.peerRelay#userId",
    "field:peer_relay#url",
];
/// An offer older than this is not used (the machine may have slept or moved).
pub const OFFER_TTL_MS: u64 = 10 * 60 * 1000;

/// 0: follow [`SWITCH_ENV`]; 1: off; 2: on.
static OVERRIDE: AtomicU8 = AtomicU8::new(0);
static FROM_ENV: LazyLock<bool> = LazyLock::new(|| std::env::var(SWITCH_ENV).is_ok_and(|v| v.trim() == "1"));

/// Whether peer relays are on: [`set_enabled`] when a host set it, else [`SWITCH_ENV`].
pub fn enabled() -> bool {
    match OVERRIDE.load(Ordering::Relaxed) {
        1 => false,
        2 => true,
        _ => *FROM_ENV,
    }
}

/// Turn peer relays on or off for this process (`None`: back to [`SWITCH_ENV`]).
pub fn set_enabled(on: Option<bool>) {
    OVERRIDE.store(
        match on {
            None => 0,
            Some(false) => 1,
            Some(true) => 2,
        },
        Ordering::Relaxed,
    );
}

/// What an always-on device advertises to its owner's other devices: that
/// it relays, where, and when it last said so.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PeerRelayOffer {
    /// The relaying device.
    pub device_id: String,
    /// Its owner: only the same user's devices may use it.
    pub user_id: String,
    /// The relay URL a join dials (the same `/v1/relay` path shape as the PoP).
    pub url: String,
    /// When the offer was made, in Unix milliseconds.
    pub at_ms: u64,
}

impl PeerRelayOffer {
    /// Whether `user_id`'s devices `a` and `b` may use this offer at `now_ms`:
    /// the same owner, neither end itself, and not stale.
    pub fn usable(&self, user_id: &str, a: &str, b: &str, now_ms: u64) -> bool {
        self.user_id == user_id
            && self.device_id != a
            && self.device_id != b
            && now_ms.saturating_sub(self.at_ms) <= OFFER_TTL_MS
            && !self.url.is_empty()
    }
}

/// A candidate peer with each end's measured round trip to it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerCandidate<'a> {
    pub offer: &'a PeerRelayOffer,
    /// End `a`'s round trip to the peer, ms.
    pub a_ms: u32,
    /// End `b`'s round trip to the peer, ms.
    pub b_ms: u32,
}

/// Which relay a dial joins.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RelayChoice {
    /// The PoP (Durable Object or our UDP PoP), as before.
    Pop,
    /// A same-user peer relay, by device id and URL.
    Peer { device_id: String, url: String },
}

/// The relay path's round trip through a hop both ends reach: each end's
/// round trip to it, summed (each leg is crossed once each way).
pub fn path_ms(a_ms: u32, b_ms: u32) -> u32 {
    a_ms.saturating_add(b_ms)
}

/// Pick the relay for `user_id`'s devices `a` and `b`, given each end's
/// round trip to the PoP and to each offered peer. A peer wins only when
/// [`enabled`], usable, and nearer than the PoP path by both margins; among
/// winners, the least path (the first on a tie).
pub fn choose(
    user_id: &str,
    a: &str,
    b: &str,
    pop_a_ms: u32,
    pop_b_ms: u32,
    candidates: &[PeerCandidate<'_>],
    now_ms: u64,
) -> RelayChoice {
    if !enabled() {
        return RelayChoice::Pop;
    }
    choose_on(user_id, a, b, pop_a_ms, pop_b_ms, candidates, now_ms)
}

/// [`choose`] with the switch taken as on (for tests and hosts that gate it themselves).
pub fn choose_on(
    user_id: &str,
    a: &str,
    b: &str,
    pop_a_ms: u32,
    pop_b_ms: u32,
    candidates: &[PeerCandidate<'_>],
    now_ms: u64,
) -> RelayChoice {
    let pop = path_ms(pop_a_ms, pop_b_ms);
    let need = MARGIN_MS.max(pop.saturating_mul(MARGIN_PERCENT) / 100);
    candidates
        .iter()
        .filter(|c| c.offer.usable(user_id, a, b, now_ms))
        .map(|c| (path_ms(c.a_ms, c.b_ms), c))
        .filter(|(ms, _)| ms.saturating_add(need) <= pop)
        .min_by_key(|(ms, _)| *ms)
        .map_or(RelayChoice::Pop, |(_, c)| RelayChoice::Peer {
            device_id: c.offer.device_id.clone(),
            url: c.offer.url.clone(),
        })
}

/// The relay endpoint a join uses for `choice`: `endpoint` as it is for
/// [`RelayChoice::Pop`] (and always while not [`enabled`]); for a peer, the same
/// device id, token and egress at the peer's URL.
pub fn endpoint_for(
    mut endpoint: crate::dial::relay::RelayEndpoint,
    choice: &RelayChoice,
) -> crate::dial::relay::RelayEndpoint {
    if let RelayChoice::Peer { url, .. } = choice
        && enabled()
        && !url.is_empty()
    {
        endpoint.base_url.clone_from(url);
    }
    endpoint
}

/// The peer relay offers a device has heard over hub presence (`hello` and `presence`,
/// [`crate::signaling::MacPresence::peer_relay`]), latest per device. An offer leaves the book
/// when its device goes offline or stops offering; one device's offer naming another is not held.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PeerRelayBook {
    offers: std::collections::BTreeMap<String, PeerRelayOffer>,
}

impl PeerRelayBook {
    /// A `hello`: its Macs are the whole list, so offers from devices it leaves out go.
    pub fn hello(&mut self, macs: &[crate::signaling::MacPresence]) {
        self.offers.clear();
        for mac in macs {
            self.presence(mac);
        }
    }

    /// A `presence` (or one Mac of a `hello`).
    pub fn presence(&mut self, mac: &crate::signaling::MacPresence) {
        match &mac.peer_relay {
            Some(offer) if mac.online && offer.device_id == mac.device_id && !offer.url.is_empty() => {
                self.offers.insert(mac.device_id.clone(), offer.clone());
            }
            _ => {
                self.offers.remove(&mac.device_id);
            }
        }
    }

    /// Every offer held, by device id.
    pub fn offers(&self) -> impl Iterator<Item = &PeerRelayOffer> {
        self.offers.values()
    }

    /// Pick the relay for `user_id`'s devices `a` and `b` from the offers held, given each end's
    /// round trip to the PoP and `measured`, each end's round trip to an offered peer (`None`:
    /// not measured, so not a candidate). [`RelayChoice::Pop`] unless [`enabled`]; then as [`choose`].
    pub fn choose(
        &self,
        user_id: &str,
        a: &str,
        b: &str,
        (pop_a_ms, pop_b_ms): (u32, u32),
        measured: impl Fn(&PeerRelayOffer) -> Option<(u32, u32)>,
        now_ms: u64,
    ) -> RelayChoice {
        if !enabled() {
            return RelayChoice::Pop;
        }
        let candidates: Vec<_> = self
            .offers()
            .filter_map(|offer| measured(offer).map(|(a_ms, b_ms)| PeerCandidate { offer, a_ms, b_ms }))
            .collect();
        choose_on(user_id, a, b, pop_a_ms, pop_b_ms, &candidates, now_ms)
    }
}

#[cfg(test)]
#[path = "peer_relay_tests.rs"]
mod tests;
