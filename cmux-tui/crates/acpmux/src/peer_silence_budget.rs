//! How long one peer's links may stay silent before they are dropped ([`SilenceBudget`]): what a
//! late answer and a drop teach it, and how long it keeps that. Part of `peer_link.rs`.

use super::LinkTimings;
use std::time::Duration;

/// How long one peer's links may stay silent before they are dropped. It starts at
/// `LinkTimings::silence_budget` (2 s), so a dead link is found in seconds, and grows for a peer
/// that answers late but answers (a loaded host): an answer that came after more than half the
/// budget raises it to twice that gap, and a link dropped for silence that opens again within a
/// connect deadline (the peer was slow, not gone) doubles it. Never past `CAP`, the 80 s of
/// before #38015. After `stable_after` with no answer that late, it halves, not under twice the
/// longest gap meanwhile, back down to the start. A fixed `ACPMUX_PEER_PING_SECS` keeps it at
/// the start. Kept per peer across its links, so a redial does not forget what it learned.
///
/// The steps down stop at what a drop taught ([`Self::keep`]). Leo's Mac, 2026-12-01, 12.5 h and
/// about 100 peers: 6,244 links dropped for silence and 6,283 of them opened straight back. Each
/// peer's budget went 2 s -> 12 s at a drop, was back at 2 s three to four minutes later, and the
/// next pause over 2 s dropped the link again: a drop each 6 minutes a peer (the median gap),
/// each one a new ssh login, a handshake and a list read of 59 KB to 3.2 MB (median by host kind;
/// 23 MB at one host's p95), with the peer's chats unreachable for 3.6 s at the median and 78 s
/// at p95. So the budget a link was given after such a drop is kept for `HOLD` (an hour), and a
/// drop inside the hold doubles both; replayed over that log, 5,418 of the 6,244 drops (86%)
/// fall inside a hold with a budget over the silence that dropped them.
///
/// A network loss teaches it nothing: a link whose redial failed or was started over (the
/// network was gone, which a slow peer's redial is not) opens with the budget back at the start,
/// never doubled. Run 43783279032 grew it 6 -> 12 -> 20 s from 10 s network drops, and each drop
/// after that took the grown budget to be noticed.
///
/// A redial that failed while this daemon's other peer links kept hearing frames
/// ([`super::frames_heard`]) was not a network loss: the network was up, and the peer was too slow to
/// answer its first dial. That is a slow peer, as a clean reopen is. A coordinator at
/// 2026-11-28 21:33Z reset a loaded lane's budget 7 s -> 2 s that way on each redial, so it
/// dropped the link about once a minute, each a new `initialize` and a 1.3 MB session list.
#[derive(Debug, Clone)]
pub struct SilenceBudget {
    floor: Duration,
    cap: Duration,
    fixed: bool,
    current: Duration,
    /// When the budget last grew or shrank, while it is over the floor.
    moved_at: Option<tokio::time::Instant>,
    /// The longest gap between answers since `moved_at`.
    longest: Duration,
    /// When a link was dropped for silence: one that opens within `reopen` of it doubles it.
    dropped_at: Option<tokio::time::Instant>,
    reopen: Duration,
    stable_after: Duration,
    /// A dial since the last link failed or was started over while no other link heard a frame
    /// (`dial_struggled`).
    struggled: bool,
    /// [`super::frames_heard`] when the last link was dropped for silence or by a probe.
    frames_at_drop: Option<u64>,
    /// The last link was dropped by a request that got no answer (`probe_dropped`).
    probe_dropped: bool,
    /// A link a request probe dropped opened again at the first try: the peer is slow, not
    /// gone, so requests to it wait out the budget rather than drop the link. Until the budget
    /// is back at the start.
    slow_proven: bool,
    /// The smoothed time a stamped ping waited for its pong, and its mean deviation (RFC 6298),
    /// on this peer's links (`answered_in`): how late this peer answers now, as measured.
    srtt: Option<Duration>,
    rttvar: Duration,
    /// The hold's first length (`LinkTimings::slow_hold`); zero is no hold.
    hold: Duration,
    /// The budget the steps down stop at until `held_until`, and how long this hold is.
    held: Duration,
    held_until: Option<tokio::time::Instant>,
    held_for: Duration,
}

impl SilenceBudget {
    /// The old fixed budget: 4 pings 20 s apart.
    pub const CAP: Duration = Duration::from_secs(80);
    /// The least a link gets once it opened straight back after a drop: the peer is live and
    /// slow. The 2 s floor finds a dead host fast; a live one that answers 7 s late gets the 12 s
    /// it had after its first drop when the floor was 6 s, so it flaps once, not three times.
    pub const SLOW_PEER: Duration = Duration::from_secs(12);
    /// How long the budget given after a drop that opened straight back is kept. A peer's drops
    /// came 6 minutes apart at the median and 11 at p75 (2026-12-01), so an hour spans several.
    pub const HOLD: Duration = Duration::from_secs(60 * 60);
    /// The longest hold, for a peer that dropped again inside one.
    pub const HOLD_CAP: Duration = Duration::from_secs(24 * 60 * 60);

    pub fn new(timings: &LinkTimings) -> Self {
        let floor = timings.silence_budget();
        Self {
            floor,
            cap: Self::CAP.max(floor),
            fixed: timings.fixed_silence,
            current: floor,
            moved_at: None,
            longest: Duration::ZERO,
            dropped_at: None,
            reopen: timings.connect,
            stable_after: timings.stable_after,
            struggled: false,
            frames_at_drop: None,
            probe_dropped: false,
            slow_proven: false,
            srtt: None,
            rttvar: Duration::ZERO,
            hold: timings.slow_hold,
            held: Duration::ZERO,
            held_until: None,
            held_for: Duration::ZERO,
        }
    }

    pub fn current(&self) -> Duration {
        self.current
    }

    fn raise(&mut self, to: Duration, now: tokio::time::Instant) {
        if self.fixed || to <= self.current {
            return;
        }
        self.current = to.min(self.cap);
        self.moved_at = Some(now);
        self.longest = Duration::ZERO;
    }

    /// The peer answered after `gap` without a byte.
    pub fn answered_after(&mut self, gap: Duration, now: tokio::time::Instant) {
        self.longest = self.longest.max(gap);
        // A pause the start budget would have dropped the link for, answered inside a hold: the
        // peer still pauses, so the hold starts over. One that stopped pausing is back at the
        // start once its hold ends.
        if gap >= self.floor
            && let Some(until) = self.held_until.as_mut()
            && now < *until
        {
            *until = now + self.held_for;
        }
        if gap * 2 > self.current {
            self.raise(gap * 2, now);
        }
    }

    /// A stamped ping was answered after `rtt`. A host at load 80 answers its pings seconds
    /// late, and so does a link from a loaded Mac whose ssh tunnel waits for a CPU: the round
    /// trip, smoothed (RFC 6298: 7/8 of the last estimate, its deviation 3/4), sets how long a
    /// request's probe waits ([`Self::probe_wait`]), and the budget is kept at twice its
    /// retransmit timeout. cosmic-gray, 2026-11-22, load 80 to 100: 788 links dropped in 3 h,
    /// 295 by a probe after 2 s on a link silent 2 to 5 s, 493 for 6 to 19 s of silence.
    pub fn answered_in(&mut self, rtt: Duration, now: tokio::time::Instant) {
        match self.srtt {
            None => {
                self.srtt = Some(rtt);
                self.rttvar = rtt / 2;
            }
            Some(srtt) => {
                let deviation = srtt.abs_diff(rtt);
                self.rttvar = (self.rttvar * 3 + deviation) / 4;
                self.srtt = Some((srtt * 7 + rtt) / 8);
            }
        }
        self.raise(self.rto() * 2, now);
    }

    /// The retransmit timeout of the measured round trip: its smoothed value and four times its
    /// deviation. Zero before any pong.
    pub fn rto(&self) -> Duration {
        self.srtt.map_or(Duration::ZERO, |srtt| srtt + self.rttvar * 4)
    }

    /// How long a request's probe on a silent link waits for an answer: `floor`
    /// (`NETWORK_PROBE`, a dead network found in 2 s), or this peer's measured retransmit
    /// timeout when it answers later than that, never past the silence budget.
    pub fn probe_wait(&self, floor: Duration) -> Duration {
        if self.fixed {
            return floor;
        }
        floor.max(self.rto()).min(self.current.max(floor))
    }

    /// The link is dropped for silence; `frames` is [`super::frames_heard`] now.
    pub fn dropped(&mut self, now: tokio::time::Instant, frames: u64) {
        self.dropped_at = Some(now);
        self.frames_at_drop = Some(frames);
    }

    /// A dial opened no path, or was started over (a client asked while it was still
    /// connecting), and `frames` is [`super::frames_heard`] now: the network was gone unless another
    /// link heard a frame since this one dropped. Not a link that opened and then dropped in its
    /// handshake, which a slow peer does too.
    pub fn dial_struggled(&mut self, frames: u64) {
        let heard_elsewhere = self.frames_at_drop.is_some_and(|at| frames > at);
        self.struggled |= !heard_elsewhere;
    }

    /// The link is dropped because a request on it got no answer within `NETWORK_PROBE`;
    /// `frames` is [`super::frames_heard`] now.
    pub fn probe_dropped(&mut self, frames: u64) {
        self.probe_dropped = true;
        self.frames_at_drop = Some(frames);
    }

    /// Whether a request on a silent link may check it at once (`NETWORK_PROBE`) rather than wait
    /// out the budget: not for a peer that proved slow, nor with a fixed budget.
    pub fn may_probe(&self) -> bool {
        !self.fixed && !self.slow_proven
    }

    /// A new link's WebSocket opened: the peer's daemon answers.
    pub fn opened(&mut self, now: tokio::time::Instant) {
        let struggled = std::mem::take(&mut self.struggled);
        self.frames_at_drop = None;
        let probed = std::mem::take(&mut self.probe_dropped);
        let dropped = self.dropped_at.take();
        if struggled {
            // The network was gone: what the last links taught does not carry into the next drop.
            // What an earlier drop proved of this peer does (`keep`): that one opened straight
            // back with the network up.
            self.current = self.floor.max(self.kept(now));
            self.moved_at = (self.current > self.floor).then_some(now);
            self.longest = Duration::ZERO;
            self.slow_proven = false;
            // A new route: its round trip is measured again.
            self.srtt = None;
            self.rttvar = Duration::ZERO;
            return;
        }
        if probed {
            self.slow_proven = true;
            self.raise((self.current * 2).max(Self::SLOW_PEER), now);
            self.keep(now);
        } else if dropped.is_some_and(|at| now.saturating_duration_since(at) <= self.reopen) {
            self.raise((self.current * 2).max(Self::SLOW_PEER), now);
            self.keep(now);
        }
    }

    /// A link dropped for silence opened straight back: the budget it has now is kept, the steps
    /// down ([`Self::settle`]) stopping at it for `HOLD`, and for `HOLD` again after each pause
    /// it covers ([`Self::answered_after`]). A drop inside a hold was one the kept budget did
    /// not cover, so that hold is twice as long (to `HOLD_CAP`) at the doubled budget.
    fn keep(&mut self, now: tokio::time::Instant) {
        if self.fixed || self.hold.is_zero() {
            return;
        }
        let again = self.held_until.is_some_and(|until| now < until);
        self.held_for = if again { (self.held_for * 2).min(Self::HOLD_CAP) } else { self.hold };
        self.held = self.current;
        self.held_until = Some(now + self.held_for);
        // The hold ends at a settle step, which runs only for a budget that moved.
        if self.moved_at.is_none() {
            self.moved_at = Some(now);
        }
    }

    /// The budget a hold keeps at `now`: zero with none, and from when it ends.
    fn kept(&mut self, now: tokio::time::Instant) -> Duration {
        match self.held_until {
            Some(until) if now < until => self.held,
            Some(_) => {
                self.held_until = None;
                self.held = Duration::ZERO;
                Duration::ZERO
            }
            None => Duration::ZERO,
        }
    }

    /// The budget kept now and for how much longer (`_acpmux/peers`, tests).
    pub fn held(&self, now: tokio::time::Instant) -> Option<(Duration, Duration)> {
        let until = self.held_until.filter(|until| now < *until)?;
        Some((self.held, until.saturating_duration_since(now)))
    }

    /// A ping interval passed on a link that is up: after `stable_after` with no late answer,
    /// the budget comes down a step.
    pub fn settle(&mut self, now: tokio::time::Instant) {
        let Some(at) = self.moved_at else { return };
        if now.saturating_duration_since(at) < self.stable_after {
            return;
        }
        // Nor under twice the measured round trip's timeout: a peer that still answers late
        // keeps the room it needs (`answered_in`). Nor under what a drop taught, while that is
        // kept (`keep`).
        let kept = self.kept(now);
        self.current = (self.current / 2)
            .max(self.longest * 2)
            .max(self.rto() * 2)
            .max(kept)
            .max(self.floor)
            .min(self.cap);
        self.moved_at = (self.current > self.floor).then_some(now);
        self.longest = Duration::ZERO;
        if self.moved_at.is_none() {
            self.slow_proven = false;
        }
    }
}
