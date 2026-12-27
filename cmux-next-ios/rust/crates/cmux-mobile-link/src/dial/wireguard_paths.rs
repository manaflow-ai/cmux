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
//! Until a path is alive (the dial, right after a roam, or a peer whose
//! tunnel never answers probes) the selector chooses nothing and the
//! underlay's own route rules decide, as before.

use cmux_transport::selector::default_medium;
use cmux_transport::{
    LocalNetwork, Medium, PathId, PathKind, PathState, ProbeOutcome, Selector, SelectorConfig,
    local_networks, medium_of,
};
use cmux_wg::{DueProbes, PathWatch, ProbeConfig, silence_window};
use std::collections::VecDeque;
use std::time::Duration;
use tokio::time::Instant;

use super::{Carrier, Route};

/// Selector path ids start here: below are the receive origins
/// (`UDP_PATH`, `TURN_PATH`), which a peer's probe answer names.
const FIRST_ID: u16 = 16;

/// While the session rides a relay, a direct route that died is probed again
/// this often, instead of at a path's 30 s `other_interval`: a phone and a Mac
/// on one Wi-Fi whose LAN path missed three probes (a radio asleep, a busy
/// access point) came back to it only 30 s later, so a same-network link spent
/// most of its time on TURN (I29: path=Turn on 20 of 24 links in a day, each
/// direct stint ending in a 34 s TURN stint).
pub(super) const DIRECT_RETRY: Duration = Duration::from_secs(2);
/// The retry doubles per further recent drop from direct back to a relay, up to this
/// (the old interval), so a path that flaps does not thrash the session.
pub(super) const DIRECT_RETRY_MAX: Duration = Duration::from_secs(30);
/// Drops from direct back to a relay count toward the retry's backoff this long.
const DROP_MEMORY: Duration = Duration::from_secs(300);
/// A direct route that received anything (terminal output, a keepalive, a late
/// pong) this recently loses no probe: its lost probes wait, and count only once
/// the route has been silent this long. An iPhone's Wi-Fi power save holds
/// packets for hundreds of ms, past a probe's 1 s timeout now and then, while
/// the route still carries the session; three such probes declared the LAN dead
/// and sent a same-network link to TURN (I29). A route that is really cut still
/// goes: about this long plus one probe after its last packet.
pub(super) const DIRECT_LIVENESS: Duration = Duration::from_millis(2500);
/// A probe on a dead route at least this old (or two of its round trips) is
/// replaced by a fresh one when the route is heard again: it most likely went
/// out into the cut. Bounds the fresh probes to one per this long, however
/// much arrives; the replaced probe's answer still counts if it comes.
const FRESH_PROBE_MIN_AGE: Duration = Duration::from_millis(50);

struct Entry {
    id: PathId,
    route: Route,
    watch: PathWatch,
    /// When this dead direct route is probed again while the session rides a relay.
    retry_at: Option<Instant>,
    /// When anything authenticated last arrived on this route.
    last_heard: Option<Instant>,
    /// Probes this direct route lost while it still received traffic
    /// ([`DIRECT_LIVENESS`]): reported together once it goes silent.
    deferred_losses: u8,
    /// The probe out on this route and when it left, until it is answered or lost.
    probe_out: Option<(u64, Instant)>,
    /// The probe a fresh one replaced (the route was heard while dead): its
    /// answer, if it comes after all, still counts, so a route slower than
    /// [`FRESH_PROBE_MIN_AGE`] that keeps receiving is not probed forever.
    given_up: Option<(u64, Instant)>,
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
    /// When the session last left a direct path for a relay (inside [`DROP_MEMORY`]).
    drops: VecDeque<Instant>,
    /// Whether the last route the session had was direct: a silence passes through no route
    /// (direct, then none, then the relay), and that is still a drop to the relay.
    last_direct: Option<bool>,
}

impl Paths {
    pub fn new() -> Self {
        Self {
            selector: Selector::new(SelectorConfig::default()),
            entries: Vec::new(),
            next_id: FIRST_ID,
            networks: local_networks(),
            probes: ProbeConfig::default(),
            last_probe_id: 0,
            drops: VecDeque::new(),
            last_direct: None,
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
                        retry_at: None,
                        last_heard: None,
                        deferred_losses: 0,
                        probe_out: None,
                        given_up: None,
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

    /// Whether `route` is a direct path inside one of this machine's local networks (the
    /// same Wi-Fi or Ethernet): not a relay, a TURN allocation, an overlay or a routed address.
    pub fn is_direct_lan(&self, route: Route) -> bool {
        route.carrier == Carrier::Udp
            && !self.networks.is_empty()
            && medium_of(route.addr.ip(), &self.networks) != Medium::Routed
    }

    /// The route the selector sends on: an alive path.
    pub fn current(&self) -> Option<Route> {
        self.route_of_id(self.selector.current())
    }

    /// The chosen path went quiet: datagrams go on every route.
    pub fn suspect(&self) -> bool {
        self.selector.chosen().is_some() && self.selector.current().is_none()
    }

    /// When the chosen route counts as silent: one silence window after the
    /// last authenticated datagram on it. Until then it still delivers,
    /// suspect or not. A probe answered late (behind a queue, or lost by
    /// itself) makes a route suspect while the session's own datagrams keep
    /// coming back on it. `None`: no route is chosen, or nothing ever
    /// arrived on it.
    pub fn chosen_silent_at(&self) -> Option<Instant> {
        let id = self.selector.chosen()?;
        let window = silence_window(self.selector.path(id).and_then(|view| view.rtt_us));
        let heard = self.entries.iter().find(|entry| entry.id == id)?.last_heard?;
        Some(heard + window)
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

    /// A datagram went out on every route (the chosen one is suspect).
    pub fn sent_everywhere(&mut self, now: Instant) {
        for entry in &mut self.entries {
            entry.watch.sent(now);
        }
    }

    /// An authenticated datagram arrived on `route`. On a dead path that
    /// is a sign it works again (the peer's upgrade spray, a network that
    /// came back): probe it now rather than at the dead path's 30 s turn,
    /// and give up a probe still out on it that went into the cut, rather
    /// than wait out its 1 s timeout ([`FRESH_PROBE_MIN_AGE`]).
    pub fn heard(&mut self, route: Route, now: Instant) {
        let timeout = self.probes.timeout;
        let Some(entry) = self.entries.iter_mut().find(|entry| entry.route == route) else { return };
        entry.watch.heard();
        entry.last_heard = Some(now);
        entry.deferred_losses = 0;
        let Some(view) = self.selector.path(entry.id).filter(|view| view.state == PathState::Dead) else {
            return;
        };
        // One probe given up per probe timeout: the fresh one then has its
        // whole timeout to be answered, however slow the route.
        if entry.given_up.is_some_and(|(_, sent)| now.saturating_duration_since(sent) < timeout) {
            entry.watch.probe_now(now);
            return;
        }
        entry.given_up = None;
        let rtt = Duration::from_micros(view.rtt_us.unwrap_or(0));
        let min_age = FRESH_PROBE_MIN_AGE.max(rtt.saturating_mul(2));
        // The watch gives up the same probe (same send time, same test); one
        // past the timeout is no longer out (the watch never holds one longer).
        let age = |sent: Instant| now.saturating_duration_since(sent);
        if entry.probe_out.is_some_and(|(_, sent)| age(sent) >= min_age && age(sent) < timeout) {
            entry.given_up = entry.probe_out.take();
        }
        entry.watch.probe_now_fresh(now, min_age);
    }

    /// The answer to probe `probe` of path `id` arrived.
    pub fn on_pong(&mut self, id: PathId, probe: u64, now: Instant) {
        let config = self.probes;
        let timeout = config.timeout;
        let Some(entry) = self.entries.iter_mut().find(|entry| entry.id == id) else { return };
        let rtt_us = match entry.watch.answer(&config, probe, now) {
            Some(rtt_us) => {
                entry.probe_out = None;
                Some(rtt_us)
            }
            None => match entry.given_up {
                // Like any answer, it counts within the probe timeout.
                Some((given_up, sent))
                    if given_up == probe && now.saturating_duration_since(sent) < timeout =>
                {
                    entry.given_up = None;
                    Some(u64::try_from(now.saturating_duration_since(sent).as_micros()).unwrap_or(u64::MAX))
                }
                _ => None,
            },
        };
        if let Some(rtt_us) = rtt_us {
            // An answer also says the path is not silent.
            entry.watch.heard();
            entry.last_heard = Some(now);
            entry.deferred_losses = 0;
            let before = self.selector.current();
            let _ = self.selector.on_probe(id, ProbeOutcome::Answered { rtt_us });
            self.note_switch(before, "a probe answered", now);
        }
    }

    /// How long a dead direct route waits for its next probe while the
    /// session rides a relay: [`DIRECT_RETRY`], doubled per recent drop.
    pub fn direct_retry(&self) -> Duration {
        // The first drop is the cut that sent the session to the relay; each further one is a flap.
        let drops = u32::try_from(self.drops.len().saturating_sub(1)).unwrap_or(u32::MAX).min(8);
        DIRECT_RETRY.saturating_mul(1 << drops).min(DIRECT_RETRY_MAX)
    }

    fn is_direct_id(&self, id: Option<PathId>) -> Option<bool> {
        id.and_then(|id| self.selector.path(id)).map(|view| view.kind.class().is_direct())
    }

    /// Logs a change of the selector's route (the person's "why is it on
    /// TURN?"), and counts a drop from direct to a relay for the retry's backoff.
    fn note_switch(&mut self, before: Option<PathId>, why: &str, now: Instant) {
        let after = self.selector.current();
        if after == before {
            return;
        }
        let kind = |paths: &Self, id: Option<PathId>| {
            id.and_then(|id| paths.selector.path(id)).map(|view| (view.kind, view.state))
        };
        tracing::info!(
            from = ?self.route_of_id(before),
            from_kind = ?kind(self, before),
            to = ?self.route_of_id(after),
            to_kind = ?kind(self, after),
            why,
            "WireGuard path selector switched route"
        );
        let was_direct = self.is_direct_id(before).or(self.last_direct);
        let is_direct = self.is_direct_id(after);
        if was_direct == Some(true) && is_direct == Some(false) {
            self.drops.push_back(now);
        }
        if is_direct.is_some() {
            self.last_direct = is_direct;
        }
    }

    /// The probes due at `now`, after applying lost probes and silences.
    pub fn poll(&mut self, now: Instant) -> DueProbes {
        let current = self.selector.current();
        let chosen = self.selector.chosen();
        let mut due = DueProbes::default();
        let mut lost = Vec::new();
        let mut silent = Vec::new();
        let config = self.probes;
        while self.drops.front().is_some_and(|at| now.saturating_duration_since(*at) > DROP_MEMORY) {
            self.drops.pop_front();
        }
        let on_relay = self.is_direct_id(current) == Some(false);
        let retry = self.direct_retry();
        for entry in &mut self.entries {
            let Some(view) = self.selector.path(entry.id) else { continue };
            if on_relay && view.kind.class().is_direct() && view.state == PathState::Dead {
                // Riding a relay: try the dead direct route again soon, not at its 30 s turn.
                match entry.retry_at {
                    Some(at) if now >= at => {
                        entry.watch.probe_now(now);
                        entry.retry_at = Some(now + retry);
                    }
                    Some(_) => {}
                    None => entry.retry_at = Some(now + retry),
                }
                due.next = match (due.next, entry.retry_at) {
                    (Some(a), Some(b)) => Some(a.min(b)),
                    (a, b) => a.or(b),
                };
            } else {
                entry.retry_at = None;
            }
            let roles = (current == Some(entry.id), chosen == Some(entry.id));
            let step = entry.watch.step(&config, &view, roles, &mut self.last_probe_id, now);
            if step.lost {
                entry.probe_out = None;
                lost.push(entry.id);
            }
            if let Some(probe) = step.ping {
                entry.probe_out = Some((probe, now));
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
        for id in lost {
            let direct = self.is_direct_id(Some(id)) == Some(true);
            let Some(entry) = self.entries.iter_mut().find(|entry| entry.id == id) else { continue };
            let live = entry.last_heard.is_some_and(|at| now.saturating_duration_since(at) < DIRECT_LIVENESS);
            if direct && live {
                // Still carrying traffic: a late or dropped pong, not a dead route.
                entry.deferred_losses = entry.deferred_losses.saturating_add(1);
                tracing::debug!(route = ?entry.route, deferred = entry.deferred_losses,
                    "WireGuard direct route lost a probe but still receives; not counted yet");
                continue;
            }
            let losses = 1 + std::mem::take(&mut entry.deferred_losses);
            let before = self.selector.current();
            for _ in 0..losses {
                let _ = self.selector.on_probe(id, ProbeOutcome::Lost);
            }
            self.note_switch(before, "a probe was lost", now);
        }
        let chosen_quiet = chosen.is_some_and(|id| silent.contains(&id));
        for id in silent {
            tracing::debug!(route = ?self.route_of(id), "WireGuard route went quiet; sending on every route");
            let before = self.selector.current();
            let _ = self.selector.on_silence(id);
            self.note_switch(before, "the route went quiet", now);
        }
        // The path we sent on lost its standing in this poll, by silence or
        // by a lost probe. Above about 250 ms of RTT the probe's 1 s timeout
        // comes before the silence deadline (four round trips and an
        // unanswered probe), so a lost probe is how such a path turns
        // suspect, and the fallback needs the same fresh answers.
        let left_current = current.is_some() && self.selector.current() != current;
        if chosen_quiet || left_current {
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

    #[test]
    fn a_quiet_route_sprays_then_falls_back_to_the_relay() {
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
            if sprayed_at.is_none() && paths.suspect() {
                sprayed_at = Some(now);
            }
            if paths.current() == Some(relay) {
                relay_at = Some(now);
                break;
            }
        }
        let sprayed = sprayed_at.expect("the quiet route turns suspect").duration_since(cut);
        assert!(sprayed <= ms(250), "sprays {sprayed:?} after the cut, not at the 14 s silence");
        let relay = relay_at.expect("the relay takes over once the LAN path dies").duration_since(cut);
        assert!(relay <= std::time::Duration::from_secs(5), "relay after {relay:?}");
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
            if suspect_at.is_none() && paths.suspect() {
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

    /// Drives `paths` in 10 ms steps from `start` for at most `limit`; `answers(route)` says
    /// whether a probe on that route is answered (after 2 ms). Returns when `done` holds.
    fn drive(
        paths: &mut Paths,
        start: Instant,
        limit: std::time::Duration,
        answers: impl Fn(Route) -> bool,
        done: impl Fn(&Paths) -> bool,
    ) -> Option<Instant> {
        let ms = std::time::Duration::from_millis;
        let mut now = start;
        while now.duration_since(start) <= limit {
            now += ms(10);
            // Traffic flows: the current route carries datagrams.
            if let Some(route) = paths.current() {
                paths.sent(route, now);
            }
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                if paths.route_of(id).is_some_and(&answers) {
                    paths.on_pong(id, probe, now + ms(2));
                }
            }
            if done(paths) {
                return Some(now);
            }
        }
        None
    }

    /// I29: a same-network link whose LAN path missed a few probes rode TURN
    /// for 30 s each time before trying the LAN again. Riding a relay, a dead
    /// direct route is probed again every [`DIRECT_RETRY`].
    #[test]
    fn a_link_on_the_relay_returns_to_the_lan_within_seconds_not_thirty() {
        let mut paths = paths_on(lan_table());
        let lan = udp("172.20.21.225:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), std::time::Duration::from_millis(2));
        assert_eq!(paths.current(), Some(lan));
        // The Wi-Fi drops the LAN path for a moment: only the relay answers until it is dead.
        let on_relay = drive(
            &mut paths,
            start,
            std::time::Duration::from_secs(10),
            |route| route == relay,
            |paths| paths.current() == Some(relay),
        )
        .expect("the relay takes over once the LAN path dies");
        // The LAN works again right away.
        let back = drive(
            &mut paths,
            on_relay,
            std::time::Duration::from_secs(40),
            |_| true,
            |paths| paths.current() == Some(lan),
        )
        .expect("the LAN path comes back");
        let took = back.duration_since(on_relay);
        assert!(
            took <= DIRECT_RETRY + std::time::Duration::from_secs(1),
            "back on the LAN {took:?} after falling to the relay, not at the 30 s turn"
        );
    }

    /// I29: an iPhone's Wi-Fi power save holds packets past the 1 s probe
    /// timeout now and then. Every LAN pong here comes 1.4 s late (each probe
    /// is lost, its answer still arrives on the route): before, three such
    /// probes declared the LAN dead and the session rode TURN.
    #[test]
    fn a_power_save_delay_past_the_probe_timeout_keeps_the_session_on_the_lan() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), ms(2));
        assert_eq!(paths.current(), Some(lan));
        let mut late: Vec<(Instant, PathId, u64)> = Vec::new();
        let mut now = start;
        let mut on_relay = None;
        while now.duration_since(start) < std::time::Duration::from_secs(30) {
            now += ms(10);
            if let Some(route) = paths.current() {
                paths.sent(route, now);
            }
            for (_, id, probe) in late.iter().filter(|(at, _, _)| *at <= now) {
                // The held packet arrives: on the route, then as the pong.
                paths.heard(lan, now);
                paths.on_pong(*id, *probe, now);
            }
            late.retain(|(at, _, _)| *at > now);
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                if paths.route_of(id) == Some(lan) {
                    late.push((now + ms(1400), id, probe));
                } else {
                    paths.on_pong(id, probe, now + ms(2));
                }
            }
            if paths.current() == Some(relay) {
                on_relay = Some(now.duration_since(start));
                break;
            }
        }
        assert_eq!(on_relay, None, "a LAN route whose pongs come late is not dropped for TURN");
    }

    /// A direct route that keeps receiving (terminal output, keepalives) is
    /// not dropped for probes it loses (the session stays on it, sending on
    /// every route while its probes go unanswered); once it goes silent its lost probes
    /// count at once, so a real cut still reaches the relay.
    #[test]
    fn a_lan_route_that_still_receives_is_kept_and_a_silent_one_still_goes() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), ms(2));
        let mut now = start;
        // Ten seconds of output on the LAN route, every LAN probe lost.
        while now.duration_since(start) < std::time::Duration::from_secs(10) {
            now += ms(10);
            if let Some(route) = paths.current() {
                paths.sent(route, now);
            }
            if now.duration_since(start).as_millis().is_multiple_of(100) {
                paths.heard(lan, now);
            }
            let due = paths.poll(now);
            for (id, probe) in due.pings {
                if paths.route_of(id) == Some(relay) {
                    paths.on_pong(id, probe, now + ms(2));
                }
            }
            assert_ne!(paths.current(), Some(relay), "kept the LAN while it received");
        }
        // Still the LAN's session: held (sending on every route while its probes go
        // unanswered), never handed to the relay.
        assert_eq!(paths.selector.chosen().and_then(|id| paths.route_of(id)), Some(lan));
        // Then the LAN goes silent: the relay takes over within the window and a probe or two.
        let cut = now;
        let moved = drive(
            &mut paths,
            cut,
            std::time::Duration::from_secs(10),
            |route| route == relay,
            |paths| paths.current() == Some(relay),
        )
        .expect("a silent LAN route still falls to the relay");
        let took = moved.duration_since(cut);
        assert!(took <= DIRECT_LIVENESS + std::time::Duration::from_millis(2500), "relay after {took:?}");
    }

    /// I29: back from a real cut, the LAN's peer reaches us while our own
    /// relay-time retry probe on that route, sent into the cut, still waits
    /// out its 1 s timeout. That probe was lost: a fresh one goes at once, so
    /// the session is back on the LAN within a round trip, not after the
    /// timeout (the bench's real-cut return was 0.3–0.8 s, base 0.1–0.2 s).
    #[test]
    fn a_dead_lan_route_heard_again_is_probed_at_once_not_after_the_cut_probe_times_out() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), ms(2));
        let on_relay = drive(
            &mut paths,
            start,
            std::time::Duration::from_secs(10),
            |route| route == relay,
            |paths| paths.current() == Some(relay),
        )
        .expect("the relay takes over once the LAN path dies");
        // Ride the relay until a LAN probe goes out into the cut.
        let mut now = on_relay;
        let mut probed = None;
        while probed.is_none() && now.duration_since(on_relay) < std::time::Duration::from_secs(10) {
            now += ms(10);
            paths.sent(relay, now);
            for (id, probe) in paths.poll(now).pings {
                if paths.route_of(id) == Some(relay) {
                    paths.on_pong(id, probe, now + ms(2));
                } else {
                    probed = Some(now);
                }
            }
        }
        let probed = probed.expect("the relay retries the LAN route");
        // 100 ms later the cut ends and the peer's datagram arrives on the LAN.
        let healed = probed + ms(100);
        paths.heard(lan, healed);
        let back = drive(
            &mut paths,
            healed,
            std::time::Duration::from_secs(5),
            |_| true,
            |paths| paths.current() == Some(lan),
        )
        .expect("the LAN path comes back");
        let took = back.duration_since(healed);
        assert!(
            took < ms(300),
            "back on the LAN {took:?} after the peer reached us, not after the cut probe's timeout"
        );
    }

    /// A dead direct route slower than [`FRESH_PROBE_MIN_AGE`] that the peer
    /// keeps sending on. Each datagram could replace the probe out on it, and
    /// a replaced probe's answer was ignored, so the session stayed on the
    /// relay. One probe is replaced per probe timeout, and the replaced
    /// probe's answer still counts: back one round trip after the first probe.
    #[test]
    fn a_slow_dead_route_the_peer_keeps_sending_on_comes_back_in_one_round_trip() {
        let ms = std::time::Duration::from_millis;
        let mut paths = paths_on(lan_table());
        let direct = udp("198.51.100.7:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: direct, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), ms(2));
        assert_eq!(paths.current(), Some(direct));
        let on_relay = drive(
            &mut paths,
            start,
            std::time::Duration::from_secs(10),
            |route| route == relay,
            |paths| paths.current() == Some(relay),
        )
        .expect("the relay takes over once the direct path dies");
        // 1.5 s on the relay: the probe sent into the cut times out.
        let healed = drive(&mut paths, on_relay, ms(1500), |route| route == relay, |_| false)
            .map_or(on_relay + ms(1500), |at| at);
        // The direct path works again, now 200 ms round trip, and the peer sends on it every 10 ms.
        let mut pending: Vec<(Instant, PathId, u64)> = Vec::new();
        let mut now = healed;
        let mut back = None;
        while now.duration_since(healed) < std::time::Duration::from_secs(10) {
            now += ms(10);
            paths.sent(relay, now);
            paths.heard(direct, now);
            for (_, id, probe) in pending.iter().filter(|(at, _, _)| *at <= now) {
                paths.on_pong(*id, *probe, now);
            }
            pending.retain(|(at, _, _)| *at > now);
            for (id, probe) in paths.poll(now).pings {
                if paths.route_of(id) == Some(direct) {
                    pending.push((now + ms(200), id, probe));
                } else {
                    paths.on_pong(id, probe, now + ms(2));
                }
            }
            if paths.current() == Some(direct) {
                back = Some(now.duration_since(healed));
                break;
            }
        }
        let back = back.expect("a slow direct route the peer sends on comes back");
        assert!(
            back <= ms(230),
            "back on the direct path {back:?} after it healed, not one 200 ms round trip"
        );
    }

    #[test]
    fn a_flapping_lan_path_backs_the_retry_off() {
        let mut paths = paths_on(lan_table());
        let lan = udp("172.20.21.225:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let mut now = answer_all(&mut paths, Instant::now(), std::time::Duration::from_millis(2));
        assert_eq!(paths.direct_retry(), DIRECT_RETRY);
        let mut retries = Vec::new();
        for _ in 0..3 {
            now = drive(
                &mut paths,
                now,
                std::time::Duration::from_secs(10),
                |route| route == relay,
                |paths| paths.current() == Some(relay),
            )
            .expect("falls to the relay");
            retries.push(paths.direct_retry());
            now = drive(
                &mut paths,
                now,
                std::time::Duration::from_secs(40),
                |_| true,
                |paths| paths.current() == Some(lan),
            )
            .expect("back on the LAN");
        }
        let secs = |n| std::time::Duration::from_secs(n);
        assert_eq!(retries, vec![secs(2), secs(4), secs(8)], "doubles per further drop back to the relay");
        // Long after the last drop the retry is quick again.
        assert_eq!(
            {
                paths.poll(now + DROP_MEMORY + secs(1));
                paths.direct_retry()
            },
            DIRECT_RETRY
        );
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
    // ---- I29 bench: a same-Wi-Fi session's time on TURN over a synthetic Wi-Fi trace ----
    // Appended to wireguard_paths.rs's test module for base, recovery-only and
    // recovery+liveness; it uses only Paths APIs all three have. Run with
    // `cargo test -p cmux-mobile-link --lib i29_wifi_trace -- --ignored --nocapture`.

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn unit(&mut self) -> f64 {
            (self.next() >> 11) as f64 / (1u64 << 53) as f64
        }
        fn range_ms(&mut self, lo: u64, hi: u64) -> u64 {
            lo + (self.unit() * (hi - lo) as f64) as u64
        }
    }

    /// A packet to the phone: when it arrives, on which route, and the pong it carries.
    type Delivery = (u64, Route, Option<(PathId, u64)>);

    #[derive(Default, Debug)]
    struct TraceStats {
        drops: u32,
        relay_ms: u64,
        longest_relay_ms: u64,
        spray_ms: u64,
    }

    /// One hour of a phone on the same Wi-Fi as the Mac. LAN: 4 ms RTT, with
    /// power-save holds (all LAN packets to the phone held, then delivered),
    /// lossy bursts (each LAN packet lost with p=0.6) and outages (all lost).
    /// The relay answers in 40 ms. Terminal output reaches the phone every 300 ms
    /// on the session's route (both while none is current).
    fn wifi_trace(seed: u64) -> TraceStats {
        let ms = std::time::Duration::from_millis;
        let mut rng = Rng(seed);
        let mut paths = paths_on(lan_table());
        let lan = udp("192.168.1.30:4100");
        let relay = turn("203.0.113.9:4100");
        paths.sync(&[Wanted { route: lan, relayed: false }, Wanted { route: relay, relayed: true }]);
        let start = answer_all(&mut paths, Instant::now(), ms(2));
        // Events on the LAN: (from_ms, to_ms, kind) kind 0 hold, 1 lossy, 2 outage.
        let total_ms: u64 = 3_600_000;
        let mut events: Vec<(u64, u64, u8)> = Vec::new();
        for (kind, mean_gap_ms, lo, hi) in [
            (0u8, 15_000u64, 150u64, 1_500u64),
            (0, 120_000, 1_500, 4_000),
            (1, 60_000, 5_000, 20_000),
            (2, 600_000, 2_000, 8_000),
        ] {
            let mut t = 0u64;
            loop {
                t += (-(1.0 - rng.unit()).ln() * mean_gap_ms as f64) as u64;
                if t >= total_ms {
                    break;
                }
                events.push((t, t + rng.range_ms(lo, hi), kind));
            }
        }
        let state = |t: u64| -> Option<(u8, u64)> {
            events
                .iter()
                .filter(|(a, b, _)| *a <= t && t < *b)
                .map(|(_, b, k)| (*k, *b))
                .max_by_key(|(k, _)| *k)
        };
        // Deliveries to the phone pending: (at_ms, route, pong).
        let mut pending: Vec<Delivery> = Vec::new();
        let mut stats = TraceStats::default();
        let mut on_relay_since: Option<u64> = None;
        let mut t = 0u64;
        while t < total_ms {
            t += 10;
            let now = start + ms(t);
            // Due deliveries first.
            let mut due: Vec<_> = pending.iter().filter(|(at, _, _)| *at <= t).cloned().collect();
            pending.retain(|(at, _, _)| *at > t);
            due.sort_by_key(|(at, _, _)| *at);
            for (_, route, pong) in due {
                paths.heard(route, now);
                if let Some((id, probe)) = pong {
                    paths.on_pong(id, probe, now);
                }
            }
            // Keystrokes out on the current route, or every route while none is.
            if t.is_multiple_of(300) {
                match paths.current() {
                    Some(route) => paths.sent(route, now),
                    None => paths.sent_everywhere(now),
                }
            }
            // A LAN packet to the phone sent now: when (if ever) it arrives.
            let lan_delivery = |rng: &mut Rng, rtt: u64| -> Option<u64> {
                match state(t) {
                    Some((0, end)) => Some(end.max(t + rtt)),
                    Some((1, _)) if rng.unit() < 0.6 => None,
                    Some((2, _)) => None,
                    _ => Some(t + rtt),
                }
            };
            // Terminal output every 300 ms on the route the session uses (every route while
            // none is current): the Mac's own selector mirrors the phone's.
            if t % 300 == 150 {
                let current = paths.current();
                if current != Some(relay)
                    && let Some(at) = lan_delivery(&mut rng, 2)
                {
                    pending.push((at, lan, None));
                }
                if current != Some(lan) {
                    pending.push((t + 20, relay, None));
                }
            }
            let due_probes = paths.poll(now);
            for (id, probe) in due_probes.pings {
                match paths.route_of(id) {
                    Some(route) if route == lan => {
                        // The probe out and its pong back both cross the LAN.
                        if let Some(at) = lan_delivery(&mut rng, 4) {
                            pending.push((at, lan, Some((id, probe))));
                        }
                    }
                    Some(route) => pending.push((t + 40, route, Some((id, probe)))),
                    None => {}
                }
            }
            match paths.current() {
                Some(route) if route == relay => {
                    if on_relay_since.is_none() {
                        on_relay_since = Some(t);
                        stats.drops += 1;
                    }
                    stats.relay_ms += 10;
                }
                current => {
                    if let Some(since) = on_relay_since.take() {
                        stats.longest_relay_ms = stats.longest_relay_ms.max(t - since);
                    }
                    if current.is_none() {
                        stats.spray_ms += 10;
                    }
                }
            }
        }
        if let Some(since) = on_relay_since {
            stats.longest_relay_ms = stats.longest_relay_ms.max(total_ms - since);
        }
        stats
    }

    #[test]
    #[ignore = "I29 bench: prints a Wi-Fi trace's time on TURN"]
    fn i29_wifi_trace() {
        let mut total = TraceStats::default();
        for seed in [
            0x9e37_79b9_7f4a_7c15u64,
            0x2545_f491_4f6c_dd1d,
            0xd1b5_4a32_d192_ed03,
            0xa076_1d64_78bd_642f,
            0xe703_7ed1_a0b4_28db,
        ] {
            let s = wifi_trace(seed);
            println!(
                "I29TRACE seed={seed:x} drops={} relay_s={:.1} relay_pct={:.2} longest_relay_s={:.1} spray_s={:.1}",
                s.drops,
                s.relay_ms as f64 / 1000.0,
                s.relay_ms as f64 / 36_000.0,
                s.longest_relay_ms as f64 / 1000.0,
                s.spray_ms as f64 / 1000.0
            );
            total.drops += s.drops;
            total.relay_ms += s.relay_ms;
            total.longest_relay_ms = total.longest_relay_ms.max(s.longest_relay_ms);
            total.spray_ms += s.spray_ms;
        }
        println!(
            "I29TRACE total hours=5 drops={} drops_per_hour={:.1} relay_pct={:.2} longest_relay_s={:.1} spray_pct={:.2}",
            total.drops,
            total.drops as f64 / 5.0,
            total.relay_ms as f64 / 180_000.0,
            total.longest_relay_ms as f64 / 1000.0,
            total.spray_ms as f64 / 180_000.0
        );
    }
}
