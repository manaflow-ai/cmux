//! What a link could carry and what waited behind what, as windows
//! (cmux-next-ios/docs/OBSERVABILITY.md "Bandwidth"). Both ends run the same
//! code: the phone through `cmux-mobile-link-ffi`, the Mac's phone host
//! directly, each for its own sending direction, so a query can set the two
//! beside each other.
//!
//! **Cost.** The link's send and receive paths add to atomics only
//! ([`WireCounters::on_write`] once per flushed batch; the lane counters of
//! [`crate::link::LaneStats`]). Nothing is recorded per frame or per packet.
//! Whoever wants windows reads the totals once a second
//! ([`crate::Link::bandwidth_reading`]) and gives them to [`Windows::tick`],
//! which keeps one small accumulator and closes a [`Window`] every
//! [`WINDOW_SLOTS`] seconds while the link carries something, and every
//! [`IDLE_WINDOW_SLOTS`] seconds while it does not.
//!
//! **Throughput.** A rate is bytes over the time the writer spent putting
//! them on the wire (feed to flush), never bytes over wall time: an idle link
//! is not a slow link. Only a second in which the writer was held for at
//! least [`SATURATED`] counts as a sample of what the path carries
//! (`tx_kbps_p50`, `tx_kbps_peak`, and `tx_kbps`: those seconds' bytes over
//! their wire time, so a write that was held for five seconds weighs five
//! seconds); a burst the transport's own buffer
//! swallowed at once says nothing about the path and is left out. With no
//! such second the window has no estimate, only what was seen
//! (`tx_kbps_seen`, `rx_kbps_peak`: lower bounds). The receiving direction is
//! estimated by the peer's own windows.
//!
//! **Verdict.** One fixed word per window ([`Verdict`]), decided here from
//! the numbers of the window, so a query can count them.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use tokio::time::Instant;

use crate::link::LaneStats;

/// A window while the link carries something, in one-second slots.
pub const WINDOW_SLOTS: u32 = 10;
/// A window while it carries nothing.
pub const IDLE_WINDOW_SLOTS: u32 = 300;
/// Wire time in one second that makes the second a sample of the path's rate.
pub const SATURATED: Duration = Duration::from_millis(500);
/// A tick later than this after the one before is a gap (the process slept):
/// its bytes count, its rates do not.
pub const GAP: Duration = Duration::from_secs(3);
/// A window that moved fewer bytes than this, with nothing queued, is idle.
pub const IDLE_BYTES: u64 = 2 * 1024;
/// A second that received at least this much counts toward `rx_kbps_p50`.
pub const RX_ACTIVE_BYTES: u64 = 8 * 1024;
/// A lane whose oldest queued frame waited this long waited behind something.
pub const QUEUE_WAIT_MS: u64 = 250;
/// A lane's own backlog this old, or senders held this long, is the link.
pub const BACKLOG_MS: u64 = 1_000;
pub const BLOCKED_MS: u64 = 500;
/// Saturated seconds in a window that make it link-limited.
pub const SATURATED_SLOTS: u32 = 3;
/// The other lane must have sent at least this much, and twice the waiting
/// lane's bytes, to be what the waiting lane waited behind.
pub const BEHIND_BYTES: u64 = 64 * 1024;
/// Echo time beyond the round trip that says the peer was slow to answer.
pub const PEER_WAIT_MS: u32 = 300;
/// Round trips kept between two readings.
const RTT_SAMPLES: usize = 64;

#[derive(Debug, Default)]
struct Rtt {
    count: u64,
    /// RFC 6298: the smoothed round trip and its mean deviation (ms).
    srtt: f64,
    var: f64,
    /// Since the last [`WireCounters::read`].
    samples: Vec<u32>,
}

/// What a link's writers and its pings feed. Atomics on the write path; the
/// round trips (one per keepalive) take a lock.
#[derive(Debug, Default)]
pub struct WireCounters {
    bytes: AtomicU64,
    busy_us: AtomicU64,
    rtt: Mutex<Rtt>,
}

/// [`WireCounters`] at one moment: totals since the link opened, and the
/// round trips since the read before (one reader).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct WireReading {
    /// Payload bytes the writers flushed, and how long they spent doing it.
    pub bytes: u64,
    pub busy: Duration,
    pub rtt_count: u64,
    pub srtt_ms: Option<u32>,
    pub rttvar_ms: Option<u32>,
    pub rtt_samples: Vec<u32>,
}

impl WireCounters {
    /// A batch of `bytes` payload bytes reached the transport `took` after
    /// its first frame was fed.
    pub fn on_write(&self, bytes: usize, took: Duration) {
        self.bytes.fetch_add(bytes as u64, Ordering::Relaxed);
        self.busy_us.fetch_add(u64::try_from(took.as_micros()).unwrap_or(u64::MAX), Ordering::Relaxed);
    }

    /// A ping was answered after `rtt`.
    #[allow(clippy::cast_precision_loss)]
    pub fn on_rtt(&self, rtt: Duration) {
        let ms = rtt.as_secs_f64() * 1000.0;
        let mut state = self.rtt.lock().unwrap_or_else(PoisonError::into_inner);
        if state.count == 0 {
            state.srtt = ms;
            state.var = ms / 2.0;
        } else {
            state.var = 0.75 * state.var + 0.25 * (state.srtt - ms).abs();
            state.srtt = 0.875 * state.srtt + 0.125 * ms;
        }
        state.count += 1;
        if state.samples.len() < RTT_SAMPLES {
            state.samples.push(u32::try_from(rtt.as_millis()).unwrap_or(u32::MAX));
        }
    }

    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    pub fn read(&self) -> WireReading {
        let mut state = self.rtt.lock().unwrap_or_else(PoisonError::into_inner);
        let known = state.count > 0;
        WireReading {
            bytes: self.bytes.load(Ordering::Relaxed),
            busy: Duration::from_micros(self.busy_us.load(Ordering::Relaxed)),
            rtt_count: state.count,
            srtt_ms: known.then(|| state.srtt.round() as u32),
            rttvar_ms: known.then(|| state.var.round() as u32),
            rtt_samples: std::mem::take(&mut state.samples),
        }
    }
}

/// A link's totals at one moment ([`crate::Link::bandwidth_reading`]).
#[derive(Debug, Clone)]
pub struct Reading {
    pub at: Instant,
    /// Frame bytes each way since the link opened (payload and framing).
    pub frame_bytes_out: u64,
    pub frame_bytes_in: u64,
    pub wire: WireReading,
    pub pings_sent: u64,
    pub pings_answered: u64,
    pub pings_waiting: u64,
    /// The latest keystroke-to-echo time and how many were taken.
    pub echo_ms: Option<u32>,
    pub echo_samples: u64,
    pub lanes: Vec<LaneStats>,
}

/// What limited a window, as one fixed word.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// Nothing to carry.
    Idle,
    /// The link carried what it was given and had room for more.
    AppLimited,
    /// The path: writers held on the transport, or a lane's own backlog.
    LinkLimited,
    /// Our own scheduling: a lane waited while another sent ([`Window::waited`], [`Window::behind`]).
    QueueLimited,
    /// The peer answered slowly on a link that was not held.
    PeerLimited,
}

impl Verdict {
    pub fn name(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::AppLimited => "app_limited",
            Self::LinkLimited => "link_limited",
            Self::QueueLimited => "queue_limited",
            Self::PeerLimited => "peer_limited",
        }
    }
}

/// One lane in a window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LaneWindow {
    /// `bulk`, `input`, and the lanes a newer link adds.
    pub lane: &'static str,
    pub own_stream: bool,
    pub bytes_out: u64,
    pub bytes_in: u64,
    /// The most bytes seen queued, and the oldest queue head seen (sampled once a second).
    pub queued_bytes_max: u64,
    pub queue_age_max_ms: u64,
    /// Time senders waited for room in the window (the link's flow control).
    pub blocked_ms: u64,
}

impl Window {
    /// The lanes worth a record of their own: every lane that queued or held something, and
    /// all of them when more than one moved bytes. One lane with an empty queue says nothing
    /// the window's own bytes do not.
    pub fn told_lanes(&self) -> impl Iterator<Item = &LaneWindow> {
        let moved = self.lanes.iter().filter(|lane| lane.bytes_out + lane.bytes_in > 0).count();
        self.lanes.iter().filter(move |lane| moved > 1 || lane.queued_bytes_max > 0 || lane.blocked_ms > 0)
    }
}

/// One closed window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Window {
    pub ms: u64,
    /// Frame bytes each way.
    pub bytes_out: u64,
    pub bytes_in: u64,
    /// The path's sending rate, from saturated seconds only (kilobits a second).
    /// Those seconds' bytes over their wire time.
    pub tx_kbps: Option<u64>,
    pub tx_kbps_p50: Option<u64>,
    pub tx_kbps_peak: Option<u64>,
    /// How many seconds were saturated, and the writers' wire time.
    pub tx_samples: u32,
    pub tx_busy_ms: u64,
    /// The best second each way and the median of the seconds that received
    /// [`RX_ACTIVE_BYTES`]: what was seen, a lower bound of what the path carries.
    pub tx_kbps_seen: u64,
    pub rx_kbps_peak: u64,
    pub rx_kbps_p50: Option<u64>,
    /// The smoothed round trip, its mean deviation, and the window's own samples.
    pub rtt_ms: Option<u32>,
    pub rtt_var_ms: Option<u32>,
    pub rtt_min_ms: Option<u32>,
    pub rtt_max_ms: Option<u32>,
    pub rtt_samples: u32,
    /// Pings sent in the window and those lost (sent, not answered, no longer waiting).
    pub pings: u64,
    pub lost: u64,
    /// Echo time beyond the round trip, when a keystroke was echoed in the window.
    pub peer_wait_ms: Option<u32>,
    /// Ticks that came late (the process slept): their rates were left out.
    pub gaps: u32,
    pub verdict: Verdict,
    /// `queue_limited` only: the lane that waited and the lane that was sending.
    pub waited: Option<&'static str>,
    pub behind: Option<&'static str>,
    /// Lanes that moved or queued something.
    pub lanes: Vec<LaneWindow>,
}

#[derive(Debug, Default)]
struct LaneAcc {
    bytes_out: u64,
    bytes_in: u64,
    queued_bytes_max: u64,
    queue_age_max_ms: u64,
    blocked_ms: u64,
    own_stream: bool,
}

#[derive(Debug)]
struct Acc {
    started: Instant,
    slots: u32,
    bytes_out: u64,
    bytes_in: u64,
    busy: Duration,
    /// Bytes and wire time of the saturated seconds.
    held: (u64, Duration),
    tx_rates: Vec<u64>,
    tx_seen: u64,
    rx_rates: Vec<u64>,
    rx_peak: u64,
    rtt: Vec<u32>,
    pings: u64,
    lost: u64,
    echo_ms: Option<u32>,
    gaps: u32,
    queued: bool,
    lanes: Vec<(&'static str, LaneAcc)>,
}

impl Acc {
    fn new(started: Instant) -> Self {
        Self {
            started,
            slots: 0,
            bytes_out: 0,
            bytes_in: 0,
            busy: Duration::ZERO,
            held: (0, Duration::ZERO),
            tx_rates: Vec::new(),
            tx_seen: 0,
            rx_rates: Vec::new(),
            rx_peak: 0,
            rtt: Vec::new(),
            pings: 0,
            lost: 0,
            echo_ms: None,
            gaps: 0,
            queued: false,
            lanes: Vec::new(),
        }
    }

    fn active(&self) -> bool {
        self.queued || self.bytes_out + self.bytes_in >= IDLE_BYTES
    }

    fn lane(&mut self, name: &'static str) -> &mut LaneAcc {
        if let Some(index) = self.lanes.iter().position(|(lane, _)| *lane == name) {
            return &mut self.lanes[index].1;
        }
        self.lanes.push((name, LaneAcc::default()));
        &mut self.lanes.last_mut().expect("just pushed").1
    }
}

/// Bytes over a time, as kilobits a second.
#[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn kbps(bytes: u64, over: Duration) -> u64 {
    if over.is_zero() {
        return 0;
    }
    (bytes as f64 * 8.0 / 1000.0 / over.as_secs_f64()).round() as u64
}

/// The nearest-rank median.
fn median<T: Copy + Ord>(values: &[T]) -> Option<T> {
    let mut sorted = values.to_vec();
    sorted.sort_unstable();
    sorted.get(sorted.len().checked_sub(1)? / 2).copied()
}

/// Turns one link's readings into windows. One per link and per end.
#[derive(Debug, Default)]
pub struct Windows {
    last: Option<Reading>,
    acc: Option<Acc>,
    /// The srtt of the latest reading (a window with no ping of its own still names it).
    srtt: (Option<u32>, Option<u32>),
}

impl Windows {
    pub fn new() -> Self {
        Self::default()
    }

    /// A meter for a link that opened at `opened`: its first reading counts everything the
    /// link carried since then (a link's totals start at zero when it opens), so what a launch
    /// reads before the first tick is in the first window. [`Windows::new`] instead starts at
    /// its first reading: for a meter that starts later (the timeline came on mid-link).
    pub fn since(opened: Instant) -> Self {
        let zero = Reading {
            at: opened,
            frame_bytes_out: 0,
            frame_bytes_in: 0,
            wire: WireReading::default(),
            pings_sent: 0,
            pings_answered: 0,
            pings_waiting: 0,
            echo_ms: None,
            echo_samples: 0,
            lanes: Vec::new(),
        };
        Self { last: Some(zero), acc: Some(Acc::new(opened)), srtt: (None, None) }
    }

    /// One reading, about a second after the one before. Returns the window
    /// this reading closed, if any.
    pub fn tick(&mut self, reading: Reading) -> Option<Window> {
        let Some(last) = self.last.replace(reading.clone()) else {
            self.acc = Some(Acc::new(reading.at));
            return None;
        };
        let elapsed = reading.at.saturating_duration_since(last.at);
        let gap = elapsed > GAP;
        let out = reading.frame_bytes_out.saturating_sub(last.frame_bytes_out);
        let received = reading.frame_bytes_in.saturating_sub(last.frame_bytes_in);
        let queued = reading.lanes.iter().any(|lane| lane.queued_bytes > 0);
        let slot_active = queued || out + received >= IDLE_BYTES;
        // An idle stretch ends where the traffic starts, so the window that follows is all traffic.
        let mut closed = None;
        if slot_active
            && self.acc.as_ref().is_some_and(|acc| !acc.active() && acc.slots > 0)
            && let Some(acc) = self.acc.take()
        {
            closed = Some(self.close(acc, last.at));
            self.acc = Some(Acc::new(last.at));
        }
        self.srtt = (reading.wire.srtt_ms.or(self.srtt.0), reading.wire.rttvar_ms.or(self.srtt.1));
        let acc = self.acc.get_or_insert_with(|| Acc::new(last.at));
        acc.slots += 1;
        acc.bytes_out += out;
        acc.bytes_in += received;
        acc.queued |= queued;
        let wrote = reading.wire.bytes.saturating_sub(last.wire.bytes);
        let busy = reading.wire.busy.saturating_sub(last.wire.busy);
        acc.busy += busy;
        if gap {
            acc.gaps += 1;
        } else {
            acc.tx_seen = acc.tx_seen.max(kbps(out, elapsed));
            let down = kbps(received, elapsed);
            acc.rx_peak = acc.rx_peak.max(down);
            if received >= RX_ACTIVE_BYTES {
                acc.rx_rates.push(down);
            }
            if busy >= SATURATED {
                acc.tx_rates.push(kbps(wrote, busy));
                acc.held = (acc.held.0 + wrote, acc.held.1 + busy);
            }
        }
        acc.rtt.extend_from_slice(&reading.wire.rtt_samples);
        acc.pings += reading.pings_sent.saturating_sub(last.pings_sent);
        // Sent, not answered and no longer waiting: a ping still waiting may yet be answered.
        let given_up = |reading: &Reading| {
            reading.pings_sent.saturating_sub(reading.pings_answered).saturating_sub(reading.pings_waiting)
        };
        acc.lost += given_up(&reading).saturating_sub(given_up(&last));
        if reading.echo_samples > last.echo_samples {
            acc.echo_ms = reading.echo_ms;
        }
        for lane in &reading.lanes {
            let before = last.lanes.iter().find(|other| other.lane == lane.lane);
            let slot = acc.lane(lane.lane.name());
            slot.own_stream = lane.own_stream;
            slot.bytes_out += lane.bytes_out.saturating_sub(before.map_or(0, |b| b.bytes_out));
            slot.bytes_in += lane.bytes_in.saturating_sub(before.map_or(0, |b| b.bytes_in));
            slot.blocked_ms += lane.blocked_ms.saturating_sub(before.map_or(0, |b| b.blocked_ms));
            slot.queued_bytes_max = slot.queued_bytes_max.max(lane.queued_bytes);
            slot.queue_age_max_ms = slot.queue_age_max_ms.max(lane.oldest_queued_ms.unwrap_or(0));
        }
        let due = if acc.active() { WINDOW_SLOTS } else { IDLE_WINDOW_SLOTS };
        if closed.is_none() && acc.slots >= due {
            let acc = self.acc.take().expect("the accumulator exists");
            closed = Some(self.close(acc, reading.at));
            self.acc = Some(Acc::new(reading.at));
        }
        closed
    }

    /// Closes the window in progress now (the path changed, the link ended), if it holds anything.
    pub fn flush(&mut self, now: Instant) -> Option<Window> {
        let acc = self.acc.take().filter(|acc| acc.slots > 0)?;
        self.acc = Some(Acc::new(now));
        Some(self.close(acc, now))
    }

    fn close(&self, acc: Acc, now: Instant) -> Window {
        let lanes: Vec<LaneWindow> = acc
            .lanes
            .iter()
            .filter(|(_, lane)| lane.bytes_out + lane.bytes_in + lane.queued_bytes_max + lane.blocked_ms > 0)
            .map(|(name, lane)| LaneWindow {
                lane: name,
                own_stream: lane.own_stream,
                bytes_out: lane.bytes_out,
                bytes_in: lane.bytes_in,
                queued_bytes_max: lane.queued_bytes_max,
                queue_age_max_ms: lane.queue_age_max_ms,
                blocked_ms: lane.blocked_ms,
            })
            .collect();
        let rtt_p50 = median(&acc.rtt);
        let peer_wait_ms = acc.echo_ms.map(|echo| echo.saturating_sub(rtt_p50.or(self.srtt.0).unwrap_or(0)));
        let tx_samples = u32::try_from(acc.tx_rates.len()).unwrap_or(u32::MAX);
        let (verdict, waited, behind) = verdict(&acc, &lanes, tx_samples, peer_wait_ms);
        Window {
            ms: u64::try_from(now.saturating_duration_since(acc.started).as_millis()).unwrap_or(u64::MAX),
            bytes_out: acc.bytes_out,
            bytes_in: acc.bytes_in,
            tx_kbps: (!acc.tx_rates.is_empty()).then(|| kbps(acc.held.0, acc.held.1)),
            tx_kbps_p50: median(&acc.tx_rates),
            tx_kbps_peak: acc.tx_rates.iter().copied().max(),
            tx_samples,
            tx_busy_ms: u64::try_from(acc.busy.as_millis()).unwrap_or(u64::MAX),
            tx_kbps_seen: acc.tx_seen,
            rx_kbps_peak: acc.rx_peak,
            rx_kbps_p50: median(&acc.rx_rates),
            rtt_ms: self.srtt.0,
            rtt_var_ms: self.srtt.1,
            rtt_min_ms: acc.rtt.iter().copied().min(),
            rtt_max_ms: acc.rtt.iter().copied().max(),
            rtt_samples: u32::try_from(acc.rtt.len()).unwrap_or(u32::MAX),
            pings: acc.pings,
            lost: acc.lost,
            peer_wait_ms,
            gaps: acc.gaps,
            verdict,
            waited,
            behind,
            lanes,
        }
    }
}

/// The window's verdict, in this order: idle; a lane that waited while
/// another sent; the path; a slow peer; else the link had room.
fn verdict(
    acc: &Acc,
    lanes: &[LaneWindow],
    tx_samples: u32,
    peer_wait_ms: Option<u32>,
) -> (Verdict, Option<&'static str>, Option<&'static str>) {
    if !acc.active() {
        return (Verdict::Idle, None, None);
    }
    // The lane that waited longest, and whoever sent the most meanwhile.
    if let Some(waiting) = lanes
        .iter()
        .filter(|lane| lane.queue_age_max_ms >= QUEUE_WAIT_MS)
        .max_by_key(|lane| lane.queue_age_max_ms)
        && let Some(sender) =
            lanes.iter().filter(|lane| lane.lane != waiting.lane).max_by_key(|lane| lane.bytes_out)
        && sender.bytes_out >= BEHIND_BYTES
        && sender.bytes_out >= waiting.bytes_out.saturating_mul(2)
    {
        return (Verdict::QueueLimited, Some(waiting.lane), Some(sender.lane));
    }
    let held = lanes.iter().any(|lane| lane.blocked_ms >= BLOCKED_MS || lane.queue_age_max_ms >= BACKLOG_MS);
    if tx_samples >= SATURATED_SLOTS || held {
        return (Verdict::LinkLimited, None, None);
    }
    if peer_wait_ms.is_some_and(|wait| wait >= PEER_WAIT_MS) {
        return (Verdict::PeerLimited, None, None);
    }
    (Verdict::AppLimited, None, None)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::link::Lane;

    fn lane(lane: Lane) -> LaneStats {
        LaneStats {
            lane,
            own_stream: true,
            bytes_out: 0,
            bytes_in: 0,
            queued_bytes: 0,
            queued_channels: 0,
            oldest_queued_ms: None,
            blocked_ms: 0,
        }
    }

    /// A reading `seconds` after `origin` with everything at zero.
    fn at(origin: Instant, seconds: u64) -> Reading {
        Reading {
            at: origin + Duration::from_secs(seconds),
            frame_bytes_out: 0,
            frame_bytes_in: 0,
            wire: WireReading::default(),
            pings_sent: 0,
            pings_answered: 0,
            pings_waiting: 0,
            echo_ms: None,
            echo_samples: 0,
            lanes: vec![lane(Lane::Bulk), lane(Lane::Input)],
        }
    }

    /// Feeds `seconds` readings built by `each` (given the second, 1-based) and returns every window.
    fn run(seconds: u64, mut each: impl FnMut(u64, &mut Reading)) -> Vec<Window> {
        let origin = Instant::now();
        let mut windows = Windows::new();
        let mut closed = Vec::new();
        closed.extend(windows.tick(at(origin, 0)));
        for second in 1..=seconds {
            let mut reading = at(origin, second);
            each(second, &mut reading);
            closed.extend(windows.tick(reading));
        }
        closed
    }

    /// The phone's sampler first reads a link some seconds after it opened, and a launch's list
    /// read is over by then: 3,022,054 bytes in on the pair, of which the windows told 40,254.
    #[tokio::test(start_paused = true)]
    async fn a_meter_started_at_link_up_counts_what_the_link_carried_before_its_first_reading() {
        let origin = Instant::now();
        let mut windows = Windows::since(origin);
        let mut closed = Vec::new();
        // The first reading comes five seconds in; the launch's read is already in the totals.
        for second in 5..=14 {
            let mut reading = at(origin, second);
            reading.frame_bytes_in = 3_000_000 + second * 100;
            reading.frame_bytes_out = 40_000;
            reading.lanes[0].bytes_in = 3_000_000 + second * 100;
            reading.lanes[0].bytes_out = 40_000;
            closed.extend(windows.tick(reading));
        }
        assert_eq!(closed.len(), 1, "one window of ten readings");
        let window = &closed[0];
        assert_eq!((window.bytes_in, window.bytes_out), (3_001_400, 40_000));
        assert_eq!(window.ms, 14_000, "the window starts where the link opened");
        let bulk = window.lanes.iter().find(|lane| lane.lane == "bulk").expect("the bulk lane moved bytes");
        assert_eq!((bulk.bytes_in, bulk.bytes_out), (3_001_400, 40_000));
        // Five seconds between link up and the first reading: its bytes count, its rate does not.
        assert_eq!(window.gaps, 1);
        assert!(
            window.rx_kbps_peak < 10,
            "no rate is made of the late first reading: {}",
            window.rx_kbps_peak
        );
    }

    /// A meter that starts mid-link (the timeline came on) tells nothing from before it started.
    #[tokio::test(start_paused = true)]
    async fn a_meter_started_later_counts_from_its_first_reading() {
        let origin = Instant::now();
        let mut windows = Windows::new();
        let mut closed = Vec::new();
        for second in 60..=70 {
            let mut reading = at(origin, second);
            reading.frame_bytes_in = 3_000_000 + (second - 60) * 10_000;
            reading.lanes[0].bytes_in = reading.frame_bytes_in;
            closed.extend(windows.tick(reading));
        }
        assert_eq!(closed.len(), 1);
        assert_eq!((closed[0].bytes_in, closed[0].ms, closed[0].gaps), (100_000, 10_000, 0));
    }

    #[tokio::test(start_paused = true)]
    async fn a_held_writer_reads_as_the_paths_rate_and_an_idle_link_as_idle() {
        // 125 000 bytes a second (1 Mbit/s), the writer on the wire the whole second.
        let windows = run(10, |second, reading| {
            reading.frame_bytes_out = second * 125_000;
            reading.wire.bytes = second * 125_000;
            reading.wire.busy = Duration::from_secs(second);
            reading.lanes[0].bytes_out = second * 125_000;
        });
        assert_eq!(windows.len(), 1);
        let window = &windows[0];
        assert_eq!(
            (window.tx_kbps_p50, window.tx_kbps_peak, window.tx_samples),
            (Some(1000), Some(1000), 10)
        );
        assert_eq!((window.ms, window.bytes_out, window.tx_busy_ms), (10_000, 1_250_000, 10_000));
        assert_eq!(window.verdict, Verdict::LinkLimited);
        // Nothing for five minutes: one idle window, no estimate, and no rate that reads as slow.
        let idle = run(u64::from(IDLE_WINDOW_SLOTS), |_, _| {});
        assert_eq!(idle.len(), 1);
        assert_eq!((idle[0].verdict, idle[0].tx_kbps_p50, idle[0].tx_kbps_seen), (Verdict::Idle, None, 0));
        assert_eq!(idle[0].ms, u64::from(IDLE_WINDOW_SLOTS) * 1000);
    }

    #[tokio::test(start_paused = true)]
    async fn a_burst_the_buffer_swallowed_is_no_estimate() {
        // 64 KB a second written in 2 ms each: the link had room; it says what was seen, not what the path carries.
        let windows = run(10, |second, reading| {
            reading.frame_bytes_out = second * 64_000;
            reading.wire.bytes = second * 64_000;
            reading.wire.busy = Duration::from_millis(second * 2);
            reading.lanes[0].bytes_out = second * 64_000;
        });
        let window = &windows[0];
        assert_eq!((window.tx_kbps_p50, window.tx_samples, window.tx_kbps_seen), (None, 0, 512));
        assert_eq!(window.tx_kbps, None);
        assert_eq!(window.verdict, Verdict::AppLimited);
    }

    #[tokio::test(start_paused = true)]
    async fn traffic_after_an_idle_stretch_starts_its_own_window() {
        let windows = run(30, |second, reading| {
            let busy = second.saturating_sub(20);
            reading.frame_bytes_in = busy * 50_000;
            reading.lanes[0].bytes_in = busy * 50_000;
        });
        // 20 idle seconds close when the traffic starts; the next 10 are one window of traffic.
        assert_eq!(windows.len(), 2);
        assert_eq!((windows[0].verdict, windows[0].ms), (Verdict::Idle, 20_000));
        assert_eq!(
            (windows[1].verdict, windows[1].ms, windows[1].bytes_in),
            (Verdict::AppLimited, 10_000, 500_000)
        );
        assert_eq!((windows[1].rx_kbps_peak, windows[1].rx_kbps_p50), (400, Some(400)));
    }

    #[tokio::test(start_paused = true)]
    async fn a_lane_that_waits_while_another_sends_is_queue_limited_behind_it() {
        let windows = run(10, |second, reading| {
            reading.frame_bytes_out = second * 100_000;
            reading.lanes[0].bytes_out = second * 100_000;
            reading.lanes[1].queued_bytes = 400;
            reading.lanes[1].oldest_queued_ms = Some(700);
        });
        let window = &windows[0];
        assert_eq!(
            (window.verdict, window.waited, window.behind),
            (Verdict::QueueLimited, Some("input"), Some("bulk"))
        );
        let input = window.lanes.iter().find(|lane| lane.lane == "input").unwrap();
        assert_eq!((input.queue_age_max_ms, input.queued_bytes_max), (700, 400));
        // The same wait with nothing else sending is the lane's own backlog: the link.
        let alone = run(10, |_, reading| {
            reading.lanes[1].queued_bytes = 400;
            reading.lanes[1].oldest_queued_ms = Some(1_500);
        });
        assert_eq!((alone[0].verdict, alone[0].waited), (Verdict::LinkLimited, None));
    }

    #[tokio::test(start_paused = true)]
    async fn senders_held_for_room_are_the_link_and_a_slow_echo_is_the_peer() {
        let held = run(10, |second, reading| {
            reading.frame_bytes_out = second * 20_000;
            reading.lanes[0].bytes_out = second * 20_000;
            reading.lanes[0].blocked_ms = second * 100;
        });
        assert_eq!(held[0].verdict, Verdict::LinkLimited);
        assert_eq!(held[0].lanes[0].blocked_ms, 1_000);
        let slow = run(10, |second, reading| {
            reading.frame_bytes_out = second * 5_000;
            reading.frame_bytes_in = second * 5_000;
            reading.wire.srtt_ms = Some(40);
            reading.wire.rttvar_ms = Some(5);
            reading.wire.rtt_samples = vec![40];
            reading.echo_ms = Some(900);
            reading.echo_samples = second;
        });
        assert_eq!((slow[0].verdict, slow[0].peer_wait_ms), (Verdict::PeerLimited, Some(860)));
        assert_eq!(
            (slow[0].rtt_ms, slow[0].rtt_var_ms, slow[0].rtt_min_ms, slow[0].rtt_samples),
            (Some(40), Some(5), Some(40), 10)
        );
    }

    #[tokio::test(start_paused = true)]
    async fn lost_pings_are_the_ones_no_longer_waiting_and_a_late_tick_gives_no_rate() {
        let windows = run(10, |second, reading| {
            reading.frame_bytes_out = second * 10_000;
            // Every ping answered until the ninth; the ninth and tenth never are, and by the
            // tenth second neither is waiting any more.
            reading.pings_sent = second;
            reading.pings_answered = second.min(8);
            reading.pings_waiting = u64::from(second == 9);
        });
        assert_eq!((windows[0].pings, windows[0].lost), (10, 2));
        // The process slept 40 s between two ticks: the bytes count, the rate of that stretch does not.
        let origin = Instant::now();
        let mut meter = Windows::new();
        assert!(meter.tick(at(origin, 0)).is_none());
        let mut late = at(origin, 40);
        late.frame_bytes_out = 1_000_000;
        late.wire.bytes = 1_000_000;
        late.wire.busy = Duration::from_secs(39);
        assert!(meter.tick(late).is_none());
        let window = meter.flush(origin + Duration::from_secs(40)).unwrap();
        assert_eq!(
            (window.gaps, window.tx_samples, window.tx_kbps_seen, window.bytes_out),
            (1, 0, 0, 1_000_000)
        );
    }

    #[tokio::test(start_paused = true)]
    async fn a_write_held_for_seconds_weighs_those_seconds() {
        // Four seconds at 1 Mbit/s, then one write of 25 000 bytes that the path held for six
        // seconds and that finished in the tenth: the median says 1 Mbit/s, the bytes over the
        // wire time say what ten seconds really carried.
        let windows = run(10, |second, reading| {
            let (bytes, busy) = match second {
                1..=4 => (second * 125_000, second),
                5..=9 => (500_000, 4),
                _ => (525_000, 10),
            };
            reading.frame_bytes_out = bytes;
            reading.wire.bytes = bytes;
            reading.wire.busy = Duration::from_secs(busy);
            reading.lanes[0].bytes_out = bytes;
        });
        let window = &windows[0];
        assert_eq!((window.tx_samples, window.tx_kbps_p50, window.tx_kbps_peak), (5, Some(1000), Some(1000)));
        assert_eq!(window.tx_kbps, Some(420));
    }

    #[tokio::test(start_paused = true)]
    async fn one_lane_with_an_empty_queue_gets_no_record_of_its_own() {
        let alone = run(10, |second, reading| {
            reading.frame_bytes_out = second * 9_000;
            reading.lanes[0].bytes_out = second * 9_000;
        });
        assert_eq!((alone[0].lanes.len(), alone[0].told_lanes().count()), (1, 0));
        let queued = run(10, |second, reading| {
            reading.frame_bytes_out = second * 9_000;
            reading.lanes[0].bytes_out = second * 9_000;
            reading.lanes[0].queued_bytes = 4_000;
            reading.lanes[0].oldest_queued_ms = Some(40);
        });
        assert_eq!(queued[0].told_lanes().count(), 1);
        let two = run(10, |second, reading| {
            reading.lanes[0].bytes_out = second * 9_000;
            reading.lanes[1].bytes_in = second * 200;
            reading.frame_bytes_out = second * 9_000;
        });
        assert_eq!(two[0].told_lanes().count(), 2);
    }

    /// What the meters cost, printed (`cargo test -p cmux-mobile-link --release --lib bandwidth_cost -- --ignored --nocapture`).
    #[test]
    #[ignore = "a measurement, not a check"]
    fn bandwidth_cost() {
        let wire = WireCounters::default();
        let began = std::time::Instant::now();
        for _ in 0..10_000_000u32 {
            wire.on_write(std::hint::black_box(16_384), Duration::from_micros(50));
        }
        let per_write = began.elapsed().as_secs_f64() * 1e9 / 1e7;
        let runtime =
            tokio::runtime::Builder::new_current_thread().enable_time().start_paused(true).build().unwrap();
        let per_tick = runtime.block_on(async {
            let origin = Instant::now();
            let mut windows = Windows::new();
            let mut closed = 0u32;
            let began = std::time::Instant::now();
            for second in 0..1_000_000u64 {
                let mut reading = at(origin, second);
                reading.frame_bytes_out = second * 50_000;
                reading.wire.bytes = second * 50_000;
                reading.wire.busy = Duration::from_millis(second * 700);
                reading.wire.rtt_samples = vec![40];
                reading.lanes[0].bytes_out = second * 50_000;
                reading.lanes[1].bytes_in = second * 300;
                closed += u32::from(windows.tick(reading).is_some());
            }
            assert_eq!(closed, 99_999);
            began.elapsed().as_secs_f64() * 1e9 / 1e6
        });
        println!(
            "BANDWIDTH_COST on_write_ns={per_write:.1} tick_ns={per_tick:.0} (the tick includes building the reading)"
        );
    }

    #[test]
    fn round_trips_smooth_as_rfc_6298_and_are_taken_once() {
        let wire = WireCounters::default();
        assert_eq!(wire.read().srtt_ms, None);
        wire.on_rtt(Duration::from_millis(100));
        wire.on_rtt(Duration::from_millis(200));
        let reading = wire.read();
        // srtt 100 then 0.875 * 100 + 0.125 * 200; var 50 then 0.75 * 50 + 0.25 * 100.
        assert_eq!((reading.srtt_ms, reading.rttvar_ms, reading.rtt_count), (Some(113), Some(63), 2));
        assert_eq!(reading.rtt_samples, vec![100, 200]);
        assert!(wire.read().rtt_samples.is_empty());
        wire.on_write(1_000, Duration::from_millis(5));
        wire.on_write(500, Duration::from_millis(5));
        assert_eq!((wire.read().bytes, wire.read().busy), (1_500, Duration::from_millis(10)));
    }
}
