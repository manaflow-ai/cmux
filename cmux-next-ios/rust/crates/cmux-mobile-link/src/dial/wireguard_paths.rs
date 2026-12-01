//! The tunnel's routes as paths of the shared path selector
//! (`cmux_transport::Selector`), probed inside the session with the same
//! schedule and quiet-path watch as every `cmux-wg` multipath tunnel
//! (`cmux_wg::PathWatch`).
//!
//! Each route the underlay can send on (plain UDP to a peer endpoint, plain
//! UDP to the peer's TURN relayed address, our TURN allocation to a peer
//! endpoint) is one path. A path is alive only after a probe sent on it is
//! answered, which proves both directions, so the selector's choice needs
//! no `reach` confirmation. The selector ranks alive paths: direct beats
//! relayed, and among direct paths the medium of the peer's address in
//! this device's interface table decides (a Thunderbolt or same-host link,
//! then the LAN, then a routed or tailnet address), RTT with hysteresis
//! after that. When the chosen path goes quiet (datagrams out, nothing
//! authenticated back on it for four round trips and an unanswered probe)
//! it is suspect: the underlay sends on every route until it answers or
//! dies, instead of waiting out the route rules' 14 s silence.
//!
//! A direct path the session left for a relay (it went suspect while the
//! relay answered, or died) takes the session back only after
//! [`REGAIN_ANSWERS`] answers in a row, doubling per drop back (the
//! selector's regain rule): on weak LTE a path that answers one probe in
//! two no longer flips the session between Direct and TURN every second.
//!
//! Until a path is alive (the dial, right after a roam, or a peer whose
//! tunnel never answers probes) the selector chooses nothing and the
//! underlay's own route rules decide, as before.

use cmux_transport::selector::default_medium;
use cmux_transport::{
    LocalNetwork, Medium, PathId, PathKind, PathState, ProbeOutcome, Selector, SelectorConfig,
    local_networks, medium_of,
};
use cmux_wg::{DueProbes, PathWatch, ProbeConfig};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::time::Instant;

use super::{Carrier, Route};

/// While the session rides a relay and carries data, every dead direct path
/// is probed this often, not at a dead path's 30 s turn: the direct path
/// that starts working (the one WebRTC media just found, a NAT mapping that
/// opened) carries the session within about this long plus a round trip.
/// Both sides do it, so their probes open each other's NAT filters.
pub(super) const UPGRADE_PROBE_EVERY: Duration = Duration::from_millis(750);
/// Answers in a row a direct path the session left for a relay needs to
/// take it back, doubling per further drop back up to 8 times. Probed every
/// [`UPGRADE_PROBE_EVERY`] while the session carries data, that is about
/// 4.5 s after the first drop and at most about 36 s (Leo's phone on weak
/// LTE, 2026-11-25, flipped Direct/TURN a dozen times in two minutes).
pub(super) const REGAIN_ANSWERS: u8 = 6;

/// The current direct path counts as quiet once a send on it has gone
/// unanswered this many smoothed round trips, at least [`QUIET_FLOOR`]
/// ([`Paths::current_quiet`]). The probe that makes it suspect is judged
/// two silence windows later (about 2.4 s at a 300 ms round trip), and on a
/// path that drops for 1.5 s at a time (Leo's phone, 2026-11-27) everything
/// sent in between was lost: a 2.3 s freeze per drop.
const QUIET_RTTS: u32 = 2;
/// The shortest quiet bound: below it, scheduling jitter alone would look
/// quiet.
const QUIET_FLOOR: Duration = Duration::from_millis(200);

/// How long after the last data datagram the session counts as carrying
/// data. An idle relayed link (keepalives only) keeps the 30 s turn, so a
/// phone on cellular does not wake its radio every second for nothing.
pub(super) const UPGRADE_BUSY: Duration = Duration::from_secs(3);

/// How often a path that is not the current one is probed while the app is
/// in front: each standby (the TURN allocation over UDP or TLS, the other
/// direct routes) stays warm, its NAT mapping, TURN permission and stream
/// under the common 30 s idle cut, so a failover from the current path
/// finds a route that answered within this and costs one packet. (The
/// shared schedule's 30 s sits on that cut.)
pub(super) const WARM_EVERY: Duration = Duration::from_secs(25);

/// The shortest bound of a quiet TURN route's server check. The route's
/// RTT is the peer's round trip, not the server's, and a fresh allocation's
/// route has none yet: from it alone the bound was 200 ms (a resend at
/// 100 ms), and a live server behind a slower cellular leg was declared
/// dead, the session took a new allocation whose routes had no RTT either,
/// and the label flipped Direct and Turn every few seconds (Leo's phone,
/// 2026-11-27). A dead server is still found within this, not the link's
/// 45 s keepalive timeout; it is the TURN dial's own UDP answer wait.
pub(super) const TURN_SERVER_CHECK_FLOOR: Duration = Duration::from_secs(2);
// A fast server check (`TurnCarrier::fast_server_bound`) is never longer than this one.
const _: () =
    assert!(TURN_SERVER_CHECK_FLOOR.as_millis() == super::super::turn::FAST_CHECK_CEILING.as_millis());

/// The phone app is in the background ([`set_app_backgrounded`]). False
/// until it says (and always on the Mac), so nothing changes for a side
/// that never calls it.
static APP_BACKGROUNDED: AtomicBool = AtomicBool::new(false);

/// The phone app went to (`true`) or came back from (`false`) the
/// background. While it is there no session sends upgrade probes
/// ([`UPGRADE_PROBE_EVERY`]) nor keeps its standbys warm ([`WARM_EVERY`]):
/// while the current path answers only it is probed, so a backgrounded
/// phone (a call, a background task) does not wake its radio for routes it
/// is not using. Once the current path goes quiet every route is probed
/// again, and back in front each standby's overdue probe goes at once. The same app state as the Link's
/// foreground probe (`Link::set_foreground_probe`, off whenever the app is
/// backgrounded).
pub fn set_app_backgrounded(backgrounded: bool) {
    APP_BACKGROUNDED.store(backgrounded, Ordering::Relaxed);
    // No second socket on cell while backgrounded.
    super::apply_multipath_to_live_sessions();
}

/// The last value [`set_app_backgrounded`] stored.
pub fn app_backgrounded() -> bool {
    APP_BACKGROUNDED.load(Ordering::Relaxed)
}

/// Selector path ids start here: below are the receive origins
/// (`UDP_PATH`, `TURN_PATH`), which a peer's probe answer names.
const FIRST_ID: u16 = 16;

struct Entry {
    id: PathId,
    route: Route,
    watch: PathWatch,
    /// When this (dead, direct) path may get its next upgrade probe.
    upgrade_probe_at: Option<Instant>,
}

/// One route the underlay may use, and whether it rides a TURN server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Wanted {
    pub route: Route,
    pub relayed: bool,
}

pub(super) struct Paths {
    selector: Selector,
    entries: Vec<Entry>,
    next_id: u16,
    /// This device's interfaces, for each direct path's medium.
    networks: Vec<LocalNetwork>,
    probes: ProbeConfig,
    last_probe_id: u64,
    /// Until when the session counts as carrying data ([`UPGRADE_BUSY`]).
    busy_until: Option<Instant>,
    /// Where the app's background state is read ([`APP_BACKGROUNDED`]; a
    /// test's own flag in unit tests, which run side by side).
    backgrounded: &'static AtomicBool,
    /// A TURN route that went quiet or lost a probe since the last
    /// [`Self::take_turn_quiet`], and its smoothed RTT then.
    turn_quiet: Option<Option<u64>>,
    /// The chosen route went quiet or lost its standing since the last
    /// [`Self::take_chosen_quiet`].
    chosen_quiet: Option<Route>,
}

impl Paths {
    pub fn new() -> Self {
        Self {
            selector: Selector::new(SelectorConfig {
                regain_streak: REGAIN_ANSWERS,
                ..SelectorConfig::default()
            }),
            entries: Vec::new(),
            next_id: FIRST_ID,
            networks: local_networks(),
            probes: ProbeConfig { other_interval: WARM_EVERY, ..ProbeConfig::default() },
            last_probe_id: 0,
            busy_until: None,
            backgrounded: &APP_BACKGROUNDED,
            turn_quiet: None,
            chosen_quiet: None,
        }
    }

    fn rank_of(&self, wanted: Wanted) -> (PathKind, Medium) {
        if wanted.route.carrier == Carrier::Relay {
            // cmux's WebSocket relay: a relay like TURN, farther away (its
            // RTT ranks it below a TURN path that answers).
            return (PathKind::DoRelay, Medium::Routed);
        }
        if wanted.relayed || wanted.route.carrier == Carrier::Turn {
            return (PathKind::TurnRelay, Medium::Routed);
        }
        if self.networks.is_empty() {
            return (PathKind::DirectWan, default_medium(PathKind::DirectWan));
        }
        match medium_of(wanted.route.addr.ip(), &self.networks) {
            Medium::Routed => (PathKind::DirectWan, Medium::Routed),
            medium => (PathKind::DirectLan, medium),
        }
    }

    /// Make the path set exactly `wanted`: new routes become probing paths,
    /// routes no longer wanted are removed (the selector moves off them). A
    /// route whose kind changed (a learned address the peer then announced
    /// as its new TURN relayed address) is removed and added again, so the
    /// selector never ranks a relay as direct.
    pub fn sync(&mut self, wanted: &[Wanted]) {
        let gone: Vec<PathId> = self
            .entries
            .iter()
            .filter(|entry| match wanted.iter().find(|want| want.route == entry.route) {
                None => true,
                Some(want) => {
                    self.selector.path(entry.id).is_some_and(|view| view.kind != self.rank_of(*want).0)
                }
            })
            .map(|entry| entry.id)
            .collect();
        for id in gone {
            self.remove_id(id);
        }
        for want in wanted {
            if self.entries.iter().any(|entry| entry.route == want.route) {
                continue;
            }
            let (kind, medium) = self.rank_of(*want);
            // Ids are never reused (a late answer must not revive a new
            // path); after all of them, the oldest free ones come back.
            for _ in 0..=u16::MAX {
                let id = PathId(self.next_id);
                self.next_id = self.next_id.checked_add(1).unwrap_or(FIRST_ID);
                if self.selector.add_path_on(id, kind, medium).is_ok() {
                    self.entries.push(Entry {
                        id,
                        route: want.route,
                        watch: PathWatch::default(),
                        upgrade_probe_at: None,
                    });
                    break;
                }
            }
        }
    }

    fn remove_id(&mut self, id: PathId) {
        let _ = self.selector.remove_path(id);
        self.entries.retain(|entry| entry.id != id);
    }

    /// The route can carry nothing (the OS refused it).
    pub fn remove(&mut self, route: Route) {
        if let Some(id) = self.entries.iter().find(|entry| entry.route == route).map(|entry| entry.id) {
            self.remove_id(id);
        }
    }

    /// Every path on `carrier` is gone (a new TURN allocation replaced the
    /// old one); the next [`Paths::sync`] adds fresh ones.
    pub fn forget_carrier(&mut self, carrier: Carrier) {
        let ids: Vec<PathId> = self
            .entries
            .iter()
            .filter(|entry| entry.route.carrier == carrier)
            .map(|entry| entry.id)
            .collect();
        for id in ids {
            self.remove_id(id);
        }
    }

    /// This device's network changed: read the interface table again and
    /// start every path over (mappings changed; each must answer again).
    pub fn on_network_change(&mut self) {
        self.networks = local_networks();
        let ranks: Vec<(PathId, Medium)> = self
            .entries
            .iter()
            .map(|entry| {
                let relayed = self.selector.path(entry.id).is_some_and(|view| !view.kind.class().is_direct());
                (entry.id, self.rank_of(Wanted { route: entry.route, relayed }).1)
            })
            .collect();
        for (id, medium) in ranks {
            let _ = self.selector.set_medium(id, medium);
        }
        self.selector.on_network_change();
        for entry in &mut self.entries {
            entry.watch = PathWatch::default();
        }
    }

    fn route_of_id(&self, id: Option<PathId>) -> Option<Route> {
        let id = id?;
        self.entries.iter().find(|entry| entry.id == id).map(|entry| entry.route)
    }

    // Keep a proven direct path first. Among relays a live hop leg repairs
    // losses locally. Use the same choice for traffic and its silence watch.
    fn current_id(&self) -> Option<PathId> {
        let current = self.selector.current();
        if current.and_then(|id| self.selector.path(id)).is_some_and(|p| p.kind.class().is_direct()) {
            return current;
        }
        self.entries
            .iter()
            .find(|entry| {
                entry.route.carrier == Carrier::Hop
                    && self.selector.path(entry.id).is_some_and(|p| p.state == PathState::Alive)
            })
            .map(|entry| entry.id)
            .or(current)
    }

    /// The route the selector sends on: an alive path.
    pub fn current(&self) -> Option<Route> {
        self.route_of_id(self.current_id())
    }

    /// The fastest other alive path that does not share the current one's
    /// way out (RFD 0229 Next 2): a relay, TURN or hop path beside a direct
    /// one, or the other way round. Plain UDP to a second address of the
    /// peer leaves through the same socket and network, so it is no second
    /// path. `None` without a current path.
    pub fn second_live(&self) -> Option<Route> {
        let current = self.current_id()?;
        let current_direct = self.selector.path(current)?.kind.class().is_direct();
        let current_carrier = self.route_of_id(Some(current))?.carrier;
        self.entries
            .iter()
            .filter(|entry| entry.id != current)
            .filter_map(|entry| {
                let view = self.selector.path(entry.id)?;
                let independent =
                    entry.route.carrier != current_carrier || view.kind.class().is_direct() != current_direct;
                (view.state == PathState::Alive && independent)
                    .then_some((view.rtt_us.unwrap_or(u64::MAX), entry.route))
            })
            .min_by_key(|(rtt_us, _)| *rtt_us)
            .map(|(_, route)| route)
    }

    /// The path the selector sends on has a send unanswered for
    /// [`QUIET_RTTS`] of its round trips: the underlay sends through the
    /// relays too until it answers or the selector judges it.
    pub fn current_quiet(&self, now: Instant) -> bool {
        let Some(id) = self.current_id() else { return false };
        let Some(entry) = self.entries.iter().find(|entry| entry.id == id) else { return false };
        let Some(rtt_us) = self.selector.path(id).and_then(|view| view.rtt_us) else { return false };
        let bound = Duration::from_micros(rtt_us).saturating_mul(QUIET_RTTS).max(QUIET_FLOOR);
        entry.watch.quiet_for(now).is_some_and(|quiet| quiet >= bound)
    }

    /// The chosen path went quiet: datagrams go on every route.
    pub fn suspect(&self) -> bool {
        self.selector.chosen().is_some() && self.current_id().is_none()
    }

    /// The selector holds a path, alive or suspect: it decides the route,
    /// not the arrival and `reach` rules.
    pub fn drives(&self) -> bool {
        self.selector.chosen().is_some()
    }

    /// The route of one of our paths (a probe goes out on it).
    pub fn route_of(&self, id: PathId) -> Option<Route> {
        self.route_of_id(Some(id))
    }

    /// A datagram went out on `route`.
    pub fn sent(&mut self, route: Route, now: Instant) {
        if let Some(entry) = self.entries.iter_mut().find(|entry| entry.route == route) {
            entry.watch.sent(now);
        }
    }

    /// A data datagram (not a keepalive or handshake) went out: while the
    /// session is relayed its dead direct paths are probed every
    /// [`UPGRADE_PROBE_EVERY`] for the next [`UPGRADE_BUSY`].
    pub fn sent_data(&mut self, now: Instant) {
        self.busy_until = Some(now + UPGRADE_BUSY);
    }

    /// The session rides a relay: the alive path it sends on is not direct.
    fn relayed(&self) -> bool {
        self.selector
            .current()
            .and_then(|id| self.selector.path(id))
            .is_some_and(|view| !view.kind.class().is_direct())
    }

    /// While relayed and busy: each dead direct path, and each the selector
    /// still holds back from its regain streak, whose upgrade probe is due
    /// gets one now. Returns when the next is due.
    fn upgrade_probes(&mut self, now: Instant) -> Option<Instant> {
        // Stops when the session goes direct, when no data went out for
        // UPGRADE_BUSY, or while the phone app is in the background.
        if !self.relayed()
            || self.busy_until.is_none_or(|until| now >= until)
            || self.backgrounded.load(Ordering::Relaxed)
        {
            for entry in &mut self.entries {
                entry.upgrade_probe_at = None;
            }
            return None;
        }
        let mut next: Option<Instant> = None;
        for entry in &mut self.entries {
            let Some(view) = self.selector.path(entry.id) else { continue };
            let waiting = view.state == PathState::Dead || self.selector.held_back(entry.id);
            if !view.kind.class().is_direct() || !waiting {
                entry.upgrade_probe_at = None;
                continue;
            }
            let at = *entry.upgrade_probe_at.get_or_insert(now);
            let at = if now >= at {
                entry.watch.probe_now(now);
                let again = now + UPGRADE_PROBE_EVERY;
                entry.upgrade_probe_at = Some(again);
                again
            } else {
                at
            };
            next = Some(next.map_or(at, |next| next.min(at)));
        }
        next
    }

    /// A datagram went out on every route (the chosen one is suspect).
    pub fn sent_everywhere(&mut self, now: Instant) {
        for entry in &mut self.entries {
            entry.watch.sent(now);
        }
    }

    /// An authenticated datagram arrived on `route`. On a dead path that
    /// is a sign it works again (the peer's upgrade spray, a network that
    /// came back): probe it now rather than at the dead path's 30 s turn.
    /// So on a path that never answered (relay-first: the session rode the
    /// relay before the direct race settled). The probe that went out while
    /// the path was black-holed is given up rather than waited out (its 1 s
    /// timeout), at most once per [`ProbeConfig::dial_interval`]: the peer's
    /// datagram is the call-me-maybe, and the next probe's answer moves the
    /// session one round trip later (RFD 0142 R1).
    pub fn heard(&mut self, route: Route, now: Instant) {
        let relayed = self.relayed();
        let Some(entry) = self.entries.iter_mut().find(|entry| entry.route == route) else { return };
        entry.watch.heard();
        // Dead, or (riding a relay) never answered yet: the peer reaching
        // us on it is the call-me-maybe, so the probe goes now.
        if self.selector.path(entry.id).is_some_and(|view| {
            view.state == PathState::Dead || (relayed && view.state == PathState::Probing)
        }) {
            entry.watch.probe_now_fresh(now, self.probes.dial_interval);
        }
    }

    /// The answer to probe `probe` of path `id` arrived.
    pub fn on_pong(&mut self, id: PathId, probe: u64, now: Instant) {
        let config = self.probes;
        let Some(entry) = self.entries.iter_mut().find(|entry| entry.id == id) else { return };
        if let Some(rtt_us) = entry.watch.answer(&config, probe, now) {
            // `answer` also says the path is not silent.
            let _ = self.selector.on_probe(id, ProbeOutcome::Answered { rtt_us });
        }
    }

    /// A route through our TURN allocation went quiet (a probe left
    /// unanswered past its silence window, or lost): the largest smoothed
    /// RTT of such routes, once per report.
    pub fn take_turn_quiet(&mut self) -> Option<Option<u64>> {
        self.turn_quiet.take()
    }

    /// The bound of the TURN server check a quiet TURN route starts
    /// ([`super::turn::TurnCarrier::check_server`]): two silence windows of
    /// that route's smoothed RTT ([`Self::take_turn_quiet`]), the server's
    /// leg being part of that round trip, and never under
    /// [`TURN_SERVER_CHECK_FLOOR`].
    pub fn turn_server_bound(rtt_us: Option<u64>) -> Duration {
        (cmux_wg::silence_window(rtt_us) * 2).max(TURN_SERVER_CHECK_FLOOR)
    }

    /// The route the selector held went quiet (silent past its window, or
    /// it lost its standing by a lost probe), once per report.
    pub fn take_chosen_quiet(&mut self) -> Option<Route> {
        self.chosen_quiet.take()
    }

    /// The probes due at `now`, after applying lost probes and silences.
    /// Hold every path's routine pings until `floor` (`PathWatch::hold_routine`).
    pub fn hold_routine(&mut self, floor: Option<Instant>) {
        for entry in &mut self.entries {
            entry.watch.hold_routine(floor);
        }
    }

    pub fn poll(&mut self, now: Instant) -> DueProbes {
        let upgrade_next = self.upgrade_probes(now);
        let current = self.current_id();
        let chosen = current.or(self.selector.chosen());
        let mut due = DueProbes::default();
        let mut lost = Vec::new();
        let mut silent = Vec::new();
        let config = self.probes;
        // Backgrounded with a current path that answers: the standbys rest
        // (their probes come due again in front, or when it goes quiet).
        let standbys_rest = self.backgrounded.load(Ordering::Relaxed)
            && current
                .and_then(|id| self.selector.path(id))
                .is_some_and(|view| view.state == PathState::Alive);
        for entry in &mut self.entries {
            let Some(view) = self.selector.path(entry.id) else { continue };
            let roles = (current == Some(entry.id), chosen == Some(entry.id));
            if standbys_rest
                && !roles.0
                && !roles.1
                && !matches!(view.state, PathState::Probing | PathState::Suspect)
            {
                continue;
            }
            let step = entry.watch.step(&config, &view, roles, &mut self.last_probe_id, now);
            if step.lost {
                lost.push(entry.id);
            }
            if step.silent {
                silent.push(entry.id);
            }
            if let Some(probe) = step.ping {
                due.pings.push((entry.id, probe));
            }
            due.next = match (due.next, step.next) {
                (Some(a), Some(b)) => Some(a.min(b)),
                (a, b) => a.or(b),
            };
        }
        for &id in lost.iter().chain(&silent) {
            if self.route_of(id).is_some_and(|route| route.carrier == Carrier::Turn) {
                let rtt = self.selector.path(id).and_then(|view| view.rtt_us);
                self.turn_quiet = Some(self.turn_quiet.flatten().max(rtt));
            }
        }
        for id in lost {
            let _ = self.selector.on_probe(id, ProbeOutcome::Lost);
        }
        let chosen_quiet = chosen.is_some_and(|id| silent.contains(&id));
        for id in silent {
            tracing::debug!(route = ?self.route_of(id), "WireGuard route went quiet; sending on every route");
            let _ = self.selector.on_silence(id);
        }
        // The path we sent on lost its standing in this poll, by silence or
        // by a lost probe. Above about 250 ms of RTT the probe's 1 s timeout
        // comes before the silence deadline (four round trips and an
        // unanswered probe), so a lost probe is how such a path turns
        // suspect, and the fallback needs the same fresh answers.
        let left_current = current.is_some() && self.current_id() != current;
        if chosen_quiet || left_current {
            self.chosen_quiet = self.route_of_id(chosen.or(current));
            // The other paths were last heard up to a 30 s probe ago, and the
            // cut that silenced the chosen one may have taken them too (one
            // Wi-Fi carries the LAN and the routed address): probe them all
            // now, so the fallback is a path that answers today.
            for entry in &mut self.entries {
                if Some(entry.id) != chosen {
                    entry.watch.probe_now(now);
                }
            }
            due.next = Some(now);
        }
        if let Some(at) = upgrade_next {
            due.next = Some(due.next.map_or(at, |next| next.min(at)));
        }
        due
    }
}

#[cfg(test)]
#[path = "wireguard_paths_tests.rs"]
mod tests;
