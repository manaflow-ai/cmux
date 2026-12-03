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
mod tests {
    use std::net::SocketAddr;

    use super::*;

    fn udp(addr: &str) -> Route {
        Route { carrier: Carrier::Udp, addr: addr.parse::<SocketAddr>().unwrap() }
    }

    fn turn(addr: &str) -> Route {
        Route { carrier: Carrier::Turn, addr: addr.parse::<SocketAddr>().unwrap() }
    }

    fn paths_on(networks: Vec<LocalNetwork>) -> Paths {
        let mut paths = Paths::new();
        paths.networks = networks;
        paths
    }

    fn lan_table() -> Vec<LocalNetwork> {
        vec![
            LocalNetwork { interface: "en0".into(), address: "192.168.1.20".parse().unwrap(), prefix: 24 },
            LocalNetwork { interface: "utun4".into(), address: "100.70.1.2".parse().unwrap(), prefix: 32 },
        ]
    }

    /// Answer every outstanding probe, `rtt` after it left.
    fn answer_all(paths: &mut Paths, at: Instant, rtt: std::time::Duration) -> Instant {
        let due = paths.poll(at);
        for (id, probe) in due.pings {
            paths.on_pong(id, probe, at + rtt);
        }
        at + rtt
    }

    /// The relay answers, the LAN path never does: it dies, the relay carries.
    /// Returns when, and the LAN path's id.
    fn relayed_with_a_dead_lan(paths: &mut Paths, lan: Route, relay: Route) -> (Instant, PathId) {
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let mut now = Instant::now();
        for _ in 0..80 {
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                if paths.route_of(id) == Some(relay) {
                    paths.on_pong(id, probe, now + std::time::Duration::from_millis(20));
                }
            }
            now += std::time::Duration::from_millis(100);
        }
        let id = paths.entries.iter().find(|entry| entry.route == lan).unwrap().id;
        assert_eq!(paths.current(), Some(relay));
        assert_eq!(paths.selector.path(id).unwrap().state, PathState::Dead);
        (now, id)
    }

    /// Pings for `id` over `span` in 50 ms steps (the others answered), `busy`
    /// marking data sent at every step.
    fn pings_for(
        paths: &mut Paths,
        id: PathId,
        from: Instant,
        span: std::time::Duration,
        busy: bool,
    ) -> usize {
        let mut now = from;
        let mut count = 0;
        while now < from + span {
            if busy {
                paths.sent_data(now);
            }
            // The relay answers; the dead path does not.
            for (ping, probe) in paths.poll(now).pings {
                if ping == id {
                    count += 1;
                } else {
                    paths.on_pong(ping, probe, now + std::time::Duration::from_millis(20));
                }
            }
            now += std::time::Duration::from_millis(50);
        }
        count
    }

    #[test]
    fn a_dead_direct_path_is_probed_often_while_a_busy_session_rides_the_relay() {
        let mut paths = paths_on(lan_table());
        let (lan, relay) = (udp("192.168.1.30:4100"), turn("203.0.113.9:4100"));
        let (now, id) = relayed_with_a_dead_lan(&mut paths, lan, relay);
        // Idle (keepalives only): the dead path keeps its 30 s turn.
        let idle = pings_for(&mut paths, id, now, std::time::Duration::from_secs(6), false);
        assert!(idle <= 1, "idle: {idle} probes in 6 s");
        // Busy: about one probe per UPGRADE_PROBE_EVERY.
        let later = now + std::time::Duration::from_secs(6);
        let busy = pings_for(&mut paths, id, later, std::time::Duration::from_secs(6), true);
        assert!((6..=9).contains(&busy), "busy: {busy} probes in 6 s");
    }

    #[test]
    fn a_backgrounded_phone_sends_no_upgrade_probes() {
        static BACKGROUNDED: AtomicBool = AtomicBool::new(false);
        let mut paths = paths_on(lan_table());
        paths.backgrounded = &BACKGROUNDED;
        let (lan, relay) = (udp("192.168.1.30:4100"), turn("203.0.113.9:4100"));
        let (now, id) = relayed_with_a_dead_lan(&mut paths, lan, relay);
        BACKGROUNDED.store(true, Ordering::Relaxed);
        // Busy but backgrounded: the dead path keeps its 30 s turn.
        let background = pings_for(&mut paths, id, now, std::time::Duration::from_secs(6), true);
        assert!(background <= 1, "backgrounded: {background} probes in 6 s");
        // Back in front: the upgrade probes resume at once.
        BACKGROUNDED.store(false, Ordering::Relaxed);
        let later = now + std::time::Duration::from_secs(6);
        let front = pings_for(&mut paths, id, later, std::time::Duration::from_secs(6), true);
        assert!((6..=9).contains(&front), "foreground: {front} probes in 6 s");
    }

    /// Probes for `id` over `span` in 100 ms steps; every path answers but
    /// the ones in `quiet`.
    fn probes_to(
        paths: &mut Paths,
        id: PathId,
        from: Instant,
        span: std::time::Duration,
        quiet: &[PathId],
    ) -> usize {
        let mut now = from;
        let mut count = 0;
        while now < from + span {
            for (ping, probe) in paths.poll(now).pings {
                count += usize::from(ping == id);
                if !quiet.contains(&ping) {
                    paths.on_pong(ping, probe, now + std::time::Duration::from_millis(20));
                }
            }
            now += std::time::Duration::from_millis(100);
        }
        count
    }

    #[test]
    fn standbys_stay_warm_in_front_and_rest_in_the_background() {
        static BACKGROUNDED: AtomicBool = AtomicBool::new(false);
        let mut paths = paths_on(lan_table());
        paths.backgrounded = &BACKGROUNDED;
        let (lan, relay) = (udp("192.168.1.30:4100"), turn("203.0.113.9:4100"));
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = Instant::now();
        let id = |paths: &Paths, route| paths.entries.iter().find(|entry| entry.route == route).unwrap().id;
        let (lan_id, relay_id) = (id(&paths, lan), id(&paths, relay));
        probes_to(&mut paths, relay_id, start, std::time::Duration::from_secs(2), &[]);
        assert_eq!(paths.current(), Some(lan));
        // In front: the relay standby hears a probe every WARM_EVERY.
        let minute = std::time::Duration::from_secs(60);
        let warm = probes_to(&mut paths, relay_id, start + std::time::Duration::from_secs(2), minute, &[]);
        assert!((2..=3).contains(&warm), "in front: {warm} standby probes in 60 s");
        // Backgrounded, the LAN answering: the standby rests.
        BACKGROUNDED.store(true, Ordering::Relaxed);
        let at = start + std::time::Duration::from_secs(62);
        let resting = probes_to(&mut paths, relay_id, at, minute, &[]);
        assert_eq!(resting, 0, "backgrounded: {resting} standby probes in 60 s");
        // The LAN goes quiet: the relay is probed again and takes over.
        let at = at + minute;
        let failover = probes_to(&mut paths, relay_id, at, std::time::Duration::from_secs(10), &[lan_id]);
        assert!(failover >= 1, "no probe to the standby after the current path went quiet");
        // It answered, so the spray that follows the quiet path reaches the
        // peer through it.
        assert_eq!(paths.selector.path(relay_id).unwrap().state, PathState::Alive);
        assert_ne!(paths.current(), Some(lan));
        BACKGROUNDED.store(false, Ordering::Relaxed);
    }

    #[test]
    fn the_first_answer_of_a_dead_direct_path_takes_the_session_from_the_relay() {
        let mut paths = paths_on(lan_table());
        let (lan, relay) = (udp("192.168.1.30:4100"), turn("203.0.113.9:4100"));
        let (now, id) = relayed_with_a_dead_lan(&mut paths, lan, relay);
        paths.sent_data(now);
        let due = paths.poll(now);
        let (_, probe) = *due.pings.iter().find(|(ping, _)| *ping == id).expect("an upgrade probe at once");
        paths.on_pong(id, probe, now + std::time::Duration::from_millis(3));
        assert_eq!(paths.current(), Some(lan));
    }

    #[test]
    fn answered_hop_precedes_turn_and_yields_to_direct() {
        let mut paths = paths_on(lan_table());
        let relay = Wanted { route: turn("203.0.113.9:4100"), relayed: true };
        let hop = Wanted {
            route: Route { carrier: Carrier::Hop, addr: "203.0.113.10:4100".parse().unwrap() },
            relayed: true,
        };
        let lan = Wanted { route: udp("192.168.1.30:4100"), relayed: false };
        paths.sync(&[relay, hop]);
        let now = Instant::now();
        for (id, probe) in paths.poll(now).pings {
            let delay = if paths.route_of(id) == Some(hop.route) { 30 } else { 2 };
            paths.on_pong(id, probe, now + std::time::Duration::from_millis(delay));
        }
        assert_eq!(paths.current(), Some(hop.route));
        paths.sync(&[relay, hop, lan]);
        answer_all(&mut paths, now + std::time::Duration::from_secs(1), std::time::Duration::from_millis(5));
        assert_eq!(paths.current(), Some(lan.route));
        paths.sync(&[relay]);
        assert_eq!(paths.current(), Some(relay.route));
    }

    #[test]
    fn the_lan_address_wins_over_the_tailnet_and_the_relay() {
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let tailnet = udp("100.80.2.3:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[
            Wanted { route: tailnet, relayed: false },
            Wanted { route: relay, relayed: true },
            Wanted { route: lan, relayed: false },
        ]);
        assert_eq!(paths.current(), None, "nothing answered yet: the route rules decide");
        assert!(!paths.drives());
        answer_all(&mut paths, Instant::now(), std::time::Duration::from_millis(5));
        assert_eq!(paths.current(), Some(lan));
        assert!(paths.drives());
    }

    /// The side that reaches the peer through the peer's TURN server sees
    /// that route go quiet first (it has data to send); the underlay hears
    /// of it once, within the route's silence window, to nudge the peer
    /// (an idle peer would otherwise find out at its next 5 s probe).
    #[test]
    fn a_quiet_chosen_route_is_reported_once_within_its_window() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let relayed = udp("203.0.113.9:4100");
        paths.sync(&[Wanted { route: relayed, relayed: true }]);
        let cut = answer_all(&mut paths, Instant::now(), ms(2));
        assert_eq!(paths.current(), Some(relayed));
        assert_eq!(paths.take_chosen_quiet(), None);
        paths.sent(relayed, cut);
        let mut now = cut;
        let mut reported = Vec::new();
        while now < cut + ms(1000) {
            now += ms(10);
            let _ = paths.poll(now);
            if let Some(route) = paths.take_chosen_quiet() {
                reported.push((route, now - cut));
            }
        }
        let (route, at) = *reported.first().expect("the quiet route is reported");
        assert_eq!(route, relayed);
        // Silence window (100 ms floor at this RTT) for the unanswered send,
        // then the probe it triggers gets the same window.
        assert!(at <= ms(250), "reported at {at:?}");
        assert_eq!(reported.len(), 1, "once per quiet spell: {reported:?}");
    }

    /// RFD 0142 R1: the session rides a relay and its direct path is dead,
    /// one probe sent into the black hole and outstanding. The peer's direct
    /// datagram arrives (its spray, the call-me-maybe): a new probe goes at
    /// once, not after the old one's 1 s timeout, and its answer takes the
    /// session direct one round trip later. A flood of such datagrams sends
    /// at most one probe per dial interval.
    #[test]
    fn a_dead_direct_path_the_peer_reaches_is_probed_at_once_despite_an_outstanding_probe() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        // Only the relay answers until the LAN is dead.
        let mut now = Instant::now();
        let mut lan_probe_at = None;
        for _ in 0..1000 {
            now += ms(10);
            paths.sent_data(now);
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                if paths.route_of(id) == Some(relay) {
                    paths.on_pong(id, probe, now);
                } else if paths.route_of(id) == Some(lan) {
                    lan_probe_at = Some(now);
                }
            }
            let dead = paths.entries.iter().any(|entry| {
                entry.route == lan
                    && paths.selector.path(entry.id).is_some_and(|view| view.state == PathState::Dead)
            });
            if dead && paths.current() == Some(relay) && lan_probe_at.is_some_and(|at| now - at >= ms(200)) {
                // An upgrade probe toward the LAN is outstanding (sent 200 ms+ ago).
                break;
            }
        }
        assert_eq!(paths.current(), Some(relay), "rides the relay");
        let heard_at = now + ms(10);
        let mut pings = 0;
        let mut direct_at = None;
        let mut t = heard_at;
        while t < heard_at + ms(300) {
            // The peer's spray: a datagram on the LAN every 10 ms.
            paths.heard(lan, t);
            let due = paths.poll(t);
            for (id, probe) in due.pings {
                if paths.route_of(id) == Some(lan) {
                    pings += 1;
                    paths.on_pong(id, probe, t + ms(2));
                }
            }
            if direct_at.is_none() && paths.current() == Some(lan) {
                direct_at = Some(t);
            }
            t += ms(10);
        }
        let direct = direct_at.expect("the LAN takes the session back").duration_since(heard_at);
        assert!(direct <= ms(30), "direct {direct:?} after the peer's first direct datagram");
        assert!(pings <= 4, "{pings} LAN probes in 300 ms of spray");
    }

    #[test]
    fn a_quiet_route_hands_the_session_to_the_relay_that_answers() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let cut = answer_all(&mut paths, Instant::now(), ms(2));
        assert_eq!(paths.current(), Some(lan));
        // The LAN is cut: datagrams go out on it, nothing comes back.
        paths.sent(lan, cut);
        let (mut sprayed_at, mut relay_at) = (None, None);
        let mut now = cut;
        for _ in 0..800 {
            now += ms(10);
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                // Only the relay answers.
                if paths.route_of(id) == Some(relay) {
                    paths.on_pong(id, probe, now);
                }
            }
            // Regain: suspect with a relay that answers is a move to the relay
            // at once (no spray while it waits to die).
            if sprayed_at.is_none() && paths.current() != Some(lan) {
                sprayed_at = Some(now);
            }
            if paths.current() == Some(relay) {
                relay_at = Some(now);
                break;
            }
        }
        let left = sprayed_at.expect("the quiet route is left").duration_since(cut);
        assert!(left <= ms(250), "left {left:?} after the cut, not at the 14 s silence");
        let relay = relay_at.expect("the relay takes over").duration_since(cut);
        assert!(relay <= ms(250), "relay after {relay:?}");
    }

    #[test]
    fn a_cut_that_takes_every_direct_path_falls_back_to_the_relay_not_a_stale_one() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let tailnet = udp("100.80.2.3:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[
            Wanted { route: lan, relayed: false },
            Wanted { route: tailnet, relayed: false },
            Wanted { route: relay, relayed: true },
        ]);
        let cut = answer_all(&mut paths, Instant::now(), ms(2));
        assert_eq!(paths.current(), Some(lan));
        // The Wi-Fi drops: the LAN and the tailnet address both go silent,
        // though the tailnet path answered its last (30 s) probe.
        paths.sent(lan, cut);
        let mut now = cut;
        let mut seen = vec![lan];
        for _ in 0..800 {
            now += ms(10);
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                if paths.route_of(id) == Some(relay) {
                    paths.on_pong(id, probe, now);
                }
            }
            if let Some(route) = paths.current()
                && seen.last() != Some(&route)
            {
                seen.push(route);
            }
            if paths.current() == Some(relay) {
                break;
            }
        }
        assert_eq!(seen, vec![lan, relay], "never moves to the stale tailnet path");
        let relay_after = now.duration_since(cut);
        assert!(relay_after <= std::time::Duration::from_secs(5), "relay after {relay_after:?}");
    }

    #[test]
    fn a_slow_route_that_loses_a_probe_probes_the_others_at_once() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let tailnet = udp("100.80.2.3:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[
            Wanted { route: lan, relayed: false },
            Wanted { route: tailnet, relayed: false },
            Wanted { route: relay, relayed: true },
        ]);
        // A 400 ms path: four round trips of silence outlast the 1 s probe
        // timeout, so the chosen path turns suspect by a lost probe.
        let mut now = answer_all(&mut paths, Instant::now(), ms(400));
        assert_eq!(paths.current(), Some(lan));
        let mut refreshed = None;
        let mut suspect_at = None;
        for _ in 0..1000 {
            now += ms(10);
            let due = paths.poll(now);
            if suspect_at.is_none() && paths.current() != Some(lan) {
                suspect_at = Some(now);
            }
            let others: Vec<_> = due
                .pings
                .iter()
                .filter(|(id, _)| paths.route_of(*id) != Some(lan))
                .map(|(id, _)| *id)
                .collect();
            if let Some(at) = suspect_at
                && refreshed.is_none()
                && others.len() == 2
            {
                refreshed = Some(now.duration_since(at));
            }
            // Nothing answers: the LAN is cut.
            if refreshed.is_some() {
                break;
            }
        }
        let at = suspect_at.expect("the slow chosen path turns suspect");
        let refreshed = refreshed.expect("the other paths are probed after the chosen one turns suspect");
        assert!(
            refreshed <= ms(20),
            "others probed {refreshed:?} after suspicion at {at:?}, not at their 30 s turn"
        );
    }

    /// One step of a session that sends data every 10 ms: the relay answers
    /// every probe, the LAN path only while `lan_up`. Returns the route.
    fn step_busy(paths: &mut Paths, lan: Route, now: Instant, lan_up: bool) -> Option<Route> {
        let ms = std::time::Duration::from_millis;
        paths.sent_data(now);
        match paths.current() {
            Some(route) => paths.sent(route, now),
            None => paths.sent_everywhere(now),
        }
        for (id, probe) in paths.poll(now).pings {
            if paths.route_of(id) != Some(lan) || lan_up {
                paths.on_pong(id, probe, now + ms(20));
            }
        }
        paths.current()
    }

    /// Leo's phone on weak LTE (2026-11-25, "I still can't connect to my
    /// Mac via iOS app right now"): a direct path that answered for a
    /// second, then went quiet for a second, flipped the session between
    /// Direct and TURN a dozen times in two minutes. Now the first drop
    /// hands the session to the relay, which carries it from then on, and
    /// the flapping path never earns it back while it flaps.
    #[test]
    fn an_alternating_direct_path_switches_a_few_times_a_minute_and_the_relay_carries() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), ms(20));
        assert_eq!(paths.current(), Some(lan));
        let mut now = start;
        let mut last = paths.current();
        let (mut switches, mut uncarried, mut steps) = (0, 0, 0);
        while now < start + std::time::Duration::from_secs(60) {
            let lan_up = (now - start).as_secs().is_multiple_of(2);
            let route = step_busy(&mut paths, lan, now, lan_up);
            if route != last {
                switches += 1;
                last = route;
            }
            uncarried += usize::from(route.is_none());
            steps += 1;
            now += ms(10);
        }
        assert!(switches <= 4, "{switches} switches in a minute");
        assert!(uncarried * 50 <= steps, "no route chosen for {uncarried} of {steps} steps");
        // The direct path steadies: it takes the session back within the regain bound.
        let steady = now;
        while paths.current() != Some(lan) {
            assert!(now - steady <= std::time::Duration::from_secs(40), "never regained");
            step_busy(&mut paths, lan, now, true);
            now += ms(10);
        }
        assert!(now - steady >= ms(3000), "regained after {:?}: not on its first answers", now - steady);
    }

    #[test]
    fn a_route_announced_as_relayed_later_is_ranked_as_a_relay() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let wan = udp("198.51.100.20:41000");
        let new_relay = udp("203.0.113.9:50002");
        // A datagram from the peer's new relayed address came before its
        // announcement: learned as a direct address.
        paths.sync(&[Wanted { route: new_relay, relayed: false }]);
        answer_all(&mut paths, Instant::now(), ms(30));
        assert_eq!(paths.current(), Some(new_relay));
        paths.sync(&[Wanted { route: new_relay, relayed: false }, Wanted { route: wan, relayed: false }]);
        answer_all(&mut paths, Instant::now(), ms(30));
        assert_eq!(paths.current(), Some(new_relay), "the same rank: the held path stays");
        // The announcement names it relayed; the direct WAN path must win.
        paths.sync(&[Wanted { route: wan, relayed: false }, Wanted { route: new_relay, relayed: true }]);
        answer_all(&mut paths, Instant::now(), ms(5));
        assert_eq!(paths.current(), Some(wan));
        let id = paths.entries.iter().find(|entry| entry.route == new_relay).map(|entry| entry.id).unwrap();
        assert_eq!(paths.selector.path(id).map(|view| view.kind), Some(PathKind::TurnRelay));
    }

    #[test]
    fn a_route_no_longer_wanted_is_left() {
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        answer_all(&mut paths, Instant::now(), std::time::Duration::from_millis(2));
        assert_eq!(paths.current(), Some(lan));
        paths.sync(&[Wanted { route: relay, relayed: true }]);
        assert_eq!(paths.current(), Some(relay));
        paths.forget_carrier(Carrier::Turn);
        assert_eq!(paths.current(), None);
        assert!(!paths.drives());
    }

    #[test]
    fn a_network_change_hands_the_route_back_until_paths_answer_again() {
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }]);
        answer_all(&mut paths, Instant::now(), std::time::Duration::from_millis(2));
        assert!(paths.drives());
        paths.on_network_change();
        paths.networks = lan_table();
        assert!(!paths.drives());
        answer_all(&mut paths, Instant::now(), std::time::Duration::from_millis(2));
        assert_eq!(paths.current(), Some(lan));
    }

    /// Leo's phone link flipped Direct and Turn every 2-5 s ("so between
    /// mac and ios connections something broke") although the regain rule
    /// bounds a flapping direct path to a few switches a minute. A quiet
    /// TURN route checks its server; the check's bound came from the
    /// route's RTT, 200 ms when the route has none yet (a fresh allocation
    /// whose first probe was lost). A cellular leg to the TURN server
    /// slower than that declared a live server dead, the session took a
    /// new allocation, its TURN routes started over with no RTT, and the
    /// next lost probe killed that one too: each death sent the session to
    /// the direct path and each new allocation back to Turn.
    #[tokio::test(start_paused = true)]
    async fn a_live_turn_server_behind_a_slow_leg_is_not_declared_dead_and_the_link_does_not_flip() {
        let ms = Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        let wanted = |turn_up: bool| {
            let mut wanted = vec![Wanted { route: lan, relayed: false }];
            if turn_up {
                wanted.push(Wanted { route: relay, relayed: true });
            }
            wanted
        };
        paths.sync(&wanted(true));
        // A lossy cellular link: 15% of datagrams lost on every route (a
        // fixed sequence), the direct path out every other second, the
        // relay's round trip 300 ms of which the leg to the server is 250.
        let mut seed: u64 = 0x2545_f491_4f6c_dd1d;
        let mut lost = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed % 100 < 15
        };
        let server_leg = ms(250);
        let start = Instant::now();
        let mut pending: Vec<(Instant, PathId, u64)> = Vec::new();
        let (mut deaths, mut switches) = (0, 0);
        let mut realloc_at: Option<Instant> = None;
        let mut last = None;
        let kind = |route: Option<Route>| route.map(|route| route.carrier);
        while Instant::now() < start + Duration::from_secs(60) {
            let now = Instant::now();
            let lan_up = (now - start).as_secs().is_multiple_of(2);
            if realloc_at.is_some_and(|at| now >= at) {
                realloc_at = None;
                paths.sync(&wanted(true));
            }
            paths.sent_data(now);
            match paths.current() {
                Some(route) => paths.sent(route, now),
                None => paths.sent_everywhere(now),
            }
            pending.retain(|&(at, id, probe)| {
                if at > now {
                    return true;
                }
                if paths.route_of(id).is_some() {
                    paths.on_pong(id, probe, now);
                }
                false
            });
            for (id, probe) in paths.poll(now).pings {
                let Some(route) = paths.route_of(id) else { continue };
                let rtt = if route.carrier == Carrier::Turn { ms(300) } else { ms(20) };
                if (route.carrier == Carrier::Turn || lan_up) && !lost() {
                    pending.push((now + rtt, id, probe));
                }
            }
            if let Some(rtt_us) = paths.take_turn_quiet()
                && realloc_at.is_none()
            {
                // The server answers one of the check's two requests (sent
                // now and at half the bound) one leg later; nothing by the
                // bound and the allocation is dead, a new one in a second.
                let bound = Paths::turn_server_bound(rtt_us);
                let first = !lost();
                let answered = (first && server_leg <= bound) || (!lost() && bound / 2 + server_leg <= bound);
                if !answered {
                    deaths += 1;
                    paths.forget_carrier(Carrier::Turn);
                    paths.sync(&wanted(false));
                    realloc_at = Some(now + ms(1000));
                }
            }
            let held = kind(paths.current());
            if held != last && held.is_some() && last.is_some() {
                switches += 1;
            }
            if held.is_some() {
                last = held;
            }
            tokio::time::advance(ms(10)).await;
        }
        assert!(
            deaths == 0 && switches <= 6,
            "a live TURN server declared dead {deaths} times, {switches} Direct/Turn switches, in a minute"
        );
    }
}
