//! What a transport change should move, measured on the link itself, so a build can be compared
//! with the one before it. The app takes these ([`crate::Link::take_proof`]) and sends them with
//! its other latency records (the iPhone's `latency_window`, docs/OBSERVABILITY.md "What the link
//! lane feeds it"), and Settings → Connection shows them ([`crate::link_report`]).
//!
//! The ping round trips of an idle link say nothing about the cases that were slow: a route
//! change in the middle of output, an upload on a relayed route, a probe behind a full stream.
//! Each of those has a number here:
//!
//! - **the lane's round trip** ([`ProofMeter::on_lane_out`]): a frame out on the input lane (a
//!   keystroke's `send`) to the Mac's reply on the lane, taken only when no earlier frame was
//!   still unanswered, so a reply is never paired with the wrong key. For the person's report
//!   only: the app already records a keystroke to its output;
//! - **the main stream's round trip while it carries a transfer** ([`ProofMeter::on_busy_rtt`]):
//!   a ping queued on the main stream behind what the stream already took. It is what the
//!   transport adds to a keystroke's echo behind heavy output and to the ping beside an upload.
//!   The Mac's own queue in front of an echo is not in it: the link cannot tell which of the
//!   frames that arrive while output streams is the echo, so it does not claim to time that;
//! - **after a path change** ([`ProofMeter::begin_move`]): from the dialer reporting the new
//!   path to a pong on the main stream, which waits behind whatever the tunnel still resends;
//! - **probes** ([`ProofMeter::probe_began`]): how many the app ran, how many were late enough
//!   to ask on the input lane too, how many the lane answered while the main stream was still
//!   silent, and how many found nothing;
//! - **uploads** ([`ProofMeter::on_upload`]): the bytes the main stream took while its outbox
//!   was backed up, and for how long. Their ratio is the rate of a transfer the link, not the
//!   sender, was holding back; the best single second says little (a collapsed upload still has
//!   one good second);
//! - **the close** ([`ProofMeter::closed`]): whether a transfer was in flight and whether a
//!   probe had just failed, which is the redial a person sees as "Reconnecting" mid-upload.
//!
//! To take the second and third, a task beside the link ([`spawn`]) pings the main stream once
//! after each path change and every [`BUSY_PING_EVERY`] while the link carries a transfer. Those
//! pings are not the link's own ([`crate::Link::proof_ping`]): its ping counts, losses and round
//! trips keep their meaning.
//!
//! Every number is a count or a duration: nothing here names a device, a session, an address or
//! what the bytes were.

use std::collections::VecDeque;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use tokio::time::Instant;

/// The most samples one take keeps per series.
pub const WINDOW_SAMPLES: usize = 256;
/// The samples kept for the person's report (latest and median).
pub const RECENT: usize = 32;
/// Queued bytes in the main stream's outbox that count as a transfer waiting on the link (four
/// full frames: the sender is ahead of the stream, not the other way around).
pub const BACKLOG_BYTES: usize = 64 * 1024;
/// A lane frame out with none unanswered is timed; a lane quiet this long forgets what it was
/// owed (a reply that never came, or two replies in one frame).
pub const LANE_FORGET: Duration = Duration::from_secs(5);
/// A probe that failed this recently before the link closed is why it closed.
pub const PROBE_BEFORE_CLOSE: Duration = Duration::from_secs(5);
/// A path change's ping is given up after this, and counted at this.
pub const MOVE_MAX: Duration = Duration::from_secs(60);
/// A busy ping is given up after this.
pub const BUSY_PING_MAX: Duration = Duration::from_secs(30);
/// How often the main stream is pinged while it carries a transfer.
pub const BUSY_PING_EVERY: Duration = Duration::from_secs(2);

fn millis(duration: Duration) -> u32 {
    u32::try_from(duration.as_millis()).unwrap_or(u32::MAX)
}

/// One series of durations (ms): what the next take returns, and the last few for the person.
#[derive(Debug, Default)]
struct Series {
    window: Vec<u32>,
    recent: VecDeque<u32>,
    total: u64,
}

impl Series {
    fn push(&mut self, ms: u32) {
        if self.window.len() < WINDOW_SAMPLES {
            self.window.push(ms);
        }
        if self.recent.len() == RECENT {
            self.recent.pop_front();
        }
        self.recent.push_back(ms);
        self.total += 1;
    }

    fn take(&mut self) -> Vec<u32> {
        std::mem::take(&mut self.window)
    }

    fn read(&self) -> SeriesReading {
        SeriesReading {
            last_ms: self.recent.back().copied(),
            p50_ms: crate::link_report::median(&self.recent),
            samples: self.total,
        }
    }
}

/// A series as the person's report shows it: the latest, the median of the last [`RECENT`], and
/// how many were taken since the link opened.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
pub struct SeriesReading {
    pub last_ms: Option<u32>,
    pub p50_ms: Option<u32>,
    pub samples: u64,
}

/// The app's probes since the link opened ([`crate::Link::probe`]).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
pub struct ProbeCounts {
    /// Probes begun.
    pub begun: u64,
    /// Probes whose pong was late enough to ping the input lane too.
    pub late: u64,
    /// Late probes the lane answered while nothing had arrived on the main stream: the main
    /// stream alone would have kept the probe waiting, and past its timeout the app redials.
    pub lane: u64,
    /// Probes that heard nothing at all before their timeout.
    pub failed: u64,
}

#[cfg(test)]
impl ProbeCounts {
    /// A test's counts in the struct's order, so a test names no field and a new one breaks none.
    pub(crate) fn of(begun: u64, late: u64, lane: u64, failed: u64) -> Self {
        Self { begun, late, lane, failed }
    }
}

impl ProbeCounts {
    /// The counts since `before`.
    pub fn since(self, before: Self) -> Self {
        Self {
            begun: self.begun.saturating_sub(before.begun),
            late: self.late.saturating_sub(before.late),
            lane: self.lane.saturating_sub(before.lane),
            failed: self.failed.saturating_sub(before.failed),
        }
    }

    pub fn is_empty(self) -> bool {
        self == Self::default()
    }
}

/// The tunnel's loss repair since the link opened (`cmux_wg::UltraStats`); only a WireGuard link
/// has one.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
pub struct RepairCounts {
    /// Times Auto turned repair data on.
    pub turned_on: u64,
    /// Datagrams rebuilt from repair data.
    pub rebuilt: u64,
}

impl RepairCounts {
    pub fn since(self, before: Self) -> Self {
        Self {
            turned_on: self.turned_on.saturating_sub(before.turned_on),
            rebuilt: self.rebuilt.saturating_sub(before.rebuilt),
        }
    }

    pub fn is_empty(self) -> bool {
        self == Self::default()
    }
}

/// What the link was doing when it closed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Close {
    /// A transfer was in flight: the main outbox held [`BACKLOG_BYTES`], or the link moved
    /// [`crate::link_report::CLOSE_BUSY_BYTES`] in its last seconds.
    pub busy: bool,
    /// A probe had failed within [`PROBE_BEFORE_CLOSE`].
    pub after_probe: bool,
}

/// What the app takes ([`crate::Link::take_proof`]): everything since the last take.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProofWindow {
    /// The main stream's round trip while it carried a transfer (ms), and the pings given up at
    /// [`BUSY_PING_MAX`]: a stream that stalled, which a list of answered pings alone would hide.
    pub busy_rtt: Vec<u32>,
    pub busy_given_up: u64,
    /// After each path change, until a pong on the main stream (ms), and those given up at
    /// [`MOVE_MAX`].
    pub moved: Vec<u32>,
    pub moved_given_up: u64,
    pub probes: ProbeCounts,
    /// How long the main stream wrote with its outbox backed up, and the bytes it took then.
    pub upload_busy: Duration,
    pub upload_bytes: u64,
    /// The best whole second each way (bytes).
    pub peak_up: u64,
    pub peak_down: u64,
    /// All zero on a link with no tunnel of ours.
    pub repair: RepairCounts,
    /// Once, in the first take after the link closed.
    pub close: Option<Close>,
}

/// The same figures for the person's report, since the link opened.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
pub struct ProofReading {
    pub ack: SeriesReading,
    pub busy_rtt: SeriesReading,
    pub moved: SeriesReading,
    pub probes: ProbeCounts,
    /// Bytes per second of the uploads the link held back; `None` before a whole second of one.
    pub upload_busy_bps: Option<u64>,
    /// The best whole second each way since the link opened (bytes).
    pub peak_up_bps: u64,
    pub peak_down_bps: u64,
    pub repair: Option<RepairCounts>,
}

#[derive(Debug, Default)]
struct Lane {
    /// Frames out that no frame back has answered yet.
    unanswered: u64,
    pending: Option<Instant>,
    last_out: Option<Instant>,
    series: Series,
}

#[derive(Debug, Default)]
struct Upload {
    /// The last data frame the main stream took, and whether its outbox was backed up then.
    prev: Option<(Instant, bool)>,
    busy: Duration,
    bytes: u64,
    total_busy: Duration,
    total_bytes: u64,
}

#[derive(Debug, Default)]
struct State {
    lane: Lane,
    busy_rtt: Series,
    busy_ping_out: bool,
    moved: Series,
    move_out: bool,
    probes: ProbeCounts,
    probe_failed_at: Option<Instant>,
    main_heard: Option<Instant>,
    upload: Upload,
    close: Option<Close>,
    /// The tunnel's repair counters at the close (its transport is dropped then).
    last_repair: Option<RepairCounts>,
    /// What the last take had counted, so the next one returns only what came after.
    probes_taken: ProbeCounts,
    repair_taken: RepairCounts,
    close_taken: bool,
}

/// What a link feeds while it runs.
#[derive(Debug, Default)]
pub struct ProofMeter {
    state: Mutex<State>,
}

impl ProofMeter {
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A data frame left on the input lane.
    pub fn on_lane_out(&self, now: Instant) {
        let mut state = self.lock();
        let lane = &mut state.lane;
        if lane.last_out.is_some_and(|at| now.saturating_duration_since(at) >= LANE_FORGET) {
            lane.unanswered = 0;
            lane.pending = None;
        }
        if lane.unanswered == 0 {
            lane.pending = Some(now);
        }
        lane.unanswered += 1;
        lane.last_out = Some(now);
    }

    /// A data frame arrived on the input lane: the answer to the oldest frame out.
    pub fn on_lane_in(&self, now: Instant) {
        let mut state = self.lock();
        let lane = &mut state.lane;
        if lane.unanswered == 0 {
            return;
        }
        lane.unanswered -= 1;
        if let Some(at) = lane.pending.take() {
            lane.series.push(millis(now.saturating_duration_since(at)));
        }
    }

    /// A frame arrived on the main stream.
    pub fn on_main_in(&self, now: Instant) {
        self.lock().main_heard = Some(now);
    }

    /// A ping on the main stream came back after `rtt`, sent while the stream carried a transfer.
    /// One given up counts at [`BUSY_PING_MAX`].
    pub fn on_busy_rtt(&self, rtt: Duration) {
        self.lock().busy_rtt.push(millis(rtt.min(BUSY_PING_MAX)));
    }

    /// Whether to send a busy ping now: at most one is out at a time. [`Self::busy_ping_done`]
    /// ends it, answered or not.
    pub fn begin_busy_ping(&self) -> bool {
        !std::mem::replace(&mut self.lock().busy_ping_out, true)
    }

    pub fn busy_ping_done(&self) {
        self.lock().busy_ping_out = false;
    }

    /// The path changed to a working one. Whether to time it: at most one such ping is out at a
    /// time, so a path that flaps is timed from its first change. [`Self::moved`] ends it.
    pub fn begin_move(&self) -> bool {
        !std::mem::replace(&mut self.lock().move_out, true)
    }

    /// The path change's ping came back `after` the change (`None`: the link closed first, no
    /// sample). A ping given up at [`MOVE_MAX`] counts at that.
    pub fn moved(&self, after: Option<Duration>) {
        let mut state = self.lock();
        state.move_out = false;
        if let Some(after) = after {
            state.moved.push(millis(after.min(MOVE_MAX)));
        }
    }

    pub fn probe_began(&self) {
        self.lock().probes.begun += 1;
    }

    /// The probe's pong was late and the input lane was pinged too.
    pub fn probe_late(&self) {
        self.lock().probes.late += 1;
    }

    /// A late probe ended on a frame from the peer. It counts for the lane when nothing arrived
    /// on the main stream since the probe `began`.
    pub fn probe_heard(&self, began: Instant) {
        let mut state = self.lock();
        if state.main_heard.is_none_or(|at| at <= began) {
            state.probes.lane += 1;
        }
    }

    pub fn probe_failed(&self, now: Instant) {
        let mut state = self.lock();
        state.probes.failed += 1;
        state.probe_failed_at = Some(now);
    }

    /// The main stream's writer took a data frame of `bytes`; `backed_up`: its outbox still
    /// holds [`BACKLOG_BYTES`] behind it. The time since the frame before counts as upload time
    /// when the outbox was backed up at both ends of it, a stall in between included.
    pub fn on_upload(&self, bytes: usize, backed_up: bool, now: Instant) {
        let mut state = self.lock();
        let upload = &mut state.upload;
        if backed_up && let Some((at, true)) = upload.prev {
            let took = now.saturating_duration_since(at);
            upload.busy += took;
            upload.total_busy += took;
            upload.bytes += bytes as u64;
            upload.total_bytes += bytes as u64;
        }
        upload.prev = Some((now, backed_up));
    }

    /// The link closed at `now` with `queued` bytes in its main outbox; `moved_bytes`: what it
    /// carried in its last seconds; `repair`: the tunnel's counters before it is dropped.
    pub fn closed(&self, now: Instant, queued: usize, moved_bytes: u64, repair: Option<RepairCounts>) {
        let mut state = self.lock();
        if state.close.is_some() {
            return;
        }
        let after_probe =
            state.probe_failed_at.is_some_and(|at| now.saturating_duration_since(at) <= PROBE_BEFORE_CLOSE);
        state.close = Some(Close {
            busy: queued >= BACKLOG_BYTES || moved_bytes >= crate::link_report::CLOSE_BUSY_BYTES,
            after_probe,
        });
        state.last_repair = repair;
    }

    /// Everything since the last take. `peaks` is the best second each way since then, from the
    /// link's [`crate::link_report::LinkMeter`]; `repair` is the tunnel's counters now, while it
    /// runs.
    pub fn take(&self, peaks: (u64, u64), repair: Option<RepairCounts>) -> ProofWindow {
        let mut state = self.lock();
        // Only the person's report reads the lane's series; its window is not kept.
        state.lane.series.take();
        let probes = state.probes.since(state.probes_taken);
        state.probes_taken = state.probes;
        let repair = match repair.or(state.last_repair) {
            Some(now) => {
                let since = now.since(state.repair_taken);
                state.repair_taken = now;
                since
            }
            None => RepairCounts::default(),
        };
        let close = if state.close_taken { None } else { state.close };
        state.close_taken = close.is_some();
        // A ping given up is in the series at its bound (the person's report shows it); here it
        // is a count, never a round trip.
        let answered = |series: &mut Series, bound: Duration| {
            let (given_up, answered): (Vec<u32>, Vec<u32>) =
                series.take().into_iter().partition(|ms| *ms >= millis(bound));
            (answered, given_up.len() as u64)
        };
        let (busy_rtt, busy_given_up) = answered(&mut state.busy_rtt, BUSY_PING_MAX);
        let (moved, moved_given_up) = answered(&mut state.moved, MOVE_MAX);
        ProofWindow {
            busy_rtt,
            busy_given_up,
            moved,
            moved_given_up,
            probes,
            upload_busy: std::mem::take(&mut state.upload.busy),
            upload_bytes: std::mem::take(&mut state.upload.bytes),
            peak_up: peaks.0,
            peak_down: peaks.1,
            repair,
            close,
        }
    }

    /// The figures for the person's report; `best` is the best whole second each way.
    pub fn read(&self, best: (u64, u64), repair: Option<RepairCounts>) -> ProofReading {
        let state = self.lock();
        let seconds = state.upload.total_busy.as_secs_f64();
        ProofReading {
            ack: state.lane.series.read(),
            busy_rtt: state.busy_rtt.read(),
            moved: state.moved.read(),
            probes: state.probes,
            upload_busy_bps: (seconds >= 1.0).then(|| (state.upload.total_bytes as f64 / seconds) as u64),
            peak_up_bps: best.0,
            peak_down_bps: best.1,
            repair: repair.or(state.last_repair),
        }
    }
}

/// Time a path change on `link`: one ping on the main stream, which waits behind whatever the
/// tunnel still resends ([`ProofMeter::begin_move`]).
fn time_move(link: &crate::link::Link) {
    if !link.proof().begin_move() {
        return;
    }
    let link = link.clone();
    tokio::spawn(async move {
        let after = match tokio::time::timeout(MOVE_MAX, link.proof_ping()).await {
            Ok(Ok(rtt)) => Some(rtt),
            // The link closed first: no sample.
            Ok(Err(_)) => None,
            Err(_) => Some(MOVE_MAX),
        };
        link.proof().moved(after);
    });
}

/// Time the main stream of a `link` that carries a transfer: one ping behind what the stream
/// already took ([`ProofMeter::begin_busy_ping`]).
fn time_busy(link: &crate::link::Link) {
    if !link.proof().begin_busy_ping() {
        return;
    }
    let link = link.clone();
    tokio::spawn(async move {
        match tokio::time::timeout(BUSY_PING_MAX, link.proof_ping()).await {
            Ok(Ok(rtt)) => link.proof().on_busy_rtt(rtt),
            // The link closed first: no sample.
            Ok(Err(_)) => {}
            // A stream that stalled for the whole bound is the case this ping is for.
            Err(_) => link.proof().on_busy_rtt(BUSY_PING_MAX),
        }
        link.proof().busy_ping_done();
    });
}

/// Take the two numbers a link cannot take from its own traffic, until `link` closes: a ping on
/// the main stream after each change of `path` to a working one, and one every
/// [`BUSY_PING_EVERY`] while the link carries a transfer. An idle link on a steady path is never
/// pinged by this task.
pub fn spawn(
    link: crate::link::Link,
    mut path: tokio::sync::watch::Receiver<crate::dial::LinkPath>,
) -> tokio::task::JoinHandle<()> {
    use crate::dial::LinkPath;
    tokio::spawn(async move {
        let mut closed = link.closed_state();
        let mut current = *path.borrow_and_update();
        let mut busy = tokio::time::interval(BUSY_PING_EVERY);
        busy.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        // The dialer's path watch can end before the link (then the link's close ends the task).
        let mut path_open = true;
        loop {
            tokio::select! {
                changed = path.changed(), if path_open => {
                    if changed.is_err() {
                        path_open = false;
                        continue;
                    }
                    let now = *path.borrow_and_update();
                    if now != current && now != LinkPath::NoPath {
                        time_move(&link);
                    }
                    current = now;
                }
                _ = busy.tick() => {
                    if link.carrying() {
                        time_busy(&link);
                    }
                }
                _ = closed.wait_for(Option::is_some) => return,
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(origin: Instant, ms: u64) -> Instant {
        origin + Duration::from_millis(ms)
    }

    #[test]
    fn a_lane_frame_is_timed_only_when_nothing_before_it_is_unanswered() {
        let origin = Instant::now();
        let meter = ProofMeter::default();
        // One key, one reply.
        meter.on_lane_out(at(origin, 0));
        meter.on_lane_in(at(origin, 40));
        // Two keys before the first reply: the first is timed, the second is not (its reply
        // would otherwise be read as the answer to a third key).
        meter.on_lane_out(at(origin, 100));
        meter.on_lane_out(at(origin, 110));
        meter.on_lane_in(at(origin, 160));
        meter.on_lane_out(at(origin, 170));
        meter.on_lane_in(at(origin, 175));
        meter.on_lane_in(at(origin, 230));
        // All answered again: the next key is timed.
        meter.on_lane_out(at(origin, 300));
        meter.on_lane_in(at(origin, 325));
        // A reply nobody asked for is no sample.
        meter.on_lane_in(at(origin, 400));
        let lane = meter.read((0, 0), None).ack;
        assert_eq!(
            lane,
            SeriesReading { last_ms: Some(25), p50_ms: Some(40), samples: 3 },
            "40, 60 and 25 ms"
        );
    }

    #[test]
    fn a_lane_that_lost_count_of_its_replies_starts_over_after_a_quiet_spell() {
        let origin = Instant::now();
        let meter = ProofMeter::default();
        // Two requests, one frame back carrying both replies: one stays "unanswered" for good.
        meter.on_lane_out(at(origin, 0));
        meter.on_lane_out(at(origin, 5));
        meter.on_lane_in(at(origin, 30));
        meter.on_lane_out(at(origin, 1_000));
        meter.on_lane_in(at(origin, 1_020));
        let lane = meter.read((0, 0), None).ack;
        assert_eq!((lane.last_ms, lane.samples), (Some(30), 1), "nothing is guessed");
        // Five quiet seconds later the lane counts from zero.
        meter.on_lane_out(at(origin, 7_000));
        meter.on_lane_in(at(origin, 7_045));
        let lane = meter.read((0, 0), None).ack;
        assert_eq!((lane.last_ms, lane.samples), (Some(45), 2));
    }

    #[test]
    fn upload_time_counts_only_between_writes_with_a_backlog_at_both_ends() {
        let origin = Instant::now();
        let meter = ProofMeter::default();
        // A keystroke-sized write with nothing queued, then a transfer: 16 KiB every 10 ms.
        meter.on_upload(40, false, at(origin, 0));
        for step in 0..=100u64 {
            meter.on_upload(16 * 1024, true, at(origin, 1_000 + step * 10));
        }
        // The stream stalls for two seconds with the backlog still there.
        meter.on_upload(16 * 1024, true, at(origin, 4_000));
        // The backlog drains: the last frame of the transfer, then idle typing a minute later.
        meter.on_upload(16 * 1024, false, at(origin, 4_010));
        meter.on_upload(40, false, at(origin, 64_000));
        let window = meter.take((0, 0), None);
        assert_eq!(window.upload_busy, Duration::from_millis(3_000), "1 s of writes and the 2 s stall");
        assert_eq!(window.upload_bytes, 101 * 16 * 1024);
        let reading = meter.read((0, 0), None);
        assert_eq!(reading.upload_busy_bps, Some(101 * 16 * 1024 / 3));
        // The next window starts at zero; the person's figure keeps the total.
        let next = meter.take((0, 0), None);
        assert_eq!((next.upload_busy, next.upload_bytes), (Duration::ZERO, 0));
        assert_eq!(meter.read((0, 0), None).upload_busy_bps, Some(101 * 16 * 1024 / 3));
    }

    #[test]
    fn a_late_probe_counts_for_the_lane_only_while_the_main_stream_is_silent() {
        let origin = Instant::now();
        let meter = ProofMeter::default();
        // Main stream heard before the probe began, nothing since: the lane's answer.
        meter.on_main_in(at(origin, 0));
        meter.probe_began();
        meter.probe_late();
        meter.probe_heard(at(origin, 100));
        // A frame on the main stream after the probe began: not the lane's.
        meter.probe_began();
        meter.probe_late();
        meter.on_main_in(at(origin, 1_300));
        meter.probe_heard(at(origin, 1_000));
        // A probe that heard nothing.
        meter.probe_began();
        meter.probe_failed(at(origin, 5_000));
        let probes = meter.take((0, 0), None).probes;
        assert_eq!(probes, ProbeCounts::of(3, 2, 1, 1));
        // A take returns what came after the one before; the person's report keeps the total.
        assert!(meter.take((0, 0), None).probes.is_empty());
        meter.probe_began();
        meter.probe_began();
        meter.probe_failed(at(origin, 9_000));
        assert_eq!(meter.take((0, 0), None).probes, ProbeCounts::of(2, 0, 0, 1));
        assert_eq!(meter.read((0, 0), None).probes, ProbeCounts::of(5, 2, 1, 2));
    }

    #[test]
    fn the_close_says_whether_a_transfer_was_in_flight_and_a_probe_had_just_failed() {
        let origin = Instant::now();
        let quiet = ProofMeter::default();
        quiet.closed(at(origin, 0), 0, 0, None);
        assert_eq!(quiet.take((0, 0), None).close, Some(Close::default()));

        let uploading = ProofMeter::default();
        uploading.probe_failed(at(origin, 1_000));
        uploading.closed(
            at(origin, 1_050),
            BACKLOG_BYTES,
            0,
            Some(RepairCounts { turned_on: 2, rebuilt: 9 }),
        );
        // Only the first close counts.
        uploading.closed(at(origin, 9_000), 0, 0, None);
        let window = uploading.take((0, 0), None);
        assert_eq!(window.close, Some(Close { busy: true, after_probe: true }));
        assert_eq!(window.repair, RepairCounts { turned_on: 2, rebuilt: 9 }, "kept past the tunnel");
        // The close is said once, and repair already taken is not counted again.
        let again = uploading.take((0, 0), None);
        assert_eq!((again.close, again.repair), (None, RepairCounts::default()));

        // Output was arriving and nothing was queued: busy. The probe failed long before: not why.
        let reading = ProofMeter::default();
        reading.probe_failed(at(origin, 0));
        reading.closed(at(origin, 60_000), 0, crate::link_report::CLOSE_BUSY_BYTES, None);
        assert_eq!(reading.take((0, 0), None).close, Some(Close { busy: true, after_probe: false }));
    }

    #[test]
    fn one_busy_ping_and_one_move_are_out_at_a_time_and_a_move_is_capped() {
        let meter = ProofMeter::default();
        assert!(meter.begin_busy_ping());
        assert!(!meter.begin_busy_ping());
        meter.on_busy_rtt(Duration::from_millis(120));
        meter.busy_ping_done();
        assert!(meter.begin_busy_ping());

        assert!(meter.begin_move());
        assert!(!meter.begin_move(), "a path that flaps is timed from its first change");
        meter.moved(Some(Duration::from_millis(81)));
        assert!(meter.begin_move());
        meter.moved(None);
        assert!(meter.begin_move());
        meter.moved(Some(Duration::from_secs(300)));
        // A busy ping the stream never answered.
        meter.on_busy_rtt(Duration::from_secs(45));
        let window = meter.take((7, 9), None);
        assert_eq!((window.busy_rtt, window.busy_given_up), (vec![120], 1));
        assert_eq!((window.moved, window.moved_given_up), (vec![81], 1), "the closed link gave no sample");
        assert_eq!((window.peak_up, window.peak_down), (7, 9));
        let reading = meter.read((7, 9), None);
        assert_eq!(reading.moved, SeriesReading { last_ms: Some(60_000), p50_ms: Some(81), samples: 2 });
        assert_eq!((reading.busy_rtt.samples, reading.busy_rtt.last_ms), (2, Some(30_000)));
    }

    #[test]
    fn repair_is_what_the_tunnel_counted_since_the_last_take() {
        let meter = ProofMeter::default();
        assert_eq!(meter.take((0, 0), None).repair, RepairCounts::default(), "no tunnel of ours");
        let first = meter.take((0, 0), Some(RepairCounts { turned_on: 1, rebuilt: 12 }));
        assert_eq!(first.repair, RepairCounts { turned_on: 1, rebuilt: 12 });
        let next = meter.take((0, 0), Some(RepairCounts { turned_on: 1, rebuilt: 40 }));
        assert_eq!(next.repair, RepairCounts { turned_on: 0, rebuilt: 28 });
        // A new tunnel under the same link counts from zero: nothing is subtracted below zero.
        let fresh = meter.take((0, 0), Some(RepairCounts { turned_on: 0, rebuilt: 3 }));
        assert_eq!(fresh.repair, RepairCounts::default());
        assert_eq!(
            meter.read((0, 0), Some(RepairCounts { turned_on: 0, rebuilt: 3 })).repair.map(|r| r.rebuilt),
            Some(3)
        );
    }

    /// The task beside a link: a change to a working path is timed once, a change to no path is
    /// not, and a link that carries a transfer is pinged while it does. None of those pings is
    /// one of the link's own, and an idle link is not pinged at all.
    #[tokio::test(start_paused = true)]
    async fn the_task_times_a_path_change_and_a_busy_stream_without_counting_its_pings() {
        use crate::dial::{LinkPath, TransportKind};
        use crate::link::{ChannelEvent, Link, LinkConfig, Role};
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let (path_tx, path_rx) = tokio::sync::watch::channel(LinkPath::Direct);
        let task = spawn(phone.clone(), path_rx);
        let read = |link: &Link| {
            link.report(
                TransportKind::WireGuard,
                LinkPath::Direct,
                None,
                crate::link_report::CandidatePair::default(),
            )
            .proof
        };
        tokio::time::sleep(Duration::from_secs(10)).await;
        assert_eq!(
            (read(&phone).moved.samples, read(&phone).busy_rtt.samples),
            (0, 0),
            "an idle link is not pinged"
        );
        path_tx.send(LinkPath::NoPath).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(read(&phone).moved.samples, 0, "no path is nothing to time");
        path_tx.send(LinkPath::Turn).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(read(&phone).moved.samples, 1);
        assert_eq!(read(&phone).busy_rtt.samples, 0);

        // 3 MB to the Mac in a few seconds: the task's 2 s tick finds the link carrying.
        let sink = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            while let Some(ChannelEvent::Data(_)) = incoming.channel.recv().await {}
            mac
        });
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        for _ in 0..48 {
            channel.send(bytes::Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert!(read(&phone).busy_rtt.samples >= 1, "{:?}", read(&phone).busy_rtt);
        let window = phone.take_proof();
        assert_eq!(window.moved.len(), 1);
        assert!(!window.busy_rtt.is_empty());
        let own = phone.take_ping_stats();
        assert_eq!((own.sent, own.answered, own.samples.len()), (0, 0, 0), "none of them is the link's own");
        phone.close("closed by the app");
        tokio::time::timeout(Duration::from_secs(5), task)
            .await
            .expect("the task ends with the link")
            .unwrap();
        sink.abort();
    }

    #[test]
    fn a_window_keeps_a_bounded_number_of_samples() {
        let meter = ProofMeter::default();
        for ms in 0..1_000u64 {
            meter.on_busy_rtt(Duration::from_millis(ms));
        }
        assert_eq!(meter.read((0, 0), None).busy_rtt.samples, 1_000);
        assert_eq!(meter.take((0, 0), None).busy_rtt.len(), WINDOW_SAMPLES);
    }
}
