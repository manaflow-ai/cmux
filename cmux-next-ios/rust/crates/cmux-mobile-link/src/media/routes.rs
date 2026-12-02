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
//! heard no TWCC feedback for [`STALL`]: video moves to the next route and
//! the stalled one is tried again after a backoff (1 s, doubling to 16 s).
//!
//! A switch happens only at a keyframe, so the phone's decoder never gets a
//! frame whose reference went the other way. While the old route still
//! works its frames keep flowing until the keyframe; while it does not, the
//! frames in between are dropped (the phone keeps showing the last one) and
//! the source is asked for a keyframe at once.

use std::time::{Duration, Instant};

use tokio::sync::{mpsc, watch};

use super::{CarrierKind, OutgoingFrame, SenderState};

/// A current route with packets out and no feedback for this long has
/// stalled (TWCC feedback comes every 25 ms on a working path).
pub const STALL: Duration = Duration::from_millis(500);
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
            return (if self.alive() { Decision::Drop } else { Decision::Closed }, false, None);
        };
        self.note_loss(now);
        if !self.started || self.current == Some(target) || (keyframe && self.current != Some(target)) {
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
            let frames = self.route(target).map(|r| r.frames.clone()).expect("target exists");
            return (Decision::Send { route: target, frames }, false, switch);
        }
        // A better (or the only working) route waits for a keyframe.
        let ask = self.ask_keyframe(now);
        if self.current_usable(now) {
            let id = self.current.expect("usable current");
            let frames = self.route(id).map(|r| r.frames.clone()).expect("current exists");
            (Decision::Send { route: id, frames }, ask, None)
        } else {
            (Decision::Drop, ask, None)
        }
    }

    /// Applies the current route's state: marks it stalled (and returns
    /// true) when its packets have gone unanswered too long and another
    /// route could take the video.
    pub fn check_stall(&mut self, now: Instant) -> bool {
        let Some(id) = self.current else { return false };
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
            && waiting >= STALL
            && now.duration_since(since) >= STALL
            && route.retry_at.is_none_or(|at| now >= at)
        {
            route.retry_at = Some(now + route.backoff);
            route.backoff = (route.backoff * 2).min(STALL_BACKOFF_MAX);
            self.answered_since = None;
            return true;
        }
        if waiting < STALL {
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
#[path = "routes_tests.rs"]
mod tests;
