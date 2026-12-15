//! A delay-based window for a bulk TCP connection (Vegas, LEDBAT and Copa's
//! idea), so bulk never fills the bottleneck queue.
//!
//! A FIFO in the path (an LTE cell's buffer, a home router) holds whatever
//! the sender puts in flight past the path's bandwidth-delay product.
//! smoltcp's loss-based congestion control only backs off once that queue
//! overflows, so a bulk transfer keeps it full, and every packet behind it,
//! a keystroke's echo included, waits the whole queue (about 250 ms on the
//! lte profile). Priority in the pacer cannot help: the packets are already
//! queued past it.
//!
//! The window here caps the bytes a connection has on the wire (sent and
//! not acknowledged), from the round-trip times of its own segments:
//!
//! - Every fresh segment's departure is kept; an ACK gives one sample per
//!   segment it covers (the newest one's), so samples come per ACK, not per
//!   round trip. A retransmission clears them (Karn).
//! - The base delay is the minimum sample over the last few minutes
//!   (LEDBAT's base history: [`BASE_BUCKETS`] minutes in one-minute
//!   buckets), so a standing queue cannot raise it within one. A route
//!   change the carrier reports starts the history and the window over
//!   ([`DelayWindow::path_changed`]); one it does not report is followed
//!   within minutes.
//! - The window is set about once every two round trips. A round's samples
//!   are only those of segments sent after the last change (the ACKs of
//!   segments already in flight describe the old window); it ends one round
//!   trip after the first of them is back. From the round's smallest
//!   sample `rtt` (the least noisy: delayed ACKs and jitter only add), the
//!   window becomes `window * (base + TARGET) / rtt`: with a standing queue
//!   the throughput is `window / rtt`, so the new window holds the
//!   bandwidth-delay product plus [`TARGET`] of queue; with no queue it grows
//!   by `TARGET / base`. Each change is at most a factor of two either way.
//! - Slow start doubles the window each measured round while the queueing
//!   delay stays under half the target, but never past what the round's
//!   ACKs show the path carries: the window leaves paced at twice its
//!   rate, so once it is past half the path's product the ACKs come back
//!   at the bottleneck's rate, and `rate * (base + TARGET)` is the window
//!   the path holds. Doubling blind past it put up to a whole product in
//!   the queue (a 60 to 110 ms keystroke-echo spike on lte, one per
//!   transfer) before the first late sample could show it. A round still
//!   grows the window by at least [`SLOW_START_MIN_GROWTH`], so a low rate
//!   reading cannot stall slow start. It ends as soon as the last
//!   [`RECENT_SAMPLES`] samples all show more than the target (cutting the
//!   window as above from the smallest, by up to four times). After it,
//!   the same samples past [`OVERSHOOT`] targets cut the window at once.
//! - On a slow path the target is at least two segments' time at the
//!   window's rate: one segment alone queues longer than [`TARGET`].
//! - A connection that did not use its window in a round (application
//!   limited) does not grow it.
//! - The window holds fresh data only: the pacer queues a resent segment
//!   ahead of the fresh ones, which may wait for the ACK it brings.
//!
//! The backlog the window holds back waits in the pacer, behind every
//! interactive connection and datagram, instead of in the path's queue.
//! Nothing changes on the wire.

use std::collections::VecDeque;
use std::sync::OnceLock;
use std::time::Duration;

use tokio::time::Instant;

/// Queueing delay the window aims to add over the base delay.
pub(crate) const TARGET: Duration = Duration::from_millis(5);
/// The smallest window: four full-size segments.
const MIN_WINDOW: u32 = 4 * SEGMENT;
/// The window before the first round is measured.
const INITIAL_WINDOW: u32 = 32 * SEGMENT;
/// Consecutive samples that must all show a queue before it cuts the window
/// mid-round.
const RECENT_SAMPLES: usize = 8;
/// Past slow start, a queue this many targets deep cuts the window at once,
/// without waiting for the round's end.
const OVERSHOOT: u32 = 4;
/// A full-size segment.
const SEGMENT: u32 = 1200;
/// Acknowledged bytes one delivery-rate sample spans at least: several
/// segments, so delayed and jittered ACKs average out. A sample also spans
/// a quarter of the window: ACKs a busy receiver or a radio bunches read
/// faster than the path over a few segments.
const RATE_SPAN: u32 = 8 * SEGMENT;
/// The least a slow-start round grows the window by, whatever the
/// delivery rate reads.
const SLOW_START_MIN_GROWTH: f64 = 1.25;
/// Departures kept for samples; past this, segments go unsampled.
const MAX_DEPARTURES: usize = 4096;
/// Minutes of base-delay history (RFC 6817's BASE_HISTORY).
const BASE_BUCKETS: usize = 10;
const BUCKET: Duration = Duration::from_secs(60);
/// Measured rounds in a row, past slow start, that may show a queue over the target before it
/// is taken for the path's own delay ([`DelayWindow::stuck`]).
const REBASE_ROUNDS: u32 = 6;

/// Segments sent again within one round trip from which they are taken for a queue that
/// overflows, not a link that loses: at a hundred segments a second a link losing one in a
/// hundred resends one about every three round trips, a full drop-tail queue a dozen a round
/// trip.
const OVERFLOW_RESENDS: u32 = 4;
/// Resends cut the window no further than this: ten segments, the flight the pacer's rate is
/// floored at (`MIN_FLIGHT` in `pacing`). Under it the window no longer sets the rate, so a cut
/// would slow nothing and only lengthen the way back.
const RESEND_CUT_FLOOR: u32 = 10 * SEGMENT;

/// Whether bulk connections are held to a delay-based window:
/// `CMUX_WG_DELAY_WINDOW=off` turns it off (to compare), read once.
pub(crate) fn enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| {
        std::env::var("CMUX_WG_DELAY_WINDOW").map_or(true, |value| value != "off" && value != "0")
    })
}

/// `a` is after `b` in sequence space.
fn after(a: u32, b: u32) -> bool {
    (a.wrapping_sub(b) as i32) > 0
}

/// The round being measured: samples of segments sent from `since` (the
/// last change) on; once the first of them is back, the round runs until the
/// ACK passes `until`, what had been sent by then.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Round {
    since: Instant,
    until: Option<u32>,
}

#[derive(Debug)]
pub(crate) struct DelayWindow {
    /// Bytes the connection may have on the wire.
    window: u32,
    slow_start: bool,
    /// Sequence end and departure of fresh segments not yet acknowledged.
    departures: VecDeque<(u32, Instant)>,
    /// Minimum sample per minute, newest last.
    base: VecDeque<(Instant, Duration)>,
    round: Option<Round>,
    /// Smallest sample of the round being measured.
    round_min: Option<Duration>,
    /// The last [`RECENT_SAMPLES`] samples.
    recent: VecDeque<Duration>,
    /// A round has been measured: the first window leaves unpaced (the
    /// pacer has no round trip yet), so its queue is its own burst's.
    measured: bool,
    /// Largest wire flight seen in the round being measured.
    round_flight: u32,
    /// Recent ACKs (arrival, number), oldest first, spanning about
    /// [`RATE_SPAN`] bytes: the delivery rate's window.
    ack_times: VecDeque<(Instant, u32)>,
    /// Largest delivery rate (bytes a second) of the round being measured.
    round_rate: f64,
    /// Rounds in a row, past slow start, that showed a queue over the target, and the smallest
    /// round trip among them ([`Self::stuck`]).
    stuck: (u32, Option<Duration>),
    /// The first segment sent again within the last round trip, and how many since
    /// ([`OVERFLOW_RESENDS`]).
    resends: Option<(Instant, u32)>,
    /// Resends cut the window, and the peer has not yet acknowledged what had been sent by
    /// then: one loss is sent again as many segments (go-back-N), which are one overflow, so
    /// the window is cut once for them.
    resend_cut: Option<u32>,
    /// The highest sequence end sent.
    sent_max: Option<u32>,
}

impl Default for DelayWindow {
    fn default() -> Self {
        Self {
            window: INITIAL_WINDOW,
            slow_start: true,
            departures: VecDeque::new(),
            base: VecDeque::new(),
            round: None,
            round_min: None,
            recent: VecDeque::new(),
            measured: false,
            round_flight: 0,
            ack_times: VecDeque::new(),
            round_rate: 0.0,
            stuck: (0, None),
            resends: None,
            resend_cut: None,
            sent_max: None,
        }
    }
}

impl DelayWindow {
    /// The bytes of fresh data allowed on the wire, or `None` when off.
    pub(crate) fn window(&self) -> Option<u32> {
        enabled().then_some(self.window)
    }

    /// The base delay: the smallest sample of the history.
    pub(crate) fn base(&self) -> Option<Duration> {
        self.base.iter().map(|(_, min)| *min).min()
    }

    /// A fresh segment ending at `end` left at `now`, with `flight` bytes on
    /// the wire after it.
    pub(crate) fn departed(&mut self, end: u32, flight: u32, now: Instant) {
        if self.departures.len() < MAX_DEPARTURES {
            self.departures.push_back((end, now));
        }
        self.round_flight = self.round_flight.max(flight);
        if self.sent_max.is_none_or(|max| after(end, max)) {
            self.sent_max = Some(end);
        }
        if self.round.is_none() {
            self.round = Some(Round { since: now, until: None });
        }
    }

    /// The tunnel began sending repair data: from now on each datagram of this connection
    /// puts `overhead` datagrams on the link (its parity leaves beside it, outside this
    /// window). The window was sized for the data alone, so kept it would put that many times
    /// the path's product on the wire at once: in the sim (1.5 Mbit/s, a queue of 16), repair
    /// turning on mid-upload overflowed the queue 438 times and a 2.9 MB upload took 37.5 s
    /// against 19 s with repair off (`tests/ultra_turn_on.rs`). The window shrinks by that
    /// factor, and measures afresh: the samples on their way back saw the old load.
    pub(crate) fn repair_began(&mut self, overhead: f64, now: Instant) {
        if overhead <= 1.0 {
            return;
        }
        self.window = ((f64::from(self.window) / overhead) as u32).max(MIN_WINDOW);
        self.recent.clear();
        if self.round.is_some() {
            self.new_round(now);
        }
    }

    /// TCP sends old sequence space again, at `now`.
    ///
    /// The samples go (Karn). So a queue that overflows blinds the window that fills it: each
    /// drop is sent again, each resend clears the samples, and no round is ever measured (in
    /// the sim, repair always on through a queue of 8 dropped over a thousand datagrams and a
    /// 2.9 MB upload took 45 s or more against 18.6 s). [`OVERFLOW_RESENDS`] resends within one
    /// round trip are therefore read as the overflow they are: the window halves, no further
    /// than [`RESEND_CUT_FLOOR`], and slow start is over. Once for everything sent by then: a
    /// single loss the stack answers by sending a whole flight again is one overflow, not one
    /// a round trip.
    pub(crate) fn resent(&mut self, now: Instant) {
        // Karn: an ACK after a resend may be for either copy.
        self.departures.clear();
        self.round_min = None;
        self.recent.clear();
        self.round = self.round.map(|round| Round { until: None, ..round });
        let Some(base) = self.base() else { return };
        let within = |since: Instant| now.saturating_duration_since(since) < base;
        let count = match self.resends {
            Some((since, count)) if within(since) => count + 1,
            _ => {
                self.resends = Some((now, 0));
                1
            }
        };
        self.resends = self.resends.map(|(since, _)| (since, count));
        if count < OVERFLOW_RESENDS || self.resend_cut.is_some() {
            return;
        }
        if self.window > RESEND_CUT_FLOOR {
            self.window = (self.window / 2).max(RESEND_CUT_FLOOR);
        }
        self.slow_start = false;
        self.resends = None;
        self.resend_cut = self.sent_max;
        self.new_round(now);
    }

    /// The ACK moved to `ack` at `now`; `snd_max` is the highest sequence end
    /// sent.
    pub(crate) fn acked(&mut self, ack: u32, snd_max: u32, now: Instant) {
        if self.resend_cut.is_some_and(|mark| !after(mark, ack)) {
            self.resend_cut = None;
        }
        self.note_rate(ack, now);
        let mut newest = None;
        while let Some(&(end, departed)) = self.departures.front() {
            if after(end, ack) {
                break;
            }
            self.departures.pop_front();
            newest = Some(departed);
        }
        let Some(round) = self.round.as_mut() else { return };
        if let Some(departed) = newest {
            let sample = now.saturating_duration_since(departed);
            if departed >= round.since {
                self.round_min = Some(self.round_min.map_or(sample, |min| min.min(sample)));
                round.until.get_or_insert(snd_max);
            }
            self.note_base(sample, now);
            if self.measured && self.queue_standing(sample) {
                return self.cut(now);
            }
        }
        let Some(round) = self.round else { return };
        if round.until.is_some_and(|until| !after(until, ack))
            && let Some(rtt) = self.round_min.take()
        {
            self.measured = true;
            self.adjust(rtt);
            self.new_round(now);
        }
    }

    /// Measure afresh from `now`: what was sent before saw the old window.
    fn new_round(&mut self, now: Instant) {
        self.round = Some(Round { since: now, until: None });
        self.round_min = None;
        self.round_flight = 0;
        self.round_rate = 0.0;
    }

    /// The ACK moved to `ack` at `now`: one delivery-rate sample over the
    /// last [`RATE_SPAN`] (or a quarter window) of acknowledged bytes.
    fn note_rate(&mut self, ack: u32, now: Instant) {
        let span = RATE_SPAN.max(self.window / 4);
        if self.ack_times.back().is_some_and(|&(_, last)| !after(ack, last)) {
            return;
        }
        self.ack_times.push_back((now, ack));
        // Keep the newest entry that is still a whole span behind.
        while self.ack_times.get(1).is_some_and(|&(_, next)| ack.wrapping_sub(next) >= span) {
            self.ack_times.pop_front();
        }
        let Some(&(since, from)) = self.ack_times.front() else { return };
        let bytes = ack.wrapping_sub(from);
        let elapsed = now.saturating_duration_since(since).as_secs_f64();
        if bytes >= span && elapsed > 0.0 {
            self.round_rate = self.round_rate.max(f64::from(bytes) / elapsed);
        }
    }

    /// Whether the last [`RECENT_SAMPLES`] samples all show a queue past
    /// the target (in slow start) or past [`OVERSHOOT`] targets (after it).
    /// A round's minimum misses a queue a grown window builds within the
    /// round, and by the round's end that queue is a whole window deep.
    /// Several samples, so one burst's own queue does not count.
    fn queue_standing(&mut self, sample: Duration) -> bool {
        if self.recent.len() == RECENT_SAMPLES {
            self.recent.pop_front();
        }
        self.recent.push_back(sample);
        let Some(base) = self.base() else { return false };
        let limit = if self.slow_start { self.target() } else { self.target() * OVERSHOOT };
        self.recent.len() == RECENT_SAMPLES
            && self.recent.iter().all(|sample| sample.saturating_sub(base) > limit)
    }

    /// Cut the window now (leaving slow start) by the queue the recent
    /// samples show, as a round would but by up to four times: the window
    /// may have overshot by more than two.
    fn cut(&mut self, now: Instant) {
        self.slow_start = false;
        if let (Some(base), Some(&rtt)) = (self.base(), self.recent.iter().min()) {
            let window = f64::from(self.window);
            let scaled =
                window * (base + self.target()).as_secs_f64() / rtt.as_secs_f64().max(1e-6);
            self.window = (scaled.clamp(window / 4.0, window) as u32).max(MIN_WINDOW);
            self.stuck(rtt);
        }
        self.recent.clear();
        self.new_round(now);
    }

    /// A round past slow start (or a cut inside one) showed a queue over the target at `rtt`,
    /// and the window was cut for it. A queue this connection's window built drains as the
    /// window shrinks. One that is still there after [`REBASE_ROUNDS`] such rounds in a row is
    /// not: the path's own delay grew and nobody reported a route change (a phone that went
    /// from Wi-Fi to cellular on one tunnel, a path shaped after the connection opened).
    /// Against the old base the window then sat at its floor, four to six segments a round
    /// trip on an empty path, until the history forgot the short path minutes later (a 2.9 MB
    /// upload: 352 s instead of 25 s). The smallest round trip of those rounds becomes the
    /// base and the window grows again as a new connection's does. A shorter sample later
    /// lowers the base as always.
    fn stuck(&mut self, rtt: Duration) {
        let (rounds, least) = self.stuck;
        let least = least.map_or(rtt, |least| least.min(rtt));
        if rounds + 1 < REBASE_ROUNDS {
            self.stuck = (rounds + 1, Some(least));
            return;
        }
        self.stuck = (0, None);
        if let Some(&(at, _)) = self.base.back() {
            self.base.clear();
            self.base.push_back((at, least));
            self.slow_start = true;
        }
    }

    /// The queueing delay to aim at: [`TARGET`], or two full-size segments'
    /// time at the window's rate where that is longer (on a slow path one
    /// segment alone queues past [`TARGET`], so it could never be met).
    fn target(&self) -> Duration {
        let Some(base) = self.base() else { return TARGET };
        let rate = f64::from(self.window.max(1)) / base.as_secs_f64().max(1e-6);
        TARGET.max(Duration::from_secs_f64(f64::from(2 * SEGMENT) / rate))
    }

    /// A new connection on the same 4-tuple: same path, so the base stays.
    pub(crate) fn restart(&mut self) {
        let base = std::mem::take(&mut self.base);
        *self = Self { base, ..Self::default() };
    }

    /// The tunnel moved to another route: the base delay was the old
    /// route's. Kept, a move from a short route to a longer
    /// one (Wi-Fi to a relay or a cell network: 2 ms to 40 ms) read every
    /// sample as a standing queue of the difference, and the window sat at
    /// [`MIN_WINDOW`] until the history forgot the short route, minutes
    /// later: four segments a round trip, a tenth of a megabit on a route
    /// that carried a hundred times that. The window starts over as a new
    /// connection's does, so one sized for the old route (megabytes on a
    /// LAN) is not put on the new one either.
    pub(crate) fn path_changed(&mut self) {
        *self = Self::default();
    }

    fn note_base(&mut self, sample: Duration, now: Instant) {
        match self.base.back_mut() {
            Some((start, min)) if now.saturating_duration_since(*start) < BUCKET => {
                *min = (*min).min(sample);
            }
            _ => {
                self.base.push_back((now, sample));
                if self.base.len() > BASE_BUCKETS {
                    self.base.pop_front();
                }
            }
        }
    }

    /// Set the window from a measured round's smallest sample.
    fn adjust(&mut self, rtt: Duration) {
        let Some(base) = self.base() else { return };
        let queueing = rtt.saturating_sub(base);
        // Application limited: the window did not bound the round, so the
        // round says nothing about it (another flow's queue included).
        if self.round_flight.saturating_mul(2) < self.window {
            return;
        }
        let window = f64::from(self.window);
        let next = if self.slow_start && queueing < self.target() / 2 {
            // The window the path holds at the rate the round's ACKs came
            // back at (none measured: no cap).
            let holds = if self.round_rate > 0.0 {
                self.round_rate * (base + self.target()).as_secs_f64()
            } else {
                f64::INFINITY
            };
            (window * 2.0).min(holds.max(window * SLOW_START_MIN_GROWTH))
        } else {
            self.slow_start = false;
            let scaled =
                window * (base + self.target()).as_secs_f64() / rtt.as_secs_f64().max(1e-6);
            scaled.clamp(window / 2.0, window * 2.0)
        };
        self.window = (next as u32).max(MIN_WINDOW);
        // At the floor the window cannot shrink for a queue any further, and a round's first
        // segment meets no queue of this connection's four: half the target says as much
        // there. (An excess of exactly the floor's target, half the base, would otherwise
        // hover at the limit and never count six rounds in a row.)
        let limit = if self.window == MIN_WINDOW { self.target() / 2 } else { self.target() };
        if queueing > limit {
            self.stuck(rtt);
        } else {
            self.stuck = (0, None);
        }
    }
}

#[cfg(test)]
#[path = "delay_window_tests.rs"]
mod tests;
