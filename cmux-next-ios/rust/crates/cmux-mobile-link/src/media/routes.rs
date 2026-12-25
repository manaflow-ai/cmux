//! The Mac's media routes (verify/hybrid-link.md): one lane may have more
//! than one carrier for the same video. On a WireGuard link with a media
//! session the lane has two: the WebRTC media session's video track
//! (preferred: libwebrtc-grade ICE paths, SRTP, its own congestion) and RTP
//! on overlay UDP inside the tunnel (the floor, always there while the link
//! is). Each route runs its own sender core; frames go to one at a time.
//!
//! Choosing a route is pure ([`Table`]): the preferred usable route wins. A
//! route is usable while its sender runs, its carrier reports healthy (the
//! media session's peer connection is connected) and it is not waiting out
//! a stall. A stall is a route that is current, has packets out and has
//! heard no TWCC feedback for longer than its path takes to answer
//! ([`stall_after`]: [`STALL`] on a fast path, more on a slow one): video
//! moves to the next route and the stalled one is tried again after a
//! backoff (1 s, doubling to 16 s). A stalled route whose packets are
//! answered after all was late, not dead: it is usable again at once, and
//! from then on it is given that long to answer.
//!
//! A switch happens only at a keyframe, so the phone's decoder never gets a
//! frame whose reference went the other way. While the old route still
//! works its frames keep flowing until the keyframe; while it does not, the
//! frames in between are dropped (the phone keeps showing the last one) and
//! the source is asked for a keyframe at once. After a dropped frame no
//! route gets a frame before a keyframe, the route the drop was on included.

use std::time::{Duration, Instant};

use tokio::sync::{mpsc, watch};

use super::{CarrierKind, OutgoingFrame, SenderState};

/// A current route with packets out and no feedback for this long has
/// stalled, on a path that answers fast (TWCC feedback comes every 25 ms
/// while packets arrive). It is the shortest wait [`stall_after`] gives.
pub const STALL: Duration = Duration::from_millis(500);
/// The longest a route is given to answer, however slow its path.
pub const STALL_MAX: Duration = Duration::from_secs(3);
/// A route is given this many of its feedback delays, plus [`STALL_MARGIN`].
const STALL_DELAYS: u32 = 3;
const STALL_MARGIN: Duration = Duration::from_millis(250);

/// How long a route's packets may go unanswered before it has stalled.
///
/// Feedback is steady only while packets are: after a pause (a skipped
/// frame, one frame a second at the lowest target, a route that just became
/// current) the first packet's feedback takes a whole round trip, queue
/// included. A fixed [`STALL`] is shorter than that on a slow link (1.5
/// Mbit/s with 150 ms each way answers in 300 to 650 ms), so every frame
/// after a pause read as a stall. `feedback_delay` is the route's smoothed
/// time from a packet to its feedback (zero: not measured); `late` is the
/// longest a stalled route of this kind took to answer after all.
pub fn stall_after(feedback_delay: Duration, late: Duration) -> Duration {
    let by_delay =
        if feedback_delay.is_zero() { Duration::ZERO } else { feedback_delay * STALL_DELAYS + STALL_MARGIN };
    by_delay.max(late * 3 / 2).clamp(STALL, STALL_MAX)
}
/// How long a stalled route waits before it is tried again, at first and at most.
pub const STALL_BACKOFF_MIN: Duration = Duration::from_secs(1);
pub const STALL_BACKOFF_MAX: Duration = Duration::from_secs(16);
/// A route that stays current and answered this long starts over at the
/// shortest backoff.
const STALL_FORGIVEN: Duration = Duration::from_secs(10);
/// Shortest time between two keyframe requests for a switch.
const SWITCH_KEYFRAME_INTERVAL: Duration = Duration::from_millis(250);

/// Lower is preferred.
pub(crate) fn rank(kind: CarrierKind) -> u8 {
    match kind {
        CarrierKind::WebRtcTrack => 0,
        CarrierKind::WireGuardUdp => 1,
    }
}

pub(crate) struct Route {
    pub id: u64,
    pub kind: CarrierKind,
    pub rank: u8,
    pub frames: mpsc::Sender<(u64, OutgoingFrame)>,
    pub state: watch::Receiver<SenderState>,
    pub health: watch::Receiver<bool>,
    /// Not tried again before this (a stall).
    pub retry_at: Option<Instant>,
    pub backoff: Duration,
    /// The stall this route waits out: when it was called, and how long its
    /// packets had waited by then.
    stalled: Option<(Instant, Duration)>,
    /// The longest this route took to answer packets that had been called
    /// stalled (zero: never). It is given that long from then on.
    late: Duration,
}

impl Route {
    fn alive(&self) -> bool {
        !self.frames.is_closed()
    }

    fn usable(&self, now: Instant) -> bool {
        self.alive() && *self.health.borrow() && self.retry_at.is_none_or(|at| now >= at)
    }
}

/// What to do with one frame.
#[derive(Debug)]
pub(crate) enum Decision {
    Send {
        #[cfg_attr(not(test), allow(dead_code))]
        route: u64,
        frames: mpsc::Sender<(u64, OutgoingFrame)>,
    },
    /// Drop it: the route it would go on is gone and the next route needs a
    /// keyframe first.
    Drop,
    /// No route left: the lane is closed.
    Closed,
}

/// A route change for the logs and labels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Switch {
    pub from: Option<CarrierKind>,
    pub to: CarrierKind,
}

#[derive(Default)]
pub(crate) struct Table {
    pub routes: Vec<Route>,
    pub current: Option<u64>,
    /// Since when the current route has been current.
    pub current_since: Option<Instant>,
    /// A frame went out: from now on a switch waits for a keyframe.
    pub started: bool,
    pub next_id: u64,
    last_keyframe_ask: Option<Instant>,
    /// The current route whose loss (removed, unhealthy or stalled) already
    /// asked for a keyframe. A loss asks at once, past the rate limit, once:
    /// video must be back in the tunnel now, not after the interval that
    /// the switch onto the lost route just started.
    loss_asked: Option<u64>,
    /// When the current route last answered with feedback after a stall-free stretch began.
    answered_since: Option<Instant>,
    /// A frame was dropped since the last keyframe went out: the phone's
    /// decoder has no reference for the next one, so nothing but a keyframe
    /// goes out, on any route.
    gap: bool,
    /// A stalled route that answered after all, for the log (taken once).
    answered_late: Option<(CarrierKind, Duration)>,
}

impl Table {
    pub fn route(&self, id: u64) -> Option<&Route> {
        self.routes.iter().find(|r| r.id == id)
    }

    fn route_mut(&mut self, id: u64) -> Option<&mut Route> {
        self.routes.iter_mut().find(|r| r.id == id)
    }

    pub fn add(
        &mut self,
        kind: CarrierKind,
        frames: mpsc::Sender<(u64, OutgoingFrame)>,
        state: watch::Receiver<SenderState>,
        health: watch::Receiver<bool>,
    ) -> u64 {
        self.next_id += 1;
        let id = self.next_id;
        self.routes.push(Route {
            id,
            kind,
            rank: rank(kind),
            frames,
            state,
            health,
            retry_at: None,
            backoff: STALL_BACKOFF_MIN,
            stalled: None,
            late: Duration::ZERO,
        });
        id
    }

    pub fn remove(&mut self, id: u64) {
        self.routes.retain(|r| r.id != id);
    }

    /// Whether any route can still carry video.
    pub fn alive(&self) -> bool {
        self.routes.iter().any(Route::alive)
    }

    /// The route frames should go on now.
    pub fn target(&self, now: Instant) -> Option<u64> {
        self.routes.iter().filter(|r| r.usable(now)).min_by_key(|r| r.rank).map(|r| r.id)
    }

    pub fn current_usable(&self, now: Instant) -> bool {
        self.current.and_then(|id| self.route(id)).is_some_and(|r| r.usable(now))
    }

    pub fn current_kind(&self) -> Option<CarrierKind> {
        self.current.and_then(|id| self.route(id)).map(|r| r.kind)
    }

    /// Whether a keyframe asked on route `id` (the phone's PLI on that
    /// carrier, a change of its path) reaches the source: only on the route
    /// video rides, or before any frame went out. The phone's receiver on a
    /// route video left (or never took) hears nothing there, so its asks
    /// are never answered on that route; each one passed on would cost the
    /// page a keyframe on the other route for as long as it kept asking
    /// (3.3 keyframes a second for 12 minutes on 2026-12-11). Moving video
    /// to another route is this table's own ask ([`Self::switch_keyframe`]).
    pub fn hears(&self, id: u64) -> bool {
        !self.started || self.current.is_none() || self.current == Some(id)
    }

    /// The route whose state the source should follow: the current one while
    /// it works, else the one video moves to next.
    pub fn shown(&self, now: Instant) -> Option<u64> {
        if self.current_usable(now) { self.current } else { self.target(now) }
    }

    /// Whether to ask the source for a keyframe now (rate limited).
    fn ask_keyframe(&mut self, now: Instant) -> bool {
        let due = self.last_keyframe_ask.is_none_or(|at| now.duration_since(at) >= SWITCH_KEYFRAME_INTERVAL);
        if due {
            self.last_keyframe_ask = Some(now);
        }
        due
    }

    /// The current route was just lost: the next keyframe ask goes out at
    /// once, whatever the rate limit.
    fn note_loss(&mut self, now: Instant) {
        if self.started
            && self.current.is_some()
            && self.loss_asked != self.current
            && !self.current_usable(now)
        {
            self.loss_asked = self.current;
            self.last_keyframe_ask = None;
        }
    }

    /// A switch is due: the source should make a keyframe (rate limited,
    /// except right after the current route was lost).
    pub fn switch_keyframe(&mut self, now: Instant) -> bool {
        self.note_loss(now);
        let pending = self.started && self.target(now).is_some_and(|t| Some(t) != self.current);
        pending && self.ask_keyframe(now)
    }

    /// Where one frame goes, and whether to ask for a keyframe. Moves the
    /// current route when the frame lets it.
    pub fn decide(&mut self, keyframe: bool, now: Instant) -> (Decision, bool, Option<Switch>) {
        let Some(target) = self.target(now) else {
            self.gap = self.started;
            return (if self.alive() { Decision::Drop } else { Decision::Closed }, false, None);
        };
        self.note_loss(now);
        // After a dropped frame only a keyframe goes out, also on the route
        // the drop was on (one that was lost and came back before the switch).
        let stays = self.current == Some(target) && (keyframe || !self.gap);
        if !self.started || stays || (keyframe && self.current != Some(target)) {
            let switch = (self.current != Some(target)).then(|| Switch {
                from: self.current_kind(),
                to: self.route(target).map_or(CarrierKind::WireGuardUdp, |r| r.kind),
            });
            if switch.is_some() {
                self.current = Some(target);
                self.current_since = Some(now);
                self.answered_since = None;
                self.loss_asked = None;
            }
            self.started = true;
            if keyframe {
                self.gap = false;
            }
            let frames = self.route(target).map(|r| r.frames.clone()).expect("target exists");
            return (Decision::Send { route: target, frames }, false, switch);
        }
        // A better (or the only working) route waits for a keyframe, and so
        // does any route after a dropped frame.
        let ask = self.ask_keyframe(now);
        if self.current_usable(now) && !self.gap {
            let id = self.current.expect("usable current");
            let frames = self.route(id).map(|r| r.frames.clone()).expect("current exists");
            (Decision::Send { route: id, frames }, ask, None)
        } else {
            self.gap = true;
            (Decision::Drop, ask, None)
        }
    }

    /// A stalled route whose packets were answered after all was late, not
    /// dead: it remembers how late, and when that fits in [`STALL_MAX`] it
    /// is usable again at once, with the backoff its stall doubled undone.
    fn forgive_late(&mut self, now: Instant) {
        for route in &mut self.routes {
            let Some((at, waited)) = route.stalled else { continue };
            if route.retry_at.is_none_or(|retry| now >= retry) {
                // The backoff ran out unanswered: a stall like any other.
                route.stalled = None;
                continue;
            }
            // No packet goes out on a route that waits out a stall, so no
            // wait left means feedback came for the ones that were out.
            if route.state.borrow().feedback_wait_us != 0 {
                continue;
            }
            let late = waited + now.duration_since(at);
            route.stalled = None;
            route.late = route.late.max(late);
            if late * 3 / 2 <= STALL_MAX {
                route.retry_at = None;
                route.backoff = (route.backoff / 2).max(STALL_BACKOFF_MIN);
                self.answered_late = Some((route.kind, late));
            }
        }
    }

    /// A stalled route that answered after all since the last call: its
    /// carrier and how long the answer took.
    pub fn take_answered_late(&mut self) -> Option<(CarrierKind, Duration)> {
        self.answered_late.take()
    }

    /// How long the current route's packets may go unanswered now
    /// ([`stall_after`]). A route with no feedback delay of its own yet (it
    /// never carried video) goes by the slowest other route's: they cross
    /// the same network.
    pub fn stall_wait(&self) -> Duration {
        let Some(route) = self.current.and_then(|id| self.route(id)) else { return STALL };
        let own = route.state.borrow().feedback_delay_us;
        let delay = if own != 0 {
            own
        } else {
            self.routes
                .iter()
                .filter(|r| r.id != route.id)
                .map(|r| r.state.borrow().feedback_delay_us)
                .max()
                .unwrap_or(0)
        };
        stall_after(Duration::from_micros(delay), route.late)
    }

    /// Applies the current route's state: marks it stalled (and returns
    /// true) when its packets have gone unanswered too long and another
    /// route could take the video.
    pub fn check_stall(&mut self, now: Instant) -> bool {
        self.forgive_late(now);
        let Some(id) = self.current else { return false };
        let stall = self.stall_wait();
        let since = self.current_since.unwrap_or(now);
        let Some(rank) = self.route(id).map(|r| r.rank) else { return false };
        // Only a route with a floor below it stalls away: the floor (the
        // tunnel) carries on whatever its feedback says.
        let fallback =
            self.routes.iter().any(|r| r.id != id && r.rank > rank && r.alive() && *r.health.borrow());
        let Some(route) = self.route_mut(id) else { return false };
        let state = *route.state.borrow();
        let waiting = Duration::from_micros(state.feedback_wait_us);
        if fallback
            && waiting >= stall
            && now.duration_since(since) >= stall
            && route.retry_at.is_none_or(|at| now >= at)
        {
            route.retry_at = Some(now + route.backoff);
            route.backoff = (route.backoff * 2).min(STALL_BACKOFF_MAX);
            route.stalled = Some((now, waiting));
            self.answered_since = None;
            return true;
        }
        if waiting < stall {
            let answered = *self.answered_since.get_or_insert(now);
            if now.duration_since(answered) >= STALL_FORGIVEN
                && let Some(route) = self.route_mut(id)
            {
                route.backoff = STALL_BACKOFF_MIN;
            }
        }
        false
    }

    /// The next time a stalled route may be tried again.
    pub fn next_retry(&self, now: Instant) -> Option<Instant> {
        self.routes.iter().filter_map(|r| r.retry_at).filter(|at| *at > now).min()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(wait_us: u64) -> SenderState {
        slow(wait_us, 0)
    }

    /// A route whose packets have waited `wait_us` for feedback, on a path
    /// that takes `delay_us` from a packet to its feedback.
    fn slow(wait_us: u64, delay_us: u64) -> SenderState {
        SenderState {
            target_bps: 1_000_000,
            in_flight_bytes: 0,
            congested: false,
            loss: 0.0,
            feedback_delay_us: delay_us,
            keyframe_requests: 0,
            packets_sent: 0,
            nacks_received: 0,
            frames_refused: 0,
            keyframes: crate::media::KeyframeStats::default(),
            feedback_wait_us: wait_us,
        }
    }

    struct Fixture {
        table: Table,
        webrtc_health: watch::Sender<bool>,
        webrtc_state: watch::Sender<SenderState>,
        _wg_state: watch::Sender<SenderState>,
        _rx: Vec<mpsc::Receiver<(u64, OutgoingFrame)>>,
        webrtc: u64,
        wg: u64,
    }

    fn fixture() -> Fixture {
        let mut table = Table::default();
        let (wg_tx, wg_rx) = mpsc::channel(4);
        let (wg_state, wg_state_rx) = watch::channel(state(0));
        let wg = table.add(CarrierKind::WireGuardUdp, wg_tx, wg_state_rx, watch::channel(true).1);
        let (rtc_tx, rtc_rx) = mpsc::channel(4);
        let (webrtc_state, rtc_state_rx) = watch::channel(state(0));
        let (webrtc_health, health) = watch::channel(true);
        let webrtc = table.add(CarrierKind::WebRtcTrack, rtc_tx, rtc_state_rx, health);
        Fixture {
            table,
            webrtc_health,
            webrtc_state,
            _wg_state: wg_state,
            _rx: vec![wg_rx, rtc_rx],
            webrtc,
            wg,
        }
    }

    fn sent_on(decision: &Decision) -> Option<u64> {
        match decision {
            Decision::Send { route, .. } => Some(*route),
            _ => None,
        }
    }

    #[test]
    fn the_webrtc_route_wins_and_the_first_frame_needs_no_keyframe() {
        let mut f = fixture();
        let now = Instant::now();
        let (decision, ask, switch) = f.table.decide(false, now);
        assert_eq!(sent_on(&decision), Some(f.webrtc));
        assert!(!ask);
        assert_eq!(switch, Some(Switch { from: None, to: CarrierKind::WebRtcTrack }));
    }

    /// A PLI on a route video does not ride is not the source's to answer:
    /// the keyframe would go on the other route.
    #[test]
    fn only_the_route_video_rides_is_heard_for_keyframes() {
        let mut f = fixture();
        let now = Instant::now();
        assert!(f.table.hears(f.wg) && f.table.hears(f.webrtc), "before the first frame");
        f.table.decide(true, now);
        assert!(f.table.hears(f.webrtc));
        assert!(!f.table.hears(f.wg));
        // Video falls back into the tunnel: now the tunnel's asks count.
        f.webrtc_health.send_replace(false);
        f.table.decide(true, now + Duration::from_millis(20));
        assert!(f.table.hears(f.wg));
        assert!(!f.table.hears(f.webrtc));
    }

    #[test]
    fn a_dead_route_falls_back_only_at_a_keyframe_and_drops_frames_meanwhile() {
        let mut f = fixture();
        let now = Instant::now();
        f.table.decide(true, now);
        f.webrtc_health.send_replace(false);
        // A P frame cannot start the WireGuard route: dropped, keyframe asked.
        let (decision, ask, _) = f.table.decide(false, now);
        assert!(matches!(decision, Decision::Drop));
        assert!(ask);
        // Asked once per 250 ms.
        assert!(!f.table.decide(false, now + Duration::from_millis(10)).1);
        let (decision, _, switch) = f.table.decide(true, now + Duration::from_millis(20));
        assert_eq!(sent_on(&decision), Some(f.wg));
        assert_eq!(
            switch,
            Some(Switch { from: Some(CarrierKind::WebRtcTrack), to: CarrierKind::WireGuardUdp })
        );
    }

    /// verify/hybrid-link.md: killing the media session moves video back
    /// into the tunnel at once. The switch onto the session asked for a
    /// keyframe moments before; losing the session must not wait out that
    /// ask's rate limit.
    #[test]
    fn losing_the_current_route_asks_for_a_keyframe_at_once() {
        let mut f = fixture();
        let now = Instant::now();
        f.webrtc_health.send_replace(false);
        f.table.decide(true, now);
        f.webrtc_health.send_replace(true);
        assert!(f.table.switch_keyframe(now), "the switch onto the session asks");
        f.table.decide(true, now + Duration::from_millis(20));
        assert_eq!(f.table.current, Some(f.webrtc));
        // 30 ms later the session dies: asked again at once, and only once.
        let lost = now + Duration::from_millis(50);
        f.table.remove(f.webrtc);
        assert!(f.table.switch_keyframe(lost));
        assert!(!f.table.switch_keyframe(lost + Duration::from_millis(10)));
        let (decision, _, switch) = f.table.decide(true, lost + Duration::from_millis(40));
        assert_eq!(sent_on(&decision), Some(f.wg));
        assert_eq!(switch.map(|s| s.to), Some(CarrierKind::WireGuardUdp));
    }

    #[test]
    fn a_recovered_route_takes_over_at_a_keyframe_while_the_old_one_keeps_sending() {
        let mut f = fixture();
        let now = Instant::now();
        f.webrtc_health.send_replace(false);
        f.table.decide(true, now);
        assert_eq!(f.table.current, Some(f.wg));
        f.webrtc_health.send_replace(true);
        assert!(f.table.switch_keyframe(now));
        let (decision, _, _) = f.table.decide(false, now);
        assert_eq!(sent_on(&decision), Some(f.wg), "P frames stay on the working route");
        let (decision, _, switch) = f.table.decide(true, now);
        assert_eq!(sent_on(&decision), Some(f.webrtc));
        assert!(switch.is_some());
    }

    #[test]
    fn a_stalled_route_backs_off_and_is_tried_again() {
        let mut f = fixture();
        let start = Instant::now();
        f.table.decide(true, start);
        // Unanswered for 600 ms on a route current for 600 ms: stalled.
        f.webrtc_state.send_replace(state(600_000));
        let t = start + Duration::from_millis(600);
        assert!(f.table.check_stall(t));
        assert_eq!(f.table.target(t), Some(f.wg));
        assert_eq!(f.table.next_retry(t), Some(t + STALL_BACKOFF_MIN));
        f.table.decide(true, t);
        assert_eq!(f.table.current, Some(f.wg));
        // After the backoff it is tried again; a second stall waits twice as long.
        let retry = t + STALL_BACKOFF_MIN;
        assert_eq!(f.table.target(retry), Some(f.webrtc));
        f.table.decide(true, retry);
        let t2 = retry + Duration::from_millis(600);
        assert!(f.table.check_stall(t2));
        assert_eq!(f.table.next_retry(t2), Some(t2 + STALL_BACKOFF_MIN * 2));
    }

    #[test]
    fn the_last_route_never_stalls_away() {
        let mut f = fixture();
        let now = Instant::now();
        f.webrtc_health.send_replace(false);
        f.table.decide(true, now);
        f.table.remove(f.webrtc);
        assert!(!f.table.check_stall(now + Duration::from_secs(5)));
    }

    #[test]
    fn the_floor_never_stalls_away_while_the_preferred_route_backs_off() {
        let mut f = fixture();
        let start = Instant::now();
        f.table.decide(true, start);
        f.webrtc_state.send_replace(state(600_000));
        let t = start + Duration::from_millis(600);
        assert!(f.table.check_stall(t));
        f.table.decide(true, t);
        assert_eq!(f.table.current, Some(f.wg));
        // The tunnel is slow to answer too (a backed-up TURN over TLS stream),
        // but it is the floor: it stays usable.
        f._wg_state.send_replace(state(900_000));
        let later = t + Duration::from_millis(700);
        assert!(!f.table.check_stall(later));
        assert_eq!(f.table.target(later), Some(f.wg));
    }

    /// A 1.5 Mbit/s link with 150 ms each way answers in 300 to 650 ms
    /// (verify M3, 2026-12-14): after a pause the first packet's feedback
    /// takes that long, and the fixed 500 ms called it a stall, 6 to 7 times
    /// a minute. A route is given as long as its own path takes to answer.
    #[test]
    fn a_slow_path_is_given_as_long_as_it_takes_to_answer() {
        let mut f = fixture();
        let start = Instant::now();
        f.table.decide(true, start);
        // The path answers in 300 ms; 600 ms and 900 ms without an answer are late, not a stall.
        for wait_ms in [600u64, 900] {
            f.webrtc_state.send_replace(slow(wait_ms * 1000, 300_000));
            let t = start + Duration::from_millis(wait_ms);
            assert!(!f.table.check_stall(t), "{wait_ms} ms on a path that answers in 300 ms");
            assert_eq!(f.table.target(t), Some(f.webrtc));
        }
        // Well past what the path takes: stalled, as before.
        f.webrtc_state.send_replace(slow(1_300_000, 300_000));
        let t = start + Duration::from_millis(1300);
        assert!(f.table.check_stall(t));
        assert_eq!(f.table.target(t), Some(f.wg));
    }

    /// The media session's track has no delay of its own before it carried
    /// video: it goes by the tunnel's, which crosses the same network.
    #[test]
    fn a_route_with_no_delay_of_its_own_goes_by_the_other_routes() {
        let mut f = fixture();
        let start = Instant::now();
        f._wg_state.send_replace(slow(0, 400_000));
        f.table.decide(true, start);
        f.webrtc_state.send_replace(slow(700_000, 0));
        let t = start + Duration::from_millis(700);
        assert!(!f.table.check_stall(t), "the tunnel beside it answers in 400 ms");
        f.webrtc_state.send_replace(slow(1_500_000, 0));
        assert!(f.table.check_stall(start + Duration::from_millis(1500)));
    }

    /// However slow the path, a route that does not answer is found.
    #[test]
    fn a_dead_route_is_found_within_three_seconds_on_any_path() {
        let mut f = fixture();
        let start = Instant::now();
        f.table.decide(true, start);
        f.webrtc_state.send_replace(slow(3_100_000, 2_000_000));
        assert!(f.table.check_stall(start + Duration::from_millis(3100)));
    }

    /// Feedback that comes after the route was called stalled says the path
    /// was slow, not dead: the route is usable again at once instead of
    /// after the backoff, it is given that long from then on, and the
    /// backoff its stall doubled is undone.
    #[test]
    fn a_stalled_route_that_answers_late_is_usable_again_at_once() {
        let mut f = fixture();
        let start = Instant::now();
        f.table.decide(true, start);
        f.webrtc_state.send_replace(state(600_000));
        let t = start + Duration::from_millis(600);
        assert!(f.table.check_stall(t));
        f.table.decide(true, t);
        assert_eq!(f.table.current, Some(f.wg));
        // 200 ms later the answer is there: 800 ms after the packets went out.
        f.webrtc_state.send_replace(state(0));
        let answered = t + Duration::from_millis(200);
        assert!(!f.table.check_stall(answered));
        assert_eq!(f.table.target(answered), Some(f.webrtc), "not after the 1 s backoff");
        f.table.decide(true, answered);
        assert_eq!(f.table.current, Some(f.webrtc));
        // The same wait is no stall the next time.
        f.webrtc_state.send_replace(state(800_000));
        let again = answered + Duration::from_millis(800);
        assert!(!f.table.check_stall(again));
        // A real stall still is one, and waits the shortest backoff.
        f.webrtc_state.send_replace(state(1_300_000));
        let dead = answered + Duration::from_millis(1300);
        assert!(f.table.check_stall(dead));
        assert_eq!(f.table.next_retry(dead), Some(dead + STALL_BACKOFF_MIN));
    }

    /// A stalled route that stays silent waits out its backoff as before.
    #[test]
    fn a_stalled_route_that_stays_silent_waits_out_its_backoff() {
        let mut f = fixture();
        let start = Instant::now();
        f.table.decide(true, start);
        f.webrtc_state.send_replace(state(600_000));
        let t = start + Duration::from_millis(600);
        assert!(f.table.check_stall(t));
        f.table.decide(true, t);
        f.webrtc_state.send_replace(state(900_000));
        let later = t + Duration::from_millis(300);
        assert!(!f.table.check_stall(later));
        assert_eq!(f.table.target(later), Some(f.wg));
        assert_eq!(f.table.next_retry(later), Some(t + STALL_BACKOFF_MIN));
    }

    /// A route that was lost and came back before video moved (its health
    /// flapped, or it answered late) missed the frames dropped meanwhile:
    /// the phone's decoder has no reference for a P frame, so the route
    /// gets nothing before a keyframe.
    #[test]
    fn after_a_dropped_frame_the_route_that_came_back_waits_for_a_keyframe() {
        let mut f = fixture();
        let now = Instant::now();
        f.table.decide(true, now);
        f.webrtc_health.send_replace(false);
        // The tunnel is the target, at a keyframe; this P frame is dropped.
        assert!(matches!(f.table.decide(false, now).0, Decision::Drop));
        f.webrtc_health.send_replace(true);
        let back = now + Duration::from_millis(300);
        let (decision, ask, _) = f.table.decide(false, back);
        assert!(matches!(decision, Decision::Drop), "a P frame after a gap: {decision:?}");
        assert!(ask, "the source is asked for a keyframe");
        let (decision, _, switch) = f.table.decide(true, back + Duration::from_millis(20));
        assert_eq!(sent_on(&decision), Some(f.webrtc));
        assert_eq!(switch, None, "the route never changed");
        // From the keyframe on, P frames flow again.
        assert_eq!(sent_on(&f.table.decide(false, back + Duration::from_millis(40)).0), Some(f.webrtc));
    }

    #[test]
    fn no_route_left_closes_the_lane() {
        let mut table = Table::default();
        let (tx, rx) = mpsc::channel(1);
        table.add(CarrierKind::WireGuardUdp, tx, watch::channel(state(0)).1, watch::channel(true).1);
        drop(rx);
        assert!(matches!(table.decide(true, Instant::now()).0, Decision::Closed));
    }
}
