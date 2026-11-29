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
fn pings_for(paths: &mut Paths, id: PathId, from: Instant, span: std::time::Duration, busy: bool) -> usize {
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
        let others: Vec<_> =
            due.pings.iter().filter(|(id, _)| paths.route_of(*id) != Some(lan)).map(|(id, _)| *id).collect();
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
