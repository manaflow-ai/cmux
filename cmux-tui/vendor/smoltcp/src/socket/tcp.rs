// Heads up! Before working on this file you should read, at least, RFC 793 and
// the parts of RFC 1122 that discuss TCP, as well as RFC 7323 for some of the TCP options.
// Consult RFC 7414 when implementing a new feature.

use core::fmt::Display;
#[cfg(feature = "async")]
use core::task::Waker;
use core::{fmt, mem};

use crate::phy::PacketMeta;
#[cfg(feature = "async")]
use crate::socket::WakerRegistration;
use crate::socket::{Context, PollAt};
use crate::storage::{Assembler, RingBuffer};
use crate::time::{Duration, Instant};
use crate::wire::{
    IpAddress, IpEndpoint, IpListenEndpoint, IpProtocol, IpRepr, TCP_HEADER_LEN, TcpControl,
    TcpRepr, TcpSeqNumber, TcpTimestampGenerator, TcpTimestampRepr,
};

mod congestion;

macro_rules! tcp_trace {
    ($($arg:expr),*) => (net_log!(trace, $($arg),*));
}

/// Error returned by [`Socket::listen`]
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
pub enum ListenError {
    InvalidState,
    Unaddressable,
}

impl Display for ListenError {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match *self {
            ListenError::InvalidState => write!(f, "invalid state"),
            ListenError::Unaddressable => write!(f, "unaddressable destination"),
        }
    }
}

impl core::error::Error for ListenError {}

/// Error returned by [`Socket::connect`]
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
pub enum ConnectError {
    InvalidState,
    Unaddressable,
}

impl Display for ConnectError {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match *self {
            ConnectError::InvalidState => write!(f, "invalid state"),
            ConnectError::Unaddressable => write!(f, "unaddressable destination"),
        }
    }
}

impl core::error::Error for ConnectError {}

/// Error returned by [`Socket::send`]
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
pub enum SendError {
    InvalidState,
}

impl Display for SendError {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match *self {
            SendError::InvalidState => write!(f, "invalid state"),
        }
    }
}

impl core::error::Error for SendError {}

/// Error returned by [`Socket::recv`]
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
pub enum RecvError {
    InvalidState,
    Finished,
}

impl Display for RecvError {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match *self {
            RecvError::InvalidState => write!(f, "invalid state"),
            RecvError::Finished => write!(f, "operation finished"),
        }
    }
}

impl core::error::Error for RecvError {}

/// A TCP socket ring buffer.
pub type SocketBuffer<'a> = RingBuffer<'a, u8>;

/// The state of a TCP socket, according to [RFC 793].
///
/// [RFC 793]: https://tools.ietf.org/html/rfc793
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
pub enum State {
    Closed,
    Listen,
    SynSent,
    SynReceived,
    Established,
    FinWait1,
    FinWait2,
    CloseWait,
    Closing,
    LastAck,
    TimeWait,
}

impl fmt::Display for State {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match *self {
            State::Closed => write!(f, "CLOSED"),
            State::Listen => write!(f, "LISTEN"),
            State::SynSent => write!(f, "SYN-SENT"),
            State::SynReceived => write!(f, "SYN-RECEIVED"),
            State::Established => write!(f, "ESTABLISHED"),
            State::FinWait1 => write!(f, "FIN-WAIT-1"),
            State::FinWait2 => write!(f, "FIN-WAIT-2"),
            State::CloseWait => write!(f, "CLOSE-WAIT"),
            State::Closing => write!(f, "CLOSING"),
            State::LastAck => write!(f, "LAST-ACK"),
            State::TimeWait => write!(f, "TIME-WAIT"),
        }
    }
}

/// RFC 6298: (2.1) Until a round-trip time (RTT) measurement has been made for a
/// segment sent between the sender and receiver, the sender SHOULD
/// set RTO <- 1 second,
const RTTE_INITIAL_RTO: u16 = 1000;

// Minimum "safety margin" for the RTO that kicks in when the
// variance gets very low.
const RTTE_MIN_MARGIN: u32 = 5;

/// K, according to RFC 6298
const RTTE_K: u32 = 4;

// RFC 6298 (2.4): Whenever RTO is computed, if it is less than 1 second, then the
// RTO SHOULD be rounded up to 1 second.
const RTTE_MIN_RTO: u16 = 1000;

// RFC 6298 (2.5) A maximum value MAY be placed on RTO provided it is at least 60
// seconds
const RTTE_MAX_RTO: u16 = 60_000;

/// Convert a user-supplied RTO to milliseconds, clamped to a usable range.
fn rto_millis(duration: Duration) -> u16 {
    duration.total_millis().clamp(1, RTTE_MAX_RTO as u64) as u16
}

#[derive(Debug, Clone, Copy)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
struct RttEstimator {
    /// true if we have made at least one rtt measurement.
    have_measurement: bool,
    // Using u32 instead of Duration to save space (Duration is i64)
    /// Smoothed RTT
    srtt: u32,
    /// RTT variance.
    rttvar: u32,
    /// Retransmission Time-Out
    rto: u16,
    /// Lower bound for the computed RTO.
    min_rto: u16,
    /// RTO used until the first RTT measurement has been made.
    initial_rto: u16,
    timestamp: Option<(Instant, TcpSeqNumber)>,
    max_seq_sent: Option<TcpSeqNumber>,
    rto_count: u8,
    /// cmux patch: the latest raw RTT sample in ms, for a controller that
    /// keeps its own minimum (BBR's min_rtt), which the smoothed RTT hides.
    latest: Option<u32>,
    /// cmux patch: the route changed and no round trip was measured on the
    /// new one yet ([`RttEstimator::on_path_change`]).
    unknown_route: bool,
    /// cmux patch: a retransmission timer fired while `timestamp` was set.
    outlived_timer: bool,
    /// cmux patch: the round trip an ACK gave for data a timer had resent: the
    /// first copy's if the timer was spurious ([`RttEstimator::on_spurious`]).
    ambiguous: Option<u32>,
}

impl Default for RttEstimator {
    fn default() -> Self {
        Self {
            have_measurement: false,
            srtt: 0,   // ignored, will be overwritten on first measurement.
            rttvar: 0, // ignored, will be overwritten on first measurement.
            rto: RTTE_INITIAL_RTO,
            min_rto: RTTE_MIN_RTO,
            initial_rto: RTTE_INITIAL_RTO,
            timestamp: None,
            max_seq_sent: None,
            rto_count: 0,
            latest: None,
            unknown_route: false,
            outlived_timer: false,
            ambiguous: None,
        }
    }
}

impl RttEstimator {
    /// Discard the current estimate, keeping the configured RTO bounds.
    fn reset(&mut self) {
        *self = Self {
            rto: self.initial_rto,
            min_rto: self.min_rto,
            initial_rto: self.initial_rto,
            ..Self::default()
        };
    }

    fn retransmission_timeout(&self) -> Duration {
        Duration::from_millis(self.rto as _)
    }

    #[cfg(feature = "socket-tcp-cubic")]
    fn smoothed_rtt(&self) -> u32 {
        if self.have_measurement { self.srtt } else { 0 }
    }

    /// cmux patch: the latest raw RTT sample, if any since the last reset.
    #[cfg(feature = "socket-tcp-bbr")]
    fn latest_sample(&self) -> Option<u32> {
        self.latest
    }

    /// cmux patch: the route changed, and the estimate was the old route's
    /// (QUIC resets it on a new path for the same reason, RFC 9000 9.4). A
    /// LAN's 6 ms kept for a 150 ms relay left the RTO at its floor, a hair
    /// above the new round trip, and the tail-loss probe and RACK's reorder
    /// window far under it, so segments were resent before their ACKs could
    /// arrive and none could be timed (Karn); a controller reading the old
    /// raw sample took the LAN's round trip for the relay's. The RTO starts
    /// over at the initial one, but not under RFC 6298's 1 s for a path
    /// with no measurement: a caller's shorter initial RTO was sized for the
    /// route it knew (cmux-wg: twice the old round trip, 300 ms at least),
    /// and on a 300 ms relay it fired before the first ACK could arrive,
    /// resent the flight again and collapsed the window. What was sent
    /// before stays untimed: its ACK may be for a copy the old route
    /// delivered.
    fn on_path_change(&mut self) {
        let max_seq_sent = self.max_seq_sent;
        self.reset();
        self.max_seq_sent = max_seq_sent;
        self.unknown_route = true;
        self.rto = self.unknown_route_rto();
    }

    /// cmux patch: the RTO before the first measurement on a route nothing
    /// is known about.
    fn unknown_route_rto(&self) -> u16 {
        self.initial_rto.max(RTTE_INITIAL_RTO)
    }

    fn sample(&mut self, new_rtt: u32) {
        self.latest = Some(new_rtt);
        self.unknown_route = false;
        if self.have_measurement {
            // RFC 6298 (2.3) When a subsequent RTT measurement R' is made, a host MUST set (...)
            let diff = (self.srtt as i32 - new_rtt as i32).unsigned_abs();
            self.rttvar = (self.rttvar * 3 + diff).div_ceil(4);
            self.srtt = (self.srtt * 7 + new_rtt).div_ceil(8);
        } else {
            // RFC 6298 (2.2) When the first RTT measurement R is made, the host MUST set (...)
            self.have_measurement = true;
            self.srtt = new_rtt;
            self.rttvar = new_rtt / 2;
        }

        // RFC 6298 (2.2), (2.3)
        let margin = RTTE_MIN_MARGIN.max(self.rttvar * RTTE_K);
        self.rto = (self.srtt + margin).clamp(self.min_rto as u32, RTTE_MAX_RTO as u32) as u16;

        self.rto_count = 0;

        tcp_trace!(
            "rtte: sample={:?} srtt={:?} rttvar={:?} rto={:?}",
            new_rtt,
            self.srtt,
            self.rttvar,
            self.rto
        );
    }

    fn on_send(&mut self, timestamp: Instant, seq: TcpSeqNumber) {
        if self
            .max_seq_sent
            .map(|max_seq_sent| seq > max_seq_sent)
            .unwrap_or(true)
        {
            self.max_seq_sent = Some(seq);
            if self.timestamp.is_none() {
                self.timestamp = Some((timestamp, seq));
                tcp_trace!("rtte: sampling at seq={:?}", seq);
            }
        }
    }

    fn on_ack(&mut self, timestamp: Instant, seq: TcpSeqNumber) {
        if let Some((sent_timestamp, sent_seq)) = self.timestamp
            && seq >= sent_seq
        {
            let rtt = (timestamp - sent_timestamp).total_millis() as u32;
            self.timestamp = None;
            // Karn: the ACK may be for the copy a timer sent.
            self.ambiguous = core::mem::take(&mut self.outlived_timer).then_some(rtt);
            if self.ambiguous.is_none() {
                self.sample(rtt);
            }
        }
    }

    /// cmux patch: a retransmission timer (tail-loss probe or RTO) fired. The
    /// sample in progress is kept for [`RttEstimator::on_spurious`].
    fn on_timer(&mut self) {
        self.outlived_timer = self.timestamp.is_some();
    }

    /// cmux patch: the peer reported the copy a timer sent as a duplicate
    /// (DSACK, RFC 2883), so the first copy arrived and the ACK timed it: the
    /// timer was early. The estimate starts over from that round trip, as the
    /// Eifel response starts the RTO over after a spurious timeout (RFC 4015
    /// 3.1). Without it a round trip that grew past the timers on the same
    /// route (4 ms to 300 ms) was never measured again: every segment was
    /// resent before its ACK, and Karn's rule dropped every sample. True when
    /// the estimate started over.
    fn on_spurious(&mut self) -> bool {
        let Some(rtt) = self.ambiguous.take() else {
            return false;
        };
        let longer = !self.have_measurement || rtt > self.srtt;
        if longer {
            self.have_measurement = false;
            self.sample(rtt);
        }
        longer
    }

    fn on_rto(&mut self) {
        // RFC 6298 (5.5) The host MUST set RTO <- RTO * 2 ("back off the timer").  The
        // maximum value discussed in (2.5) above may be used to provide
        // an upper bound to this doubling operation.
        self.rto = (self.rto as u32 * 2).min(RTTE_MAX_RTO as u32) as u16;
        tcp_trace!("rtte: doubling rto to {:?}", self.rto);

        // RFC 6298: a TCP implementation MAY clear SRTT and RTTVAR after
        // backing off the timer multiple times as it is likely that the current
        // SRTT and RTTVAR are bogus in this situation.  Once SRTT and RTTVAR
        // are cleared, they should be initialized with the next RTT sample
        // taken per (2.2) rather than using (2.3).
        self.rto_count += 1;
        if self.rto_count >= 3 {
            self.rto_count = 0;
            self.have_measurement = false;
            tcp_trace!("rtte: too many retransmissions, clearing srtt, rttvar.");
        }
    }

    /// cmux patch: the RTO the current estimate gives, with no backoff.
    fn restore_rto(&mut self) {
        self.rto = if self.have_measurement {
            let margin = RTTE_MIN_MARGIN.max(self.rttvar * RTTE_K);
            (self.srtt + margin).clamp(self.min_rto as u32, RTTE_MAX_RTO as u32) as u16
        } else if self.unknown_route {
            self.unknown_route_rto()
        } else {
            self.initial_rto
        };
        self.rto_count = 0;
    }

    fn on_retransmit(&mut self) {
        if self.timestamp.is_some() {
            tcp_trace!("rtte: abort sampling due to retransmit");
        }
        self.timestamp = None;
        self.outlived_timer = false;
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
enum Timer {
    Idle {
        keep_alive_at: Option<Instant>,
    },
    Retransmit {
        expires_at: Instant,
    },
    FastRetransmit,
    /// cmux patch: the retransmit timer, with a tail-loss probe due before it
    /// (RFC 8985 section 7). At `expires_at` the oldest unacknowledged segment
    /// is sent once more; the RTO still stands at `rto_at`.
    TailLossProbe {
        expires_at: Instant,
        rto_at: Instant,
    },
    ZeroWindowProbe {
        expires_at: Instant,
        delay: Duration,
    },
    Close {
        expires_at: Instant,
    },
}

const ACK_DELAY_DEFAULT: Duration = Duration::from_millis(10);
/// cmux patch: the floor under `2 * SRTT` in the probe timeout (RFC 8985
/// section 7.2 uses 10 ms when the timer granularity allows).
const TLP_MIN_PTO: Duration = Duration::from_millis(10);
const CLOSE_DELAY: Duration = Duration::from_millis(10_000);

/// cmux patch: the most SACKed ranges a sender remembers. Past this the
/// highest ranges are forgotten, which only makes loss detection later.
const SACK_SCOREBOARD_LEN: usize = 16;
/// cmux patch: RFC 6675's DupThresh. A hole is lost once this many segments'
/// worth of data, or this many separate ranges, were SACKed above it.
const SACK_DUP_THRESH: usize = 3;

/// cmux patch: what the peer's SACK blocks (RFC 2018) say it holds above the
/// cumulative ACK: sorted, disjoint, non-adjacent `[start, end)` ranges.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
struct SackScoreboard {
    ranges: [(TcpSeqNumber, TcpSeqNumber); SACK_SCOREBOARD_LEN],
    len: usize,
}

impl Default for SackScoreboard {
    fn default() -> Self {
        Self {
            ranges: [(TcpSeqNumber::default(), TcpSeqNumber::default()); SACK_SCOREBOARD_LEN],
            len: 0,
        }
    }
}

impl SackScoreboard {
    fn ranges(&self) -> &[(TcpSeqNumber, TcpSeqNumber)] {
        &self.ranges[..self.len]
    }

    fn is_empty(&self) -> bool {
        self.len == 0
    }

    fn clear(&mut self) {
        self.len = 0;
    }

    /// Record `[start, end)` as held by the peer, merging it with the ranges it
    /// overlaps or touches.
    fn insert(&mut self, mut start: TcpSeqNumber, mut end: TcpSeqNumber) {
        if end <= start {
            return;
        }
        let mut merged = [(TcpSeqNumber::default(), TcpSeqNumber::default()); SACK_SCOREBOARD_LEN];
        let mut len = 0;
        let mut placed = false;
        let mut push = |range: (TcpSeqNumber, TcpSeqNumber), len: &mut usize| {
            // Sorted ascending, so a full board drops its highest ranges.
            if let Some(slot) = merged.get_mut(*len) {
                *slot = range;
                *len += 1;
            }
        };
        for &(s, e) in self.ranges() {
            if e < start {
                push((s, e), &mut len);
            } else if end < s {
                if !placed {
                    push((start, end), &mut len);
                    placed = true;
                }
                push((s, e), &mut len);
            } else {
                start = start.min(s);
                end = end.max(e);
            }
        }
        if !placed {
            push((start, end), &mut len);
        }
        self.ranges = merged;
        self.len = len;
    }

    /// Forget everything below the cumulative ACK `una`.
    fn prune(&mut self, una: TcpSeqNumber) {
        let mut kept = 0;
        for i in 0..self.len {
            let (s, e) = self.ranges[i];
            if e <= una {
                continue;
            }
            self.ranges[kept] = (s.max(una), e);
            kept += 1;
        }
        self.len = kept;
    }

    fn sacked_bytes(&self) -> usize {
        self.ranges().iter().map(|&(s, e)| e - s).sum()
    }
}

/// cmux patch: how many first transmissions RACK remembers the send time of.
const RACK_TX_LEN: usize = 32;
/// cmux patch: RACK's reorder window is srtt/4 times this, which grows by one
/// each time a DSACK shows a retransmission was spurious (RFC 8985 6.2).
const RACK_REO_MULT_MAX: u8 = 4;

/// cmux patch: RACK time-based loss detection (RFC 8985). Remembers when each
/// run of new data was first sent, so that a segment still unacknowledged
/// srtt + a reorder window after it was sent, while data sent LATER was
/// SACKed, is marked lost without waiting for three duplicate ACKs. With
/// keystroke-sized segments those never come in time: the third duplicate
/// ACK needs three more keystrokes, which at 20 ms apart is 60 ms later.
/// (Upstreaming note: this is the RACK-TLP half of RFC 8985 that smoltcp's
/// tail-loss probe lacks; the scoreboard and recovery entry are the existing
/// SACK ones.)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Rack {
    /// `(start, end, last sent at, lost)`, in sequence order. `lost`: the
    /// time rule declared this record's latest transmission lost and it was
    /// not sent again since, so its bytes are due whatever `sack_high_rxt`
    /// says (a lost repair is repaired again).
    tx: [(TcpSeqNumber, TcpSeqNumber, Instant, bool); RACK_TX_LEN],
    len: usize,
    /// The end of the newest recorded data: only data above it is new.
    high_tx: Option<TcpSeqNumber>,
    /// Reorder window multiplier, 1..=RACK_REO_MULT_MAX.
    reo_mult: u8,
}

/// cmux patch: RFC 8985's RACK_sent_after, inverted: `a` (send time, end
/// sequence) went out before `b`. Segments sent in the same poll share a
/// timestamp; the lower end sequence went first.
fn rack_sent_before(a: (Instant, TcpSeqNumber), b: (Instant, TcpSeqNumber)) -> bool {
    a.0 < b.0 || (a.0 == b.0 && a.1 < b.1)
}

impl Default for Rack {
    fn default() -> Self {
        Self {
            tx: [(
                TcpSeqNumber::default(),
                TcpSeqNumber::default(),
                Instant::ZERO,
                false,
            ); RACK_TX_LEN],
            len: 0,
            high_tx: None,
            reo_mult: 1,
        }
    }
}

impl Rack {
    fn clear(&mut self) {
        self.len = 0;
        self.high_tx = None;
    }

    /// Note that `[start, end)` was sent at `now`. New data is appended;
    /// retransmitted data restarts the clock of the records it overlaps and
    /// is in flight again, not lost. A record only partly resent is split
    /// first (while there is room), so its other bytes keep their clock.
    fn on_send(&mut self, start: TcpSeqNumber, end: TcpSeqNumber, now: Instant) {
        if end <= start {
            return;
        }
        let high = self.high_tx.unwrap_or(start);
        if end <= high {
            let mut i = 0;
            while i < self.len {
                let rec = self.tx[i];
                if rec.0 < end && start < rec.1 {
                    if rec.0 < start && self.insert(i, (rec.0, start, rec.2, rec.3)) {
                        i += 1;
                        self.tx[i].0 = start;
                    }
                    let rec = self.tx[i];
                    if end < rec.1 && self.insert(i + 1, (end, rec.1, rec.2, rec.3)) {
                        self.tx[i].1 = end;
                    }
                    self.tx[i].2 = now;
                    self.tx[i].3 = false;
                }
                i += 1;
            }
            return;
        }
        let from = start.max(high);
        if self.len == RACK_TX_LEN {
            self.tx.copy_within(1.., 0);
            self.len -= 1;
        }
        self.tx[self.len] = (from, end, now, false);
        self.len += 1;
        self.high_tx = Some(end);
    }

    /// Put `rec` at `at`, if there is room.
    fn insert(&mut self, at: usize, rec: (TcpSeqNumber, TcpSeqNumber, Instant, bool)) -> bool {
        if self.len == RACK_TX_LEN {
            return false;
        }
        self.tx.copy_within(at..self.len, at + 1);
        self.tx[at] = rec;
        self.len += 1;
        true
    }

    fn prune(&mut self, una: TcpSeqNumber) {
        let gone = self.tx[..self.len]
            .iter()
            .take_while(|r| r.1 <= una)
            .count();
        if gone > 0 {
            self.tx.copy_within(gone..self.len, 0);
            self.len -= gone;
        }
    }
}

/// cmux patch: the scoreboard's verdict for a sender in SACK loss recovery.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct SackScan {
    /// The next lost bytes not yet retransmitted in this recovery: their
    /// start and how many there are before the next SACKed range.
    next_retransmit: Option<(TcpSeqNumber, usize)>,
    /// Bytes deemed lost and not yet retransmitted: they are out of the pipe.
    lost_bytes: usize,
    /// A hole is lost by the duplicate threshold, not only by early retransmit.
    congestion: bool,
}

impl SackScan {
    /// `[from, to)` is lost and due; ranges come lowest first.
    fn add_lost(&mut self, from: TcpSeqNumber, to: TcpSeqNumber) {
        self.lost_bytes += to - from;
        match &mut self.next_retransmit {
            None => self.next_retransmit = Some((from, to - from)),
            Some((start, len)) if *start + *len == from => *len += to - from,
            Some(_) => {}
        }
    }
}

impl Timer {
    fn new() -> Timer {
        Timer::Idle {
            keep_alive_at: None,
        }
    }

    fn should_keep_alive(&self, timestamp: Instant) -> bool {
        match *self {
            Timer::Idle {
                keep_alive_at: Some(keep_alive_at),
            } if timestamp >= keep_alive_at => true,
            _ => false,
        }
    }

    fn should_retransmit(&self, timestamp: Instant) -> bool {
        match *self {
            Timer::Retransmit { expires_at } if timestamp >= expires_at => true,
            Timer::FastRetransmit => true,
            Timer::TailLossProbe { expires_at, .. } if timestamp >= expires_at => true,
            _ => false,
        }
    }

    fn should_close(&self, timestamp: Instant) -> bool {
        match *self {
            Timer::Close { expires_at } if timestamp >= expires_at => true,
            _ => false,
        }
    }

    fn should_zero_window_probe(&self, timestamp: Instant) -> bool {
        match *self {
            Timer::ZeroWindowProbe { expires_at, .. } if timestamp >= expires_at => true,
            _ => false,
        }
    }

    fn poll_at(&self) -> PollAt {
        match *self {
            Timer::Idle {
                keep_alive_at: Some(keep_alive_at),
            } => PollAt::Time(keep_alive_at),
            Timer::Idle {
                keep_alive_at: None,
            } => PollAt::Ingress,
            Timer::ZeroWindowProbe { expires_at, .. } => PollAt::Time(expires_at),
            Timer::Retransmit { expires_at, .. } => PollAt::Time(expires_at),
            Timer::FastRetransmit => PollAt::Now,
            Timer::TailLossProbe { expires_at, .. } => PollAt::Time(expires_at),
            Timer::Close { expires_at } => PollAt::Time(expires_at),
        }
    }

    fn set_for_idle(&mut self, timestamp: Instant, interval: Option<Duration>) {
        *self = Timer::Idle {
            keep_alive_at: interval.map(|interval| timestamp + interval),
        }
    }

    fn set_keep_alive(&mut self) {
        if let Timer::Idle { keep_alive_at } = self
            && keep_alive_at.is_none()
        {
            *keep_alive_at = Some(Instant::from_millis(0))
        }
    }

    fn cancel_keep_alive(&mut self) {
        if let Timer::Idle { keep_alive_at } = self {
            *keep_alive_at = None;
        }
    }

    fn rewind_keep_alive(&mut self, timestamp: Instant, interval: Option<Duration>) {
        if let Timer::Idle { keep_alive_at } = self {
            *keep_alive_at = interval.map(|interval| timestamp + interval)
        }
    }

    fn set_for_retransmit(&mut self, timestamp: Instant, delay: Duration) {
        match *self {
            Timer::Idle { .. }
            | Timer::FastRetransmit
            | Timer::Retransmit { .. }
            | Timer::TailLossProbe { .. }
            | Timer::ZeroWindowProbe { .. } => {
                *self = Timer::Retransmit {
                    expires_at: timestamp + delay,
                }
            }
            Timer::Close { .. } => (),
        }
    }

    /// cmux patch: like [`Timer::set_for_retransmit`], with a probe at
    /// `probe` before the RTO at `rto`.
    fn set_for_tail_loss_probe(&mut self, timestamp: Instant, probe: Duration, rto: Duration) {
        match *self {
            Timer::Close { .. } => (),
            _ => {
                *self = Timer::TailLossProbe {
                    expires_at: timestamp + probe,
                    rto_at: timestamp + rto,
                }
            }
        }
    }

    fn set_for_fast_retransmit(&mut self) {
        *self = Timer::FastRetransmit
    }

    fn set_for_close(&mut self, timestamp: Instant) {
        *self = Timer::Close {
            expires_at: timestamp + CLOSE_DELAY,
        }
    }

    fn set_for_zero_window_probe(&mut self, timestamp: Instant, delay: Duration) {
        *self = Timer::ZeroWindowProbe {
            expires_at: timestamp + delay,
            delay,
        }
    }

    fn rewind_zero_window_probe(&mut self, timestamp: Instant) {
        if let Timer::ZeroWindowProbe { mut delay, .. } = *self {
            delay = (delay * 2).min(Duration::from_millis(RTTE_MAX_RTO as _));
            *self = Timer::ZeroWindowProbe {
                expires_at: timestamp + delay,
                delay,
            }
        }
    }

    fn is_idle(&self) -> bool {
        matches!(self, Timer::Idle { .. })
    }

    fn is_zero_window_probe(&self) -> bool {
        matches!(self, Timer::ZeroWindowProbe { .. })
    }

    fn is_retransmit(&self) -> bool {
        matches!(
            self,
            Timer::Retransmit { .. } | Timer::FastRetransmit | Timer::TailLossProbe { .. }
        )
    }
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
enum AckDelayTimer {
    Idle,
    Waiting(Instant),
    Immediate,
}

#[derive(Debug, Copy, Clone, Eq, PartialEq)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
struct Tuple {
    local: IpEndpoint,
    remote: IpEndpoint,
}

impl Display for Tuple {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}", self.local, self.remote)
    }
}

/// A congestion control algorithm.
#[derive(Debug, Copy, Clone, Eq, PartialEq)]
#[cfg_attr(feature = "defmt", derive(defmt::Format))]
pub enum CongestionControl {
    None,

    #[cfg(feature = "socket-tcp-reno")]
    Reno,

    #[cfg(feature = "socket-tcp-cubic")]
    Cubic,

    /// cmux patch: a BBR-style model-based controller (RFD 0142 O1): its
    /// window follows the measured bottleneck rate and minimum RTT, so random
    /// loss does not shrink it.
    #[cfg(feature = "socket-tcp-bbr")]
    Bbr,
}

/// A Transmission Control Protocol socket.
///
/// A TCP socket may passively listen for connections or actively connect to another endpoint.
/// Note that, for listening sockets, there is no "backlog"; to be able to simultaneously
/// accept several connections, as many sockets must be allocated, or any new connection
/// attempts will be reset.
#[derive(Debug)]
pub struct Socket<'a> {
    state: State,
    timer: Timer,
    rtte: RttEstimator,
    assembler: Assembler,
    rx_buffer: SocketBuffer<'a>,
    rx_fin_received: bool,
    tx_buffer: SocketBuffer<'a>,
    /// Interval after which, if no inbound packets are received, the connection is aborted.
    timeout: Option<Duration>,
    /// Interval at which keep-alive packets will be sent.
    keep_alive: Option<Duration>,
    /// The time-to-live (IPv4) or hop limit (IPv6) value used in outgoing packets.
    hop_limit: Option<u8>,
    /// Address passed to listen(). Listen address is set when listen() is called and
    /// used every time the socket is reset back to the LISTEN state.
    listen_endpoint: IpListenEndpoint,
    /// Current 4-tuple (local and remote endpoints).
    tuple: Option<Tuple>,
    /// The sequence number corresponding to the beginning of the transmit buffer.
    /// I.e. an ACK(local_seq_no+n) packet removes n bytes from the transmit buffer.
    local_seq_no: TcpSeqNumber,
    /// The sequence number corresponding to the beginning of the receive buffer.
    /// I.e. userspace reading n bytes adds n to remote_seq_no.
    remote_seq_no: TcpSeqNumber,
    /// The last sequence number sent.
    /// I.e. in an idle socket, local_seq_no+tx_buffer.len().
    remote_last_seq: TcpSeqNumber,
    /// cmux patch: how far the highest sequence number ever sent (SND.MAX)
    /// lies past `remote_last_seq`: nonzero only after a retransmission
    /// timeout rewound `remote_last_seq` to resend everything.
    remote_rewound: usize,
    /// The last acknowledgement number sent.
    /// I.e. in an idle socket, remote_seq_no+rx_buffer.len().
    remote_last_ack: Option<TcpSeqNumber>,
    /// The last window length sent.
    remote_last_win: u16,
    /// The sending window scaling factor advertised to remotes which support RFC 1323.
    /// It is zero if the window <= 64KiB and/or the remote does not support it.
    remote_win_shift: u8,
    /// The remote window size, relative to local_seq_no
    /// I.e. we're allowed to send octets until local_seq_no+remote_win_len
    remote_win_len: usize,
    /// The receive window scaling factor for remotes which support RFC 1323, None if unsupported.
    remote_win_scale: Option<u8>,
    /// Whether or not the remote supports selective ACK as described in RFC 2018.
    remote_has_sack: bool,
    /// The maximum number of data octets that the remote side may receive.
    remote_mss: usize,
    /// The timestamp of the last packet received.
    remote_last_ts: Option<Instant>,
    /// The sequence number of the last packet received, used for sACK
    local_rx_last_seq: Option<TcpSeqNumber>,
    /// The ACK number of the last packet received.
    local_rx_last_ack: Option<TcpSeqNumber>,
    /// The number of packets received directly after
    /// each other which have the same ACK number.
    local_rx_dup_acks: u8,
    /// If a fast retransmit needs to occur
    pending_fast_retransmit: bool,
    /// cmux patch: the allowance for the peer's delayed ACK in the tail-loss
    /// probe timeout, or `None` when probes are off (the default).
    tail_loss_probe: Option<Duration>,
    /// cmux patch: a probe went out and no ACK of new data has come since.
    tail_loss_probe_sent: bool,
    /// cmux patch: act on the peer's SACK blocks (RFC 6675 loss recovery).
    /// Off by default; it takes effect only when the peer permitted SACK.
    sack_recovery: bool,
    /// cmux patch: the ranges the peer SACKed above the cumulative ACK.
    sack_scoreboard: SackScoreboard,
    /// cmux patch: SACK loss recovery lasts until the cumulative ACK reaches
    /// this (the highest sequence sent when it began); `None` outside it.
    sack_recovery_point: Option<TcpSeqNumber>,
    /// cmux patch: lost bytes below this were retransmitted in this recovery.
    sack_high_rxt: TcpSeqNumber,
    /// cmux patch: this recovery episode already cut the congestion window.
    sack_window_cut: bool,
    /// cmux patch: the head hole's last SACK resend, as (the head, the
    /// highest sequence sent when it went out). The head still
    /// unacknowledged once three segments of data sent after it were SACKed
    /// (Linux's `tcp_mark_lost_retrans`) means the resend was lost too: it
    /// goes again at once, instead of after an RTO that Karn's backoff can
    /// stretch past the user timeout.
    sack_head_rxt: Option<(TcpSeqNumber, TcpSeqNumber)>,
    /// cmux patch: RACK time-based loss detection state.
    rack: Rack,
    /// cmux patch: the largest segment our own path takes (the interface MTU
    /// less headers), learned at the handshake. SACK recovery counts and
    /// admits repairs in min(this, remote MSS), the segments actually sent.
    local_mss: usize,
    /// cmux patch: the path under the connection changed; the next RTO
    /// branch resends without backing off ([path_changed](#method.path_changed)).
    path_change_retransmit: bool,
    /// cmux patch: the resend [path_changed](#method.path_changed) forces is
    /// for a new route ([route_changed](#method.route_changed)).
    route_change_retransmit: bool,
    /// cmux patch: a route change resent everything up to here; until the
    /// cumulative ACK passes it, plain duplicate ACKs are that resend's
    /// echoes ([route_changed](#method.route_changed)).
    path_change_resent: Option<TcpSeqNumber>,
    /// cmux patch: retransmission is held while the peer is silent on purpose
    /// ([set_retransmit_paused](#method.set_retransmit_paused)).
    retransmit_paused: bool,
    /// cmux patch: lower the segment size when full segments keep timing out
    /// ([set_black_hole_fallback](#method.set_black_hole_fallback)).
    black_hole_fallback: bool,
    /// cmux patch: the most data in the network at once, below the congestion
    /// window ([set_send_window_cap](#method.set_send_window_cap)).
    send_window_cap: Option<usize>,
    /// cmux patch: retransmission timeouts in a row, with no ACK of new data
    /// between them, of a head segment larger than the base.
    black_hole_rtos: u8,
    /// cmux patch: the segment size black-hole fallback lowered this
    /// connection to (an MSS, before options); `None` while it has not.
    path_mss_cap: Option<usize>,
    /// cmux patch: losses of data sent below this happened before the link
    /// under the connection began repairing its own losses
    /// ([link_repairs_losses](#method.link_repairs_losses)); they cut no window.
    repaired_below: Option<TcpSeqNumber>,
    /// cmux patch: the congestion controller as it was before the latest
    /// window cut, and the sequence that cut's episode lasts until.
    window_before_cut: Option<(congestion::AnyController, TcpSeqNumber)>,
    /// cmux patch: the first unacknowledged octet when a retransmission timer
    /// last fired, and the controller before an RTO cut its window: restored
    /// when the peer reports that resend as a duplicate (`process_sack`).
    timer_resent: Option<(TcpSeqNumber, Option<congestion::AnyController>)>,

    /// Duration for Delayed ACK. If None no ACKs will be delayed.
    ack_delay: Option<Duration>,
    /// Delayed ack timer. If set, packets containing exclusively
    /// ACK or window updates (ie, no data) won't be sent until expiry.
    ack_delay_timer: AckDelayTimer,

    /// Used for rate-limiting: No more challenge ACKs will be sent until this instant.
    challenge_ack_timer: Instant,

    /// Nagle's Algorithm enabled.
    nagle: bool,

    /// The congestion control algorithm.
    congestion_controller: congestion::AnyController,

    /// tsval generator - if some, tcp timestamp is enabled
    tsval_generator: Option<TcpTimestampGenerator>,

    /// 0 if not seen or timestamp not enabled
    last_remote_tsval: u32,

    #[cfg(feature = "async")]
    rx_waker: WakerRegistration,
    #[cfg(feature = "async")]
    tx_waker: WakerRegistration,

    /// If this is set, we will not send a SYN|ACK until this is unset.
    #[cfg(feature = "socket-tcp-pause-synack")]
    synack_paused: bool,

    /// cmux patch: data on the SYN (`set_syn_data`).
    syn_data: bool,
    /// cmux patch: this listening socket took data from the peer's SYN; it is
    /// in the receive buffer and the SYN|ACK acknowledges it.
    syn_data_in: bool,
    /// cmux patch: the SYN|ACK acknowledging `syn_data_in` has been sent.
    syn_data_acked: bool,
    /// cmux patch: how long a connecting socket with `syn_data` holds its
    /// SYN for the first write (`set_syn_data_hold`).
    syn_data_hold: Duration,
    /// cmux patch: until when this connect's SYN waits for that write.
    syn_hold_until: Option<Instant>,
    /// cmux patch: the peer acknowledged this connect's SYN data on a segment
    /// that reached us before its SYN|ACK. The SYN goes again at once, and
    /// bare: the peer has the data.
    syn_data_taken: bool,
    /// cmux patch: how long a held SYN waits after the first write for the
    /// writes right behind it (`set_syn_data_coalesce`).
    syn_data_coalesce: Duration,
    /// cmux patch: when that wait ends, set by the first dispatch to see a
    /// write before the SYN.
    syn_coalesce_until: Option<Instant>,
}

const DEFAULT_MSS: usize = 536;

/// cmux patch: the most option bytes our SYN carries (MSS, window scale,
/// SACK permitted, timestamps, padding), kept free when data rides on it.
const SYN_OPTIONS_MAX: usize = 40;

/// cmux patch: the IP packet size every IPv6 path carries (RFC 8200's minimum
/// link MTU). Black-hole fallback sends segments that fit it.
const BLACK_HOLE_BASE_MTU: usize = 1280;

/// cmux patch: consecutive retransmission timeouts of a segment larger than the
/// base before black-hole fallback lowers the segment size.
const BLACK_HOLE_RTOS: u8 = 2;

/// Minimum MSS we accept from the remote, same value as Linux's `TCP_MIN_SND_MSS`.
/// Without it, a peer advertising a tiny MSS could force segments to carry little
/// or no payload once the TCP options length is subtracted from the effective MSS,
/// stalling the connection in an endless stream of empty segments.
///
/// Must exceed the maximum possible length of the TCP options (currently 12, for
/// timestamps) so that every segment carries some payload.
const MIN_REMOTE_MSS: usize = 48;

impl<'a> Socket<'a> {
    #[allow(unused_comparisons)] // small usize platforms always pass rx_capacity check
    /// Create a socket using the given buffers.
    pub fn new<T>(rx_buffer: T, tx_buffer: T) -> Socket<'a>
    where
        T: Into<SocketBuffer<'a>>,
    {
        let (rx_buffer, tx_buffer) = (rx_buffer.into(), tx_buffer.into());
        let rx_capacity = rx_buffer.capacity();

        // From RFC 1323:
        // [...] the above constraints imply that 2 * the max window size must be less
        // than 2**31 [...] Thus, the shift count must be limited to 14 (which allows
        // windows of 2**30 = 1 Gbyte).
        #[cfg(not(target_pointer_width = "16"))] // Prevent overflow
        if rx_capacity > (1 << 30) {
            panic!("receiving buffer too large, cannot exceed 1 GiB")
        }
        let rx_cap_log2 = mem::size_of::<usize>() * 8 - rx_capacity.leading_zeros() as usize;

        Socket {
            state: State::Closed,
            timer: Timer::new(),
            rtte: RttEstimator::default(),
            assembler: Assembler::new(),
            tx_buffer,
            rx_buffer,
            rx_fin_received: false,
            timeout: None,
            keep_alive: None,
            hop_limit: None,
            listen_endpoint: IpListenEndpoint::default(),
            tuple: None,
            local_seq_no: TcpSeqNumber::default(),
            remote_seq_no: TcpSeqNumber::default(),
            remote_last_seq: TcpSeqNumber::default(),
            remote_rewound: 0,
            remote_last_ack: None,
            remote_last_win: 0,
            remote_win_len: 0,
            remote_win_shift: rx_cap_log2.saturating_sub(16) as u8,
            remote_win_scale: None,
            remote_has_sack: false,
            remote_mss: DEFAULT_MSS,
            remote_last_ts: None,
            local_rx_last_ack: None,
            local_rx_last_seq: None,
            local_rx_dup_acks: 0,
            pending_fast_retransmit: false,
            tail_loss_probe: None,
            tail_loss_probe_sent: false,
            sack_recovery: false,
            sack_scoreboard: SackScoreboard::default(),
            sack_recovery_point: None,
            sack_high_rxt: TcpSeqNumber::default(),
            sack_head_rxt: None,
            sack_window_cut: false,
            rack: Rack::default(),
            local_mss: usize::MAX,
            path_change_retransmit: false,
            route_change_retransmit: false,
            path_change_resent: None,
            retransmit_paused: false,
            black_hole_fallback: false,
            send_window_cap: None,
            black_hole_rtos: 0,
            path_mss_cap: None,
            repaired_below: None,
            window_before_cut: None,
            timer_resent: None,
            ack_delay: Some(ACK_DELAY_DEFAULT),
            ack_delay_timer: AckDelayTimer::Idle,
            challenge_ack_timer: Instant::from_secs(0),
            nagle: true,
            tsval_generator: None,
            last_remote_tsval: 0,
            congestion_controller: congestion::AnyController::new(),

            #[cfg(feature = "async")]
            rx_waker: WakerRegistration::new(),
            #[cfg(feature = "async")]
            tx_waker: WakerRegistration::new(),

            #[cfg(feature = "socket-tcp-pause-synack")]
            synack_paused: false,

            syn_data: false,
            syn_data_in: false,
            syn_data_acked: false,
            syn_data_hold: Duration::ZERO,
            syn_data_taken: false,
            syn_data_coalesce: Duration::ZERO,
            syn_coalesce_until: None,
            syn_hold_until: None,
        }
    }

    /// Enable or disable TCP Timestamp.
    pub fn set_tsval_generator(&mut self, generator: Option<TcpTimestampGenerator>) {
        self.tsval_generator = generator;
    }

    /// Return whether TCP Timestamp is enabled.
    pub fn timestamp_enabled(&self) -> bool {
        self.tsval_generator.is_some()
    }

    /// Set an algorithm for congestion control.
    ///
    /// `CongestionControl::None` indicates that no congestion control is applied.
    /// Options `CongestionControl::Cubic` and `CongestionControl::Reno` are also available.
    /// To use Reno and Cubic, please enable the `socket-tcp-reno` and `socket-tcp-cubic` features
    /// in the `smoltcp` crate, respectively.
    ///
    /// `CongestionControl::Reno` is a classic congestion control algorithm valued for its simplicity.
    /// Despite having a lower algorithmic complexity than `Cubic`,
    /// it is less efficient in terms of bandwidth usage.
    ///
    /// `CongestionControl::Cubic` represents a modern congestion control algorithm designed to
    /// be more efficient and fair compared to `CongestionControl::Reno`.
    /// It is the default choice for Linux, Windows, and macOS.
    /// `CongestionControl::Cubic` relies on double precision (`f64`) floating point operations, which may cause issues in some contexts:
    /// * Small embedded processors (such as Cortex-M0, Cortex-M1, and Cortex-M3) do not have an FPU, and floating point operations consume significant amounts of CPU time and Flash space.
    /// * Interrupt handlers should almost always avoid floating-point operations.
    /// * Kernel-mode code on desktop processors usually avoids FPU operations to reduce the penalty of saving and restoring FPU registers.
    ///
    /// In all these cases, `CongestionControl::Reno` is a better choice of congestion control algorithm.
    pub fn set_congestion_control(&mut self, congestion_control: CongestionControl) {
        use congestion::*;

        self.congestion_controller = match congestion_control {
            CongestionControl::None => AnyController::None(no_control::NoControl),

            #[cfg(feature = "socket-tcp-reno")]
            CongestionControl::Reno => AnyController::Reno(reno::Reno::new()),

            #[cfg(feature = "socket-tcp-cubic")]
            CongestionControl::Cubic => AnyController::Cubic(cubic::Cubic::new()),

            #[cfg(feature = "socket-tcp-bbr")]
            CongestionControl::Bbr => AnyController::Bbr(bbr::Bbr::new()),
        }
    }

    /// Return the current congestion control algorithm.
    pub fn congestion_control(&self) -> CongestionControl {
        use congestion::*;

        match self.congestion_controller {
            AnyController::None(_) => CongestionControl::None,

            #[cfg(feature = "socket-tcp-reno")]
            AnyController::Reno(_) => CongestionControl::Reno,

            #[cfg(feature = "socket-tcp-cubic")]
            AnyController::Cubic(_) => CongestionControl::Cubic,

            #[cfg(feature = "socket-tcp-bbr")]
            AnyController::Bbr(_) => CongestionControl::Bbr,
        }
    }

    /// Register a waker for receive operations.
    ///
    /// The waker is woken on state changes that might affect the return value
    /// of `recv` method calls, such as receiving data, or the socket closing.
    ///
    /// Notes:
    ///
    /// - Only one waker can be registered at a time. If another waker was previously registered,
    ///   it is overwritten and will no longer be woken.
    /// - The Waker is woken only once. Once woken, you must register it again to receive more wakes.
    /// - "Spurious wakes" are allowed: a wake doesn't guarantee the result of `recv` has
    ///   necessarily changed.
    #[cfg(feature = "async")]
    pub fn register_recv_waker(&mut self, waker: &Waker) {
        self.rx_waker.register(waker)
    }

    /// Register a waker for send operations.
    ///
    /// The waker is woken on state changes that might affect the return value
    /// of `send` method calls, such as space becoming available in the transmit
    /// buffer, or the socket closing.
    ///
    /// Notes:
    ///
    /// - Only one waker can be registered at a time. If another waker was previously registered,
    ///   it is overwritten and will no longer be woken.
    /// - The Waker is woken only once. Once woken, you must register it again to receive more wakes.
    /// - "Spurious wakes" are allowed: a wake doesn't guarantee the result of `send` has
    ///   necessarily changed.
    #[cfg(feature = "async")]
    pub fn register_send_waker(&mut self, waker: &Waker) {
        self.tx_waker.register(waker)
    }

    /// Return the timeout duration.
    ///
    /// See also the [set_timeout](#method.set_timeout) method.
    pub fn timeout(&self) -> Option<Duration> {
        self.timeout
    }

    /// Return the ACK delay duration.
    ///
    /// See also the [set_ack_delay](#method.set_ack_delay) method.
    pub fn ack_delay(&self) -> Option<Duration> {
        self.ack_delay
    }

    /// Return the minimum retransmission timeout.
    ///
    /// See also the [set_min_rto](#method.set_min_rto) method.
    pub fn min_rto(&self) -> Duration {
        Duration::from_millis(self.rtte.min_rto as u64)
    }

    /// Return the retransmission timeout used before the first RTT measurement.
    ///
    /// See also the [set_initial_rto](#method.set_initial_rto) method.
    pub fn initial_rto(&self) -> Duration {
        Duration::from_millis(self.rtte.initial_rto as u64)
    }

    /// cmux patch: the retransmission timeout the next timer is armed with.
    pub fn retransmission_timeout(&self) -> Duration {
        Duration::from_millis(self.rtte.rto as u64)
    }

    /// Return whether Nagle's Algorithm is enabled.
    ///
    /// See also the [set_nagle_enabled](#method.set_nagle_enabled) method.
    pub fn nagle_enabled(&self) -> bool {
        self.nagle
    }

    /// Pause sending of SYN|ACK packets.
    ///
    /// When this flag is set, the socket will get stuck in `SynReceived` state without sending
    /// any SYN|ACK packets back, until this flag is unset. This is useful for certain niche TCP
    /// proxy usecases.
    #[cfg(feature = "socket-tcp-pause-synack")]
    pub fn pause_synack(&mut self, pause: bool) {
        self.synack_paused = pause;
    }

    /// cmux patch: carry data on the SYN, both ways.
    ///
    /// Connecting, bytes sent before the SYN goes out ride on it (up to a
    /// segment). A peer that takes them acknowledges them in its SYN|ACK; one
    /// that ignores them acknowledges only the SYN, and they are sent again
    /// as ordinary data once the connection is established.
    ///
    /// Listening, data on a peer's SYN is kept and acknowledged by the
    /// SYN|ACK. Once the SYN|ACK has gone out ([`Socket::syn_data_acked`]),
    /// the data can be read and replies sent, before the handshake's last
    /// ACK arrives. The peer is authenticated by the tunnel below, so no
    /// cookie (RFC 7413) guards it.
    pub fn set_syn_data(&mut self, enabled: bool) {
        self.syn_data = enabled;
    }

    /// cmux patch: whether data on the SYN is enabled (`set_syn_data`).
    pub fn syn_data(&self) -> bool {
        self.syn_data
    }

    /// cmux patch: with `syn_data`, a connect holds its SYN up to `hold`
    /// for the first write so the write rides on it. Zero (the default)
    /// sends the SYN at once.
    pub fn set_syn_data_hold(&mut self, hold: Duration) {
        self.syn_data_hold = hold;
    }

    /// cmux patch: with a hold (`set_syn_data_hold`), a SYN that carries the
    /// first write waits up to `coalesce` past it for the writes right behind
    /// it, within the hold. An owner that writes a request as two writes (a
    /// channel open, then its first request) gets both on the SYN, so the
    /// peer answers the request a round trip sooner. Zero (the default)
    /// sends the SYN on the first write.
    pub fn set_syn_data_coalesce(&mut self, coalesce: Duration) {
        self.syn_data_coalesce = coalesce;
    }

    /// cmux patch: the connect's SYN is waiting for the first write
    /// (`set_syn_data_hold`), or for the writes behind it
    /// (`set_syn_data_coalesce`).
    fn syn_held(&self, now: Instant) -> Option<Instant> {
        let until = self.syn_hold_until?;
        if !self.syn_data_open() || now >= until {
            return None;
        }
        if self.tx_buffer.is_empty() {
            return Some(until);
        }
        match self.syn_coalesce_until {
            Some(coalesce) if now < coalesce && !self.syn_data_full() => Some(coalesce.min(until)),
            _ => None,
        }
    }

    /// cmux patch: the transmit buffer fills a default-sized segment less the
    /// SYN's options, so the SYN goes rather than wait for more writes. (The
    /// SYN may carry more on a tunnel with a larger MTU; the wait is short.)
    fn syn_data_full(&self) -> bool {
        self.tx_buffer.len() >= self.remote_mss.saturating_sub(SYN_OPTIONS_MAX)
    }

    /// cmux patch: a listening socket took data from the peer's SYN and its
    /// SYN|ACK, which acknowledges that data, has been sent. The data may be
    /// read, and replies sent, from now on.
    pub fn syn_data_acked(&self) -> bool {
        self.state == State::SynReceived && self.syn_data_acked
    }

    /// cmux patch: the socket connects with data on its SYN and the SYN is
    /// not out yet, so a write now rides on it.
    fn syn_data_open(&self) -> bool {
        self.state == State::SynSent && self.syn_data && self.remote_last_seq == self.local_seq_no
    }

    /// Return the current window field value, including scaling according to RFC 1323.
    ///
    /// Used in internal calculations as well as packet generation.
    #[inline]
    fn scaled_window(&self) -> u16 {
        u16::try_from(self.rx_buffer.window() >> self.remote_win_shift).unwrap_or(u16::MAX)
    }

    /// Return the last window field value, including scaling according to RFC 1323.
    ///
    /// Used in internal calculations as well as packet generation.
    ///
    /// Unlike `remote_last_win`, we take into account new packets received (but not acknowledged)
    /// since the last window update and adjust the window length accordingly. This ensures a fair
    /// comparison between the last window length and the new window length we're going to
    /// advertise.
    #[inline]
    fn last_scaled_window(&self) -> Option<u16> {
        let last_ack = self.remote_last_ack?;
        let next_ack = self.remote_seq_no + self.rx_buffer.len();

        let last_win = (self.remote_last_win as usize) << self.remote_win_shift;
        let last_win_adjusted = last_win.saturating_sub(next_ack - last_ack);

        Some(u16::try_from(last_win_adjusted >> self.remote_win_shift).unwrap_or(u16::MAX))
    }

    /// Set the timeout duration.
    ///
    /// A socket with a timeout duration set will abort the connection if either of the following
    /// occurs:
    ///
    ///   * After a [connect](#method.connect) call, the remote endpoint does not respond within
    ///     the specified duration;
    ///   * After establishing a connection, there is data in the transmit buffer and the remote
    ///     endpoint exceeds the specified duration between any two packets it sends;
    ///   * After enabling [keep-alive](#method.set_keep_alive), the remote endpoint exceeds
    ///     the specified duration between any two packets it sends.
    pub fn set_timeout(&mut self, duration: Option<Duration>) {
        self.timeout = duration
    }

    /// Set the ACK delay duration.
    ///
    /// By default, the ACK delay is set to 10ms.
    pub fn set_ack_delay(&mut self, duration: Option<Duration>) {
        self.ack_delay = duration
    }

    /// Set the minimum retransmission timeout.
    ///
    /// The RTO computed from the RTT estimate is never allowed below this value.
    /// By default it is 1s, as recommended by RFC 6298 (2.4).
    ///
    /// On links whose round-trip time is far below a second, such as virtio, TAP, or a local
    /// Ethernet segment, this floor rather than the estimate determines the RTO, so a single lost
    /// segment costs a full second to recover.
    ///
    /// Setting this below the remote peer's delayed-ACK timer turns every delayed
    /// ACK into a spurious retransmission. [set_ack_delay](#method.set_ack_delay)
    /// delays ACKs by 10ms by default.
    ///
    /// The value is clamped to 1ms..=60s, and is preserved across [listen](#method.listen) and
    /// [connect](#method.connect). Raising it takes effect immediately.
    /// Lowering it takes effect at the next RTT measurement.
    pub fn set_min_rto(&mut self, duration: Duration) {
        self.rtte.min_rto = rto_millis(duration);
        self.rtte.rto = self.rtte.rto.max(self.rtte.min_rto);
    }

    /// cmux patch: turn tail-loss probes (RFC 8985 section 7) on or off.
    ///
    /// A segment lost at the end of a burst draws no duplicate ACKs, so without
    /// a probe only the retransmission timeout resends it, and the timeout then
    /// collapses the congestion window and resends everything in flight. With
    /// probes on, once `max(2 * SRTT, 10 ms) + max_ack_delay` passes with no
    /// ACK of new data, the socket resends the oldest unacknowledged segment once,
    /// leaving the congestion window as it is. With no selective ACKs that segment
    /// is where the receiver's first hole is, when there is one. The RTO keeps
    /// its deadline; a probe is sent only when it would come before it, only
    /// after an RTT measurement, and at most once per ACK of new data.
    ///
    /// `max_ack_delay` is how long the peer may hold an ACK
    /// ([set_ack_delay](#method.set_ack_delay) on a smoltcp peer, 10 ms by default).
    /// `None` (the default) turns probes off. The value is preserved across
    /// [listen](#method.listen) and [connect](#method.connect).
    pub fn set_tail_loss_probe(&mut self, max_ack_delay: Option<Duration>) {
        self.tail_loss_probe = max_ack_delay;
        // A probe already armed is dropped, and its RTO stays.
        if max_ack_delay.is_none()
            && let Timer::TailLossProbe { rto_at, .. } = self.timer
        {
            self.timer = Timer::Retransmit { expires_at: rto_at };
        }
    }

    /// cmux patch: the path under this connection carries traffic again.
    ///
    /// A tunnel whose path was silent and is heard again (a blackout ended,
    /// a held peer came back) calls this; one whose datagrams moved to
    /// another route calls [route_changed](#method.route_changed), which
    /// does this and more. Whatever was in flight may have been lost while
    /// the path was down, where its retransmissions were lost too and backed
    /// the timer off; waiting out that timer is the stall. With data
    /// unacknowledged, the socket resends from the oldest unacknowledged
    /// byte at its next poll, as an RTO would (slow start included), but the
    /// RTO goes back to what the RTT estimate gives instead of doubling. With
    /// nothing in flight it resends nothing. Either way it lifts a
    /// black-hole fallback's segment size cap.
    pub fn path_changed(&mut self) {
        // The path may carry full segments again (black-hole fallback).
        self.black_hole_rtos = 0;
        if self.path_mss_cap.take().is_some() {
            let mss = self.sack_segment();
            self.congestion_controller.inner_mut().set_mss(mss);
        }
        let in_flight = matches!(
            self.timer,
            Timer::Retransmit { .. } | Timer::TailLossProbe { .. }
        );
        if !in_flight || matches!(self.state, State::Closed | State::Listen | State::TimeWait) {
            return;
        }
        self.path_change_retransmit = true;
        self.timer = Timer::Retransmit {
            expires_at: Instant::from_micros(0),
        };
    }

    /// cmux patch: the tunnel moved this connection to another route.
    ///
    /// A tunnel whose datagrams now go another way (the old route went quiet
    /// and they go on every route, the carrier switched, the peer roamed)
    /// calls this instead of [path_changed](#method.path_changed). It resends
    /// what is in flight the same way, and the connection also forgets what
    /// it learned about the old route, as QUIC does on a new path (RFC 9000
    /// section 9.4):
    ///
    /// - the RTT estimate, so the RTO starts over (1 s at least until the new
    ///   route gives a measurement) and no segment sent before is timed;
    /// - the congestion controller's model of the path
    ///   (`Controller::on_path_change`: BBR's minimum RTT and delivery rate);
    /// - losses of what the old route carried: until it is acknowledged, a
    ///   loss cuts no window, and with SACK a duplicate ACK with no blocks
    ///   (the echo of a copy the peer already had) is not counted.
    pub fn route_changed(&mut self) {
        self.rtte.on_path_change();
        self.congestion_controller.inner_mut().on_path_change();
        // A controller saved before a window cut holds the old model too.
        self.window_before_cut = None;
        // Until what the old route carried is acknowledged, a loss cuts no
        // window: it was the old route's (found from the first ACKs the new
        // one brings, with or without a resend here), or it is no loss at
        // all but the duplicate ACKs the resend draws for copies that did
        // arrive. One such cut ended BBR's startup on the new route with the
        // window near its floor, a segment a round from there: a 60 fps
        // stream moved from a LAN to a 150 ms relay ran a second behind for
        // the three seconds it took to grow back.
        let send_max = self.send_max();
        if send_max > self.local_seq_no {
            self.repaired_below = Some(
                self.repaired_below
                    .map_or(send_max, |bound| bound.max(send_max)),
            );
        }
        // Only a resend this change forces is the new route's: a flag left
        // by an earlier change whose resend never went out is not.
        self.path_change_retransmit = false;
        self.path_changed();
        self.route_change_retransmit = self.path_change_retransmit;
    }

    /// cmux patch: hold or resume retransmission.
    ///
    /// A tunnel whose peer went silent on purpose (a phone the OS suspended in
    /// the background) holds it: data in flight stays unacknowledged and is
    /// not resent, by the RTO, a tail-loss probe or a zero-window probe, so the
    /// silence costs no segments. New data is still sent once, and segments
    /// that arrive are answered as usual. Resumed with data in flight, the
    /// socket resends from the oldest unacknowledged byte at its next poll
    /// with the RTO back at the RTT estimate's value, as
    /// [path_changed](#method.path_changed) does: the peer is back. Off by
    /// default; the setting is preserved across [listen](#method.listen) and
    /// [connect](#method.connect).
    pub fn set_retransmit_paused(&mut self, paused: bool) {
        let was = core::mem::replace(&mut self.retransmit_paused, paused);
        if was && !paused {
            self.path_changed();
        }
    }

    /// cmux patch: the link under this connection repairs its own losses
    /// from now on.
    ///
    /// A tunnel that starts sending repair data (cmux-wg's ultra mode, which
    /// Auto turns on at the first loss) calls this. The losses that turned it
    /// on, and any other loss of data already in flight, were the link's
    /// before it repaired anything: they are still resent, but they cut no
    /// congestion window, and a cut one of them already made is undone (the
    /// controller returns to its state before that cut, as an undo after a
    /// spurious retransmission does). A loss of data sent after this call
    /// cuts the window as usual. With nothing in flight and no cut pending it
    /// does nothing.
    pub fn link_repairs_losses(&mut self) {
        if self.remote_last_seq > self.local_seq_no {
            self.repaired_below = Some(self.remote_last_seq);
        }
        if let Some((controller, _)) = self.window_before_cut.take() {
            net_debug!("undoing a window cut: the link repairs losses now");
            self.congestion_controller = controller;
            self.congestion_controller
                .inner_mut()
                .set_remote_window(self.remote_win_len);
        }
    }

    /// cmux patch: before a loss cuts the window. False when the lost data
    /// was sent before the link began repairing losses: no cut. Otherwise
    /// remembers the controller so [`Self::link_repairs_losses`] can undo the cut.
    fn loss_cuts_window(&mut self) -> bool {
        if self
            .repaired_below
            .is_some_and(|bound| self.local_seq_no < bound)
        {
            net_debug!("loss of data sent before the link repaired losses: no window cut");
            return false;
        }
        self.window_before_cut = Some((self.congestion_controller.clone(), self.remote_last_seq));
        true
    }

    /// cmux patch: forget the marks of [`Self::link_repairs_losses`] and of the last
    /// window cut once the cumulative ACK passes them.
    fn prune_loss_marks(&mut self) {
        if self
            .repaired_below
            .is_some_and(|bound| self.local_seq_no >= bound)
        {
            self.repaired_below = None;
        }
        if self
            .window_before_cut
            .as_ref()
            .is_some_and(|(_, until)| self.local_seq_no >= *until)
        {
            self.window_before_cut = None;
        }
        if self
            .path_change_resent
            .is_some_and(|bound| self.local_seq_no > bound)
        {
            self.path_change_resent = None;
        }
    }

    /// cmux patch: octets in the transmit buffer that were never sent (the
    /// queue Linux's `TCP_NOTSENT_LOWAT` bounds). [`Self::send_queue`] also
    /// counts the octets in flight; after a retransmission timeout rewinds
    /// the send point, those count as unsent again until they are resent.
    pub fn unsent_queue(&self) -> usize {
        self.tx_buffer.len().saturating_sub(self.flight_size())
    }

    /// cmux patch: the smoothed round-trip time (RFC 6298 SRTT), `None`
    /// before the first measurement.
    pub fn smoothed_rtt(&self) -> Option<Duration> {
        self.rtte
            .have_measurement
            .then(|| Duration::from_millis(self.rtte.srtt as u64))
    }

    /// cmux patch: the delayed-ACK allowance of tail-loss probes, `None` when they are off.
    pub fn tail_loss_probe(&self) -> Option<Duration> {
        self.tail_loss_probe
    }

    /// cmux patch: the tail-loss probe timeout, when a probe may be armed now.
    fn probe_timeout(&self) -> Option<Duration> {
        let max_ack_delay = self.tail_loss_probe?;
        if self.tail_loss_probe_sent
            || !self.rtte.have_measurement
            || !matches!(self.state, State::Established | State::CloseWait)
        {
            return None;
        }
        let srtt = Duration::from_millis(self.rtte.srtt as u64);
        // RFC 8985 (7.2): the floor applies to 2 * SRTT, before the ACK delay.
        Some((srtt * 2).max(TLP_MIN_PTO) + max_ack_delay)
    }

    /// Start the retransmit timer from `timestamp`: a tail-loss probe first when
    /// one is due before the RTO (cmux patch), else the RTO alone.
    fn arm_retransmit_timer(&mut self, timestamp: Instant) {
        let rto = self.rtte.retransmission_timeout();
        match self.probe_timeout() {
            Some(probe) if probe < rto => self.timer.set_for_tail_loss_probe(timestamp, probe, rto),
            _ => self.timer.set_for_retransmit(timestamp, rto),
        }
    }

    /// cmux patch: turn SACK loss recovery (RFC 6675) on or off.
    ///
    /// smoltcp always offers SACK in its SYN and sends SACK blocks to a peer
    /// that offered it, but as a sender it reads only the cumulative ACK. Under
    /// repeated loss that recovers one hole per round trip, and each partial
    /// ACK cuts the congestion window again. With this on, and when the peer
    /// permitted SACK, the socket keeps a scoreboard of the ranges the peer
    /// holds and, in one recovery episode with a single window cut:
    /// - deems a hole lost once three segments' worth of data (or three
    ///   ranges, or everything sent after it) was SACKed above it;
    /// - cuts the window once per episode, and not at all for an episode whose
    ///   only losses had everything after them SACKed (as with the tail-loss
    ///   probe those replace: a short flight's loss, not a full queue's);
    /// - retransmits only the lost holes, several per round trip if the
    ///   congestion window allows;
    /// - counts SACKed and lost bytes out of the data in flight, so new data
    ///   keeps flowing while holes are repaired.
    ///
    /// A peer that did not permit SACK, or sends no blocks, gets the plain
    /// behavior. The scoreboard is dropped on a retransmission timeout
    /// (RFC 2018 section 8). The value is preserved across
    /// [listen](#method.listen) and [connect](#method.connect).
    pub fn set_sack_recovery(&mut self, enabled: bool) {
        self.sack_recovery = enabled;
        if !enabled {
            self.sack_scoreboard.clear();
            self.sack_recovery_point = None;
            self.rack.clear();
        }
    }

    /// cmux patch: whether SACK loss recovery is on.
    pub fn sack_recovery(&self) -> bool {
        self.sack_recovery
    }

    /// cmux patch: the most data the connection keeps in the network at
    /// once (bytes sent and neither acknowledged nor known lost), below the
    /// congestion window. The receive window bounds how much a connection
    /// could use; this bounds how much it does, so an owner that measures
    /// the path can keep a large buffer for long paths without a whole
    /// buffer of data queued in front of every segment on short ones.
    /// Retransmissions and zero window probes do not wait for it.
    ///
    /// `None` (the default) leaves the congestion and remote windows alone.
    pub fn set_send_window_cap(&mut self, cap: Option<usize>) {
        self.send_window_cap = cap;
    }

    /// cmux patch: the cap [set_send_window_cap](#method.set_send_window_cap) set.
    pub fn send_window_cap(&self) -> Option<usize> {
        self.send_window_cap
    }

    /// cmux patch: turn black-hole fallback (RFC 4821 section 7.7, Linux's
    /// `tcp_mtu_probing=1`) on or off.
    ///
    /// A path whose MTU is below the interface's, and which drops oversized
    /// packets without telling anyone, carries every small segment (the
    /// handshake, ACKs, keystrokes) and loses every full one, so a bulk
    /// transfer stalls for good. With fallback on, after two retransmission
    /// timeouts in a row of a segment larger than a 1280 byte IP packet's (an
    /// MSS of 1240 over IPv4 and 1220 over IPv6), with no ACK of new data
    /// between them, the connection sends segments that size from then on,
    /// starting with the retransmission at hand. Nothing changes on the wire
    /// but the segment size, so it works with any peer.
    /// [path_changed](#method.path_changed) lifts the limit: the new route
    /// may carry full segments.
    ///
    /// Off by default. The value is preserved across [listen](#method.listen)
    /// and [connect](#method.connect).
    pub fn set_black_hole_fallback(&mut self, enabled: bool) {
        self.black_hole_fallback = enabled;
        if !enabled {
            self.black_hole_rtos = 0;
            self.path_mss_cap = None;
        }
    }

    /// cmux patch: the segment size black-hole fallback lowered this
    /// connection to (an MSS, before TCP options), or `None` while it has not.
    pub fn black_hole_mss(&self) -> Option<usize> {
        self.path_mss_cap
    }

    /// cmux patch: the largest segment this socket sends on a path whose
    /// interface takes `interface_mss`, after any black-hole fallback.
    fn capped_mss(&self, interface_mss: usize) -> usize {
        self.path_mss_cap
            .map_or(interface_mss, |cap| interface_mss.min(cap))
    }

    /// cmux patch: at a retransmission timeout, count it toward black-hole
    /// fallback, and lower the segment size once enough came in a row.
    fn black_hole_on_rto(&mut self, cx: &Context, in_flight: usize) {
        if !self.black_hole_fallback || self.path_mss_cap.is_some() {
            return;
        }
        let Some(tuple) = self.tuple else { return };
        let ip_header_len = match tuple.remote.addr {
            #[cfg(feature = "proto-ipv4")]
            IpAddress::Ipv4(_) => crate::wire::IPV4_HEADER_LEN,
            #[cfg(feature = "proto-ipv6")]
            IpAddress::Ipv6(_) => crate::wire::IPV6_HEADER_LEN,
        };
        let base = BLACK_HOLE_BASE_MTU - ip_header_len - TCP_HEADER_LEN;
        let interface_mss = cx.ip_mtu().saturating_sub(ip_header_len + TCP_HEADER_LEN);
        // The head segment that timed out: a full one unless less was in flight.
        let head = in_flight.min(interface_mss.min(self.remote_mss));
        if head <= base {
            self.black_hole_rtos = 0;
            return;
        }
        self.black_hole_rtos += 1;
        if self.black_hole_rtos >= BLACK_HOLE_RTOS {
            net_debug!("black-hole fallback: segments of at most {} bytes", base);
            self.black_hole_rtos = 0;
            self.path_mss_cap = Some(base);
            let mss = self.sack_segment();
            self.congestion_controller.inner_mut().set_mss(mss);
        }
    }

    /// cmux patch: SACK loss recovery applies to this connection.
    fn sack_active(&self) -> bool {
        self.sack_recovery && self.remote_has_sack
    }

    /// cmux patch: the size of the segments this socket sends, the unit SACK
    /// recovery counts lost and SACKed data in. The peer's MSS alone can be
    /// far larger than what our own path takes.
    fn sack_segment(&self) -> usize {
        self.capped_mss(self.local_mss).min(self.remote_mss).max(1)
    }

    /// cmux patch: whether the hole starting at `start` is lost (RFC 6675
    /// IsLost), given what was SACKed above it: `Some(true)` when the
    /// duplicate threshold says so, which is a congestion signal;
    /// `Some(false)` when only the early-retransmit rule does.
    fn sack_hole_is_lost(
        &self,
        start: TcpSeqNumber,
        sacked_above: usize,
        ranges_above: usize,
    ) -> Option<bool> {
        let mss = self.sack_segment();
        let tail_received = self
            .sack_scoreboard
            .ranges()
            .last()
            .is_some_and(|&(_, end)| end >= self.remote_last_seq);
        if sacked_above >= SACK_DUP_THRESH * mss
            || ranges_above >= SACK_DUP_THRESH
            // Three duplicate ACKs with no blocks: the head is lost (RFC 5681).
            || (start == self.local_seq_no && self.local_rx_dup_acks >= SACK_DUP_THRESH as u8)
        {
            Some(true)
        } else if ranges_above > 0
            && tail_received
            && self.remote_last_seq - start < (SACK_DUP_THRESH + 1) * mss
        {
            // Nothing sent after the hole is still on its way (RFC 5827's
            // early retransmit, for a frame or keystroke of a few segments).
            // Without SACK the tail-loss probe repaired these, with no window
            // cut; this repairs them a round trip sooner, also with none.
            // As in RFC 5827, only when fewer than four segments are
            // outstanding from the hole on: in a long flight where only the
            // last segment arrived, the rest is left to the probe and the RTO
            // rather than all resent at once.
            Some(false)
        } else {
            None
        }
    }

    /// cmux patch: walk the holes between the cumulative ACK and the SACKed
    /// ranges, lowest first.
    fn sack_scan(&self) -> SackScan {
        let mut scan = SackScan {
            next_retransmit: None,
            lost_bytes: 0,
            congestion: false,
        };
        let ranges = self.sack_scoreboard.ranges();
        let high_rxt = if self.sack_recovery_point.is_some() {
            self.sack_high_rxt.max(self.local_seq_no)
        } else {
            self.local_seq_no
        };
        let mut sacked_above = self.sack_scoreboard.sacked_bytes();
        let mut hole_start = self.local_seq_no;
        for (i, &(start, end)) in ranges.iter().enumerate() {
            // The hole is [hole_start, start). The walk stops at the first
            // hole that is not lost: `sack_high_rxt` marks one point, so
            // resending a higher hole first would move it past the lower one
            // and leave that hole to the probe and the RTO once it is lost.
            if hole_start < start {
                let rule = self.sack_hole_is_lost(hole_start, sacked_above, ranges.len() - i);
                // What the rule leaves out (all of the hole when it does not
                // apply, what was resent already when it does): RACK's lost
                // records, a resend that was itself lost included. Only
                // those records' bytes: a later one in the same hole may
                // still be inside its reorder window.
                let rack_to = match rule {
                    Some(_) => hole_start.max(high_rxt).min(start),
                    None => start,
                };
                for &(r_start, r_end, _, lost) in &self.rack.tx[..self.rack.len] {
                    let (from, to) = (r_start.max(hole_start), r_end.min(rack_to));
                    if lost && from < to {
                        scan.congestion = true;
                        scan.add_lost(from, to);
                    }
                }
                let Some(congestion) = rule else {
                    break;
                };
                scan.congestion |= congestion;
                let from = hole_start.max(high_rxt);
                if from < start {
                    scan.add_lost(from, start);
                }
            }
            sacked_above -= end - start;
            hole_start = end;
        }
        if ranges.is_empty()
            && self.sack_hole_is_lost(self.local_seq_no, 0, 0).is_some()
            && high_rxt == self.local_seq_no
            && self.local_seq_no < self.remote_last_seq
        {
            // Duplicate ACKs without blocks: resend the head segment only.
            scan.congestion = true;
            scan.next_retransmit =
                Some((self.local_seq_no, self.remote_last_seq - self.local_seq_no));
        }
        scan
    }

    /// cmux patch: bytes in the network: sent and not ACKed, less what the
    /// peer SACKed and what is lost and not yet resent (RFC 6675 `pipe`).
    fn sack_pipe(&self, scan: &SackScan) -> usize {
        self.flight_size()
            .saturating_sub(self.sack_scoreboard.sacked_bytes())
            .saturating_sub(scan.lost_bytes)
    }

    /// cmux patch: the lost bytes to retransmit now, when in SACK recovery
    /// and the congestion window has room (the head is always allowed, as a
    /// fast retransmit is).
    fn sack_retransmit_due(&self) -> Option<(TcpSeqNumber, usize)> {
        // A held connection resends nothing, whatever an ACK says.
        if self.retransmit_paused
            || !self.sack_active()
            || self.sack_recovery_point.is_none()
            || self.tx_buffer.is_empty()
        {
            return None;
        }
        let scan = self.sack_scan();
        let (start, len) = scan.next_retransmit?;
        // Only buffered bytes can be resent (a FIN is the RTO's to resend).
        let len = len.min(
            self.tx_buffer
                .len()
                .checked_sub(start - self.local_seq_no)?,
        );
        if len == 0 {
            return None;
        }
        let window = self.congestion_controller.inner().window();
        let room = self.sack_pipe(&scan) + self.sack_segment().min(len) <= window;
        (room || start == self.local_seq_no).then_some((start, len))
    }

    /// cmux patch: RACK's reorder window (RFC 8985 6.2): a quarter of the
    /// smoothed RTT, times the DSACK-driven multiplier.
    fn rack_reo_wnd(&self) -> Duration {
        Duration::from_millis(self.rtte.srtt as u64 / 4 * self.rack.reo_mult as u64)
    }

    /// cmux patch: the send time and end of the most recently sent SACKed
    /// data (RACK.xmit_ts and RACK.end_seq), which any unSACKed data sent
    /// before it is judged against.
    fn rack_delivered(&self) -> Option<(Instant, TcpSeqNumber)> {
        let ranges = self.sack_scoreboard.ranges();
        self.rack.tx[..self.rack.len]
            .iter()
            .filter(|&&(_, end, _, _)| ranges.iter().any(|&(s, e)| s < end && end <= e))
            .map(|&(_, end, ts, _)| (ts, end))
            .reduce(|a, b| if rack_sent_before(a, b) { b } else { a })
    }

    /// cmux patch: the time at which `ts`-sent data counts as lost.
    fn rack_expiry(&self, ts: Instant) -> Instant {
        ts + Duration::from_millis(self.rtte.srtt as u64) + self.rack_reo_wnd()
    }

    /// cmux patch: RACK's loss rule (RFC 8985 6.2). Returns true when it
    /// declared a record lost. A segment is lost when later-sent data was
    /// SACKed and it has been out for srtt plus the reorder window.
    fn rack_update(&mut self, now: Instant) -> bool {
        if !self.sack_active() || !self.rtte.have_measurement {
            return false;
        }
        self.rack.prune(self.local_seq_no);
        let Some(delivered) = self.rack_delivered() else {
            return false;
        };
        let ranges = self.sack_scoreboard.ranges();
        let mut declared = false;
        for i in 0..self.rack.len {
            let (_, end, ts, lost) = self.rack.tx[i];
            let sacked = ranges.iter().any(|&(s, e)| s < end && end <= e);
            if !lost
                && !sacked
                && rack_sent_before((ts, end), delivered)
                && self.rack_expiry(ts) <= now
            {
                self.rack.tx[i].3 = true;
                declared = true;
            }
        }
        declared
    }

    /// cmux patch: when RACK next has to look: the earliest expiry of
    /// unSACKed data sent before the newest SACKed data. `None` if nothing
    /// is waiting on the clock.
    fn rack_deadline(&self) -> Option<Instant> {
        if !self.sack_active() || !self.rtte.have_measurement {
            return None;
        }
        let delivered = self.rack_delivered()?;
        let ranges = self.sack_scoreboard.ranges();
        self.rack.tx[..self.rack.len]
            .iter()
            .filter(|&&(_, end, ts, lost)| {
                !lost
                    && rack_sent_before((ts, end), delivered)
                    && end > self.local_seq_no
                    && !ranges.iter().any(|&(s, e)| s < end && end <= e)
            })
            .map(|&(_, _, ts, _)| self.rack_expiry(ts))
            .min()
    }

    /// cmux patch: read the SACK blocks of an acceptable ACK, then enter or
    /// leave loss recovery.
    fn process_sack(&mut self, cx: &mut Context, repr: &TcpRepr) {
        if !self.sack_active() {
            return;
        }
        self.sack_scoreboard.prune(self.local_seq_no);
        // RFC 2018: only blocks of data sent and not yet ACKed count. Both
        // edges are checked as offsets into the flight: wrapping comparisons
        // alone accept a block that spans more than half the sequence space.
        let una = self.local_seq_no.0 as u32;
        let flight = self.remote_last_seq - self.local_seq_no;
        // The highest edge SACKed by this ACK, as an offset into the flight:
        // a full scoreboard drops its highest ranges, so its last one can lag.
        let mut sacked_high = 0;
        // RFC 2883 DSACK: a first block below the cumulative ACK says data
        // arrived twice, so a retransmission was spurious: reorder more.
        if let Some((left, right)) = repr.sack_ranges[0]
            && (right.wrapping_sub(una) as i32) <= 0
        {
            if self.rack.reo_mult < RACK_REO_MULT_MAX {
                self.rack.reo_mult += 1;
            }
            // The duplicate is what a timer resent: the timer was early (see
            // `RttEstimator::on_spurious`), and the window an RTO cut for it
            // is given back, as Linux undoes a cut on a DSACK.
            if self
                .timer_resent
                .as_ref()
                .is_some_and(|(head, _)| head.0 as u32 == left)
            {
                let longer = self.rtte.on_spurious();
                if let Some((_, Some(before))) = self.timer_resent.take() {
                    net_debug!("undoing a window cut: the timeout was spurious");
                    self.congestion_controller = before;
                    self.congestion_controller
                        .inner_mut()
                        .set_remote_window(self.remote_win_len);
                    self.window_before_cut = None;
                }
                // The round trip grew under the connection: the controller's
                // model was the shorter path's too, as after a route change
                // (`route_changed`). BBR kept its 4 ms minimum for ten seconds
                // on a 300 ms path and its window sat on the floor: ten
                // segments a round trip.
                if longer {
                    self.congestion_controller.inner_mut().on_path_change();
                }
            }
        }
        for &(left, right) in repr.sack_ranges.iter().flatten() {
            let start = left.wrapping_sub(una) as usize;
            let end = right.wrapping_sub(una) as usize;
            if 0 < start && start < end && end <= flight {
                self.sack_scoreboard
                    .insert(self.local_seq_no + start, self.local_seq_no + end);
                sacked_high = sacked_high.max(end);
            }
        }
        if let Some(point) = self.sack_recovery_point
            && self.local_seq_no >= point
        {
            net_debug!("SACK recovery done at {}", self.local_seq_no);
            self.sack_recovery_point = None;
        }
        // Outside recovery nothing was resent yet. (Compared only within a
        // recovery: sequence numbers are ordered only within half the space,
        // so a stale value can look ahead of the cumulative ACK.)
        if self.sack_recovery_point.is_none() || self.sack_high_rxt < self.local_seq_no {
            self.sack_high_rxt = self.local_seq_no;
        }
        // The head's resend is lost once the peer SACKed three segments of
        // data sent after it: mark the head lost again (resending what was
        // resent below `sack_high_rxt` along with it).
        if let Some((head, sent_high)) = self.sack_head_rxt {
            let threshold = SACK_DUP_THRESH * self.sack_segment();
            if self.sack_recovery_point.is_none() || head != self.local_seq_no {
                self.sack_head_rxt = None;
            } else if sent_high - self.local_seq_no + threshold <= sacked_high {
                net_debug!("SACK resend of {} lost, resending", head);
                self.sack_head_rxt = None;
                self.sack_high_rxt = self.local_seq_no;
            }
        }
        self.rack_update(cx.now());
        self.sack_evaluate(cx);
    }

    /// cmux patch: enter SACK recovery if a hole is lost, and cut the window
    /// once per episode on a congestion signal.
    fn sack_evaluate(&mut self, cx: &mut Context) {
        let scan = self.sack_scan();
        if self.sack_recovery_point.is_none() && scan.next_retransmit.is_some() {
            net_debug!(
                "SACK recovery from {} to {}",
                self.local_seq_no,
                self.remote_last_seq
            );
            self.sack_recovery_point = Some(self.remote_last_seq);
            self.sack_high_rxt = self.local_seq_no;
            self.sack_window_cut = false;
        }
        // One window cut for the whole episode, however many holes it has,
        // and only once the duplicate threshold shows a loss.
        if self.sack_recovery_point.is_some() && scan.congestion && !self.sack_window_cut {
            // cmux patch: a loss from before the link repaired losses
            // leaves the episode uncut, so a later loss can still cut it.
            if self.loss_cuts_window() {
                self.sack_window_cut = true;
                let in_flight = self.flight_size();
                self.congestion_controller
                    .inner_mut()
                    .on_sack_loss(cx.now(), in_flight);
            }
        }
    }

    /// Set the retransmission timeout used before the first RTT measurement.
    ///
    /// This is the RTO for the SYN, and for data sent before a round trip has been measured.
    /// By default it is 1s, as recommended by RFC 6298 (2.1).
    ///
    /// The value is clamped to 1ms..=60s, and is preserved across [listen](#method.listen) and
    /// [connect](#method.connect), so the usual place to call it is right after [new](#method.new).
    /// On a connected socket it takes effect only while no RTT measurement has been made and the
    /// retransmit timer has not backed off.
    pub fn set_initial_rto(&mut self, duration: Duration) {
        let initial_rto = rto_millis(duration);
        let follows = !self.rtte.have_measurement && self.rtte.rto == self.rtte.initial_rto;
        self.rtte.initial_rto = initial_rto;
        if follows {
            // cmux patch: on a route not measured yet the floor stays
            // ([route_changed](#method.route_changed)).
            self.rtte.rto = if self.rtte.unknown_route {
                self.rtte.unknown_route_rto()
            } else {
                initial_rto
            };
        }
    }

    /// Enable or disable Nagle's Algorithm.
    ///
    /// Also known as "tinygram prevention". By default, it is enabled.
    /// Disabling it is equivalent to Linux's TCP_NODELAY flag.
    ///
    /// When enabled, Nagle's Algorithm prevents sending segments smaller than MSS if
    /// there is data in flight (sent but not acknowledged). In other words, it ensures
    /// at most only one segment smaller than MSS is in flight at a time.
    ///
    /// It ensures better network utilization by preventing sending many very small packets,
    /// at the cost of increased latency in some situations, particularly when the remote peer
    /// has ACK delay enabled.
    pub fn set_nagle_enabled(&mut self, enabled: bool) {
        self.nagle = enabled
    }

    /// Return the keep-alive interval.
    ///
    /// See also the [set_keep_alive](#method.set_keep_alive) method.
    pub fn keep_alive(&self) -> Option<Duration> {
        self.keep_alive
    }

    /// Set the keep-alive interval.
    ///
    /// An idle socket with a keep-alive interval set will transmit a "keep-alive ACK" packet
    /// every time it receives no communication during that interval. As a result, three things
    /// may happen:
    ///
    ///   * The remote endpoint is fine and answers with an ACK packet.
    ///   * The remote endpoint has rebooted and answers with an RST packet.
    ///   * The remote endpoint has crashed and does not answer.
    ///
    /// The keep-alive functionality together with the timeout functionality allows to react
    /// to these error conditions.
    pub fn set_keep_alive(&mut self, interval: Option<Duration>) {
        self.keep_alive = interval;
        if self.keep_alive.is_some() {
            // If the connection is idle and we've just set the option, it would not take effect
            // until the next packet, unless we wind up the timer explicitly.
            self.timer.set_keep_alive();
        } else {
            self.timer.cancel_keep_alive();
        }
    }

    /// Return the time-to-live (IPv4) or hop limit (IPv6) value used in outgoing packets.
    ///
    /// See also the [set_hop_limit](#method.set_hop_limit) method
    pub fn hop_limit(&self) -> Option<u8> {
        self.hop_limit
    }

    /// Set the time-to-live (IPv4) or hop limit (IPv6) value used in outgoing packets.
    ///
    /// A socket without an explicitly set hop limit value uses the default [IANA recommended]
    /// value (64).
    ///
    /// # Panics
    ///
    /// This function panics if a hop limit value of 0 is given. See [RFC 1122 § 3.2.1.7].
    ///
    /// [IANA recommended]: https://www.iana.org/assignments/ip-parameters/ip-parameters.xhtml
    /// [RFC 1122 § 3.2.1.7]: https://tools.ietf.org/html/rfc1122#section-3.2.1.7
    pub fn set_hop_limit(&mut self, hop_limit: Option<u8>) {
        // A host MUST NOT send a datagram with a hop limit value of 0
        if let Some(0) = hop_limit {
            panic!("the time-to-live value of a packet must not be zero")
        }

        self.hop_limit = hop_limit
    }

    /// Return the listen endpoint
    #[inline]
    pub fn listen_endpoint(&self) -> IpListenEndpoint {
        self.listen_endpoint
    }

    /// Return the local endpoint, or None if not connected.
    #[inline]
    pub fn local_endpoint(&self) -> Option<IpEndpoint> {
        Some(self.tuple?.local)
    }

    /// Return the remote endpoint, or None if not connected.
    #[inline]
    pub fn remote_endpoint(&self) -> Option<IpEndpoint> {
        Some(self.tuple?.remote)
    }

    /// Return the connection state, in terms of the TCP state machine.
    #[inline]
    pub fn state(&self) -> State {
        self.state
    }

    fn reset(&mut self) {
        let rx_cap_log2 =
            mem::size_of::<usize>() * 8 - self.rx_buffer.capacity().leading_zeros() as usize;

        self.state = State::Closed;
        self.timer = Timer::new();
        self.rtte.reset();
        self.assembler = Assembler::new();
        self.tx_buffer.clear();
        self.rx_buffer.clear();
        self.rx_fin_received = false;
        self.listen_endpoint = IpListenEndpoint::default();
        self.tuple = None;
        self.local_seq_no = TcpSeqNumber::default();
        self.remote_seq_no = TcpSeqNumber::default();
        self.remote_last_seq = TcpSeqNumber::default();
        self.remote_rewound = 0;
        self.remote_last_ack = None;
        self.remote_last_win = 0;
        self.remote_win_len = 0;
        self.remote_win_scale = None;
        self.remote_win_shift = rx_cap_log2.saturating_sub(16) as u8;
        self.remote_mss = DEFAULT_MSS;
        // cmux patch: a reused socket starts its next connection with a fresh
        // controller (initial window included), not the last connection's state.
        self.set_congestion_control(self.congestion_control());
        self.remote_last_ts = None;
        self.tail_loss_probe_sent = false;
        self.sack_scoreboard.clear();
        self.sack_recovery_point = None;
        self.sack_high_rxt = TcpSeqNumber::default();
        self.sack_head_rxt = None;
        self.sack_window_cut = false;
        self.rack = Rack::default();
        self.local_mss = usize::MAX;
        self.path_change_retransmit = false;
        self.route_change_retransmit = false;
        self.path_change_resent = None;
        self.black_hole_rtos = 0;
        self.path_mss_cap = None;
        self.repaired_below = None;
        self.window_before_cut = None;
        self.timer_resent = None;
        self.syn_data_in = false;
        self.syn_data_acked = false;
        self.syn_hold_until = None;
        self.syn_data_taken = false;
        self.syn_coalesce_until = None;
        self.ack_delay_timer = AckDelayTimer::Idle;
        self.challenge_ack_timer = Instant::from_secs(0);

        #[cfg(feature = "async")]
        {
            self.rx_waker.wake();
            self.tx_waker.wake();
        }
    }

    /// Start listening on the given endpoint.
    ///
    /// This function returns `Err(Error::InvalidState)` if the socket was already open
    /// (see [is_open](#method.is_open)), and `Err(Error::Unaddressable)`
    /// if the port in the given endpoint is zero.
    pub fn listen<T>(&mut self, local_endpoint: T) -> Result<(), ListenError>
    where
        T: Into<IpListenEndpoint>,
    {
        let local_endpoint = local_endpoint.into();
        if local_endpoint.port == 0 {
            return Err(ListenError::Unaddressable);
        }

        if self.is_open() {
            // If we were already listening to same endpoint there is nothing to do; exit early.
            //
            // In the past listening on an socket that was already listening was an error,
            // however this makes writing an acceptor loop with multiple sockets impossible.
            // Without this early exit, if you tried to listen on a socket that's already listening you'll
            // immediately get an error. The only way around this is to abort the socket first
            // before listening again, but this means that incoming connections can actually
            // get aborted between the abort() and the next listen().
            if matches!(self.state, State::Listen) && self.listen_endpoint == local_endpoint {
                return Ok(());
            } else {
                return Err(ListenError::InvalidState);
            }
        }

        self.reset();
        self.listen_endpoint = local_endpoint;
        self.tuple = None;
        self.set_state(State::Listen);
        Ok(())
    }

    /// Connect to a given endpoint.
    ///
    /// The local port must be provided explicitly. Assuming `fn get_ephemeral_port() -> u16`
    /// allocates a port between 49152 and 65535, a connection may be established as follows:
    ///
    /// ```no_run
    /// # #[cfg(all(
    /// #     feature = "medium-ethernet",
    /// #     feature = "proto-ipv4",
    /// # ))]
    /// # {
    /// # use smoltcp::socket::tcp::{Socket, SocketBuffer};
    /// # use smoltcp::iface::Interface;
    /// # use smoltcp::wire::IpAddress;
    /// #
    /// # fn get_ephemeral_port() -> u16 {
    /// #     49152
    /// # }
    /// #
    /// # let mut socket = Socket::new(
    /// #     SocketBuffer::new(vec![0; 1200]),
    /// #     SocketBuffer::new(vec![0; 1200])
    /// # );
    /// #
    /// # let mut iface: Interface = todo!();
    /// #
    /// socket.connect(
    ///     iface.context(),
    ///     (IpAddress::v4(10, 0, 0, 1), 80),
    ///     get_ephemeral_port()
    /// ).unwrap();
    /// # }
    /// ```
    ///
    /// The local address may optionally be provided.
    ///
    /// This function returns an error if the socket was open; see [is_open](#method.is_open).
    /// It also returns an error if the local or remote port is zero, or if the remote address
    /// is unspecified.
    pub fn connect<T, U>(
        &mut self,
        cx: &mut Context,
        remote_endpoint: T,
        local_endpoint: U,
    ) -> Result<(), ConnectError>
    where
        T: Into<IpEndpoint>,
        U: Into<IpListenEndpoint>,
    {
        let remote_endpoint: IpEndpoint = remote_endpoint.into();
        let local_endpoint: IpListenEndpoint = local_endpoint.into();

        if self.is_open() {
            return Err(ConnectError::InvalidState);
        }
        if remote_endpoint.port == 0 || remote_endpoint.addr.is_unspecified() {
            return Err(ConnectError::Unaddressable);
        }
        if local_endpoint.port == 0 {
            return Err(ConnectError::Unaddressable);
        }

        // If local address is not provided, choose it automatically.
        let local_endpoint = IpEndpoint {
            addr: match local_endpoint.addr {
                Some(addr) => {
                    if addr.is_unspecified() {
                        return Err(ConnectError::Unaddressable);
                    }
                    addr
                }
                None => cx
                    .get_source_address(&remote_endpoint.addr)
                    .ok_or(ConnectError::Unaddressable)?,
            },
            port: local_endpoint.port,
        };

        if local_endpoint.addr.version() != remote_endpoint.addr.version() {
            return Err(ConnectError::Unaddressable);
        }

        self.reset();
        self.tuple = Some(Tuple {
            local: local_endpoint,
            remote: remote_endpoint,
        });
        self.set_state(State::SynSent);

        let seq = Self::random_seq_no(cx);
        self.local_seq_no = seq;
        self.remote_last_seq = seq;
        self.remote_rewound = 0;
        if self.syn_data && self.syn_data_hold > Duration::ZERO {
            self.syn_hold_until = Some(cx.now() + self.syn_data_hold);
        }
        Ok(())
    }

    #[cfg(test)]
    fn random_seq_no(_cx: &mut Context) -> TcpSeqNumber {
        TcpSeqNumber(10000)
    }

    #[cfg(not(test))]
    fn random_seq_no(cx: &mut Context) -> TcpSeqNumber {
        TcpSeqNumber(cx.rand().rand_u32() as i32)
    }

    /// Close the transmit half of the full-duplex connection.
    ///
    /// Note that there is no corresponding function for the receive half of the full-duplex
    /// connection; only the remote end can close it. If you no longer wish to receive any
    /// data and would like to reuse the socket right away, use [abort](#method.abort).
    pub fn close(&mut self) {
        match self.state {
            // In the LISTEN state there is no established connection.
            State::Listen => self.set_state(State::Closed),
            // In the SYN-SENT state the remote endpoint is not yet synchronized and, upon
            // receiving an RST, will abort the connection.
            State::SynSent => self.set_state(State::Closed),
            // In the SYN-RECEIVED, ESTABLISHED and CLOSE-WAIT states the transmit half
            // of the connection is open, and needs to be explicitly closed with a FIN.
            State::SynReceived | State::Established => self.set_state(State::FinWait1),
            State::CloseWait => self.set_state(State::LastAck),
            // In the FIN-WAIT-1, FIN-WAIT-2, CLOSING, LAST-ACK, TIME-WAIT and CLOSED states,
            // the transmit half of the connection is already closed, and no further
            // action is needed.
            State::FinWait1
            | State::FinWait2
            | State::Closing
            | State::TimeWait
            | State::LastAck
            | State::Closed => (),
        }
    }

    /// Aborts the connection, if any.
    ///
    /// This function instantly closes the socket. One reset packet will be sent to the remote
    /// endpoint.
    ///
    /// In terms of the TCP state machine, the socket may be in any state and is moved to
    /// the `CLOSED` state.
    pub fn abort(&mut self) {
        self.set_state(State::Closed);
    }

    /// Return whether the socket is passively listening for incoming connections.
    ///
    /// In terms of the TCP state machine, the socket must be in the `LISTEN` state.
    #[inline]
    pub fn is_listening(&self) -> bool {
        match self.state {
            State::Listen => true,
            _ => false,
        }
    }

    /// Return whether the socket is open.
    ///
    /// This function returns true if the socket will process incoming or dispatch outgoing
    /// packets. Note that this does not mean that it is possible to send or receive data through
    /// the socket; for that, use [can_send](#method.can_send) or [can_recv](#method.can_recv).
    ///
    /// In terms of the TCP state machine, the socket must not be in the `CLOSED`
    /// or `TIME-WAIT` states.
    #[inline]
    pub fn is_open(&self) -> bool {
        match self.state {
            State::Closed => false,
            State::TimeWait => false,
            _ => true,
        }
    }

    /// Return whether a connection is active.
    ///
    /// This function returns true if the socket is actively exchanging packets with
    /// a remote endpoint. Note that this does not mean that it is possible to send or receive
    /// data through the socket; for that, use [can_send](#method.can_send) or
    /// [can_recv](#method.can_recv).
    ///
    /// If a connection is established, [abort](#method.close) will send a reset to
    /// the remote endpoint.
    ///
    /// In terms of the TCP state machine, the socket must not be in the `CLOSED`, `TIME-WAIT`,
    /// or `LISTEN` state.
    #[inline]
    pub fn is_active(&self) -> bool {
        match self.state {
            State::Closed => false,
            State::TimeWait => false,
            State::Listen => false,
            _ => true,
        }
    }

    /// Return whether the transmit half of the full-duplex connection is open.
    ///
    /// This function returns true if it's possible to send data and have it arrive
    /// to the remote endpoint. However, it does not make any guarantees about the state
    /// of the transmit buffer, and even if it returns true, [send](#method.send) may
    /// not be able to enqueue any octets.
    ///
    /// In terms of the TCP state machine, the socket must be in the `ESTABLISHED` or
    /// `CLOSE-WAIT` state.
    #[inline]
    pub fn may_send(&self) -> bool {
        match self.state {
            State::Established => true,
            // In CLOSE-WAIT, the remote endpoint has closed our receive half of the connection
            // but we still can transmit indefinitely.
            State::CloseWait => true,
            // cmux patch: data written before the SYN goes out rides on it,
            // and a listener that took SYN data may reply before the last ACK.
            State::SynSent => self.syn_data_open(),
            State::SynReceived => self.syn_data_acked(),
            _ => false,
        }
    }

    /// Return whether the receive half of the full-duplex connection is open.
    ///
    /// This function returns true if it's possible to receive data from the remote endpoint.
    /// It will return true while there is data in the receive buffer, and if there isn't,
    /// as long as the remote endpoint has not closed the connection.
    ///
    /// In terms of the TCP state machine, the socket must be in the `ESTABLISHED`,
    /// `FIN-WAIT-1`, or `FIN-WAIT-2` state, or have data in the receive buffer instead.
    #[inline]
    pub fn may_recv(&self) -> bool {
        match self.state {
            State::Established => true,
            // In FIN-WAIT-1/2, we have closed our transmit half of the connection but
            // we still can receive indefinitely.
            State::FinWait1 | State::FinWait2 => true,
            // cmux patch: a connection opened with SYN data is handed to its
            // owner before it is established; its receive half is open.
            // Until the SYN|ACK acknowledging SYN data is out, that data
            // stays put: the stale-SYN rule (`recv_error_check`) holds.
            State::SynSent if self.syn_data => true,
            State::SynReceived => self.syn_data_acked(),
            // If we have something in the receive buffer, we can receive that.
            _ if self.can_recv() => true,
            _ => false,
        }
    }

    /// Check whether the transmit half of the full-duplex connection is open
    /// (see [may_send](#method.may_send)), and the transmit buffer is not full.
    #[inline]
    pub fn can_send(&self) -> bool {
        if !self.may_send() {
            return false;
        }

        !self.tx_buffer.is_full()
    }

    /// Return the maximum number of bytes inside the recv buffer.
    #[inline]
    pub fn recv_capacity(&self) -> usize {
        self.rx_buffer.capacity()
    }

    /// Return the maximum number of bytes inside the transmit buffer.
    #[inline]
    pub fn send_capacity(&self) -> usize {
        self.tx_buffer.capacity()
    }

    /// Check whether the receive buffer is not empty.
    #[inline]
    pub fn can_recv(&self) -> bool {
        !self.rx_buffer.is_empty()
    }

    fn send_impl<'b, F, R>(&'b mut self, f: F) -> Result<R, SendError>
    where
        F: FnOnce(&'b mut SocketBuffer<'a>) -> (usize, R),
    {
        if !self.may_send() {
            return Err(SendError::InvalidState);
        }

        let old_length = self.tx_buffer.len();
        let (size, result) = f(&mut self.tx_buffer);
        if size > 0 {
            // The connection might have been idle for a long time, and so remote_last_ts
            // would be far in the past. Unless we clear it here, we'll abort the connection
            // down over in dispatch() by erroneously detecting it as timed out.
            if old_length == 0 {
                self.remote_last_ts = None
            }

            // if remote win is zero and we go from having no data to some data pending to
            // send, start the zero window probe timer.
            if self.remote_win_len == 0 && self.timer.is_idle() {
                let delay = self.rtte.retransmission_timeout();
                tcp_trace!("starting zero-window-probe timer for t+{}", delay);

                // We don't have access to the current time here, so use Instant::ZERO instead.
                // this will cause the first ZWP to be sent immediately, but that's okay.
                self.timer.set_for_zero_window_probe(Instant::ZERO, delay);
            }

            #[cfg(any(test, feature = "verbose"))]
            tcp_trace!(
                "tx buffer: enqueueing {} octets (now {})",
                size,
                old_length + size
            );
        }
        Ok(result)
    }

    /// Call `f` with the largest contiguous slice of octets in the transmit buffer,
    /// and enqueue the amount of elements returned by `f`.
    ///
    /// This function returns `Err(Error::Illegal)` if the transmit half of
    /// the connection is not open; see [may_send](#method.may_send).
    pub fn send<'b, F, R>(&'b mut self, f: F) -> Result<R, SendError>
    where
        F: FnOnce(&'b mut [u8]) -> (usize, R),
    {
        self.send_impl(|tx_buffer| tx_buffer.enqueue_many_with(f))
    }

    /// Enqueue a sequence of octets to be sent, and fill it from a slice.
    ///
    /// This function returns the amount of octets actually enqueued, which is limited
    /// by the amount of free space in the transmit buffer; down to zero.
    ///
    /// See also [send](#method.send).
    pub fn send_slice(&mut self, data: &[u8]) -> Result<usize, SendError> {
        self.send_impl(|tx_buffer| {
            let size = tx_buffer.enqueue_slice(data);
            (size, size)
        })
    }

    fn recv_error_check(&mut self) -> Result<(), RecvError> {
        // We may have received some data inside the initial SYN, but until the connection
        // is fully open we must not dequeue any data, as it may be overwritten by e.g.
        // another (stale) SYN. (We do not support TCP Fast Open.)
        if !self.may_recv() {
            if self.rx_fin_received {
                return Err(RecvError::Finished);
            }
            return Err(RecvError::InvalidState);
        }

        Ok(())
    }

    fn recv_impl<'b, F, R>(&'b mut self, f: F) -> Result<R, RecvError>
    where
        F: FnOnce(&'b mut SocketBuffer<'a>) -> (usize, R),
    {
        self.recv_error_check()?;

        let _old_length = self.rx_buffer.len();
        let (size, result) = f(&mut self.rx_buffer);
        self.remote_seq_no += size;
        if size > 0 {
            #[cfg(any(test, feature = "verbose"))]
            tcp_trace!(
                "rx buffer: dequeueing {} octets (now {})",
                size,
                _old_length - size
            );
        }
        Ok(result)
    }

    /// Call `f` with the largest contiguous slice of octets in the receive buffer,
    /// and dequeue the amount of elements returned by `f`.
    ///
    /// This function errors if the receive half of the connection is not open.
    ///
    /// If the receive half has been gracefully closed (with a FIN packet), `Err(Error::Finished)`
    /// is returned. In this case, the previously received data is guaranteed to be complete.
    ///
    /// In all other cases, `Err(Error::Illegal)` is returned and previously received data (if any)
    /// may be incomplete (truncated).
    pub fn recv<'b, F, R>(&'b mut self, f: F) -> Result<R, RecvError>
    where
        F: FnOnce(&'b mut [u8]) -> (usize, R),
    {
        self.recv_impl(|rx_buffer| rx_buffer.dequeue_many_with(f))
    }

    /// Dequeue a sequence of received octets, and fill a slice from it.
    ///
    /// This function returns the amount of octets actually dequeued, which is limited
    /// by the amount of occupied space in the receive buffer; down to zero.
    ///
    /// See also [recv](#method.recv).
    pub fn recv_slice(&mut self, data: &mut [u8]) -> Result<usize, RecvError> {
        self.recv_impl(|rx_buffer| {
            let size = rx_buffer.dequeue_slice(data);
            (size, size)
        })
    }

    /// Peek at a sequence of received octets without removing them from
    /// the receive buffer, and return a pointer to it.
    ///
    /// This function otherwise behaves identically to [recv](#method.recv).
    pub fn peek(&mut self, size: usize) -> Result<&[u8], RecvError> {
        self.recv_error_check()?;

        let buffer = self.rx_buffer.get_allocated(0, size);
        if !buffer.is_empty() {
            #[cfg(any(test, feature = "verbose"))]
            tcp_trace!("rx buffer: peeking at {} octets", buffer.len());
        }
        Ok(buffer)
    }

    /// Peek at a sequence of received octets without removing them from
    /// the receive buffer, and fill a slice from it.
    ///
    /// This function otherwise behaves identically to [recv_slice](#method.recv_slice).
    pub fn peek_slice(&mut self, data: &mut [u8]) -> Result<usize, RecvError> {
        Ok(self.rx_buffer.read_allocated(0, data))
    }

    /// Return the amount of octets queued in the transmit buffer.
    ///
    /// Note that the Berkeley sockets interface does not have an equivalent of this API.
    pub fn send_queue(&self) -> usize {
        self.tx_buffer.len()
    }

    /// cmux patch: the highest sequence number sent (SND.MAX).
    fn send_max(&self) -> TcpSeqNumber {
        self.remote_last_seq + self.remote_rewound
    }

    /// cmux patch: after `remote_last_seq` moved, keep SND.MAX at
    /// `send_max` (or at `remote_last_seq`, once that passes it).
    fn keep_send_max(&mut self, send_max: TcpSeqNumber) {
        self.remote_rewound = if send_max > self.remote_last_seq {
            send_max - self.remote_last_seq
        } else {
            0
        };
    }

    /// Number of octets transmitted but not yet ACKed.
    fn flight_size(&self) -> usize {
        self.remote_last_seq - self.local_seq_no
    }

    fn cwnd_remaining(&self) -> usize {
        // cmux patch: with SACK, data the peer holds or that is lost has left
        // the network, so it does not count against the window (RFC 6675).
        let in_network = if self.sack_active()
            && (!self.sack_scoreboard.is_empty() || self.sack_recovery_point.is_some())
        {
            self.sack_pipe(&self.sack_scan())
        } else {
            self.flight_size()
        };
        let window = self.congestion_controller.inner().window();
        let window = self.send_window_cap.map_or(window, |cap| window.min(cap));
        window.saturating_sub(in_network)
    }

    /// Return the amount of octets queued in the receive buffer. This value can be larger than
    /// the slice read by the next `recv` or `peek` call because it includes all queued octets,
    /// and not only the octets that may be returned as a contiguous slice.
    ///
    /// Note that the Berkeley sockets interface does not have an equivalent of this API.
    pub fn recv_queue(&self) -> usize {
        self.rx_buffer.len()
    }

    fn set_state(&mut self, state: State) {
        if self.state != state {
            tcp_trace!("state={}=>{}", self.state, state);
        }

        self.state = state;

        #[cfg(feature = "async")]
        {
            // Wake all tasks waiting. Even if we haven't received/sent data, this
            // is needed because return values of functions may change depending on the state.
            // For example, a pending read has to fail with an error if the socket is closed.
            self.rx_waker.wake();
            self.tx_waker.wake();
        }
    }

    pub(crate) fn reply(ip_repr: &IpRepr, repr: &TcpRepr) -> (IpRepr, TcpRepr<'static>) {
        let reply_repr = TcpRepr {
            src_port: repr.dst_port,
            dst_port: repr.src_port,
            control: TcpControl::None,
            seq_number: TcpSeqNumber(0),
            ack_number: None,
            window_len: 0,
            window_scale: None,
            max_seg_size: None,
            sack_permitted: false,
            sack_ranges: [None, None, None],
            timestamp: None,
            payload: &[],
        };
        let ip_reply_repr = IpRepr::new(
            ip_repr.dst_addr(),
            ip_repr.src_addr(),
            IpProtocol::Tcp,
            reply_repr.buffer_len(),
            64,
        );
        (ip_reply_repr, reply_repr)
    }

    pub(crate) fn rst_reply(ip_repr: &IpRepr, repr: &TcpRepr) -> (IpRepr, TcpRepr<'static>) {
        debug_assert!(repr.control != TcpControl::Rst);

        let (ip_reply_repr, mut reply_repr) = Self::reply(ip_repr, repr);

        // See https://www.snellman.net/blog/archive/2016-02-01-tcp-rst/ for explanation
        // of why we sometimes send an RST and sometimes an RST|ACK
        reply_repr.control = TcpControl::Rst;
        reply_repr.seq_number = repr.ack_number.unwrap_or_default();
        if repr.control == TcpControl::Syn && repr.ack_number.is_none() {
            reply_repr.ack_number = Some(repr.seq_number + repr.segment_len());
        }

        (ip_reply_repr, reply_repr)
    }

    fn ack_reply(&mut self, ip_repr: &IpRepr, repr: &TcpRepr) -> (IpRepr, TcpRepr<'static>) {
        let (mut ip_reply_repr, mut reply_repr) = Self::reply(ip_repr, repr);
        reply_repr.timestamp = repr
            .timestamp
            .and_then(|tcp_ts| tcp_ts.generate_reply(self.tsval_generator));

        // From RFC 793:
        // [...] an empty acknowledgment segment containing the current send-sequence number
        // and an acknowledgment indicating the next sequence number expected
        // to be received.
        // cmux patch: SND.MAX, as on every pure ACK (see `dispatch`).
        reply_repr.seq_number = self.send_max();
        reply_repr.ack_number = Some(self.remote_seq_no + self.rx_buffer.len());
        self.remote_last_ack = reply_repr.ack_number;

        // From RFC 1323:
        // The window field [...] of every outgoing segment, with the exception of SYN
        // segments, is right-shifted by [advertised scale value] bits[...]
        reply_repr.window_len = self.scaled_window();
        self.remote_last_win = reply_repr.window_len;

        // If the remote supports selective acknowledgement, add the option to the outgoing
        // segment.
        if self.remote_has_sack {
            net_debug!("sending sACK option with current assembler ranges");

            // RFC 2018: The first SACK block (i.e., the one immediately following the kind and
            // length fields in the option) MUST specify the contiguous block of data containing
            // the segment which triggered this ACK, unless that segment advanced the
            // Acknowledgment Number field in the header.
            reply_repr.sack_ranges[0] = None;

            let ack = reply_repr.ack_number.unwrap_or(TcpSeqNumber(0));

            if let Some(last_seg_seq) = self.local_rx_last_seq {
                reply_repr.sack_ranges[0] = self
                    .assembler
                    .iter_data()
                    .map(|(left, right)| (ack + left, ack + right))
                    .find(|&(left, right)| left <= last_seg_seq && right >= last_seg_seq)
                    .map(|(left, right)| (left.0 as u32, right.0 as u32));
            }

            if reply_repr.sack_ranges[0].is_none() {
                // The matching segment was removed from the assembler, meaning the acknowledgement
                // number has advanced, or there was no previous sACK.
                //
                // While the RFC says we SHOULD keep a list of reported sACK ranges, and iterate
                // through those, that is currently infeasible. Instead, we offer the range with
                // the lowest sequence number (if one exists) to hint at what segments would
                // most quickly advance the acknowledgement number.
                reply_repr.sack_ranges[0] = self
                    .assembler
                    .iter_data()
                    .map(|(left, right)| (ack + left, ack + right))
                    .next()
                    .map(|(left, right)| (left.0 as u32, right.0 as u32));
            }

            // cmux patch: fill the other blocks with the lowest ranges not
            // already reported (RFC 2018 asks for as many blocks as fit), so a
            // sender with several holes learns them in one ACK, not one per ACK.
            let first = reply_repr.sack_ranges[0];
            let mut others = self
                .assembler
                .iter_data()
                .map(|(left, right)| ((ack + left).0 as u32, (ack + right).0 as u32))
                .filter(|range| Some(*range) != first);
            for slot in reply_repr.sack_ranges.iter_mut().skip(1) {
                *slot = if first.is_some() { others.next() } else { None };
            }
        }

        // Since the sACK option may have changed the length of the payload, update that.
        ip_reply_repr.set_payload_len(reply_repr.buffer_len());
        (ip_reply_repr, reply_repr)
    }

    fn challenge_ack_reply(
        &mut self,
        cx: &mut Context,
        ip_repr: &IpRepr,
        repr: &TcpRepr,
    ) -> Option<(IpRepr, TcpRepr<'static>)> {
        if cx.now() < self.challenge_ack_timer {
            return None;
        }

        // Rate-limit to 1 per second max.
        self.challenge_ack_timer = cx.now() + Duration::from_secs(1);

        Some(self.ack_reply(ip_repr, repr))
    }

    pub(crate) fn accepts(&self, _cx: &mut Context, ip_repr: &IpRepr, repr: &TcpRepr) -> bool {
        if self.state == State::Closed {
            return false;
        }

        // If we're still listening for SYNs and the packet has an ACK or a RST,
        // it cannot be destined to this socket, but another one may well listen
        // on the same local endpoint.
        if self.state == State::Listen
            && (repr.ack_number.is_some() || repr.control == TcpControl::Rst)
        {
            return false;
        }

        if let Some(tuple) = &self.tuple {
            // Reject packets not matching the 4-tuple
            ip_repr.dst_addr() == tuple.local.addr
                && repr.dst_port == tuple.local.port
                && ip_repr.src_addr() == tuple.remote.addr
                && repr.src_port == tuple.remote.port
        } else {
            // We're listening, reject packets not matching the listen endpoint.
            let addr_ok = match self.listen_endpoint.addr {
                Some(addr) => ip_repr.dst_addr() == addr,
                None => true,
            };
            addr_ok && repr.dst_port != 0 && repr.dst_port == self.listen_endpoint.port
        }
    }

    pub(crate) fn process(
        &mut self,
        cx: &mut Context,
        ip_repr: &IpRepr,
        repr: &TcpRepr,
    ) -> Option<(IpRepr, TcpRepr<'static>)> {
        debug_assert!(self.accepts(cx, ip_repr, repr));

        // Consider how much the sequence number space differs from the transmit buffer space.
        let (sent_syn, sent_fin) = match self.state {
            // In SYN-SENT or SYN-RECEIVED, we've just sent a SYN.
            State::SynSent | State::SynReceived => (true, false),
            // In FIN-WAIT-1, LAST-ACK, or CLOSING, we've just sent a FIN.
            State::FinWait1 | State::LastAck | State::Closing => (false, true),
            // In all other states we've already got acknowledgements for
            // all of the control flags we sent.
            _ => (false, false),
        };
        let control_len = (sent_syn as usize) + (sent_fin as usize);

        // Reject unacceptable acknowledgements.
        match (self.state, repr.control, repr.ack_number) {
            // An RST received in response to initial SYN is acceptable if it acknowledges
            // the initial SYN.
            (State::SynSent, TcpControl::Rst, None) => {
                net_debug!("unacceptable RST (expecting RST|ACK) in response to initial SYN");
                return None;
            }
            (State::SynSent, TcpControl::Rst, Some(ack_number)) => {
                if ack_number != self.local_seq_no + 1 {
                    net_debug!("unacceptable RST|ACK in response to initial SYN");
                    return None;
                }
            }
            // Any other RST need only have a valid sequence number.
            (_, TcpControl::Rst, _) => (),
            // The initial SYN cannot contain an acknowledgement.
            (State::Listen, _, None) => (),
            // This case is handled in `accepts()`.
            (State::Listen, _, Some(_)) => unreachable!(),
            // SYN|ACK in the SYN-SENT state must have the exact ACK number.
            (State::SynSent, TcpControl::Syn, Some(ack_number)) => {
                // cmux patch: with data on our SYN the SYN|ACK acknowledges the
                // SYN alone (a peer that ignored the data) or some or all of it.
                let acceptable = if self.syn_data {
                    ack_number >= self.local_seq_no + 1 && ack_number <= self.send_max()
                } else {
                    ack_number == self.local_seq_no + 1
                };
                if !acceptable {
                    net_debug!("unacceptable SYN|ACK in response to initial SYN");
                    return Some(Self::rst_reply(ip_repr, repr));
                }
            }
            // TCP simultaneous open.
            // This is required by RFC 9293, which states "A TCP implementation MUST support
            // simultaneous open attempts (MUST-10)."
            (State::SynSent, TcpControl::Syn, None) => (),
            // ACKs in the SYN-SENT state are invalid.
            (State::SynSent, TcpControl::None | TcpControl::Psh, Some(ack_number)) => {
                // If the sequence number matches, ignore it instead of RSTing.
                // I'm not sure why, I think it may be a workaround for broken TCP
                // servers, or a defense against reordering. Either way, if Linux
                // does it, we do too.
                // cmux patch: or one acknowledging data on our SYN: a reply the
                // peer sent after its SYN|ACK, which was lost or is behind it.
                // The reply comes again. Our SYN goes again now, once and
                // bare, rather than at our RTO: a peer that lost its SYN|ACK
                // resends it, and the replies behind it, on our SYN.
                if self.syn_data
                    && ack_number > self.local_seq_no + 1
                    && ack_number <= self.send_max()
                {
                    if !core::mem::replace(&mut self.syn_data_taken, true) {
                        net_debug!("SYN data acknowledged before the SYN|ACK, resending the SYN");
                        let send_max = self.send_max();
                        self.remote_last_seq = self.local_seq_no;
                        self.keep_send_max(send_max);
                        self.rtte.on_retransmit();
                    }
                    return None;
                }
                if ack_number == self.local_seq_no + 1 {
                    net_debug!(
                        "expecting a SYN|ACK, received an ACK with the right ack_number, ignoring."
                    );
                    return None;
                }

                net_debug!(
                    "expecting a SYN|ACK, received an ACK with the wrong ack_number, sending RST."
                );
                return Some(Self::rst_reply(ip_repr, repr));
            }
            // Anything else in the SYN-SENT state is invalid.
            (State::SynSent, _, _) => {
                net_debug!("expecting a SYN|ACK");
                return None;
            }
            // cmux patch: the peer sent its SYN again, so our SYN|ACK did not
            // reach it, nor did the replies behind it (`set_syn_data`). They
            // go again now rather than at our RTO.
            (State::SynReceived, TcpControl::Syn, None) if self.syn_data_acked() => {
                net_debug!("SYN again after SYN data, resending the SYN|ACK");
                let send_max = self.send_max();
                self.remote_last_seq = self.local_seq_no;
                self.keep_send_max(send_max);
                self.rtte.on_retransmit();
                return None;
            }
            // Every packet after the initial SYN must be an acknowledgement.
            (_, _, None) => {
                net_debug!("expecting an ACK");
                return None;
            }
            // ACK in the SYN-RECEIVED state must have the exact ACK number, or we RST it.
            (State::SynReceived, _, Some(ack_number)) => {
                // cmux patch: after SYN data the listener may have sent replies
                // before this ACK; it may acknowledge them too.
                let acceptable = if self.syn_data_in {
                    ack_number >= self.local_seq_no + 1 && ack_number <= self.send_max()
                } else {
                    ack_number == self.local_seq_no + 1
                };
                if !acceptable {
                    net_debug!("unacceptable ACK in response to SYN|ACK");
                    return Some(Self::rst_reply(ip_repr, repr));
                }
            }
            // Every acknowledgement must be for transmitted but unacknowledged data.
            (_, _, Some(ack_number)) => {
                let unacknowledged = self.tx_buffer.len() + control_len;

                // Acceptable ACK range (both inclusive)
                let mut ack_min = self.local_seq_no;
                let ack_max = self.local_seq_no + unacknowledged;

                // If we have sent a SYN, it MUST be acknowledged.
                if sent_syn {
                    ack_min += 1;
                }

                if ack_number < ack_min {
                    net_debug!(
                        "duplicate ACK ({} not in {}...{})",
                        ack_number,
                        ack_min,
                        ack_max
                    );
                    return None;
                }

                if ack_number > ack_max {
                    net_debug!(
                        "unacceptable ACK ({} not in {}...{})",
                        ack_number,
                        ack_min,
                        ack_max
                    );
                    return self.challenge_ack_reply(cx, ip_repr, repr);
                }
            }
        }

        let window_start = self.remote_seq_no + self.rx_buffer.len();
        let window_end = if let Some(last_ack) = self.remote_last_ack {
            last_ack + ((self.remote_last_win as usize) << self.remote_win_shift)
        } else {
            window_start
        };
        let segment_start = repr.seq_number;
        let segment_end = repr.seq_number + repr.payload.len();

        // cmux patch: set when a segment past a closed receive window still
        // counts for its ACK (below); `Some(true)` if it carried data.
        let mut zero_window_reply: Option<bool> = None;
        let (payload, payload_offset) = match self.state {
            // In LISTEN and SYN-SENT states, we have not yet synchronized with the remote end.
            State::Listen | State::SynSent => (&[][..], 0),
            _ => {
                // https://www.rfc-editor.org/rfc/rfc9293.html#name-segment-acceptability-tests
                let segment_in_window = match (
                    segment_start == segment_end,
                    window_start == window_end,
                ) {
                    (true, _) if segment_end == window_start - 1 => {
                        net_debug!(
                            "received a keep-alive or window probe packet, will send an ACK"
                        );
                        false
                    }
                    (true, true) => {
                        if window_start == segment_start {
                            true
                        } else {
                            net_debug!(
                                "zero-length segment not inside zero-length window, will send an ACK."
                            );
                            false
                        }
                    }
                    (true, false) => {
                        if window_start <= segment_start && segment_start < window_end {
                            true
                        } else {
                            net_debug!("zero-length segment not inside window, will send an ACK.");
                            false
                        }
                    }
                    (false, true) => {
                        net_debug!(
                            "non-zero-length segment with zero receive window, will only send an ACK"
                        );
                        false
                    }
                    (false, false) => {
                        if (window_start <= segment_start && segment_start < window_end)
                            || (window_start < segment_end && segment_end <= window_end)
                        {
                            true
                        } else {
                            net_debug!(
                                "segment not in receive window ({}..{} not intersecting {}..{}), will send challenge ACK",
                                segment_start,
                                segment_end,
                                window_start,
                                window_end
                            );
                            false
                        }
                    }
                };

                if segment_in_window {
                    let overlap_start = window_start.max(segment_start);
                    let overlap_end = window_end.min(segment_end);

                    // the checks done above imply this.
                    debug_assert!(overlap_start <= overlap_end);

                    self.local_rx_last_seq = Some(repr.seq_number);

                    (
                        &repr.payload[overlap_start - segment_start..overlap_end - segment_start],
                        overlap_start - window_start,
                    )
                } else if window_start == window_end
                    && segment_start >= window_start
                    && repr.ack_number.is_some()
                    && matches!(repr.control, TcpControl::None | TcpControl::Psh)
                    && matches!(
                        self.state,
                        State::Established | State::CloseWait | State::FinWait1 | State::FinWait2
                    )
                {
                    // cmux patch: our receive window is closed, so the
                    // segment's data is dropped, but not its ACK (RFC 9293
                    // 3.10.7.4: "special allowance should be made to accept
                    // valid ACKs"). The remote acknowledges what we send on
                    // the segments it sends us: its data, or a pure ACK past
                    // the data we dropped. Dropping those whole left our
                    // send queue unacknowledged and the user timeout counting
                    // from the last segment we did take, so a connection whose
                    // peer kept acknowledging was reset after one timeout.
                    // The ACK (and window) is processed with no payload, and
                    // the reply the segment drew before is still sent.
                    zero_window_reply = Some(!repr.payload.is_empty());
                    (&[][..], 0)
                } else {
                    // Out-of-window RSTs are silently dropped, per RFC 9293
                    // (3.10.7.4) and RFC 5961 (3.2): no reply is sent, and the
                    // TIME-WAIT timer below is not refreshed. RST senders don't
                    // need a reply to make progress.
                    if repr.control == TcpControl::Rst {
                        net_debug!("dropping out-of-window RST");
                        return None;
                    }

                    // cmux patch: a keep-alive probe (one octet, or none, just
                    // below the window) proves the remote is alive as well as
                    // the ACK it elicits proves us alive to it. Count it for
                    // the timeout. The passive side (it listened) also pushes
                    // its own probe a quarter interval past the remote's
                    // next one: on an idle connection only the active side
                    // then probes, half the datagrams, and its probes keep
                    // our timeout as our own did. One side only: probes
                    // that cross would defer both alike, and both would
                    // still fire together.
                    if repr.control == TcpControl::None
                        && repr.payload.len() <= 1
                        && segment_start + 1 == window_start
                    {
                        self.remote_last_ts = Some(cx.now());
                        if self.listen_endpoint.port != 0 {
                            let defer = self.keep_alive.map(|interval| interval + interval / 4);
                            self.timer.rewind_keep_alive(cx.now(), defer);
                        }
                    }

                    // If we're in the TIME-WAIT state, restart the TIME-WAIT timeout, since
                    // the remote end may not have realized we've closed the connection.
                    if self.state == State::TimeWait {
                        self.timer.set_for_close(cx.now());
                    }

                    // Segments carrying data are exempt from challenge ACK rate
                    // limiting: an out-of-window data segment is a retransmission
                    // whose ACK was lost, or a window probe, and per RFC 9293
                    // (3.10.7.4, 3.8.6.1) it should elicit an ACK so the remote
                    // can make progress. Withholding these ACKs strands the
                    // remote in retransmission backoff or persist state. The
                    // rate limit exists to break ACK loops between desynced
                    // peers, and exempting data segments cannot sustain such a
                    // loop: the remote paces them with its retransmission and
                    // persist timers, and the data it may send in response to a
                    // duplicate ACK of ours (fast recovery) is bounded by its
                    // send window, which never advances during a desync.
                    //
                    // The exemption covers FIN (a retransmitted final segment is
                    // the same lost-ACK situation) but not SYN: a SYN in a
                    // synchronized state is a challenge ACK situation (RFC 5961
                    // 4.2), and challenge ACKs should be throttled (RFC 5961 7).
                    // One per second is ample for a restarted peer to complete
                    // the challenge exchange, since it retransmits its SYN on
                    // its own timer.
                    if !repr.payload.is_empty()
                        && matches!(
                            repr.control,
                            TcpControl::None | TcpControl::Psh | TcpControl::Fin
                        )
                    {
                        let (mut ip_reply, mut reply) = self.ack_reply(ip_repr, repr);
                        // cmux patch: RFC 2883 (4): data we already have, all of
                        // it, is reported as a duplicate in the first block, so
                        // the sender learns its resend was not needed.
                        if self.remote_has_sack && segment_end <= window_start {
                            let [first, second, _] = reply.sack_ranges;
                            let duplicate = (segment_start.0 as u32, segment_end.0 as u32);
                            reply.sack_ranges = [Some(duplicate), first, second];
                            ip_reply.set_payload_len(reply.buffer_len());
                        }
                        return Some((ip_reply, reply));
                    }

                    return self.challenge_ack_reply(cx, ip_repr, repr);
                }
            }
        };

        // Compute the amount of acknowledged octets, removing the SYN and FIN bits
        // from the sequence space.
        let mut ack_len = 0;
        let mut ack_of_fin = false;
        let mut ack_all = false;
        if repr.control != TcpControl::Rst
            && let Some(ack_number) = repr.ack_number
        {
            // Sequence number corresponding to the first byte in `tx_buffer`.
            // This normally equals `local_seq_no`, but is 1 higher if we have sent a SYN,
            // as the SYN occupies 1 sequence number "before" the data.
            let tx_buffer_start_seq = self.local_seq_no + (sent_syn as usize);

            if ack_number >= tx_buffer_start_seq {
                ack_len = ack_number - tx_buffer_start_seq;

                // We could've sent data before the FIN, so only remove FIN from the sequence
                // space if all of that data is acknowledged.
                if sent_fin && self.tx_buffer.len() + 1 == ack_len {
                    ack_len -= 1;
                    tcp_trace!("received ACK of FIN");
                    ack_of_fin = true;
                }

                ack_all = self.remote_last_seq <= ack_number;
            }
        }

        // Disregard control flags we don't care about or shouldn't act on yet.
        let mut control = repr.control;
        control = control.quash_psh();

        // If a FIN is received at the end of the current segment, but
        // we have a hole in the assembler before the current segment, disregard this FIN.
        if control == TcpControl::Fin && window_start < segment_start {
            tcp_trace!(
                "ignoring FIN because we don't have full data yet. window_start={} segment_start={}",
                window_start,
                segment_start
            );
            control = TcpControl::None;
        }

        // Validate and update the state.
        match (self.state, control) {
            // RSTs are not accepted in the LISTEN state.
            (State::Listen, TcpControl::Rst) => return None,

            // RSTs in SYN-RECEIVED flip the socket back to the LISTEN state.
            // Here we need to additionally check `listen_endpoint`, because we want to make sure
            // that SYN-RECEIVED was actually converted from the LISTEN state (another possible
            // reason is TCP simultaneous open).
            (State::SynReceived, TcpControl::Rst) if self.listen_endpoint.port != 0 => {
                tcp_trace!("received RST");
                // cmux patch: a connection that took SYN data may already be
                // its owner's; it ends instead of listening again.
                if self.syn_data_in {
                    self.set_state(State::Closed);
                    self.tuple = None;
                    return None;
                }
                self.tuple = None;
                // cmux patch: the next SYN is a new connection: it gets the default
                // MSS and a fresh controller (initial window), not this peer's.
                self.remote_mss = DEFAULT_MSS;
                self.set_congestion_control(self.congestion_control());
                self.set_state(State::Listen);
                return None;
            }

            // RSTs in any other state close the socket.
            (_, TcpControl::Rst) => {
                tcp_trace!("received RST");
                self.set_state(State::Closed);
                self.tuple = None;
                return None;
            }

            // SYN packets in the LISTEN state change it to SYN-RECEIVED.
            (State::Listen, TcpControl::Syn) => {
                tcp_trace!("received SYN");
                if let Some(max_seg_size) = repr.max_seg_size {
                    // Treat a zero MSS as if the option were absent, like Linux does.
                    if max_seg_size != 0 {
                        self.remote_mss = (max_seg_size as usize).max(MIN_REMOTE_MSS);
                    }
                }
                // cmux patch: size the congestion window in the segments this socket
                // actually sends, min(local, remote) MSS, also when the peer sent none.
                let local_mss = cx
                    .ip_mtu()
                    .saturating_sub(ip_repr.header_len() + TCP_HEADER_LEN);
                self.local_mss = local_mss;
                self.congestion_controller
                    .inner_mut()
                    .set_mss(local_mss.min(self.remote_mss));

                self.tuple = Some(Tuple {
                    local: IpEndpoint::new(ip_repr.dst_addr(), repr.dst_port),
                    remote: IpEndpoint::new(ip_repr.src_addr(), repr.src_port),
                });
                self.local_seq_no = Self::random_seq_no(cx);
                self.remote_seq_no = repr.seq_number + 1;
                // cmux patch: keep data on the SYN (`set_syn_data`). What fits
                // is enqueued; the SYN|ACK acknowledges exactly that, and the
                // peer sends the rest again.
                if self.syn_data && !repr.payload.is_empty() {
                    let taken = self.rx_buffer.enqueue_slice(repr.payload);
                    self.syn_data_in = taken > 0;
                }
                self.remote_last_seq = self.local_seq_no;
                self.remote_rewound = 0;
                self.remote_has_sack = repr.sack_permitted;
                self.remote_win_scale = repr.window_scale;
                // Remote doesn't support window scaling, don't do it.
                if self.remote_win_scale.is_none() {
                    self.remote_win_shift = 0;
                }
                // Remote doesn't support timestamping, don't do it.
                if repr.timestamp.is_none() {
                    self.tsval_generator = None;
                }
                self.set_state(State::SynReceived);
                self.timer.set_for_idle(cx.now(), self.keep_alive);
            }

            // ACK packets in the SYN-RECEIVED state change it to ESTABLISHED.
            (State::SynReceived, TcpControl::None) => {
                self.set_state(State::Established);
            }

            // FIN packets in the SYN-RECEIVED state change it to CLOSE-WAIT.
            // It's not obvious from RFC 793 that this is permitted, but
            // 7th and 8th steps in the "SEGMENT ARRIVES" event describe this behavior.
            (State::SynReceived, TcpControl::Fin) => {
                self.remote_seq_no += 1;
                self.rx_fin_received = true;
                self.set_state(State::CloseWait);
            }

            // SYN|ACK packets in the SYN-SENT state change it to ESTABLISHED.
            // SYN packets in the SYN-SENT state change it to SYN-RECEIVED.
            (State::SynSent, TcpControl::Syn) => {
                if repr.ack_number.is_some() {
                    tcp_trace!("received SYN|ACK");
                } else {
                    tcp_trace!("received SYN");
                }
                if let Some(max_seg_size) = repr.max_seg_size {
                    // Treat a zero MSS as if the option were absent, like Linux does.
                    if max_seg_size != 0 {
                        self.remote_mss = (max_seg_size as usize).max(MIN_REMOTE_MSS);
                    }
                }
                // cmux patch: size the congestion window in the segments this socket
                // actually sends, min(local, remote) MSS, also when the peer sent none.
                let local_mss = cx
                    .ip_mtu()
                    .saturating_sub(ip_repr.header_len() + TCP_HEADER_LEN);
                self.local_mss = local_mss;
                self.congestion_controller
                    .inner_mut()
                    .set_mss(local_mss.min(self.remote_mss));

                self.remote_seq_no = repr.seq_number + 1;
                self.remote_last_seq = self.local_seq_no + 1;
                self.remote_rewound = 0;
                self.remote_last_ack = Some(repr.seq_number);
                self.remote_has_sack = repr.sack_permitted;
                self.remote_win_scale = repr.window_scale;
                // Remote doesn't support window scaling, don't do it.
                if self.remote_win_scale.is_none() {
                    self.remote_win_shift = 0;
                }
                // Remote doesn't support timestamping, don't do it.
                if repr.timestamp.is_none() {
                    self.tsval_generator = None;
                }

                if repr.ack_number.is_some() {
                    self.set_state(State::Established);
                } else {
                    self.set_state(State::SynReceived);
                }
            }

            (State::Established, TcpControl::None) => {}

            // FIN packets in ESTABLISHED state indicate the remote side has closed.
            (State::Established, TcpControl::Fin) => {
                self.remote_seq_no += 1;
                self.rx_fin_received = true;
                self.set_state(State::CloseWait);
            }

            // ACK packets in FIN-WAIT-1 state change it to FIN-WAIT-2, if we've already
            // sent everything in the transmit buffer. If not, they reset the retransmit timer.
            (State::FinWait1, TcpControl::None) => {
                if ack_of_fin {
                    self.set_state(State::FinWait2);
                }
            }

            // FIN packets in FIN-WAIT-1 state change it to CLOSING, or to TIME-WAIT
            // if they also acknowledge our FIN.
            (State::FinWait1, TcpControl::Fin) => {
                self.remote_seq_no += 1;
                self.rx_fin_received = true;
                if ack_of_fin {
                    self.set_state(State::TimeWait);
                    self.timer.set_for_close(cx.now());
                } else {
                    self.set_state(State::Closing);
                }
            }

            (State::FinWait2, TcpControl::None) => {}

            // FIN packets in FIN-WAIT-2 state change it to TIME-WAIT.
            (State::FinWait2, TcpControl::Fin) => {
                self.remote_seq_no += 1;
                self.rx_fin_received = true;
                self.set_state(State::TimeWait);
                self.timer.set_for_close(cx.now());
            }

            // ACK packets in CLOSING state change it to TIME-WAIT.
            (State::Closing, TcpControl::None) => {
                if ack_of_fin {
                    self.set_state(State::TimeWait);
                    self.timer.set_for_close(cx.now());
                }
            }

            (State::CloseWait, TcpControl::None) => {}

            // ACK packets in LAST-ACK state change it to CLOSED.
            (State::LastAck, TcpControl::None) => {
                if ack_of_fin {
                    // Clear the remote endpoint, or we'll send an RST there.
                    self.set_state(State::Closed);
                    self.tuple = None;
                } else if ack_len == 0 {
                    // Duplicate ACK; our FIN has not been acknowledged.
                    // Per RFC 9293 (3.10.7.4), send a challenge ACK.
                    return self.challenge_ack_reply(cx, ip_repr, repr);
                }
                // Partial ACK: fall through to advance SND.UNA normally.
            }

            _ => {
                net_debug!("unexpected packet {}", repr);
                return None;
            }
        }

        // Update remote state.
        self.remote_last_ts = Some(cx.now());

        // RFC 1323: The window field (SEG.WND) in the header of every incoming segment, with the
        // exception of SYN segments, is left-shifted by Snd.Wind.Scale bits before updating SND.WND.
        let scale = match repr.control {
            TcpControl::Syn => 0,
            _ => self.remote_win_scale.unwrap_or(0),
        };
        let new_remote_win_len = (repr.window_len as usize) << (scale as usize);
        let is_window_update = new_remote_win_len != self.remote_win_len;
        self.remote_win_len = new_remote_win_len;

        self.congestion_controller
            .inner_mut()
            .set_remote_window(new_remote_win_len);

        if ack_len > 0 {
            // Dequeue acknowledged octets.
            debug_assert!(self.tx_buffer.len() >= ack_len);
            tcp_trace!(
                "tx buffer: dequeueing {} octets (now {})",
                ack_len,
                self.tx_buffer.len() - ack_len
            );
            self.tx_buffer.dequeue_allocated(ack_len);

            // There's new room available in tx_buffer, wake the waiting task if any.
            #[cfg(feature = "async")]
            self.tx_waker.wake();
        }

        if let Some(ack_number) = repr.ack_number {
            // TODO: When flow control is implemented,
            // refractor the following block within that implementation

            match self.local_rx_last_ack {
                // Duplicate ACK if payload empty and ACK doesn't move send window ->
                // Increment duplicate ACK count, notify congestion controller and
                // set for retransmit if we just received the third duplicate ACK
                Some(last_rx_ack)
                    if repr.payload.is_empty()
                        && last_rx_ack == ack_number
                        && ack_number < self.remote_last_seq
                        && !is_window_update =>
                {
                    // cmux patch: after a path change resent the flight, the
                    // copies the peer already had (the tunnel replays its
                    // recent datagrams on the new route too) each draw a
                    // plain duplicate ACK. They are echoes of the resend, not
                    // a hole: with SACK, a real loss past them shows in the
                    // blocks. Counted, three of them declared the head of the
                    // new data lost and cut the window on a route that had
                    // lost nothing (BBR left startup near its floor).
                    // The same goes for one that reports a duplicate (DSACK):
                    // it answers a copy the peer did not need, as those a
                    // spurious timeout's resent flight draws.
                    let duplicate = repr.sack_ranges[0].is_some_and(|(_, right)| {
                        (right.wrapping_sub(ack_number.0 as u32) as i32) <= 0
                    });
                    let echo = self.sack_active()
                        && (duplicate
                            || repr.sack_ranges[0].is_none()
                                && self
                                    .path_change_resent
                                    .is_some_and(|bound| ack_number <= bound));
                    if !echo {
                        // Increment duplicate ACK count
                        self.local_rx_dup_acks = self.local_rx_dup_acks.saturating_add(1);
                    }

                    net_debug!(
                        "received duplicate ACK for seq {} (duplicate nr {}{})",
                        ack_number,
                        self.local_rx_dup_acks,
                        if self.local_rx_dup_acks == u8::MAX {
                            "+"
                        } else {
                            ""
                        }
                    );

                    // cmux patch: with SACK, process_sack below decides what is
                    // lost, and the pipe replaces the window inflation.
                    if !self.sack_active() {
                        if self.local_rx_dup_acks == 3 {
                            self.timer.set_for_fast_retransmit();
                            net_debug!("started fast retransmit");
                        }

                        // Notify of duplicate ACK
                        let in_flight = self.flight_size();
                        self.congestion_controller.inner_mut().on_dup_ack(
                            cx.now(),
                            self.remote_mss,
                            in_flight,
                        );
                    }
                }

                // No duplicate ACK means we reset the duplicate ACK count
                // and notify the congestion controller of the fresh ACK
                _ => {
                    if self.local_rx_dup_acks > 0 {
                        self.local_rx_dup_acks = 0;
                        net_debug!("reset duplicate ACK count");
                    }
                    self.local_rx_last_ack = Some(ack_number);

                    // Notify of fresh ACK
                    self.rtte.on_ack(cx.now(), ack_number);
                    let new_flight_size = self.flight_size().saturating_sub(ack_len);
                    self.congestion_controller.inner_mut().on_ack(
                        cx.now(),
                        ack_len,
                        new_flight_size,
                        &self.rtte,
                    );
                }
            };

            // We've processed everything in the incoming segment, so advance the local
            // sequence number past it.
            self.local_seq_no = ack_number;

            // During retransmission, if an earlier segment got lost but later was
            // successfully received, self.local_seq_no can move past self.remote_last_seq.
            // Do not attempt to retransmit the latter segments; not only this is pointless
            // in theory but also impossible in practice, since they have been already
            // deallocated from the buffer.
            if self.remote_last_seq < self.local_seq_no {
                let send_max = self.send_max();
                self.remote_last_seq = self.local_seq_no;
                self.keep_send_max(send_max);
            }

            self.prune_loss_marks();
            self.process_sack(cx, repr);
        }

        // update last remote tsval
        if let Some(timestamp) = repr.timestamp {
            self.last_remote_tsval = timestamp.tsval;
        }

        // An ACK of new data ends a tail-loss probe's episode (cmux patch).
        if ack_len > 0 {
            self.tail_loss_probe_sent = false;
            // ...and a run of timeouts toward black-hole fallback.
            self.black_hole_rtos = 0;
        }

        // update timers.
        match self.timer {
            Timer::Retransmit { .. } | Timer::FastRetransmit | Timer::TailLossProbe { .. } => {
                if ack_all {
                    // cmux patch: nothing is left of what a route change was
                    // to resend, so the next timeout is an ordinary one.
                    if core::mem::take(&mut self.route_change_retransmit) {
                        self.path_change_retransmit = false;
                    }
                    // RFC 6298: (5.2) ACK of all outstanding data turn off the retransmit timer.
                    self.timer.set_for_idle(cx.now(), self.keep_alive);
                } else if ack_len > 0 {
                    if self.route_change_retransmit {
                        // cmux patch: an ACK that was already waiting when the
                        // route changed leaves the rest still to resend at
                        // this poll. Re-arming here put it a whole unknown-route
                        // timeout (a second) away, with no probe before it.
                        self.timer = Timer::Retransmit {
                            expires_at: Instant::from_micros(0),
                        };
                    } else {
                        // (5.3) ACK of new data in ESTABLISHED state restart the retransmit timer.
                        self.arm_retransmit_timer(cx.now());
                    }
                }
            }
            Timer::Idle { keep_alive_at } => {
                // any packet on idle refresh the keepalive timer.
                // cmux patch: but never earlier than a probe the remote's
                // keep-alive deferred (above): the ACK to a probe of ours
                // that crossed it would undo the deferral.
                let fresh = self.keep_alive.map(|interval| cx.now() + interval);
                let at = match (keep_alive_at, fresh) {
                    (Some(deferred), Some(fresh)) => Some(deferred.max(fresh)),
                    (_, fresh) => fresh,
                };
                self.timer = Timer::Idle { keep_alive_at: at };
            }
            _ => {}
        }

        // start/stop the Zero Window Probe timer.
        if self.remote_win_len == 0
            && !self.tx_buffer.is_empty()
            && (self.timer.is_idle() || ack_len > 0)
            // In-flight data is handled by the retransmission timer.
            && self.flight_size() == 0
        {
            let delay = self.rtte.retransmission_timeout();
            tcp_trace!("starting zero-window-probe timer for t+{}", delay);
            self.timer.set_for_zero_window_probe(cx.now(), delay);
        }
        if self.remote_win_len != 0 && self.timer.is_zero_window_probe() {
            tcp_trace!("stopping zero-window-probe timer");
            self.timer.set_for_idle(cx.now(), self.keep_alive);
        }

        let payload_len = payload.len();
        if payload_len == 0 {
            // cmux patch: the reply a segment past a closed window draws.
            return match zero_window_reply {
                Some(true) => Some(self.ack_reply(ip_repr, repr)),
                Some(false) => self.challenge_ack_reply(cx, ip_repr, repr),
                None => None,
            };
        }

        let assembler_was_empty = self.assembler.is_empty();

        // Try adding payload octets to the assembler.
        let Ok(contig_len) = self
            .assembler
            .add_then_remove_front(payload_offset, payload_len)
        else {
            net_debug!(
                "assembler: too many holes to add {} octets at offset {}",
                payload_len,
                payload_offset
            );
            return None;
        };

        // Place payload octets into the buffer.
        tcp_trace!(
            "rx buffer: receiving {} octets at offset {}",
            payload_len,
            payload_offset
        );
        let len_written = self.rx_buffer.write_unallocated(payload_offset, payload);
        debug_assert!(len_written == payload_len);

        if contig_len != 0 {
            // Enqueue the contiguous data octets in front of the buffer.
            tcp_trace!(
                "rx buffer: enqueueing {} octets (now {})",
                contig_len,
                self.rx_buffer.len() + contig_len
            );
            self.rx_buffer.enqueue_unallocated(contig_len);

            // There's new data in rx_buffer, notify waiting task if any.
            #[cfg(feature = "async")]
            self.rx_waker.wake();
        }

        if !self.assembler.is_empty() {
            // Print the ranges recorded in the assembler.
            tcp_trace!("assembler: {}", self.assembler);
        }

        // Handle delayed acks
        if let Some(ack_delay) = self.ack_delay
            && self.ack_to_transmit()
        {
            self.ack_delay_timer = match self.ack_delay_timer {
                AckDelayTimer::Idle => {
                    tcp_trace!("starting delayed ack timer");
                    AckDelayTimer::Waiting(cx.now() + ack_delay)
                }
                AckDelayTimer::Waiting(_) if self.immediate_ack_to_transmit() => {
                    tcp_trace!("delayed ack timer already started, forcing expiry");
                    AckDelayTimer::Immediate
                }
                timer @ AckDelayTimer::Waiting(_) => {
                    tcp_trace!("waiting until delayed ack timer expires");
                    timer
                }
                AckDelayTimer::Immediate => {
                    tcp_trace!("delayed ack timer already force-expired");
                    AckDelayTimer::Immediate
                }
            };
        }

        // Per RFC 5681, we should send an immediate ACK when either:
        //  1) an out-of-order segment is received, or
        //  2) a segment arrives that fills in all or part of a gap in sequence space.
        if !self.assembler.is_empty() || !assembler_was_empty {
            // Note that we change the transmitter state here.
            // This is fine because smoltcp assumes that it can always transmit zero or one
            // packets for every packet it receives.
            tcp_trace!("ACKing incoming segment");
            Some(self.ack_reply(ip_repr, repr))
        } else {
            None
        }
    }

    fn timed_out(&self, timestamp: Instant) -> bool {
        match (self.remote_last_ts, self.timeout) {
            (Some(remote_last_ts), Some(timeout)) => timestamp >= remote_last_ts + timeout,
            (_, _) => false,
        }
    }

    fn seq_to_transmit(&self, cx: &mut Context) -> bool {
        // Fast retransmits should always send, even if later congestion checks would disallow
        if self.pending_fast_retransmit && !self.tx_buffer.is_empty() {
            return true;
        }

        // cmux patch: a lost hole the window has room to resend.
        if self.sack_retransmit_due().is_some() {
            return true;
        }

        let ip_header_len = match self.tuple.unwrap().local.addr {
            #[cfg(feature = "proto-ipv4")]
            IpAddress::Ipv4(_) => crate::wire::IPV4_HEADER_LEN,
            #[cfg(feature = "proto-ipv6")]
            IpAddress::Ipv6(_) => crate::wire::IPV6_HEADER_LEN,
        };

        // The effective max segment size, taking into account the options and the local and remote limits.
        let options_len = if self.tsval_generator.is_some() {
            12
        } else {
            0
        };

        let local_mss = self.capped_mss(cx.ip_mtu() - ip_header_len - TCP_HEADER_LEN);
        let effective_mss = local_mss.min(self.remote_mss).saturating_sub(options_len);

        // Have we sent data that hasn't been ACKed yet?
        let data_in_flight = self.remote_last_seq != self.local_seq_no;

        // If we want to send a SYN and we haven't done so, do it!
        if matches!(self.state, State::SynSent | State::SynReceived) && !data_in_flight {
            // cmux patch: unless the SYN waits for the first write.
            return self.syn_held(cx.now()).is_none();
        }

        // cmux patch: past its SYN, a handshake sends data only as a listener
        // that took SYN data (`set_syn_data`), behind its unacknowledged
        // SYN|ACK, which takes one sequence number before the data.
        let syn_len = match self.state {
            State::SynSent => return false,
            State::SynReceived if !self.syn_data_acked() => return false,
            State::SynReceived => 1,
            _ => 0,
        };

        // max sequence number we can send.
        let max_send_seq =
            self.local_seq_no + syn_len + core::cmp::min(self.remote_win_len, self.tx_buffer.len());

        // Max amount of octets we can send.
        let capped_send_seq = if max_send_seq >= self.remote_last_seq {
            max_send_seq - self.remote_last_seq
        } else {
            0
        };

        // compare max bytes allowed by cwnd with max bytes allowed by remote
        let max_send = capped_send_seq.min(self.cwnd_remaining());

        // Can we send at least 1 octet?
        let mut can_send = max_send != 0;
        // Can we send at least 1 full segment?
        let can_send_full = max_send >= effective_mss;

        // Do we have to send a FIN?
        let want_fin = match self.state {
            State::FinWait1 => true,
            State::Closing => true,
            State::LastAck => true,
            _ => false,
        };

        // If we're applying the Nagle algorithm we don't want to send more
        // until one of:
        // * There's no data in flight
        // * We can send a full packet
        // * We have all the data we'll ever send (we're closing send)
        if self.nagle && data_in_flight && !can_send_full && !want_fin {
            can_send = false;
        }

        // Can we actually send the FIN? We can send it if:
        // 1. We have unsent data that fits in the remote window.
        // 2. We have no unsent data.
        // This condition matches only if #2, because #1 is already covered by can_data and we're ORing them.
        let can_fin = want_fin && self.remote_last_seq == self.local_seq_no + self.tx_buffer.len();

        can_send || can_fin
    }

    fn delayed_ack_expired(&self, timestamp: Instant) -> bool {
        match self.ack_delay_timer {
            AckDelayTimer::Idle => true,
            AckDelayTimer::Waiting(t) => t <= timestamp,
            AckDelayTimer::Immediate => true,
        }
    }

    fn ack_to_transmit(&self) -> bool {
        if let Some(remote_last_ack) = self.remote_last_ack {
            remote_last_ack < self.remote_seq_no + self.rx_buffer.len()
        } else {
            false
        }
    }

    /// Return whether to send ACK immediately due to the amount of unacknowledged data.
    ///
    /// RFC 9293 states "An ACK SHOULD be generated for at least every second full-sized segment or
    /// 2*RMSS bytes of new data (where RMSS is the MSS specified by the TCP endpoint receiving the
    /// segments to be acknowledged, or the default value if not specified) (SHLD-19)."
    ///
    /// Note that the RFC above only says "at least 2*RMSS bytes", which is not a hard requirement.
    /// In practice, we follow the Linux kernel's empirical value of sending an ACK for every RMSS
    /// byte of new data. For details, see
    /// <https://elixir.bootlin.com/linux/v6.11.4/source/net/ipv4/tcp_input.c#L5747>.
    fn immediate_ack_to_transmit(&self) -> bool {
        if let Some(remote_last_ack) = self.remote_last_ack {
            remote_last_ack + self.remote_mss < self.remote_seq_no + self.rx_buffer.len()
        } else {
            false
        }
    }

    /// Return whether we should send ACK immediately due to significant window updates.
    ///
    /// ACKs with significant window updates should be sent immediately to let the sender know that
    /// more data can be sent. According to the Linux kernel implementation, "significant" means
    /// doubling the receive window. The Linux kernel implementation can be found at
    /// <https://elixir.bootlin.com/linux/v6.9.9/source/net/ipv4/tcp.c#L1472>.
    fn window_to_update(&self) -> bool {
        match self.state {
            State::SynSent
            | State::SynReceived
            | State::Established
            | State::FinWait1
            | State::FinWait2 => {
                let new_win = self.scaled_window();
                if let Some(last_win) = self.last_scaled_window() {
                    new_win > 0 && new_win / 2 >= last_win
                } else {
                    false
                }
            }
            _ => false,
        }
    }

    pub(crate) fn dispatch<F, E>(&mut self, cx: &mut Context, emit: F) -> Result<(), E>
    where
        F: FnOnce(&mut Context, PacketMeta, (IpRepr, TcpRepr)) -> Result<(), E>,
    {
        if self.tuple.is_none() {
            return Ok(());
        }

        // NOTE(unwrap): we check tuple is not None above.
        let tuple = self.tuple.unwrap();

        // Check if the interface still has our source IP address.
        // If not (e.g. the interface's IP changed), reset the socket.
        // We use reset() instead of set_state(Closed) to avoid sending
        // an RST packet with the now-invalid source IP.
        if !cx.has_ip_addr(tuple.local.addr) {
            net_debug!("source IP address no longer available, closing socket");
            self.reset();
            return Ok(());
        }

        if self.remote_last_ts.is_none() {
            // We get here in exactly two cases:
            //  1) This socket just transitioned into SYN-SENT.
            //  2) This socket had an empty transmit buffer and some data was added there.
            // Both are similar in that the socket has been quiet for an indefinite
            // period of time, it isn't anymore, and the local endpoint is talking.
            // So, we start counting the timeout not from the last received packet
            // but from the first transmitted one.
            self.remote_last_ts = Some(cx.now());
        }

        // cmux patch: the first write before a held SYN starts the wait for
        // the writes right behind it (`set_syn_data_coalesce`).
        if self.syn_coalesce_until.is_none()
            && self.syn_data_coalesce > Duration::ZERO
            && self.syn_hold_until.is_some()
            && self.syn_data_open()
            && !self.tx_buffer.is_empty()
        {
            self.syn_coalesce_until = Some(cx.now() + self.syn_data_coalesce);
        }

        self.congestion_controller
            .inner_mut()
            .pre_transmit(cx.now());

        // cmux patch: RACK's reorder timer may have declared data lost.
        if !self.retransmit_paused && self.rack_update(cx.now()) {
            self.sack_evaluate(cx);
        }

        // Check if any state needs to be changed because of a timer.
        if self.timed_out(cx.now()) {
            // If a timeout expires, we should abort the connection.
            net_debug!("timeout exceeded");
            self.set_state(State::Closed);
        } else if !self.retransmit_paused
            && let Timer::TailLossProbe { rto_at, .. } = self.timer
            && self.timer.should_retransmit(cx.now())
        {
            // cmux patch: the probe timer expired with no ACK of new data. Resend
            // the oldest unacknowledged segment once; the congestion window stays.
            if self.tx_buffer.is_empty() {
                // Only a FIN is outstanding: leave it to the RTO.
                self.timer = Timer::Retransmit { expires_at: rto_at };
            } else {
                net_debug!("sending a tail-loss probe");
                self.pending_fast_retransmit = true;
                self.tail_loss_probe_sent = true;
                // The RTO keeps the deadline it had, so a lost probe costs no
                // extra time. The timer stays running, so sending the probe does
                // not restart it.
                self.timer = Timer::Retransmit { expires_at: rto_at };
                self.rtte.on_timer();
                self.timer_resent = Some((self.local_seq_no, None));
            }
        } else if !self.retransmit_paused && self.timer.should_retransmit(cx.now()) {
            let rto_fired = matches!(self.timer, Timer::Retransmit { .. });
            if let Timer::Retransmit { .. } = self.timer {
                // If a retransmit timer expired, we should resend data starting at the last ACK.
                net_debug!("retransmitting after rto");

                // Inform the congestion controller that we're retransmitting and should enter the slow start state
                // (cmux patch: a route change's resend does too, whatever
                // `route_changed` marked as the old route's losses: the new
                // route starts in slow start).
                let in_flight = self.flight_size();
                let new_route = self.path_change_retransmit
                    && core::mem::take(&mut self.route_change_retransmit);
                let before = self.congestion_controller.clone();
                let cut = new_route || self.loss_cuts_window();
                if cut {
                    self.congestion_controller
                        .inner_mut()
                        .on_rto(cx.now(), in_flight);
                }
                self.timer_resent =
                    Some((self.local_seq_no, (cut && !new_route).then_some(before)));

                // Rewind "last sequence number sent", as if we never
                // had sent them. This will cause all data in the queue
                // to be sent again.
                let send_max = self.send_max();
                self.remote_last_seq = self.local_seq_no;
                self.keep_send_max(send_max);

                // cmux patch: RFC 2018 (8): after a timeout the sender must not
                // trust earlier SACK blocks, since the peer may have dropped that
                // data. Everything is resent; later ACKs rebuild the scoreboard.
                self.sack_scoreboard.clear();
                self.sack_recovery_point = None;
                self.sack_high_rxt = self.local_seq_no;
                self.sack_head_rxt = None;
                self.rack.clear();

                if core::mem::take(&mut self.path_change_retransmit) {
                    // cmux patch: the path changed; the loss was the old
                    // path's, so the new one starts from the estimate.
                    self.rtte.restore_rto();
                    if new_route {
                        self.path_change_resent = Some(send_max);
                    }
                } else {
                    // cmux patch: full segments that keep timing out may be
                    // too big for the path; the resend may go out smaller.
                    self.black_hole_on_rto(cx, in_flight);
                    // Inform RTTE, so that it can can handle RTO backoff
                    self.rtte.on_rto();
                }
            } else {
                // If a fast rentrasmit timer expired, we should resend only the earliest unAcked segment
                net_debug!("retransmitting for fast-retransmit");

                // Inform the congestion controller that we're doing a fast retransmit and should enter the fast recovery state
                let in_flight = self.flight_size();
                if self.loss_cuts_window() {
                    self.congestion_controller
                        .inner_mut()
                        .on_loss(cx.now(), in_flight);
                }

                self.pending_fast_retransmit = true;
            }

            if self.remote_win_len == 0 && !self.tx_buffer.is_empty() {
                // Start a zero-window probe timer, it will fire in the future and always send something
                // so there is no infinite polling concern.
                let delay = self.rtte.retransmission_timeout();
                tcp_trace!("starting zero-window-probe timer for t+{}", delay);
                self.timer.set_for_zero_window_probe(cx.now(), delay);
            } else {
                // Clear the `should_retransmit` state. If we can't retransmit right
                // now for whatever reason, this avoids an infinite polling loop where
                // `poll_at` returns `Now` but `dispatch` can't actually do anything.
                self.timer.set_for_idle(cx.now(), self.keep_alive);
            }

            // Inform RTTE, so that it can avoid bogus measurements (cmux patch:
            // an RTO keeps the sample in progress for a DSACK to confirm).
            if rto_fired {
                self.rtte.on_timer();
            } else {
                self.rtte.on_retransmit();
            }
        }

        #[cfg(feature = "socket-tcp-pause-synack")]
        if matches!(self.state, State::SynReceived) && self.synack_paused {
            return Ok(());
        }

        // Decide whether we're sending a packet.
        if self.seq_to_transmit(cx) {
            // If we have data to transmit and it fits into partner's window, do it.
            tcp_trace!("outgoing segment will send data or flags");
        } else if self.ack_to_transmit() && self.delayed_ack_expired(cx.now()) {
            // If we have data to acknowledge, do it.
            tcp_trace!("outgoing segment will acknowledge");
        } else if self.window_to_update() {
            // If we have window length increase to advertise, do it.
            tcp_trace!("outgoing segment will update window");
        } else if self.state == State::Closed {
            // If we need to abort the connection, do it.
            tcp_trace!("outgoing segment will abort connection");
        } else if self.timer.should_keep_alive(cx.now()) {
            // If we need to transmit a keep-alive packet, do it.
            tcp_trace!("keep-alive timer expired");
        } else if !self.retransmit_paused && self.timer.should_zero_window_probe(cx.now()) {
            tcp_trace!("sending zero-window probe");
        } else if self.timer.should_close(cx.now()) {
            // If we have spent enough time in the TIME-WAIT state, close the socket.
            tcp_trace!("TIME-WAIT timer expired");
            self.reset();
            return Ok(());
        } else {
            return Ok(());
        }

        // Construct the lowered IP representation.
        // We might need this to calculate the MSS, so do it early.
        let mut ip_repr = IpRepr::new(
            tuple.local.addr,
            tuple.remote.addr,
            IpProtocol::Tcp,
            0,
            self.hop_limit.unwrap_or(64),
        );

        // Construct the basic TCP representation, an empty ACK packet.
        // We'll adjust this to be more specific as needed.
        let mut repr = TcpRepr {
            src_port: tuple.local.port,
            dst_port: tuple.remote.port,
            control: TcpControl::None,
            seq_number: self.remote_last_seq,
            ack_number: Some(self.remote_seq_no + self.rx_buffer.len()),
            window_len: self.scaled_window(),
            window_scale: None,
            max_seg_size: None,
            sack_permitted: false,
            sack_ranges: [None, None, None],
            timestamp: TcpTimestampRepr::generate_reply_with_tsval(
                self.tsval_generator,
                self.last_remote_tsval,
            ),
            payload: &[],
        };

        let mut is_zero_window_probe = false;
        let mut is_sack_retransmit = false;

        #[cfg_attr(
            not(feature = "segmentation-offload"),
            expect(
                unused_mut,
                reason = "The default is not mutated if the segmentation offload feature is not enabled."
            )
        )]
        let mut packet_meta = PacketMeta::default();

        match self.state {
            // We transmit an RST in the CLOSED state. If we ended up in the CLOSED state
            // with a specified endpoint, it means that the socket was aborted.
            State::Closed => {
                repr.control = TcpControl::Rst;
            }

            // We never transmit anything in the LISTEN state.
            State::Listen => return Ok(()),

            // cmux patch: a listener that took SYN data sends replies after its
            // SYN|ACK, before the handshake's last ACK (`set_syn_data`).
            State::SynReceived
                if self.syn_data_acked() && self.remote_last_seq != self.local_seq_no =>
            {
                let options_len = repr.header_len() - TCP_HEADER_LEN;
                let local_mss =
                    self.capped_mss(cx.ip_mtu() - ip_repr.header_len() - TCP_HEADER_LEN);
                let effective_mss = local_mss.min(self.remote_mss).saturating_sub(options_len);
                // The SYN|ACK takes the sequence number before the first byte.
                let offset = self.remote_last_seq - (self.local_seq_no + 1);
                let win_right_edge = self.local_seq_no + 1 + self.remote_win_len;
                let win_limit = if win_right_edge >= self.remote_last_seq {
                    win_right_edge - self.remote_last_seq
                } else {
                    0
                };
                let size = win_limit
                    .min(effective_mss)
                    .min(self.cwnd_remaining())
                    .min(self.tx_buffer.len().saturating_sub(offset));
                repr.payload = self.tx_buffer.get_allocated(offset, size);
                if !repr.payload.is_empty() && offset + size == self.tx_buffer.len() {
                    repr.control = TcpControl::Psh;
                }
            }

            // We transmit a SYN in the SYN-SENT state.
            // We transmit a SYN|ACK in the SYN-RECEIVED state.
            State::SynSent | State::SynReceived => {
                repr.control = TcpControl::Syn;
                repr.seq_number = self.local_seq_no;
                // window len must NOT be scaled in SYNs.
                repr.window_len = u16::try_from(self.rx_buffer.window()).unwrap_or(u16::MAX);
                if self.state == State::SynSent {
                    repr.ack_number = None;
                    repr.window_scale = Some(self.remote_win_shift);
                    repr.sack_permitted = true;
                    // cmux patch: data written before the SYN rides on it, up
                    // to a segment less the SYN's options (`set_syn_data`).
                    if self.syn_data && !self.syn_data_taken && !self.tx_buffer.is_empty() {
                        let local_mss =
                            self.capped_mss(cx.ip_mtu() - ip_repr.header_len() - TCP_HEADER_LEN);
                        // Both ends sit on the same tunnel, so its MTU, not
                        // the 536-byte default, bounds the peer's segment.
                        let room = local_mss.saturating_sub(SYN_OPTIONS_MAX);
                        let size = room.min(self.tx_buffer.len());
                        repr.payload = self.tx_buffer.get_allocated(0, size);
                    }
                } else {
                    repr.sack_permitted = self.remote_has_sack;
                    repr.window_scale = self.remote_win_scale.map(|_| self.remote_win_shift);
                }
            }

            // We transmit data in all states where we may have data in the buffer,
            // or the transmit half of the connection is still open.
            State::Established
            | State::FinWait1
            | State::Closing
            | State::CloseWait
            | State::LastAck => {
                // Extract as much data as the remote side can receive in this packet
                // from the transmit buffer.

                // Maximum size we're allowed to send. This can be limited by 4 factors:
                // 1. remote window
                // 2. MSS the remote is willing to accept, probably determined by their MTU
                // 3. MSS we can send, determined by our MTU.
                // 4. Our congestion window
                let options_len = repr.header_len() - TCP_HEADER_LEN;
                let local_mss =
                    self.capped_mss(cx.ip_mtu() - ip_repr.header_len() - TCP_HEADER_LEN);
                let effective_mss = local_mss.min(self.remote_mss).saturating_sub(options_len);

                let offset = if self.pending_fast_retransmit {
                    let size = effective_mss.min(self.tx_buffer.len());
                    repr.seq_number = self.local_seq_no;
                    repr.payload = self.tx_buffer.get_allocated(0, size);

                    0
                } else if let Some((start, len)) = self.sack_retransmit_due() {
                    // cmux patch: resend the next lost hole, at most a segment.
                    let offset = start - self.local_seq_no;
                    let size = effective_mss.min(len);
                    repr.seq_number = start;
                    repr.payload = self.tx_buffer.get_allocated(offset, size);
                    is_sack_retransmit = true;
                    offset
                } else {
                    // Right edge of window, ie the max sequence number we're allowed to send.
                    let win_right_edge = self.local_seq_no + self.remote_win_len;

                    // Max amount of octets we're allowed to send according to the remote window.
                    let mut win_limit = if win_right_edge >= self.remote_last_seq {
                        win_right_edge - self.remote_last_seq
                    } else {
                        // This can happen if we've sent some data and later the remote side
                        // has shrunk its window so that data is no longer inside the window.
                        // This should be very rare and is strongly discouraged by the RFCs,
                        // but it does happen in practice.
                        // http://www.tcpipguide.com/free/t_TCPWindowManagementIssues.htm
                        0
                    };

                    // To send a zero-window-probe, force the window limit to at least 1 byte.
                    if win_limit == 0
                        && !self.retransmit_paused
                        && self.timer.should_zero_window_probe(cx.now())
                    {
                        win_limit = 1;
                        is_zero_window_probe = true;
                    }

                    // Maximum size we're allowed to send. This can be limited by 4 factors:
                    // 1. remote window
                    // 2. congestion window
                    // 3. MSS the remote is willing to accept, probably determined by their MTU
                    // 4. MSS we can send, determined by our MTU.
                    //
                    // If the device supports its offload, segmentation that is needed
                    // to comply with the latter two will be handled by the device based on the
                    // metadata we provide.

                    #[cfg(not(feature = "segmentation-offload"))]
                    let device_limit = effective_mss;

                    #[cfg(feature = "segmentation-offload")]
                    let device_limit = {
                        let segmentation_caps = cx.segmentation_caps();
                        match ip_repr.version() {
                            #[cfg(feature = "proto-ipv4")]
                            crate::wire::IpVersion::Ipv4 => segmentation_caps.tcpv4,
                            #[cfg(feature = "proto-ipv6")]
                            crate::wire::IpVersion::Ipv6 => segmentation_caps.tcpv6,
                        }
                        .map(|buf_size| {
                            let pre_ip_header_len = cx.max_transmission_unit() - cx.ip_mtu();
                            buf_size.get()
                                - pre_ip_header_len
                                - ip_repr.header_len()
                                - TCP_HEADER_LEN
                                - options_len
                        })
                        .unwrap_or(effective_mss)
                    };

                    let size = if is_zero_window_probe {
                        // Zero-window probes are exempt from the congestion window: they
                        // are sent precisely when normal transmission is impossible, and
                        // an empty segment elicits no reply, so capping the probe to a
                        // zero length would stall the connection if a window update from
                        // the remote got lost.
                        win_limit.min(device_limit)
                    } else {
                        win_limit.min(device_limit).min(self.cwnd_remaining())
                    };

                    let offset = self.flight_size();
                    repr.payload = self.tx_buffer.get_allocated(offset, size);

                    #[cfg(feature = "segmentation-offload")]
                    if repr.payload.len() > effective_mss {
                        packet_meta.segmentation_offload_size =
                            core::num::NonZeroU16::try_from(u16::try_from(effective_mss).unwrap())
                                .unwrap()
                                .into();
                    }

                    offset
                };

                // If we've sent everything we had in the buffer, follow it with the PSH or FIN
                // flags, depending on whether the transmit half of the connection is open.
                if offset + repr.payload.len() == self.tx_buffer.len() {
                    match self.state {
                        State::FinWait1 | State::LastAck | State::Closing => {
                            repr.control = TcpControl::Fin
                        }
                        State::Established | State::CloseWait if !repr.payload.is_empty() => {
                            repr.control = TcpControl::Psh
                        }
                        _ => (),
                    }
                }
            }

            // In FIN-WAIT-2 and TIME-WAIT states we may only transmit ACKs for incoming data or FIN
            State::FinWait2 | State::TimeWait => {}
        }

        // There might be more than one reason to send a packet. E.g. the keep-alive timer
        // has expired, and we also have data in transmit buffer. Since any packet that occupies
        // sequence space will elicit an ACK, we only need to send an explicit packet if we
        // couldn't fill the sequence space with anything.
        let is_keep_alive;
        if self.timer.should_keep_alive(cx.now()) && repr.is_empty() {
            repr.seq_number = repr.seq_number - 1;
            repr.payload = b"\x00"; // RFC 1122 says we should do this
            is_keep_alive = true;
        } else {
            is_keep_alive = false;
        }

        // Trace a summary of what will be sent.
        if is_keep_alive {
            tcp_trace!("sending a keep-alive");
        } else if !repr.payload.is_empty() {
            tcp_trace!(
                "tx buffer: sending {} octets at offset {}",
                repr.payload.len(),
                self.flight_size()
            );
        }
        if repr.control != TcpControl::None || repr.payload.is_empty() {
            let flags = match (repr.control, repr.ack_number) {
                (TcpControl::Syn, None) => "SYN",
                (TcpControl::Syn, Some(_)) => "SYN|ACK",
                (TcpControl::Fin, Some(_)) => "FIN|ACK",
                (TcpControl::Rst, Some(_)) => "RST|ACK",
                (TcpControl::Psh, Some(_)) => "PSH|ACK",
                (TcpControl::None, Some(_)) => "ACK",
                _ => "<unreachable>",
            };
            tcp_trace!("sending {}", flags);
        }

        if repr.control == TcpControl::Syn {
            // Fill the MSS option. See RFC 6691 for an explanation of this calculation.
            let max_segment_size = cx.ip_mtu() - ip_repr.header_len() - TCP_HEADER_LEN;
            repr.max_seg_size = Some(max_segment_size as u16);
        }

        // Actually send the packet. If this succeeds, it means the packet is in
        // the device buffer, and its transmission is imminent. If not, we might have
        // a number of problems, e.g. we need neighbor discovery.
        //
        // Bailing out if the packet isn't placed in the device buffer allows us
        // to not waste time waiting for the retransmit timer on packets that we know
        // for sure will not be successfully transmitted.
        ip_repr.set_payload_len(repr.buffer_len());
        // cmux patch: a pure ACK carries the highest sequence number sent
        // (SND.MAX), as Linux's do, not the send point a retransmission
        // timeout rewound. The peer may hold data past the rewound point whose
        // ACK was lost; to it a segment numbered there is old, so it drops the
        // segment with its ACK field (RFC 9293 3.10.7.4). With both ends
        // rewound, each dropped the other's ACKs, and a connection carrying
        // data both ways through loss stalled until its user timeout.
        let mut wire_repr = repr;
        if wire_repr.payload.is_empty()
            && wire_repr.control == TcpControl::None
            && !is_keep_alive
            && !is_zero_window_probe
        {
            wire_repr.seq_number = self.send_max();
        }
        emit(cx, packet_meta, (ip_repr, wire_repr))?;

        // We have successfully emitted, if this was a fast retransmission it is not pending anymore
        self.pending_fast_retransmit = false;

        // We've sent something, whether useful data or a keep-alive packet, so rewind
        // the keep-alive timer.
        self.timer.rewind_keep_alive(cx.now(), self.keep_alive);

        // Reset delayed-ack timer
        match self.ack_delay_timer {
            AckDelayTimer::Idle => {}
            AckDelayTimer::Waiting(_) => {
                tcp_trace!("stop delayed ack timer")
            }
            AckDelayTimer::Immediate => {
                tcp_trace!("stop delayed ack timer (was force-expired)")
            }
        }
        self.ack_delay_timer = AckDelayTimer::Idle;

        // Leave the rest of the state intact if sending a zero-window probe.
        if is_zero_window_probe {
            self.timer.rewind_zero_window_probe(cx.now());
            return Ok(());
        }

        // Leave the rest of the state intact if sending a keep-alive packet, since those
        // carry a fake segment.
        if is_keep_alive {
            return Ok(());
        }

        // We've sent a packet successfully, so we can update the internal state now.
        // Use max() so a fast-retransmit segment (whose seq_number is local_seq_no, well
        // behind the current frontier) doesn't rewind the tracked "highest sent" sequence.
        let send_max = self.remote_last_seq + self.remote_rewound;
        self.remote_last_seq = self
            .remote_last_seq
            .max(repr.seq_number + repr.segment_len());
        // As `keep_send_max`, inline: `repr` still borrows the send buffer.
        self.remote_rewound = if send_max > self.remote_last_seq {
            send_max - self.remote_last_seq
        } else {
            0
        };
        self.remote_last_ack = repr.ack_number;
        self.remote_last_win = repr.window_len;
        // cmux patch: the SYN|ACK acknowledging SYN data is out (`set_syn_data`).
        if repr.control == TcpControl::Syn && repr.ack_number.is_some() {
            self.syn_data_acked |= self.syn_data_in;
        }

        if !repr.payload.is_empty() {
            self.rack.on_send(
                repr.seq_number,
                repr.seq_number + repr.payload.len(),
                cx.now(),
            );
        }

        if is_sack_retransmit {
            self.sack_high_rxt = self.sack_high_rxt.max(repr.seq_number + repr.payload.len());
            if repr.seq_number == self.local_seq_no {
                self.sack_head_rxt = Some((self.local_seq_no, self.remote_last_seq));
            }
            // Karn: no RTT sample from a retransmitted segment.
            self.rtte.on_retransmit();
            // Resending the head restarts the retransmit timer, probe
            // included, as the duplicate-ACK fast retransmit does. Its ACK is
            // due a round trip from now, and the timer armed at the last new
            // ACK would otherwise fire first on a long path, collapse the
            // window and discard the scoreboard. If the repair is lost too,
            // the probe resends it before the RTO.
            if repr.seq_number == self.local_seq_no {
                // As arm_retransmit_timer, inline: `repr` still borrows the
                // send buffer.
                let rto = self.rtte.retransmission_timeout();
                match self.probe_timeout() {
                    Some(probe) if probe < rto => {
                        self.timer.set_for_tail_loss_probe(cx.now(), probe, rto)
                    }
                    _ => self.timer.set_for_retransmit(cx.now(), rto),
                }
            }
        }

        if repr.segment_len() > 0 {
            self.rtte
                .on_send(cx.now(), repr.seq_number + repr.segment_len());
            self.congestion_controller
                .inner_mut()
                .post_transmit(cx.now(), repr.segment_len());
        }

        if repr.segment_len() > 0 && !self.timer.is_retransmit() {
            // RFC 6298 (5.1) Every time a packet containing data is sent (including a
            // retransmission), if the timer is not running, start it running
            // so that it will expire after RTO seconds.
            self.arm_retransmit_timer(cx.now());
        }

        if self.state == State::Closed {
            // When aborting a connection, forget about it after sending a single RST packet.
            self.tuple = None;
            #[cfg(feature = "async")]
            {
                // Wake tx now so that async users can wait for the RST to be sent
                self.tx_waker.wake();
            }
        }

        Ok(())
    }

    #[allow(clippy::if_same_then_else)]
    pub(crate) fn poll_at(&self, cx: &mut Context) -> PollAt {
        // The logic here mirrors the beginning of dispatch() closely.
        if self.tuple.is_none() {
            // No one to talk to, nothing to transmit.
            PollAt::Ingress
        } else if self.remote_last_ts.is_none() {
            // Socket stopped being quiet recently, we need to acquire a timestamp.
            PollAt::Now
        } else if self.state == State::Closed {
            // Socket was aborted, we have an RST packet to transmit.
            PollAt::Now
        } else if let Some(until) = self.syn_held(cx.now()) {
            // cmux patch: the SYN waits for the first write, or until then.
            PollAt::Time(until)
        } else if self.seq_to_transmit(cx) {
            // We have a data or flag packet to transmit.
            PollAt::Now
        } else if self.window_to_update() {
            // The receive window has been raised significantly.
            PollAt::Now
        } else {
            let want_ack = self.ack_to_transmit();

            let delayed_ack_poll_at = match (want_ack, self.ack_delay_timer) {
                (false, _) => PollAt::Ingress,
                (true, AckDelayTimer::Idle) => PollAt::Now,
                (true, AckDelayTimer::Waiting(t)) => PollAt::Time(t),
                (true, AckDelayTimer::Immediate) => PollAt::Now,
            };

            let timeout_poll_at = match (self.remote_last_ts, self.timeout) {
                // If we're transmitting or retransmitting data, we need to poll at the moment
                // when the timeout would expire.
                (Some(remote_last_ts), Some(timeout)) => PollAt::Time(remote_last_ts + timeout),
                // Otherwise we have no timeout.
                (_, _) => PollAt::Ingress,
            };

            // cmux patch: while retransmission is held, its deadlines wait
            // for a segment from the peer instead.
            let timer_poll_at = match self.timer {
                Timer::Retransmit { .. }
                | Timer::FastRetransmit
                | Timer::TailLossProbe { .. }
                | Timer::ZeroWindowProbe { .. }
                    if self.retransmit_paused =>
                {
                    PollAt::Ingress
                }
                _ => self.timer.poll_at(),
            };

            // cmux patch: and for RACK's reorder timer.
            let rack_poll_at = match self.rack_deadline() {
                Some(t) if !self.retransmit_paused => PollAt::Time(t),
                _ => PollAt::Ingress,
            };

            // We wait for the earliest of our timers to fire.
            *[
                timer_poll_at,
                timeout_poll_at,
                delayed_ack_poll_at,
                rack_poll_at,
            ]
            .iter()
            .min()
            .unwrap_or(&PollAt::Ingress)
        }
    }
}

impl<'a> fmt::Write for Socket<'a> {
    fn write_str(&mut self, slice: &str) -> fmt::Result {
        let slice = slice.as_bytes();
        if self.send_slice(slice) == Ok(slice.len()) {
            Ok(())
        } else {
            Err(fmt::Error)
        }
    }
}

// TODO: TCP should work for all features. For now, we only test with the IP feature. We could do
// it for other features as well with rstest, however, this means we have to modify a lot of the
// tests in here, which I didn't had the time for at the moment.
#[cfg(all(test, feature = "medium-ip"))]
mod test {
    use super::*;
    use crate::config::IFACE_MAX_ADDR_COUNT;
    use crate::wire::{IpCidr, IpRepr};
    use std::ops::{Deref, DerefMut};
    use std::vec::Vec;

    // =========================================================================================//
    // Constants
    // =========================================================================================//

    const LOCAL_PORT: u16 = 80;
    const REMOTE_PORT: u16 = 49500;
    const LISTEN_END: IpListenEndpoint = IpListenEndpoint {
        addr: None,
        port: LOCAL_PORT,
    };
    const TUPLE: Tuple = Tuple {
        local: LOCAL_END,
        remote: REMOTE_END,
    };
    const LOCAL_SEQ: TcpSeqNumber = TcpSeqNumber(10000);
    const REMOTE_SEQ: TcpSeqNumber = TcpSeqNumber(-10001);

    cfg_if::cfg_if! {
        if #[cfg(feature = "proto-ipv4")] {
            use crate::wire::Ipv4Address as IpvXAddress;
            use crate::wire::Ipv4Repr as IpvXRepr;
            use IpRepr::Ipv4 as IpReprIpvX;

            const LOCAL_ADDR: IpvXAddress = IpvXAddress::new(192, 168, 1, 1);
            const REMOTE_ADDR: IpvXAddress = IpvXAddress::new(192, 168, 1, 2);
            const OTHER_ADDR: IpvXAddress = IpvXAddress::new(192, 168, 1, 3);

            const BASE_MSS: u16 = 1460;

            const LOCAL_END: IpEndpoint = IpEndpoint {
                addr: IpAddress::Ipv4(LOCAL_ADDR),
                port: LOCAL_PORT,
            };
            const REMOTE_END: IpEndpoint = IpEndpoint {
                addr: IpAddress::Ipv4(REMOTE_ADDR),
                port: REMOTE_PORT,
            };
        } else {
            use crate::wire::Ipv6Address as IpvXAddress;
            use crate::wire::Ipv6Repr as IpvXRepr;
            use IpRepr::Ipv6 as IpReprIpvX;

            const LOCAL_ADDR: IpvXAddress = IpvXAddress::new(0xfe80, 0, 0, 0, 0, 0, 0, 1);
            const REMOTE_ADDR: IpvXAddress = IpvXAddress::new(0xfe80, 0, 0, 0, 0, 0, 0, 2);
            const OTHER_ADDR: IpvXAddress = IpvXAddress::new(0xfe80, 0, 0, 0, 0, 0, 0, 3);

            const BASE_MSS: u16 = 1440;

            const LOCAL_END: IpEndpoint = IpEndpoint {
                addr: IpAddress::Ipv6(LOCAL_ADDR),
                port: LOCAL_PORT,
            };
            const REMOTE_END: IpEndpoint = IpEndpoint {
                addr: IpAddress::Ipv6(REMOTE_ADDR),
                port: REMOTE_PORT,
            };
        }
    }

    const SEND_IP_TEMPL: IpRepr = IpReprIpvX(IpvXRepr {
        src_addr: LOCAL_ADDR,
        dst_addr: REMOTE_ADDR,
        next_header: IpProtocol::Tcp,
        payload_len: 20,
        hop_limit: 64,
    });
    const SEND_TEMPL: TcpRepr<'static> = TcpRepr {
        src_port: REMOTE_PORT,
        dst_port: LOCAL_PORT,
        control: TcpControl::None,
        seq_number: TcpSeqNumber(0),
        ack_number: Some(TcpSeqNumber(0)),
        window_len: 256,
        window_scale: None,
        max_seg_size: None,
        sack_permitted: false,
        sack_ranges: [None, None, None],
        timestamp: None,
        payload: &[],
    };
    const _RECV_IP_TEMPL: IpRepr = IpReprIpvX(IpvXRepr {
        src_addr: LOCAL_ADDR,
        dst_addr: REMOTE_ADDR,
        next_header: IpProtocol::Tcp,
        payload_len: 20,
        hop_limit: 64,
    });
    const RECV_TEMPL: TcpRepr<'static> = TcpRepr {
        src_port: LOCAL_PORT,
        dst_port: REMOTE_PORT,
        control: TcpControl::None,
        seq_number: TcpSeqNumber(0),
        ack_number: Some(TcpSeqNumber(0)),
        window_len: 64,
        window_scale: None,
        max_seg_size: None,
        sack_permitted: false,
        sack_ranges: [None, None, None],
        timestamp: None,
        payload: &[],
    };

    // =========================================================================================//
    // Helper functions
    // =========================================================================================//

    struct TestSocket {
        socket: Socket<'static>,
        cx: Context,
    }

    impl Deref for TestSocket {
        type Target = Socket<'static>;
        fn deref(&self) -> &Self::Target {
            &self.socket
        }
    }

    impl DerefMut for TestSocket {
        fn deref_mut(&mut self) -> &mut Self::Target {
            &mut self.socket
        }
    }

    #[track_caller]
    fn send(
        socket: &mut TestSocket,
        timestamp: Instant,
        repr: &TcpRepr,
    ) -> Option<TcpRepr<'static>> {
        socket.cx.set_now(timestamp);

        let ip_repr = IpReprIpvX(IpvXRepr {
            src_addr: REMOTE_ADDR,
            dst_addr: LOCAL_ADDR,
            next_header: IpProtocol::Tcp,
            payload_len: repr.buffer_len(),
            hop_limit: 64,
        });
        net_trace!("send: {}", repr);

        assert!(socket.socket.accepts(&mut socket.cx, &ip_repr, repr));

        match socket.socket.process(&mut socket.cx, &ip_repr, repr) {
            Some((_ip_repr, repr)) => {
                net_trace!("recv: {}", repr);
                Some(repr)
            }
            None => None,
        }
    }

    #[track_caller]
    fn recv<F>(socket: &mut TestSocket, timestamp: Instant, mut f: F)
    where
        F: FnMut(Result<TcpRepr, ()>),
    {
        socket.cx.set_now(timestamp);

        let mut sent = 0;
        let result = socket
            .socket
            .dispatch(&mut socket.cx, |_, _, (ip_repr, tcp_repr)| {
                assert_eq!(ip_repr.next_header(), IpProtocol::Tcp);
                assert_eq!(ip_repr.src_addr(), LOCAL_ADDR.into());
                assert_eq!(ip_repr.dst_addr(), REMOTE_ADDR.into());
                assert_eq!(ip_repr.payload_len(), tcp_repr.buffer_len());

                net_trace!("recv: {}", tcp_repr);
                sent += 1;
                Ok(f(Ok(tcp_repr)))
            });
        match result {
            Ok(()) => assert_eq!(sent, 1, "Exactly one packet should be sent"),
            Err(e) => f(Err(e)),
        }
    }

    #[track_caller]
    fn recv_nothing(socket: &mut TestSocket, timestamp: Instant) {
        socket.cx.set_now(timestamp);

        let mut fail = false;
        let result: Result<(), ()> = socket.socket.dispatch(&mut socket.cx, |_, _, _| {
            fail = true;
            Ok(())
        });
        if fail {
            panic!("Should not send a packet")
        }

        assert_eq!(result, Ok(()))
    }

    #[collapse_debuginfo(yes)]
    macro_rules! send {
        ($socket:ident, $repr:expr) =>
            (send!($socket, time 0, $repr));
        ($socket:ident, $repr:expr, $result:expr) =>
            (send!($socket, time 0, $repr, $result));
        ($socket:ident, time $time:expr, $repr:expr) =>
            (send!($socket, time $time, $repr, None));
        ($socket:ident, time $time:expr, $repr:expr, $result:expr) =>
            (assert_eq!(send(&mut $socket, Instant::from_millis($time), &$repr), $result));
    }

    #[collapse_debuginfo(yes)]
    macro_rules! recv {
        ($socket:ident, [$( $repr:expr ),*]) => ({
            $( recv!($socket, Ok($repr)); )*
            recv_nothing!($socket)
        });
        ($socket:ident, time $time:expr, [$( $repr:expr ),*]) => ({
            $( recv!($socket, time $time, Ok($repr)); )*
            recv_nothing!($socket, time $time)
        });
        ($socket:ident, $result:expr) =>
            (recv!($socket, time 0, $result));
        ($socket:ident, time $time:expr, $result:expr) =>
            (recv(&mut $socket, Instant::from_millis($time), |result| {
                // Most of the time we don't care about the PSH flag.
                let result = result.map(|mut repr| {
                    repr.control = repr.control.quash_psh();
                    repr
                });
                assert_eq!(result, $result)
            }));
        ($socket:ident, time $time:expr, $result:expr, exact) =>
            (recv(&mut $socket, Instant::from_millis($time), |repr| assert_eq!(repr, $result)));
    }

    #[collapse_debuginfo(yes)]
    macro_rules! recv_nothing {
        ($socket:ident) => (recv_nothing!($socket, time 0));
        ($socket:ident, time $time:expr) => (recv_nothing(&mut $socket, Instant::from_millis($time)));
    }

    #[collapse_debuginfo(yes)]
    macro_rules! sanity {
        ($socket1:expr, $socket2:expr) => {{
            let (s1, s2) = ($socket1, $socket2);
            assert_eq!(s1.state, s2.state, "state");
            assert_eq!(s1.tuple, s2.tuple, "tuple");
            assert_eq!(s1.local_seq_no, s2.local_seq_no, "local_seq_no");
            assert_eq!(s1.remote_seq_no, s2.remote_seq_no, "remote_seq_no");
            assert_eq!(s1.remote_last_seq, s2.remote_last_seq, "remote_last_seq");
            assert_eq!(s1.remote_last_ack, s2.remote_last_ack, "remote_last_ack");
            assert_eq!(s1.remote_last_win, s2.remote_last_win, "remote_last_win");
            assert_eq!(s1.remote_win_len, s2.remote_win_len, "remote_win_len");
            assert_eq!(s1.timer, s2.timer, "timer");
        }};
    }

    fn socket() -> TestSocket {
        socket_with_buffer_sizes(64, 64)
    }

    fn socket_with_buffer_sizes(tx_len: usize, rx_len: usize) -> TestSocket {
        let (iface, _, _) = crate::tests::setup(crate::phy::Medium::Ip);

        let rx_buffer = SocketBuffer::new(vec![0; rx_len]);
        let tx_buffer = SocketBuffer::new(vec![0; tx_len]);
        let mut socket = Socket::new(rx_buffer, tx_buffer);
        socket.set_ack_delay(None);
        TestSocket {
            socket,
            cx: iface.inner,
        }
    }

    fn socket_syn_received_with_buffer_sizes(tx_len: usize, rx_len: usize) -> TestSocket {
        let mut s = socket_with_buffer_sizes(tx_len, rx_len);
        s.state = State::SynReceived;
        s.tuple = Some(TUPLE);
        s.local_seq_no = LOCAL_SEQ;
        s.remote_seq_no = REMOTE_SEQ + 1;
        s.remote_last_seq = LOCAL_SEQ;
        s.remote_win_len = 256;
        s
    }

    fn socket_syn_received() -> TestSocket {
        socket_syn_received_with_buffer_sizes(64, 64)
    }

    fn socket_syn_sent_with_buffer_sizes(tx_len: usize, rx_len: usize) -> TestSocket {
        let mut s = socket_with_buffer_sizes(tx_len, rx_len);
        s.state = State::SynSent;
        s.tuple = Some(TUPLE);
        s.local_seq_no = LOCAL_SEQ;
        s.remote_last_seq = LOCAL_SEQ;
        s
    }

    fn socket_syn_sent() -> TestSocket {
        socket_syn_sent_with_buffer_sizes(64, 64)
    }

    fn socket_established_with_buffer_sizes(tx_len: usize, rx_len: usize) -> TestSocket {
        let mut s = socket_syn_received_with_buffer_sizes(tx_len, rx_len);
        s.state = State::Established;
        s.local_seq_no = LOCAL_SEQ + 1;
        s.remote_last_seq = LOCAL_SEQ + 1;
        s.remote_last_ack = Some(REMOTE_SEQ + 1);
        s.remote_last_win = s.scaled_window();
        s
    }

    fn socket_established() -> TestSocket {
        socket_established_with_buffer_sizes(64, 64)
    }

    fn socket_fin_wait_1() -> TestSocket {
        let mut s = socket_established();
        s.state = State::FinWait1;
        s
    }

    fn socket_fin_wait_2() -> TestSocket {
        let mut s = socket_fin_wait_1();
        s.state = State::FinWait2;
        s.local_seq_no = LOCAL_SEQ + 1 + 1;
        s.remote_last_seq = LOCAL_SEQ + 1 + 1;
        s
    }

    fn socket_closing() -> TestSocket {
        let mut s = socket_fin_wait_1();
        s.state = State::Closing;
        s.remote_last_seq = LOCAL_SEQ + 1 + 1;
        s.remote_seq_no = REMOTE_SEQ + 1 + 1;
        s.timer = Timer::Retransmit {
            expires_at: Instant::from_millis_const(1000),
        };
        s
    }

    fn socket_time_wait(from_closing: bool) -> TestSocket {
        let mut s = socket_fin_wait_2();
        s.state = State::TimeWait;
        s.remote_seq_no = REMOTE_SEQ + 1 + 1;
        if from_closing {
            s.remote_last_ack = Some(REMOTE_SEQ + 1 + 1);
        }
        s.timer = Timer::Close {
            expires_at: Instant::from_secs(1) + CLOSE_DELAY,
        };
        s
    }

    fn socket_close_wait() -> TestSocket {
        let mut s = socket_established();
        s.state = State::CloseWait;
        s.remote_seq_no = REMOTE_SEQ + 1 + 1;
        s.remote_last_ack = Some(REMOTE_SEQ + 1 + 1);
        s
    }

    fn socket_last_ack() -> TestSocket {
        let mut s = socket_close_wait();
        s.state = State::LastAck;
        s
    }

    fn socket_recved() -> TestSocket {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            }]
        );
        s
    }

    // =========================================================================================//
    // Tests for the CLOSED state.
    // =========================================================================================//
    #[test]
    fn test_closed_reject() {
        let mut s = socket();
        assert_eq!(s.state, State::Closed);

        let tcp_repr = TcpRepr {
            control: TcpControl::Syn,
            ..SEND_TEMPL
        };
        assert!(!s.socket.accepts(&mut s.cx, &SEND_IP_TEMPL, &tcp_repr));
    }

    #[test]
    fn test_closed_reject_after_listen() {
        let mut s = socket();
        s.listen(LOCAL_END).unwrap();
        s.close();

        let tcp_repr = TcpRepr {
            control: TcpControl::Syn,
            ..SEND_TEMPL
        };
        assert!(!s.socket.accepts(&mut s.cx, &SEND_IP_TEMPL, &tcp_repr));
    }

    #[test]
    fn test_closed_close() {
        let mut s = socket();
        s.close();
        assert_eq!(s.state, State::Closed);
    }

    // =========================================================================================//
    // Tests for the LISTEN state.
    // =========================================================================================//
    fn socket_listen() -> TestSocket {
        let mut s = socket();
        s.state = State::Listen;
        s.listen_endpoint = LISTEN_END;
        s
    }

    #[test]
    fn test_listen_sack_option() {
        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                sack_permitted: false,
                ..SEND_TEMPL
            }
        );
        assert!(!s.remote_has_sack);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );

        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                sack_permitted: true,
                ..SEND_TEMPL
            }
        );
        assert!(s.remote_has_sack);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_listen_syn_win_scale_buffers() {
        for (buffer_size, shift_amt) in &[
            (64, 0),
            (128, 0),
            (1024, 0),
            (65535, 0),
            (65536, 1),
            (65537, 1),
            (131071, 1),
            (131072, 2),
            (524287, 3),
            (524288, 4),
            (655350, 4),
            (1048576, 5),
        ] {
            let mut s = socket_with_buffer_sizes(64, *buffer_size);
            s.state = State::Listen;
            s.listen_endpoint = LISTEN_END;
            assert_eq!(s.remote_win_shift, *shift_amt);
            send!(
                s,
                TcpRepr {
                    control: TcpControl::Syn,
                    seq_number: REMOTE_SEQ,
                    ack_number: None,
                    window_scale: Some(0),
                    ..SEND_TEMPL
                }
            );
            assert_eq!(s.remote_win_shift, *shift_amt);
            recv!(
                s,
                [TcpRepr {
                    control: TcpControl::Syn,
                    seq_number: LOCAL_SEQ,
                    ack_number: Some(REMOTE_SEQ + 1),
                    max_seg_size: Some(BASE_MSS),
                    window_scale: Some(*shift_amt),
                    window_len: u16::try_from(*buffer_size).unwrap_or(u16::MAX),
                    ..RECV_TEMPL
                }]
            );
        }
    }

    #[test]
    fn test_listen_syn_tiny_mss_is_clamped() {
        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(10),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynReceived);
        assert_eq!(s.remote_mss, MIN_REMOTE_MSS);
    }

    #[test]
    fn test_listen_syn_zero_mss_is_ignored() {
        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(0),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynReceived);
        assert_eq!(s.remote_mss, DEFAULT_MSS);
    }

    #[test]
    fn test_listen_sanity() {
        let mut s = socket();
        s.listen(LOCAL_PORT).unwrap();
        sanity!(s, socket_listen());
    }

    #[test]
    fn test_listen_validation() {
        let mut s = socket();
        assert_eq!(s.listen(0), Err(ListenError::Unaddressable));
    }

    #[test]
    fn test_listen_twice() {
        let mut s = socket();
        assert_eq!(s.listen(80), Ok(()));
        // multiple calls to listen are okay if its the same local endpoint and the state is still in listening
        assert_eq!(s.listen(80), Ok(()));
        s.set_state(State::SynReceived); // state change, simulate incoming connection
        assert_eq!(s.listen(80), Err(ListenError::InvalidState));
    }

    #[test]
    fn test_listen_syn() {
        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        sanity!(s, socket_syn_received());
    }

    #[test]
    fn test_listen_syn_reject_ack() {
        let mut s = socket_listen();

        let tcp_repr = TcpRepr {
            control: TcpControl::Syn,
            seq_number: REMOTE_SEQ,
            ack_number: Some(LOCAL_SEQ),
            ..SEND_TEMPL
        };
        assert!(!s.socket.accepts(&mut s.cx, &SEND_IP_TEMPL, &tcp_repr));

        assert_eq!(s.state, State::Listen);
    }

    #[test]
    fn test_listen_rst() {
        let mut s = socket_listen();
        let tcp_repr = TcpRepr {
            control: TcpControl::Rst,
            seq_number: REMOTE_SEQ,
            ack_number: None,
            ..SEND_TEMPL
        };
        assert!(!s.socket.accepts(&mut s.cx, &SEND_IP_TEMPL, &tcp_repr));
        assert_eq!(s.state, State::Listen);
    }

    #[test]
    fn test_listen_close() {
        let mut s = socket_listen();
        s.close();
        assert_eq!(s.state, State::Closed);
    }

    // =========================================================================================//
    // Tests for the SYN-RECEIVED state.
    // =========================================================================================//

    // cmux patch: data on the SYN, end to end between two sockets.

    fn owned(tcp: &TcpRepr) -> TcpRepr<'static> {
        TcpRepr {
            src_port: tcp.src_port,
            dst_port: tcp.dst_port,
            control: tcp.control,
            seq_number: tcp.seq_number,
            ack_number: tcp.ack_number,
            window_len: tcp.window_len,
            window_scale: tcp.window_scale,
            max_seg_size: tcp.max_seg_size,
            sack_permitted: tcp.sack_permitted,
            sack_ranges: tcp.sack_ranges,
            timestamp: tcp.timestamp,
            payload: Box::leak(tcp.payload.to_vec().into_boxed_slice()),
        }
    }

    /// Move the next segment `from` sends to `to` (and `to`'s immediate
    /// reply back). Returns the segment's control and payload, if one went.
    fn hop(from: &mut TestSocket, to: &mut TestSocket) -> Option<(TcpControl, Vec<u8>)> {
        let mut out: Option<(IpRepr, TcpRepr<'static>)> = None;
        let _ = from.socket.dispatch(&mut from.cx, |_, _, (ip, tcp)| {
            out = Some((ip, owned(&tcp)));
            Ok::<(), ()>(())
        });
        let (ip, tcp) = out?;
        if to.socket.accepts(&mut to.cx, &ip, &tcp)
            && let Some((reply_ip, reply)) = to.socket.process(&mut to.cx, &ip, &tcp)
        {
            let reply = owned(&reply);
            if from.socket.accepts(&mut from.cx, &reply_ip, &reply) {
                let _ = from.socket.process(&mut from.cx, &reply_ip, &reply);
            }
        }
        Some((tcp.control, tcp.payload.to_vec()))
    }

    fn syn_data_pair(server_takes_it: bool) -> (TestSocket, TestSocket) {
        let mut client = socket_syn_sent();
        client.socket.set_syn_data(true);
        let mut server = socket();
        let mut addrs = heapless::Vec::<IpCidr, IFACE_MAX_ADDR_COUNT>::new();
        addrs.push(IpCidr::new(REMOTE_ADDR.into(), 24)).unwrap();
        server.cx.set_ip_addrs(addrs);
        server.socket.set_syn_data(server_takes_it);
        // As cmux-wg's sockets: Nagle would hold a reply behind the SYN|ACK.
        server.socket.set_nagle_enabled(false);
        client.socket.set_nagle_enabled(false);
        server.socket.listen(REMOTE_PORT).unwrap();
        (client, server)
    }

    fn drain(socket: &mut TestSocket) -> Vec<u8> {
        let mut got = vec![];
        while socket.socket.can_recv() {
            let mut buffer = [0u8; 64];
            let count = socket.socket.recv_slice(&mut buffer).unwrap();
            got.extend_from_slice(&buffer[..count]);
        }
        got
    }

    #[test]
    fn test_syn_data_peer_ignores_it_falls_back_without_double_delivery() {
        let (mut client, mut server) = syn_data_pair(false);
        assert_eq!(client.socket.send_slice(b"hello"), Ok(5));
        // The data rides on the SYN; the peer acknowledges only the SYN.
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"hello".to_vec()));
        assert_eq!(server.socket.state(), State::SynReceived);
        assert_eq!(server.socket.recv_queue(), 0);
        let syn_ack = hop(&mut server, &mut client).unwrap();
        assert_eq!(syn_ack.0, TcpControl::Syn);
        assert_eq!(client.socket.state(), State::Established);
        // Sent again as ordinary data, once.
        let resent = hop(&mut client, &mut server).unwrap();
        assert_eq!(resent.1, b"hello".to_vec());
        for _ in 0..8 {
            hop(&mut server, &mut client);
            hop(&mut client, &mut server);
        }
        assert_eq!(server.socket.state(), State::Established);
        assert_eq!(drain(&mut server), b"hello".to_vec());
        assert!(client.socket.tx_buffer.is_empty());
        assert_eq!(client.socket.local_seq_no, LOCAL_SEQ + 1 + 5);
    }

    #[test]
    fn test_syn_data_peer_takes_it_and_replies_before_the_last_ack() {
        let (mut client, mut server) = syn_data_pair(true);
        assert_eq!(client.socket.send_slice(b"hello"), Ok(5));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"hello".to_vec()));
        // Kept, but not readable until the SYN|ACK acknowledging it is out.
        assert_eq!(server.socket.state(), State::SynReceived);
        assert!(!server.socket.syn_data_acked());
        assert!(server.socket.recv_slice(&mut [0u8; 8]).is_err());
        assert!(
            !client.socket.may_send(),
            "the SYN is out: later writes wait"
        );
        let syn_ack = hop(&mut server, &mut client).unwrap();
        assert_eq!(syn_ack.0, TcpControl::Syn);
        assert!(server.socket.syn_data_acked());
        assert_eq!(client.socket.state(), State::Established);
        assert!(
            client.socket.tx_buffer.is_empty(),
            "the SYN|ACK acknowledged it"
        );
        assert_eq!(drain(&mut server), b"hello".to_vec());
        // The listener replies before the handshake's last ACK arrives.
        assert_eq!(server.socket.send_slice(b"world"), Ok(5));
        let reply = hop(&mut server, &mut client).unwrap();
        assert_eq!(reply.1, b"world".to_vec());
        assert_eq!(server.socket.state(), State::SynReceived);
        for _ in 0..8 {
            hop(&mut client, &mut server);
            hop(&mut server, &mut client);
        }
        assert_eq!(server.socket.state(), State::Established);
        assert_eq!(drain(&mut client), b"world".to_vec());
        assert_eq!(drain(&mut server), b"");
        assert!(server.socket.tx_buffer.is_empty());
        // Nothing was sent twice.
        assert_eq!(client.socket.remote_last_seq, LOCAL_SEQ + 1 + 5);
    }

    /// The next segment `from` sends, lost on the way.
    fn lose(from: &mut TestSocket) -> Option<(TcpControl, Vec<u8>)> {
        let mut out = None;
        let _ = from.socket.dispatch(&mut from.cx, |_, _, (_, tcp)| {
            out = Some((tcp.control, tcp.payload.to_vec()));
            Ok::<(), ()>(())
        });
        out
    }

    #[test]
    fn test_syn_data_lost_syn_ack_is_resent_on_the_reply_not_the_rto() {
        let (mut client, mut server) = syn_data_pair(true);
        assert_eq!(client.socket.send_slice(b"hello"), Ok(5));
        hop(&mut client, &mut server).unwrap();
        // The SYN|ACK is lost; the reply behind it arrives.
        assert_eq!(lose(&mut server).unwrap().0, TcpControl::Syn);
        assert_eq!(drain(&mut server), b"hello".to_vec());
        assert_eq!(server.socket.send_slice(b"world"), Ok(5));
        let reply = hop(&mut server, &mut client).unwrap();
        assert_eq!(reply.1, b"world".to_vec());
        assert_eq!(client.socket.state(), State::SynSent);
        // With no clock moving (no RTO), the client sends its SYN again,
        // bare, and the server its SYN|ACK and the reply.
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, vec![]));
        let syn_ack = hop(&mut server, &mut client).unwrap();
        assert_eq!(syn_ack.0, TcpControl::Syn);
        assert_eq!(client.socket.state(), State::Established);
        assert!(client.socket.tx_buffer.is_empty());
        for _ in 0..8 {
            hop(&mut server, &mut client);
            hop(&mut client, &mut server);
        }
        assert_eq!(server.socket.state(), State::Established);
        // Each byte once, each way.
        assert_eq!(drain(&mut client), b"world".to_vec());
        assert_eq!(drain(&mut server), b"");
        assert!(server.socket.tx_buffer.is_empty());
        assert_eq!(client.socket.local_seq_no, LOCAL_SEQ + 1 + 5);
    }

    #[test]
    fn test_syn_data_resent_syn_draws_the_syn_ack_again() {
        let (mut client, mut server) = syn_data_pair(true);
        assert_eq!(client.socket.send_slice(b"hello"), Ok(5));
        hop(&mut client, &mut server).unwrap();
        // The SYN|ACK and the reply are both lost.
        lose(&mut server).unwrap();
        assert_eq!(server.socket.send_slice(b"world"), Ok(5));
        assert_eq!(lose(&mut server).unwrap().1, b"world".to_vec());
        // The client's RTO resends its SYN, data and all; the server answers
        // at once, not at its own RTO.
        client.cx.set_now(client.cx.now() + Duration::from_secs(4));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"hello".to_vec()));
        let syn_ack = hop(&mut server, &mut client).unwrap();
        assert_eq!(syn_ack.0, TcpControl::Syn);
        assert_eq!(client.socket.state(), State::Established);
        for _ in 0..8 {
            hop(&mut server, &mut client);
            hop(&mut client, &mut server);
        }
        assert_eq!(server.socket.state(), State::Established);
        assert_eq!(drain(&mut client), b"world".to_vec());
        assert_eq!(drain(&mut server), b"hello".to_vec());
    }

    #[test]
    fn test_syn_data_hold_waits_for_the_first_write() {
        let (mut client, mut server) = syn_data_pair(true);
        let start = client.cx.now();
        client.socket.syn_hold_until = Some(start + Duration::from_millis(20));
        // Held: no SYN until a write or the hold's end.
        assert!(hop(&mut client, &mut server).is_none());
        assert_eq!(
            client.socket.poll_at(&mut client.cx),
            PollAt::Time(start + Duration::from_millis(20))
        );
        assert_eq!(client.socket.send_slice(b"hello"), Ok(5));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"hello".to_vec()));
    }

    #[test]
    fn test_syn_data_hold_ends_with_a_bare_syn() {
        let (mut client, mut server) = syn_data_pair(true);
        let start = client.cx.now();
        client.socket.syn_hold_until = Some(start + Duration::from_millis(20));
        assert!(hop(&mut client, &mut server).is_none());
        client.cx.set_now(start + Duration::from_millis(20));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, vec![]));
    }

    /// The relay miss (#61583's rtt-400 relay cell): the owner's first
    /// request reaches the socket as two writes, and a poll between them
    /// sends the SYN with the first alone. The second waits for the
    /// handshake, so its answer costs a round trip more.
    #[test]
    fn test_syn_data_split_write_without_coalesce_leaves_the_rest_behind() {
        let (mut client, mut server) = syn_data_pair(true);
        let start = client.cx.now();
        client.socket.syn_hold_until = Some(start + Duration::from_millis(30));
        assert_eq!(client.socket.send_slice(b"open"), Ok(4));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"open".to_vec()));
        // The request behind it no longer rides on anything.
        assert!(!client.socket.may_send());
        assert!(client.socket.send_slice(b"request").is_err());
    }

    #[test]
    fn test_syn_data_coalesce_puts_a_split_write_on_one_syn() {
        let (mut client, mut server) = syn_data_pair(true);
        let start = client.cx.now();
        client.socket.syn_hold_until = Some(start + Duration::from_millis(30));
        client
            .socket
            .set_syn_data_coalesce(Duration::from_millis(5));
        assert_eq!(client.socket.send_slice(b"open"), Ok(4));
        // A poll between the two writes holds the SYN for the second.
        assert!(hop(&mut client, &mut server).is_none());
        assert_eq!(
            client.socket.poll_at(&mut client.cx),
            PollAt::Time(start + Duration::from_millis(5))
        );
        client.cx.set_now(start + Duration::from_millis(1));
        assert!(hop(&mut client, &mut server).is_none());
        assert_eq!(client.socket.send_slice(b"request"), Ok(7));
        client.cx.set_now(start + Duration::from_millis(5));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"openrequest".to_vec()));
        // The peer took both, so it answers the request behind its SYN|ACK.
        let syn_ack = hop(&mut server, &mut client).unwrap();
        assert_eq!(syn_ack.0, TcpControl::Syn);
        assert!(server.socket.syn_data_acked());
        assert_eq!(drain(&mut server), b"openrequest".to_vec());
    }

    #[test]
    fn test_syn_data_coalesce_ends_within_the_hold() {
        let (mut client, mut server) = syn_data_pair(true);
        let start = client.cx.now();
        client.socket.syn_hold_until = Some(start + Duration::from_millis(3));
        client
            .socket
            .set_syn_data_coalesce(Duration::from_millis(5));
        assert_eq!(client.socket.send_slice(b"open"), Ok(4));
        assert!(hop(&mut client, &mut server).is_none());
        // The hold ends first: the SYN goes with what it has.
        assert_eq!(
            client.socket.poll_at(&mut client.cx),
            PollAt::Time(start + Duration::from_millis(3))
        );
        client.cx.set_now(start + Duration::from_millis(3));
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, b"open".to_vec()));
    }

    #[test]
    fn test_syn_data_off_keeps_the_plain_handshake() {
        let mut client = socket_syn_sent();
        assert!(!client.socket.may_send());
        assert!(client.socket.send_slice(b"hello").is_err());
        let mut server = socket();
        server.socket.listen(REMOTE_PORT).unwrap();
        let syn = hop(&mut client, &mut server).unwrap();
        assert_eq!(syn, (TcpControl::Syn, vec![]));
    }

    #[test]
    fn test_syn_received_ack() {
        let mut s = socket_syn_received();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        sanity!(s, socket_established());
    }

    #[cfg(feature = "socket-tcp-pause-synack")]
    #[test]
    fn test_syn_paused_ack() {
        let mut s = socket_syn_received();

        s.pause_synack(true);
        recv_nothing!(s);
        assert_eq!(s.state, State::SynReceived);

        s.pause_synack(false);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
    }

    #[test]
    fn test_syn_received_ack_too_low() {
        let mut s = socket_syn_received();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ), // wrong
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                control: TcpControl::Rst,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                window_len: 0,
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.state, State::SynReceived);
    }

    #[test]
    fn test_syn_received_ack_too_high() {
        let mut s = socket_syn_received();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 2), // wrong
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                control: TcpControl::Rst,
                seq_number: LOCAL_SEQ + 2,
                ack_number: None,
                window_len: 0,
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.state, State::SynReceived);
    }

    #[test]
    fn test_syn_received_fin() {
        let mut s = socket_syn_received();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6 + 1),
                window_len: 58,
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::CloseWait);

        let mut s2 = socket_close_wait();
        s2.remote_last_ack = Some(REMOTE_SEQ + 1 + 6 + 1);
        s2.remote_last_win = 58;
        sanity!(s, s2);
    }

    #[test]
    fn test_syn_received_rst() {
        let mut s = socket_syn_received();
        s.listen_endpoint = LISTEN_END;
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Listen);
        assert_eq!(s.listen_endpoint, LISTEN_END);
        assert_eq!(s.tuple, None);
    }

    #[test]
    fn test_syn_received_no_window_scaling() {
        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::SynReceived);
        assert_eq!(s.tuple, Some(TUPLE));
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                window_scale: None,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_scale: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.remote_win_shift, 0);
        assert_eq!(s.remote_win_scale, None);
    }

    #[test]
    fn test_syn_received_window_scaling() {
        for scale in 0..14 {
            let mut s = socket_listen();
            send!(
                s,
                TcpRepr {
                    control: TcpControl::Syn,
                    seq_number: REMOTE_SEQ,
                    ack_number: None,
                    window_scale: Some(scale),
                    ..SEND_TEMPL
                }
            );
            assert_eq!(s.state(), State::SynReceived);
            assert_eq!(s.tuple, Some(TUPLE));
            recv!(
                s,
                [TcpRepr {
                    control: TcpControl::Syn,
                    seq_number: LOCAL_SEQ,
                    ack_number: Some(REMOTE_SEQ + 1),
                    max_seg_size: Some(BASE_MSS),
                    window_scale: Some(0),
                    ..RECV_TEMPL
                }]
            );
            send!(
                s,
                TcpRepr {
                    seq_number: REMOTE_SEQ + 1,
                    ack_number: Some(LOCAL_SEQ + 1),
                    window_scale: None,
                    ..SEND_TEMPL
                }
            );
            assert_eq!(s.remote_win_scale, Some(scale));
        }
    }

    #[test]
    fn test_syn_received_close() {
        let mut s = socket_syn_received();
        s.close();
        assert_eq!(s.state, State::FinWait1);
    }

    // =========================================================================================//
    // Tests for the SYN-SENT state.
    // =========================================================================================//

    #[test]
    fn test_connect_validation() {
        let mut s = socket();
        assert_eq!(
            s.socket
                .connect(&mut s.cx, REMOTE_END, (IpvXAddress::UNSPECIFIED, 0)),
            Err(ConnectError::Unaddressable)
        );
        assert_eq!(
            s.socket
                .connect(&mut s.cx, REMOTE_END, (IpvXAddress::UNSPECIFIED, 1024)),
            Err(ConnectError::Unaddressable)
        );
        assert_eq!(
            s.socket
                .connect(&mut s.cx, (IpvXAddress::UNSPECIFIED, 0), LOCAL_END),
            Err(ConnectError::Unaddressable)
        );
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END)
            .expect("Connect failed with valid parameters");
        assert_eq!(s.tuple, Some(TUPLE));
    }

    #[test]
    fn test_connect() {
        let mut s = socket();
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        assert_eq!(s.tuple, Some(TUPLE));
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.tuple, Some(TUPLE));
    }

    #[test]
    fn test_connect_synack_tiny_mss_is_clamped() {
        let mut s = socket();
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(10),
                window_scale: Some(0),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        assert_eq!(s.remote_mss, MIN_REMOTE_MSS);
    }

    #[test]
    fn test_connect_synack_zero_mss_is_ignored() {
        let mut s = socket();
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(0),
                window_scale: Some(0),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        assert_eq!(s.remote_mss, DEFAULT_MSS);
    }

    #[test]
    fn test_connect_unspecified_local() {
        let mut s = socket();
        assert_eq!(s.socket.connect(&mut s.cx, REMOTE_END, 80), Ok(()));
    }

    #[test]
    fn test_connect_specified_local() {
        let mut s = socket();
        assert_eq!(
            s.socket.connect(&mut s.cx, REMOTE_END, (REMOTE_ADDR, 80)),
            Ok(())
        );
    }

    #[test]
    fn test_connect_twice() {
        let mut s = socket();
        assert_eq!(s.socket.connect(&mut s.cx, REMOTE_END, 80), Ok(()));
        assert_eq!(
            s.socket.connect(&mut s.cx, REMOTE_END, 80),
            Err(ConnectError::InvalidState)
        );
    }

    #[test]
    fn test_syn_sent_sanity() {
        let mut s = socket();
        s.local_seq_no = LOCAL_SEQ;
        s.socket.connect(&mut s.cx, REMOTE_END, LOCAL_END).unwrap();
        sanity!(s, socket_syn_sent());
    }

    #[test]
    fn test_syn_sent_syn_ack() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        recv_nothing!(s, time 1000);
        assert_eq!(s.state, State::Established);
        sanity!(s, socket_established());
    }

    #[test]
    fn test_syn_sent_syn_received_ack() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );

        // A SYN packet changes the SYN-SENT state to SYN-RECEIVED.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynReceived);

        // The socket will then send a SYN|ACK packet.
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                ..RECV_TEMPL
            }]
        );
        recv_nothing!(s);

        // The socket may retransmit the SYN|ACK packet.
        recv!(
            s,
            time 1001,
            Ok(TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                ..RECV_TEMPL
            })
        );

        // An ACK packet changes the SYN-RECEIVED state to ESTABLISHED.
        send!(
            s,
            TcpRepr {
                control: TcpControl::None,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        sanity!(s, socket_established());
    }

    #[test]
    fn test_syn_sent_syn_ack_not_incremented() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ), // WRONG
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                control: TcpControl::Rst,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                window_len: 0,
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.state, State::SynSent);
    }

    #[test]
    fn test_syn_sent_syn_received_rst() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );

        // A SYN packet changes the SYN-SENT state to SYN-RECEIVED.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynReceived);

        // A RST packet changes the SYN-RECEIVED state to CLOSED.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_syn_sent_rst() {
        let mut s = socket_syn_sent();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_syn_sent_rst_no_ack() {
        let mut s = socket_syn_sent();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynSent);
    }

    #[test]
    fn test_syn_sent_rst_bad_ack() {
        let mut s = socket_syn_sent();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ,
                ack_number: Some(TcpSeqNumber(1234)),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynSent);
    }

    #[test]
    fn test_syn_sent_bad_ack() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::None, // Unexpected
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1), // Correct
                ..SEND_TEMPL
            }
        );

        // It should trigger no response and change no state
        recv!(s, []);
        assert_eq!(s.state, State::SynSent);
    }

    #[test]
    fn test_syn_sent_bad_ack_seq_1() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::None,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ), // WRONG
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                control: TcpControl::Rst,
                seq_number: LOCAL_SEQ, // matching the ack_number of the unexpected ack
                ack_number: None,
                window_len: 0,
                ..RECV_TEMPL
            })
        );

        // It should trigger a RST, and change no state
        assert_eq!(s.state, State::SynSent);
    }

    #[test]
    fn test_syn_sent_bad_ack_seq_2() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::None,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 123456), // WRONG
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                control: TcpControl::Rst,
                seq_number: LOCAL_SEQ + 123456, // matching the ack_number of the unexpected ack
                ack_number: None,
                window_len: 0,
                ..RECV_TEMPL
            })
        );

        // It should trigger a RST, and change no state
        assert_eq!(s.state, State::SynSent);
    }

    #[test]
    fn test_syn_sent_close() {
        let mut s = socket();
        s.close();
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_syn_sent_sack_option() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                sack_permitted: true,
                ..SEND_TEMPL
            }
        );
        assert!(s.remote_has_sack);

        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                sack_permitted: false,
                ..SEND_TEMPL
            }
        );
        assert!(!s.remote_has_sack);
    }

    #[test]
    fn test_syn_sent_win_scale_buffers() {
        for (buffer_size, shift_amt) in &[
            (64, 0),
            (128, 0),
            (1024, 0),
            (65535, 0),
            (65536, 1),
            (65537, 1),
            (131071, 1),
            (131072, 2),
            (524287, 3),
            (524288, 4),
            (655350, 4),
            (1048576, 5),
        ] {
            let mut s = socket_with_buffer_sizes(64, *buffer_size);
            s.local_seq_no = LOCAL_SEQ;
            assert_eq!(s.remote_win_shift, *shift_amt);
            s.socket.connect(&mut s.cx, REMOTE_END, LOCAL_END).unwrap();
            recv!(
                s,
                [TcpRepr {
                    control: TcpControl::Syn,
                    seq_number: LOCAL_SEQ,
                    ack_number: None,
                    max_seg_size: Some(BASE_MSS),
                    window_scale: Some(*shift_amt),
                    window_len: u16::try_from(*buffer_size).unwrap_or(u16::MAX),
                    sack_permitted: true,
                    ..RECV_TEMPL
                }]
            );
        }
    }

    #[test]
    fn test_syn_sent_syn_ack_no_window_scaling() {
        let mut s = socket_syn_sent_with_buffer_sizes(1048576, 1048576);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                // scaling does NOT apply to the window value in SYN packets
                window_len: 65535,
                window_scale: Some(5),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.remote_win_shift, 5);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: None,
                window_len: 42,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        assert_eq!(s.remote_win_shift, 0);
        assert_eq!(s.remote_win_scale, None);
        assert_eq!(s.remote_win_len, 42);
    }

    #[test]
    fn test_syn_sent_syn_ack_window_scaling() {
        let mut s = socket_syn_sent();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(7),
                window_len: 42,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        assert_eq!(s.remote_win_scale, Some(7));
        // scaling does NOT apply to the window value in SYN packets
        assert_eq!(s.remote_win_len, 42);
    }

    // =========================================================================================//
    // Tests for the ESTABLISHED state.
    // =========================================================================================//

    #[test]
    fn test_established_recv() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.rx_buffer.dequeue_many(6), &b"abcdef"[..]);
    }

    #[test]
    fn test_peek_slice() {
        const BUF_SIZE: usize = 10;

        let send_buf = b"0123456";

        let mut s = socket_established_with_buffer_sizes(BUF_SIZE, BUF_SIZE);

        // Populate the recv buffer
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &send_buf[..],
                ..SEND_TEMPL
            }
        );

        // Peek into the recv buffer
        let mut peeked_buf = [0u8; BUF_SIZE];
        let actually_peeked = s.peek_slice(&mut peeked_buf[..]).unwrap();
        let mut recv_buf = [0u8; BUF_SIZE];
        let actually_recvd = s.recv_slice(&mut recv_buf[..]).unwrap();
        assert_eq!(
            &mut peeked_buf[..actually_peeked],
            &mut recv_buf[..actually_recvd]
        );
    }

    #[test]
    fn test_peek_slice_buffer_wrap() {
        const BUF_SIZE: usize = 10;

        let send_buf = b"0123456789";

        let mut s = socket_established_with_buffer_sizes(BUF_SIZE, BUF_SIZE);

        let _ = s.rx_buffer.enqueue_slice(&send_buf[..8]);
        let _ = s.rx_buffer.dequeue_many(6);
        let _ = s.rx_buffer.enqueue_slice(&send_buf[..5]);

        let mut peeked_buf = [0u8; BUF_SIZE];
        let actually_peeked = s.peek_slice(&mut peeked_buf[..]).unwrap();
        let mut recv_buf = [0u8; BUF_SIZE];
        let actually_recvd = s.recv_slice(&mut recv_buf[..]).unwrap();
        assert_eq!(
            &mut peeked_buf[..actually_peeked],
            &mut recv_buf[..actually_recvd]
        );
    }

    fn setup_rfc2018_cases() -> (TestSocket, Vec<u8>) {
        // This is a utility function used by the tests for RFC 2018 cases. It configures a socket
        // in a particular way suitable for those cases.
        //
        // RFC 2018: Assume the left window edge is 5000 and that the data transmitter sends [...]
        // segments, each containing 500 data bytes.
        let mut s = socket_established_with_buffer_sizes(4000, 4000);
        s.remote_has_sack = true;

        // create a segment that is 500 bytes long
        let mut segment: Vec<u8> = Vec::with_capacity(500);

        // move the last ack to 5000 by sending ten of them
        for _ in 0..50 {
            segment.extend_from_slice(b"abcdefghij")
        }
        for offset in (0..5000).step_by(500) {
            send!(
                s,
                TcpRepr {
                    seq_number: REMOTE_SEQ + 1 + offset,
                    ack_number: Some(LOCAL_SEQ + 1),
                    payload: &segment,
                    ..SEND_TEMPL
                }
            );
            recv!(
                s,
                [TcpRepr {
                    seq_number: LOCAL_SEQ + 1,
                    ack_number: Some(REMOTE_SEQ + 1 + offset + 500),
                    window_len: 3500,
                    ..RECV_TEMPL
                }]
            );
            s.recv(|data| {
                assert_eq!(data.len(), 500);
                assert_eq!(data, segment.as_slice());
                (500, ())
            })
            .unwrap();
        }
        assert_eq!(s.remote_last_win, 3500);
        (s, segment)
    }

    #[test]
    fn test_established_rfc2018_cases() {
        // This test case verifies the exact scenarios described on pages 8-9 of RFC 2018. Please
        // ensure its behavior does not deviate from those scenarios.

        let (mut s, segment) = setup_rfc2018_cases();
        // RFC 2018:
        //
        // Case 2: The first segment is dropped but the remaining 7 are received.
        //
        // Upon receiving each of the last seven packets, the data receiver will return a TCP ACK
        // segment that acknowledges sequence number 5000 and contains a SACK option specifying one
        // block of queued data:
        //
        //   Triggering   ACK      Left Edge  Right Edge
        //   Segment
        //
        //   5000         (lost)
        //   5500         5000     5500       6000
        //   6000         5000     5500       6500
        //   6500         5000     5500       7000
        //   7000         5000     5500       7500
        //   7500         5000     5500       8000
        //   8000         5000     5500       8500
        //   8500         5000     5500       9000
        //
        for offset in (500..3500).step_by(500) {
            send!(
                s,
                TcpRepr {
                    seq_number: REMOTE_SEQ + 1 + offset + 5000,
                    ack_number: Some(LOCAL_SEQ + 1),
                    payload: &segment,
                    ..SEND_TEMPL
                },
                Some(TcpRepr {
                    seq_number: LOCAL_SEQ + 1,
                    ack_number: Some(REMOTE_SEQ + 1 + 5000),
                    window_len: 4000,
                    sack_ranges: [
                        Some((
                            REMOTE_SEQ.0 as u32 + 1 + 5500,
                            REMOTE_SEQ.0 as u32 + 1 + 5500 + offset as u32
                        )),
                        None,
                        None
                    ],
                    ..RECV_TEMPL
                })
            );
        }
    }

    #[test]
    fn test_established_sack_no_overflow_on_near_max_seqnumber() {
        let mut s = socket_established();
        s.remote_has_sack = true;
        s.remote_seq_no = TcpSeqNumber(-4);
        s.remote_last_ack = Some(TcpSeqNumber(-4));

        // Send an out-of-order segment 10 bytes past the expected sequence,
        // creating a 10-byte hole at the front of the assembler.
        send!(
            s,
            TcpRepr {
                seq_number: TcpSeqNumber(-4 + 10),
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"AAAAAAAAAA"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(TcpSeqNumber(-4)),
                window_len: 64,
                sack_ranges: [
                    Some(((-4_i32 + 10) as u32, (-4_i32 + 20) as u32,)),
                    None,
                    None,
                ],
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_established_sliding_window_recv() {
        let mut s = socket_established();
        // Update our scaling parameters for a TCP with a scaled buffer.
        assert_eq!(s.rx_buffer.len(), 0);
        s.rx_buffer = SocketBuffer::new(vec![0; 262143]);
        s.assembler = Assembler::new();
        s.remote_win_scale = Some(0);
        s.remote_last_win = 65535;
        s.remote_win_shift = 2;

        // Create a TCP segment that will mostly fill an IP frame.
        let mut segment: Vec<u8> = Vec::with_capacity(1400);
        for _ in 0..100 {
            segment.extend_from_slice(b"abcdefghijklmn")
        }
        assert_eq!(segment.len(), 1400);

        // Send the frame
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &segment,
                ..SEND_TEMPL
            }
        );

        // Ensure that the received window size is shifted right by 2.
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1400),
                window_len: 65185,
                ..RECV_TEMPL
            }]
        );
    }

    /// cmux patch: `unsent_queue` counts only what was never sent, and
    /// `smoothed_rtt` appears with the first measurement.
    #[test]
    fn test_unsent_queue_and_smoothed_rtt() {
        let mut s = socket_established();
        assert_eq!(s.smoothed_rtt(), None);
        s.send_slice(b"abcdef").unwrap();
        assert_eq!(s.unsent_queue(), 6);
        recv!(
            s,
            time 0,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.unsent_queue(), 0);
        assert_eq!(s.send_queue(), 6);
        s.send_slice(b"gh").unwrap();
        assert_eq!(s.unsent_queue(), 2);
        send!(
            s,
            time 40,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.smoothed_rtt(), Some(Duration::from_millis(40)));
        assert_eq!(s.send_queue(), 2);
        assert_eq!(s.unsent_queue(), 2);
    }

    #[test]
    fn test_established_send() {
        let mut s = socket_established();
        // First roundtrip after establishing.
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.tx_buffer.len(), 6);
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.tx_buffer.len(), 0);
        // Second roundtrip.
        s.send_slice(b"foobar").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"foobar"[..],
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 6),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.tx_buffer.len(), 0);
    }

    #[test]
    fn test_established_send_no_ack_send() {
        let mut s = socket_established();
        s.set_nagle_enabled(false);
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        s.send_slice(b"foobar").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"foobar"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_send_buf_gt_win() {
        let mut data = [0; 32];
        for (i, elem) in data.iter_mut().enumerate() {
            *elem = i as u8
        }

        let mut s = socket_established();
        s.remote_win_len = 16;
        s.send_slice(&data[..]).unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &data[0..16],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_send_window_shrink() {
        let mut s = socket_established();

        // 6 octets fit on the remote side's window, so we send them.
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.tx_buffer.len(), 6);

        println!(
            "local_seq_no={} remote_win_len={} remote_last_seq={}",
            s.local_seq_no, s.remote_win_len, s.remote_last_seq
        );

        // - Peer doesn't ack them yet
        // - Sends data so we need to reply with an ACK
        // - ...AND and sends a window announcement that SHRINKS the window, so data we've
        //   previously sent is now outside the window. Yes, this is allowed by TCP.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 3,
                payload: &b"xyzxyz"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.tx_buffer.len(), 6);

        println!(
            "local_seq_no={} remote_win_len={} remote_last_seq={}",
            s.local_seq_no, s.remote_win_len, s.remote_last_seq
        );

        // More data should not get sent since it doesn't fit in the window
        s.send_slice(b"foobar").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 64 - 6,
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_receive_partially_outside_window() {
        let mut s = socket_established();

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );

        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();

        // Peer decides to retransmit (perhaps because the ACK was lost)
        // and also pushed data.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );

        s.recv(|data| {
            assert_eq!(data, b"def");
            (3, ())
        })
        .unwrap();
    }

    #[test]
    fn test_established_receive_partially_outside_window_fin() {
        let mut s = socket_established();

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );

        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();

        // Peer decides to retransmit (perhaps because the ACK was lost)
        // and also pushed data, and sent a FIN.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                control: TcpControl::Fin,
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );

        s.recv(|data| {
            assert_eq!(data, b"def");
            (3, ())
        })
        .unwrap();

        // We should accept the FIN, because even though the last packet was partially
        // outside the receive window, there is no hole after adding its data to the assembler.
        assert_eq!(s.state, State::CloseWait);
    }

    #[test]
    fn test_established_send_wrap() {
        let mut s = socket_established();
        let local_seq_start = TcpSeqNumber(i32::MAX - 1);
        s.local_seq_no = local_seq_start + 1;
        s.remote_last_seq = local_seq_start + 1;
        s.send_slice(b"abc").unwrap();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: local_seq_start + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_established_no_ack() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
    }

    #[test]
    fn test_established_bad_ack() {
        let mut s = socket_established();
        // Already acknowledged data.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(TcpSeqNumber(LOCAL_SEQ.0 - 1)),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.local_seq_no, LOCAL_SEQ + 1);
        // Data not yet transmitted.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 10),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.local_seq_no, LOCAL_SEQ + 1);
    }

    #[test]
    fn test_established_bad_seq() {
        let mut s = socket_established();
        // Data outside of receive window.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.remote_seq_no, REMOTE_SEQ + 1);

        // Challenge ACKs are rate-limited, we don't get a second one immediately.
        send!(
            s,
            time 100,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );

        // If we wait a bit, we do get a new one.
        send!(
            s,
            time 2000,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.remote_seq_no, REMOTE_SEQ + 1);
    }

    #[test]
    fn test_old_data_ack_not_rate_limited() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            }]
        );
        s.recv(|data| {
            assert_eq!(data, b"abcdef");
            (6, ())
        })
        .unwrap();
        // The remote retransmits data we already acknowledged, e.g. because
        // the ACK above was lost. Each retransmission must elicit a duplicate
        // ACK, even within the challenge ACK rate limit window: withholding it
        // strands the remote in retransmission backoff.
        send!(
            s,
            time 100,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                ..RECV_TEMPL
            })
        );
        send!(
            s,
            time 200,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_bad_seq_rst_dropped_silently() {
        let mut s = socket_established();
        // Out-of-window RSTs are silently dropped, per RFC 9293 (3.10.7.4)
        // and RFC 5961 (3.2): no challenge ACK, no state change.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);

        // A payload doesn't make it eligible for the data segment exemption
        // from challenge ACK rate limiting either: still no reply.
        send!(
            s,
            time 100,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
    }

    #[test]
    fn test_bad_seq_syn_with_data_rate_limited() {
        let mut s = socket_established();
        // An out-of-window SYN carrying data must not be exempt from challenge
        // ACK rate limiting: RFC 5961 (4.2) says challenge ACKs sent in
        // response to SYNs should be throttled.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );

        // The second one within the rate limit window gets no reply.
        send!(
            s,
            time 100,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ + 1 + 256,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
    }

    #[test]
    fn test_established_options_reduce_payload_when_local_mss_limited() {
        const EFFECTIVE_MSS: usize = 64;

        // construct socket where remote MSS is less than local MSS
        let mut s = socket_established();
        s.set_tsval_generator(Some(|| 1));
        s.remote_mss = EFFECTIVE_MSS;

        // Payload should contain 12 bytes less due to timestamp
        s.send_slice(&[0; EFFECTIVE_MSS]).unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &[0; EFFECTIVE_MSS - 12],
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_options_reduce_payload_when_remote_mss_limited() {
        const EFFECTIVE_MSS: usize = BASE_MSS as usize;

        // construct socket where remote MSS is more than local MSS
        let mut s = socket_established_with_buffer_sizes(EFFECTIVE_MSS, 64);
        s.set_tsval_generator(Some(|| 1));
        s.remote_mss = 9999;
        s.remote_win_len = 9999;

        // Payload should contain 12 bytes less due to timestamp
        s.send_slice(&[0; EFFECTIVE_MSS]).unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &[0; EFFECTIVE_MSS - 12],
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_tiny_mss_with_options_makes_progress() {
        // Connect with timestamps enabled to a remote advertising an absurdly
        // small MSS. Without the MIN_SND_MSS clamp, an MSS smaller than the
        // options length would result in an effective MSS of zero, sending
        // empty segments in a loop without ever making progress.
        let mut s = socket();
        s.set_tsval_generator(Some(|| 1));
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(10),
                window_scale: Some(0),
                timestamp: Some(TcpTimestampRepr::new(500, 1)),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Established);
        assert_eq!(s.remote_mss, MIN_REMOTE_MSS);

        s.send_slice(&[0; 64]).unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &[0; MIN_REMOTE_MSS - 12],
                timestamp: Some(TcpTimestampRepr::new(1, 500)),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_fin() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::CloseWait);
        sanity!(s, socket_close_wait());
    }

    #[test]
    fn test_established_fin_after_missing() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"123456"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.state, State::Established);
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6 + 6),
                window_len: 52,
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.state, State::Established);
    }

    #[test]
    fn test_established_send_fin() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::CloseWait);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_rst() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_established_rst_no_ack() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_established_close() {
        let mut s = socket_established();
        s.close();
        assert_eq!(s.state, State::FinWait1);
        sanity!(s, socket_fin_wait_1());
    }

    #[test]
    fn test_established_abort() {
        let mut s = socket_established();
        s.abort();
        assert_eq!(s.state, State::Closed);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Rst,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_established_rst_bad_seq() {
        let mut s = socket_established();
        // Out-of-window RSTs are dropped silently, per RFC 9293 (3.10.7.4)
        // and RFC 5961 (3.2).
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ, // Wrong seq
                ack_number: None,
                ..SEND_TEMPL
            }
        );

        assert_eq!(s.state, State::Established);

        // An in-window RST still resets the connection.
        send!(
            s,
            time 2000,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1, // Correct seq
                ack_number: None,
                ..SEND_TEMPL
            }
        );

        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_established_bad_seq_challenge_ack_updated() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ, // Wrong seq
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );

        assert_eq!(s.state, State::Established);

        // Send something to advance seq by 1
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1, // correct seq
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"a"[..],
                ..SEND_TEMPL
            }
        );

        // Send the wrong seq again, check that the challenge ack is correctly updated
        // The ack number must be updated even if we don't call dispatch on the socket
        // See https://github.com/smoltcp-rs/smoltcp/issues/338
        send!(
            s,
            time 2000,
            TcpRepr {
                seq_number: REMOTE_SEQ, // Wrong seq
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 2), // this has changed
                window_len: 63,
                ..RECV_TEMPL
            })
        );
    }

    // =========================================================================================//
    // Tests for the FIN-WAIT-1 state.
    // =========================================================================================//

    #[test]
    fn test_fin_wait_1_fin_ack() {
        let mut s = socket_fin_wait_1();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::FinWait2);
        sanity!(s, socket_fin_wait_2());
    }

    #[test]
    fn test_fin_wait_1_fin_fin() {
        let mut s = socket_fin_wait_1();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closing);
        sanity!(s, socket_closing());
    }

    #[test]
    fn test_fin_wait_1_fin_with_data_queued() {
        let mut s = socket_established();
        s.remote_win_len = 6;
        s.send_slice(b"abcdef123456").unwrap();
        s.close();
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            })
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::FinWait1);
    }

    #[test]
    fn test_fin_wait_1_recv() {
        let mut s = socket_fin_wait_1();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::FinWait1);
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
    }

    #[test]
    fn test_fin_wait_1_close() {
        let mut s = socket_fin_wait_1();
        s.close();
        assert_eq!(s.state, State::FinWait1);
    }

    // =========================================================================================//
    // Tests for the FIN-WAIT-2 state.
    // =========================================================================================//

    #[test]
    fn test_fin_wait_2_fin() {
        let mut s = socket_fin_wait_2();
        send!(s, time 1_000, TcpRepr {
            control: TcpControl::Fin,
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 1),
            ..SEND_TEMPL
        });
        assert_eq!(s.state, State::TimeWait);
        sanity!(s, socket_time_wait(false));
    }

    #[test]
    fn test_fin_wait_2_recv() {
        let mut s = socket_fin_wait_2();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::FinWait2);
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_fin_wait_2_close() {
        let mut s = socket_fin_wait_2();
        s.close();
        assert_eq!(s.state, State::FinWait2);
    }

    // =========================================================================================//
    // Tests for the CLOSING state.
    // =========================================================================================//

    #[test]
    fn test_closing_ack_fin() {
        let mut s = socket_closing();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        send!(s, time 1_000, TcpRepr {
            seq_number: REMOTE_SEQ + 1 + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 1),
            ..SEND_TEMPL
        });
        assert_eq!(s.state, State::TimeWait);
        sanity!(s, socket_time_wait(true));
    }

    #[test]
    fn test_closing_close() {
        let mut s = socket_closing();
        s.close();
        assert_eq!(s.state, State::Closing);
    }

    // =========================================================================================//
    // Tests for the TIME-WAIT state.
    // =========================================================================================//

    #[test]
    fn test_time_wait_from_fin_wait_2_ack() {
        let mut s = socket_time_wait(false);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_time_wait_from_closing_no_ack() {
        let mut s = socket_time_wait(true);
        recv!(s, []);
    }

    #[test]
    fn test_time_wait_close() {
        let mut s = socket_time_wait(false);
        s.close();
        assert_eq!(s.state, State::TimeWait);
    }

    #[test]
    fn test_time_wait_retransmit() {
        let mut s = socket_time_wait(false);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        send!(s, time 5_000, TcpRepr {
            control: TcpControl::Fin,
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 1),
            ..SEND_TEMPL
        }, Some(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 1),
            ..RECV_TEMPL
        }));
        assert_eq!(
            s.timer,
            Timer::Close {
                expires_at: Instant::from_secs(5) + CLOSE_DELAY
            }
        );
    }

    #[test]
    fn test_time_wait_timeout() {
        let mut s = socket_time_wait(false);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::TimeWait);
        recv_nothing!(s, time 60_000);
        assert_eq!(s.state, State::Closed);
    }

    // =========================================================================================//
    // Tests for the CLOSE-WAIT state.
    // =========================================================================================//

    #[test]
    fn test_close_wait_ack() {
        let mut s = socket_close_wait();
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6),
                ..SEND_TEMPL
            }
        );
    }

    #[test]
    fn test_close_wait_close() {
        let mut s = socket_close_wait();
        s.close();
        assert_eq!(s.state, State::LastAck);
        sanity!(s, socket_last_ack());
    }

    // =========================================================================================//
    // Tests for the LAST-ACK state.
    // =========================================================================================//
    #[test]
    fn test_last_ack_fin_ack() {
        let mut s = socket_last_ack();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::LastAck);
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_last_ack_ack_not_of_fin() {
        let mut s = socket_last_ack();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::LastAck);

        // A duplicate ACK (ack_number == SND.UNA, not the FIN ACK) must elicit a
        // challenge ACK per RFC 9293 §3.10.7.4 and must keep the state in LAST-ACK.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.state, State::LastAck);

        // ACK received of fin: socket should change to Closed.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    // RFC 9293 §3.10.7.4: duplicate ACK in LAST-ACK must elicit a challenge ACK,
    // not be silently dropped.
    #[test]
    fn test_last_ack_duplicate_ack_challenge_ack() {
        let mut s = socket_last_ack();
        // Trigger dispatch so our FIN is sent and remote_last_seq advances.
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::LastAck);

        // Remote re-sends an ACK for SND.UNA (not the FIN).  RFC 9293 requires a
        // challenge ACK in response so the remote can learn the current state.
        let challenge = send(
            &mut s,
            Instant::from_millis(0),
            &TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
        );
        assert_eq!(
            challenge,
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }),
            "expected challenge ACK in response to duplicate ACK in LAST-ACK"
        );
        // State must remain LAST-ACK: we have not received the FIN ACK.
        assert_eq!(s.state, State::LastAck);

        // A second duplicate in the same second is rate-limited; the FIN ACK
        // must still be correctly accepted regardless.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    // A partial ACK in LAST-ACK (ack_len > 0 but not FIN ACK) advances SND.UNA
    // without a challenge ACK; the FIN will be retransmitted by the timer.
    #[test]
    fn test_last_ack_partial_ack_no_challenge_ack() {
        // Build a LAST-ACK socket that has one byte of data still unacknowledged
        // before the FIN.  We manually wire the state so we can send a partial ACK.
        let mut s = socket_last_ack();
        // Push one byte into the tx buffer to simulate data that preceded the FIN.
        let _ = s.tx_buffer.enqueue_slice(b"x");
        // Mark it as already sent (remote_last_seq is past the data byte and the FIN).
        s.remote_last_seq = LOCAL_SEQ + 1 + 1 + 1; // data(1) + FIN(1)

        // Remote ACKs just the data byte, not the FIN (partial ACK).
        // ack_number = local_seq_no + 1  =>  ack_len = 1, ack_of_fin = false.
        // Per RFC 9293, a valid partial ACK should advance SND.UNA normally;
        // no challenge ACK should be emitted.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1), // acks the data byte, not FIN
                ..SEND_TEMPL
            }
        );
        // State remains LAST-ACK; FIN retransmission is handled by the timer.
        assert_eq!(s.state, State::LastAck);
        // SND.UNA has advanced to the partial ACK number.
        assert_eq!(s.local_seq_no, LOCAL_SEQ + 1 + 1);
    }

    #[test]
    fn test_last_ack_close() {
        let mut s = socket_last_ack();
        s.close();
        assert_eq!(s.state, State::LastAck);
    }

    // =========================================================================================//
    // Tests for transitioning through multiple states.
    // =========================================================================================//

    #[test]
    fn test_listen() {
        let mut s = socket();
        s.listen(LISTEN_END).unwrap();
        assert_eq!(s.state, State::Listen);
    }

    #[test]
    fn test_three_way_handshake() {
        let mut s = socket_listen();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::SynReceived);
        assert_eq!(s.tuple, Some(TUPLE));
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::Established);
        assert_eq!(s.local_seq_no, LOCAL_SEQ + 1);
        assert_eq!(s.remote_seq_no, REMOTE_SEQ + 1);
    }

    #[test]
    fn test_remote_close() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::CloseWait);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        s.close();
        assert_eq!(s.state, State::LastAck);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_local_close() {
        let mut s = socket_established();
        s.close();
        assert_eq!(s.state, State::FinWait1);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::FinWait2);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_simultaneous_close() {
        let mut s = socket_established();
        s.close();
        assert_eq!(s.state, State::FinWait1);
        recv!(
            s,
            [TcpRepr {
                // due to reordering, this is logically located...
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closing);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        // ... at this point
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);
        recv!(s, []);
    }

    #[test]
    fn test_simultaneous_close_combined_fin_ack() {
        let mut s = socket_established();
        s.close();
        assert_eq!(s.state, State::FinWait1);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_simultaneous_close_raced() {
        let mut s = socket_established();
        s.close();
        assert_eq!(s.state, State::FinWait1);

        // Socket receives FIN before it has a chance to send its own FIN
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closing);

        // FIN + ack-of-FIN
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::Closing);

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);
        recv!(s, []);
    }

    #[test]
    fn test_simultaneous_close_raced_with_data() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        s.close();
        assert_eq!(s.state, State::FinWait1);

        // Socket receives FIN before it has a chance to send its own data+FIN
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closing);

        // data + FIN + ack-of-FIN
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::Closing);

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);
        recv!(s, []);
    }

    #[test]
    fn test_fin_with_data() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        s.close();
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        )
    }

    #[test]
    fn test_mutual_close_with_data_1() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        s.close();
        assert_eq!(s.state, State::FinWait1);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 1),
                ..SEND_TEMPL
            }
        );
    }

    #[test]
    fn test_mutual_close_with_data_2() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        s.close();
        assert_eq!(s.state, State::FinWait1);
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::FinWait2);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 1),
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6 + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 1),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.state, State::TimeWait);
    }

    // =========================================================================================//
    // Tests for retransmission on packet loss.
    // =========================================================================================//

    #[test]
    fn test_duplicate_seq_ack() {
        let mut s = socket_recved();
        // remote retransmission
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_data_retransmit() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 1050);
        recv!(s, time 2000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    #[cfg(feature = "socket-tcp-reno")]
    fn test_congestion_window_limits_data_in_flight() {
        let mut s = socket_established_with_buffer_sizes(8192, 64);
        s.set_congestion_control(CongestionControl::Reno);
        s.remote_win_len = 65535;
        s.remote_mss = 1024;

        let data = [b'x'; 8192];
        s.send_slice(&data[..]).unwrap();

        // Reno's initial congestion window is 2048 bytes: only two
        // 1024-byte segments may be in flight, the rest must wait for ACKs.
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 1024,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);

        // ACKing one segment frees congestion window space and grows
        // cwnd (slow start), allowing further segments out.
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 1024),
            window_len: 65535,
            ..SEND_TEMPL
        });
        recv!(s, time 10, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 2048,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
    }

    #[test]
    #[cfg(feature = "socket-tcp-reno")]
    fn test_send_window_cap_limits_data_in_flight_below_cwnd() {
        let mut s = socket_established_with_buffer_sizes(8192, 64);
        s.set_congestion_control(CongestionControl::Reno);
        s.remote_win_len = 65535;
        s.remote_mss = 1024;
        // Reno's initial window is 2048 bytes; the cap allows one segment.
        s.set_send_window_cap(Some(1024));
        assert_eq!(s.send_window_cap(), Some(1024));

        let data = [b'x'; 8192];
        s.send_slice(&data[..]).unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);

        // Lifting the cap lets the congestion window's second segment out.
        s.set_send_window_cap(None);
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 1024,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);
    }

    #[test]
    #[cfg(feature = "socket-tcp-reno")]
    fn test_congestion_window_doesnt_limit_fast_retransmit() {
        let mut s = socket_established_with_buffer_sizes(8192, 64);
        s.set_congestion_control(CongestionControl::Reno);
        s.remote_win_len = 65535;
        s.remote_mss = 1024;

        // Normal ACK of previously received segment
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 65535,
            ..SEND_TEMPL
        });

        let data = [b'x'; 8192];
        s.send_slice(&data[..]).unwrap();

        // Reno's initial congestion window is 2048 bytes, allowing 2 segments
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));

        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 1024,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);

        // Send three duplicate ACKS, treating the first segment as lost
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 65535,
            ..SEND_TEMPL
        });
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 65535,
            ..SEND_TEMPL
        });
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 65535,
            ..SEND_TEMPL
        });

        // A fast retrnasmit should be sent and not be blocked by congestion control
        recv!(s, time 20, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_data_retransmit_bursts() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef012345").unwrap();

        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        recv_nothing!(s, time 0);

        recv_nothing!(s, time 50);

        recv!(s, time 1000, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 1500, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        recv_nothing!(s, time 1550);
    }

    /// cmux patch: after a retransmission timeout rewinds the send point, a
    /// pure ACK still carries the highest sequence number sent (SND.MAX). The
    /// peer may have every byte up to it; to that peer an ACK numbered at
    /// the rewound point is old, and it would drop the ACK it carries.
    #[test]
    fn test_pure_ack_after_rto_carries_send_max() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef012345").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // The RTO rewinds the send point and resends from the start.
        recv!(s, time 1000, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // An ACK now (data from the peer, no new data to send) is numbered
        // at SND.MAX, not at the resent segment's end.
        let mut acks = Vec::new();
        s.cx.set_now(Instant::from_millis(1001));
        s.remote_win_len = 0;
        s.socket.ack_delay_timer = AckDelayTimer::Immediate;
        // An ACK is owed: the last one sent lags what was received. (`None`
        // owes nothing: `ack_to_transmit` is false for it.)
        s.socket.remote_last_ack = Some(REMOTE_SEQ);
        let _ = s.socket.dispatch(&mut s.cx, |_, _, (_, repr)| {
            if repr.payload.is_empty() {
                acks.push(repr.seq_number);
            }
            Ok::<(), ()>(())
        });
        assert_eq!(acks, vec![LOCAL_SEQ + 1 + 12]);
        // A reply to an unacceptable segment carries it too.
        let (_, reply) = s.socket.ack_reply(&SEND_IP_TEMPL, &SEND_TEMPL);
        assert_eq!(reply.seq_number, LOCAL_SEQ + 1 + 12);
    }

    #[test]
    fn test_data_retransmit_bursts_half_ack() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef012345").unwrap();

        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // Acknowledge the first packet
        send!(s, time 5, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        // The second packet should be re-sent.
        recv!(s, time 1500, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);

        recv_nothing!(s, time 1550);
    }

    #[test]
    fn test_retransmit_timer_restart_on_partial_ack() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef012345").unwrap();

        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // Acknowledge the first packet
        send!(s, time 600, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        // The ACK of the first packet should restart the retransmit timer and delay a retransmission.
        recv_nothing!(s, time 2399);
        // The second packet should be re-sent.
        recv!(s, time 2400, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
    }

    #[test]
    fn test_data_retransmit_bursts_half_ack_close() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef012345").unwrap();
        s.close();

        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // Acknowledge the first packet
        send!(s, time 5, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        // The second packet should be re-sent.
        recv!(s, time 1500, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);

        recv_nothing!(s, time 1550);
    }

    #[test]
    fn test_send_data_after_syn_ack_retransmit() {
        let mut s = socket_syn_received();
        recv!(s, time 50, Ok(TcpRepr {
            control:    TcpControl::Syn,
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            max_seg_size: Some(BASE_MSS),
            ..RECV_TEMPL
        }));
        recv!(s, time 1050, Ok(TcpRepr { // retransmit
            control:    TcpControl::Syn,
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            max_seg_size: Some(BASE_MSS),
            ..RECV_TEMPL
        }));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::Established);
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        )
    }

    #[test]
    fn test_established_retransmit_for_dup_ack() {
        let mut s = socket_established();
        // Duplicate ACKs do not replace the retransmission timer
        s.send_slice(b"abc").unwrap();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));
        // Retransmit timer is on because all data was sent
        assert_eq!(s.tx_buffer.len(), 3);
        // ACK nothing new
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // Retransmit
        recv!(s, time 4000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_established_retransmit_reset_after_ack() {
        let mut s = socket_established();
        s.remote_win_len = 6;
        s.send_slice(b"abcdef").unwrap();
        s.send_slice(b"123456").unwrap();
        s.send_slice(b"ABCDEF").unwrap();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
        send!(s, time 1005, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        recv!(s, time 1010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"123456"[..],
            ..RECV_TEMPL
        }));
        send!(s, time 1015, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        recv!(s, time 1020, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"ABCDEF"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_established_queue_during_retransmission() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef123456ABCDEF").unwrap();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        })); // this one is dropped
        recv!(s, time 1005, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"123456"[..],
            ..RECV_TEMPL
        })); // this one is received
        recv!(s, time 1010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"ABCDEF"[..],
            ..RECV_TEMPL
        })); // also dropped
        recv!(s, time 3000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        })); // retransmission
        send!(s, time 3005, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6 + 6),
            ..SEND_TEMPL
        }); // acknowledgement of both segments
        recv!(s, time 3010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"ABCDEF"[..],
            ..RECV_TEMPL
        })); // retransmission of only unacknowledged data
    }

    #[test]
    fn test_close_wait_retransmit_reset_after_ack() {
        let mut s = socket_close_wait();
        s.remote_win_len = 6;
        s.send_slice(b"abcdef").unwrap();
        s.send_slice(b"123456").unwrap();
        s.send_slice(b"ABCDEF").unwrap();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
        send!(s, time 1005, TcpRepr {
            seq_number: REMOTE_SEQ + 1 + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        recv!(s, time 1010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1 + 1),
            payload:    &b"123456"[..],
            ..RECV_TEMPL
        }));
        send!(s, time 1015, TcpRepr {
            seq_number: REMOTE_SEQ + 1 + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        recv!(s, time 1020, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6 + 6,
            ack_number: Some(REMOTE_SEQ + 1 + 1),
            payload:    &b"ABCDEF"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_fin_wait_1_retransmit_reset_after_ack() {
        let mut s = socket_established();
        s.remote_win_len = 6;
        s.send_slice(b"abcdef").unwrap();
        s.send_slice(b"123456").unwrap();
        s.send_slice(b"ABCDEF").unwrap();
        s.close();
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
        send!(s, time 1005, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        recv!(s, time 1010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"123456"[..],
            ..RECV_TEMPL
        }));
        send!(s, time 1015, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6 + 6),
            window_len: 6,
            ..SEND_TEMPL
        });
        recv!(s, time 1020, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1 + 6 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"ABCDEF"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_fast_retransmit_after_triple_duplicate_ack() {
        let mut s = socket_established();
        s.remote_mss = 3;

        // Normal ACK of previously received segment
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        // Send a long string of text divided into several packets
        // because of previously received "window_len"
        s.send_slice(b"aaaBBBcccDDDeeeFFF").unwrap();

        // This packet is lost
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"aaa"[..],
            ..RECV_TEMPL
        }));

        // These packets arrive
        recv!(s, time 1005, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 3,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"BBB"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + (3 * 2),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"ccc"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1015, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + (3 * 3),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"DDD"[..],
            ..RECV_TEMPL
        }));

        // Duplicate ACKs trigger fast rentramsit after 3rd successive one
        send!(s, time 1050, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        send!(s, time 1055, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        send!(s, time 1060, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        // Fast retransmit should have triggered
        recv!(s, time 1100, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"aaa"[..],
            ..RECV_TEMPL
        }));

        // Transmission should continue as normal after re-transitting the first segment
        recv!(s, time 1105, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + (3 * 4),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"eee"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1110, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + (3 * 5),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"FFF"[..],
            ..RECV_TEMPL
        }));

        // ACK all received segments
        send!(s, time 1120, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + (3 * 5)),
            ..SEND_TEMPL
        });
    }

    #[test]
    fn test_fast_retransmit_duplicate_detection_with_data() {
        let mut s = socket_established();

        s.send_slice(b"abc").unwrap(); // This is lost
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));

        // Normal ACK of previously received segment
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // First duplicate
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // Second duplicate
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );

        assert_eq!(s.local_rx_dup_acks, 2, "duplicate ACK counter is not set");

        // This packet has content, hence should not be detected
        // as a duplicate ACK and should reset the duplicate ACK count
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"xxxxxx"[..],
                ..SEND_TEMPL
            }
        );

        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 3,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            }]
        );

        assert_eq!(
            s.local_rx_dup_acks, 0,
            "duplicate ACK counter is not reset when receiving data"
        );
    }

    #[test]
    fn test_fast_retransmit_duplicate_detection_with_window_update() {
        let mut s = socket_established();

        s.send_slice(b"abc").unwrap(); // This is lost
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));

        // Normal ACK of previously received segment
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // First duplicate
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // Second duplicate
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );

        assert_eq!(s.local_rx_dup_acks, 2, "duplicate ACK counter is not set");

        // This packet has a window update, hence should not be detected
        // as a duplicate ACK and should reset the duplicate ACK count
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 400,
                ..SEND_TEMPL
            }
        );

        assert_eq!(
            s.local_rx_dup_acks, 0,
            "duplicate ACK counter is not reset when receiving a window update"
        );
    }

    #[test]
    fn test_fast_retransmit_duplicate_detection() {
        let mut s = socket_established();
        s.remote_mss = 6;

        // Normal ACK of previously received segment
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        // First duplicate, should not be counted as there is nothing to resend
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        assert_eq!(
            s.local_rx_dup_acks, 0,
            "duplicate ACK counter is set but wound not transmit data"
        );

        // Send a long string of text divided into several packets
        // because of small remote_mss
        s.send_slice(b"xxxxxxyyyyyywwwwwwzzzzzz").unwrap();

        // This packet is reordered in network
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"xxxxxx"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1005, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"yyyyyy"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1010, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + (6 * 2),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"wwwwww"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1015, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + (6 * 3),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"zzzzzz"[..],
            ..RECV_TEMPL
        }));

        // First duplicate ACK
        send!(s, time 1050, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        // Second duplicate ACK
        send!(s, time 1055, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        // Reordered packet arrives which should reset duplicate ACK count
        send!(s, time 1060, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + (6 * 3)),
            ..SEND_TEMPL
        });

        assert_eq!(
            s.local_rx_dup_acks, 0,
            "duplicate ACK counter is not reset when receiving ACK which updates send window"
        );

        // ACK all received segments
        send!(s, time 1120, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + (6 * 4)),
            ..SEND_TEMPL
        });
    }

    #[test]
    fn test_fast_retransmit_dup_acks_counter() {
        let mut s = socket_established();

        s.send_slice(b"abc").unwrap(); // This is lost
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));

        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        // A lot of retransmits happen here
        s.local_rx_dup_acks = u8::MAX - 1;

        // Send 3 more ACKs, which could overflow local_rx_dup_acks,
        // but intended behaviour is that we saturate the bounds
        // of local_rx_dup_acks
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        send!(s, time 0, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        assert_eq!(
            s.local_rx_dup_acks,
            u8::MAX,
            "duplicate ACK count should not overflow but saturate"
        );
    }

    #[test]
    fn test_fast_retransmit_zero_window_does_not_loop() {
        let mut s = socket_established();

        send!(s, time 1000, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        s.send_slice(b"abc").unwrap();

        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));

        // 3 dup acks
        send!(s, time 1050, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        send!(s, time 1050, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        // The ack with zero-window does not count as a duplicated ack
        // and will not trigger fast retransmit by itself.
        send!(s, time 1050, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        send!(s, time 1050, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 0, // boom
            ..SEND_TEMPL
        });

        // Per RFC 1122 §4.2.2.16 fast retransmit is okay (a MAY) despite the zero-window condition.
        recv!(s, time 1050, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abc"[..],
            ..RECV_TEMPL
        }));

        // Ensure an RTO timer is set in the future (not immediately to avoid a busy loop).
        recv_nothing!(s, time 1051);
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(2050))
        );
    }

    #[test]
    fn test_fast_retransmit_retries_after_failed_emit() {
        let mut s = socket_established();
        s.remote_mss = 1;

        // Baseline ack
        send!(s, time 1000, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });

        // We will not get acks for this data
        let data_to_send = b"abc";
        assert_eq!(s.send_slice(data_to_send), Ok(3));
        for (i, chunk) in data_to_send.chunks(s.remote_mss).enumerate() {
            recv!(s, time 1000 + i as i64, Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1 + i,
                ack_number: Some(REMOTE_SEQ + 1),
                payload:    chunk,
                ..RECV_TEMPL
            }));
        }

        // Send 3 duplicate ACKs pointing to the "a" segment to trigger fast retransmit
        for _ in 0..3 {
            send!(s, time 1100, TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            });
        }

        // Fail to fast-retransmit
        assert_eq!(
            s.socket.dispatch(&mut s.cx, |_, _, (_, repr)| {
                assert_eq!(repr.payload, &b"a"[..]);
                assert_eq!(repr.seq_number, LOCAL_SEQ + 1);
                Err::<_, ()>(())
            }),
            Err(())
        );
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Now);

        // The fast-retransmit should be retried
        recv!(s, time 1200, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"a"[..],
            ..RECV_TEMPL
        }));
        recv_nothing!(s);
        assert_ne!(s.socket.poll_at(&mut s.cx), PollAt::Now);
    }

    #[test]
    fn test_retransmit_exponential_backoff() {
        let mut s = socket_established();
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));

        let expected_retransmission_instant = s.rtte.retransmission_timeout().total_millis() as i64;
        recv_nothing!(s, time expected_retransmission_instant - 1);
        recv!(s, time expected_retransmission_instant, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));

        // "current time" is expected_retransmission_instant, and we want to wait 2 * retransmission timeout
        let expected_retransmission_instant = 3 * expected_retransmission_instant;

        recv_nothing!(s, time expected_retransmission_instant - 1);
        recv!(s, time expected_retransmission_instant, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_data_retransmit_ack_more_than_expected() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"aaaaaabbbbbbcccccc").unwrap();

        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"aaaaaa"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"bbbbbb"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 12,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"cccccc"[..],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);

        recv_nothing!(s, time 50);

        // retransmit timer expires, we want to retransmit all 3 packets
        // but we only manage to retransmit 2 (due to e.g. lack of device buffer space)
        assert!(s.timer.is_retransmit());
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"aaaaaa"[..],
            ..RECV_TEMPL
        }));
        recv!(s, time 1000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"bbbbbb"[..],
            ..RECV_TEMPL
        }));

        // ack first packet.
        send!(
            s,
            time 3000,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6),
                ..SEND_TEMPL
            }
        );

        // this should keep retransmit timer on, because there's
        // still unacked data.
        assert!(s.timer.is_retransmit());

        // ack all three packets.
        // This might confuse the TCP stack because after the retransmit
        // it "thinks" the 3rd packet hasn't been transmitted yet, but it is getting acked.
        send!(
            s,
            time 3000,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 18),
                ..SEND_TEMPL
            }
        );

        // this should exit retransmit mode.
        assert!(!s.timer.is_retransmit());
        // and consider all data ACKed.
        assert!(s.tx_buffer.is_empty());
        recv_nothing!(s, time 5000);
    }

    #[test]
    fn test_retransmit_fin() {
        let mut s = socket_established();
        s.close();
        recv!(s, time 0, Ok(TcpRepr {
            control: TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));

        recv_nothing!(s, time 999);
        recv!(s, time 1000, Ok(TcpRepr {
            control: TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_retransmit_fin_wait() {
        let mut s = socket_fin_wait_1();
        // we send FIN
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            }]
        );
        // remote also sends FIN, does NOT ack ours.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // we ack it
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::None,
                seq_number: LOCAL_SEQ + 2,
                ack_number: Some(REMOTE_SEQ + 2),
                ..RECV_TEMPL
            }]
        );

        // we haven't got an ACK for our FIN, we should retransmit.
        recv_nothing!(s, time 999);
        recv!(
            s,
            time 1000,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 2),
                ..RECV_TEMPL
            }]
        );
        recv_nothing!(s, time 2999);
        recv!(
            s,
            time 3000,
            [TcpRepr {
                control: TcpControl::Fin,
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 2),
                ..RECV_TEMPL
            }]
        );
    }

    // =========================================================================================//
    // Tests for window management.
    // =========================================================================================//

    #[test]
    fn test_maximum_segment_size() {
        let mut s = socket_listen();
        s.tx_buffer = SocketBuffer::new(vec![0; 32767]);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(1000),
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 32767,
                ..SEND_TEMPL
            }
        );
        s.send_slice(&[0; 1200][..]).unwrap();
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &[0; 1000][..],
                ..RECV_TEMPL
            })
        );
    }

    #[cfg(feature = "segmentation-offload")]
    #[test]
    fn test_segmentation_offload() {
        use crate::tests::segmentation_offload::MAX_SEGMENTABLE_SIZE;
        use crate::wire;

        let (interface, _, _) =
            crate::tests::segmentation_offload::setup_segmenting(crate::phy::Medium::Ip);
        let mut s = TestSocket {
            cx: interface.inner,
            ..socket_listen()
        };
        s.tx_buffer = SocketBuffer::new(vec![0; 2 * MAX_SEGMENTABLE_SIZE]);

        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                window_scale: Some(2),
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: u16::MAX,
                ..SEND_TEMPL
            }
        );

        s.send_slice(&[0; 2 * MAX_SEGMENTABLE_SIZE][..]).unwrap();

        // We want to ensure that the size of the unsegmented packets exceed the
        // maximum allowed by the length field in the IP headers to check if the
        // relevant code incorrectly assumes that the length fits into the
        // field.
        let ip_header_len = match s.local_endpoint().unwrap().addr {
            #[cfg(feature = "proto-ipv4")]
            IpAddress::Ipv4(_) => {
                assert!(MAX_SEGMENTABLE_SIZE > usize::from(u16::MAX));
                wire::IPV4_HEADER_LEN
            }
            #[cfg(feature = "proto-ipv6")]
            IpAddress::Ipv6(_) => {
                assert!(MAX_SEGMENTABLE_SIZE - wire::IPV6_HEADER_LEN > usize::from(u16::MAX));
                wire::IPV6_HEADER_LEN
            }
        };
        let payload = vec![0; MAX_SEGMENTABLE_SIZE - ip_header_len - TCP_HEADER_LEN];
        assert!(
            payload.len() > usize::from(BASE_MSS),
            "the payload is not large enough to require segmentation!"
        );

        recv!(
            s,
            [
                TcpRepr {
                    seq_number: LOCAL_SEQ + 1,
                    ack_number: Some(REMOTE_SEQ + 1),
                    payload: payload.as_slice(),
                    ..RECV_TEMPL
                },
                TcpRepr {
                    seq_number: LOCAL_SEQ + payload.len() + 1,
                    ack_number: Some(REMOTE_SEQ + 1),
                    payload: payload.as_slice(),
                    ..RECV_TEMPL
                }
            ]
        );
    }

    #[test]
    fn test_recv_out_of_recv_win() {
        let mut s = socket_established();
        s.set_ack_delay(Some(ACK_DELAY_DEFAULT));
        s.remote_mss = 32;

        // No ACKs are sent due to the ACK delay.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Psh,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[0; 32],
                ..SEND_TEMPL
            }
        );
        recv_nothing!(s);

        // RMSS+1 bytes of data has been received, so ACK is sent without delay.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Psh,
                seq_number: REMOTE_SEQ + 33,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[0; 1],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 34),
                window_len: 31,
                ..RECV_TEMPL
            })
        );

        // This frees up a byte in the receive buffer. However, the remote shouldn't be aware of
        // this since no ACKs are sent.
        s.recv_slice(&mut [0; 1]).unwrap();
        recv_nothing!(s);

        // Now, if the remote wants to send one byte outside of the receive window that we
        // previously advertised, it should not succeed.
        send!(
            s,
            TcpRepr {
                control: TcpControl::Psh,
                seq_number: REMOTE_SEQ + 34,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[0; 32],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 65),
                window_len: 1, // The last byte isn't accepted.
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_close_wait_no_window_update() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[1, 2, 3, 4],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::CloseWait);

        // we ack the FIN, with the reduced window size.
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 6),
                window_len: 60,
                ..RECV_TEMPL
            })
        );

        let rx_buf = &mut [0; 32];
        assert_eq!(s.recv_slice(rx_buf), Ok(4));

        // check that we do NOT send a window update even if it has changed.
        recv_nothing!(s);
    }

    #[test]
    fn test_time_wait_no_window_update() {
        let mut s = socket_fin_wait_2();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 2),
                payload: &[1, 2, 3, 4],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);

        // we ack the FIN, with the reduced window size.
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 2,
                ack_number: Some(REMOTE_SEQ + 6),
                window_len: 60,
                ..RECV_TEMPL
            })
        );

        let rx_buf = &mut [0; 32];
        assert_eq!(s.recv_slice(rx_buf), Ok(4));

        // check that we do NOT send a window update even if it has changed.
        recv_nothing!(s);
    }

    // =========================================================================================//
    // Tests for flow control.
    // =========================================================================================//

    #[test]
    fn test_psh_transmit() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef").unwrap();
        s.send_slice(b"123456").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"123456"[..],
            ..RECV_TEMPL
        }), exact);
    }

    #[test]
    fn test_psh_receive() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Psh,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_zero_window_ack() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"123456"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_zero_window_ack_not_rate_limited() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"123456"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            })
        );
        // The remote retransmits into the zero window again within a second,
        // e.g. because the ACK above was lost. The ACK must not be withheld by
        // challenge ACK rate limiting: it is the remote's only way to learn
        // the window state, and a data segment cannot cause an ACK loop.
        send!(
            s,
            time 100,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"123456"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_zero_window_fin() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();
        s.ack_delay = None;

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            }]
        );

        // Even though the sequence space for the FIN itself is outside the window,
        // it is not data, so FIN must be accepted when window full.
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[],
                control: TcpControl::Fin,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::CloseWait);
        assert_eq!(s.last_scaled_window(), Some(0));

        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 7),
                window_len: 0,
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_zero_window_ack_on_window_growth() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            }]
        );
        recv_nothing!(s, time 0);
        s.recv(|buffer| {
            assert_eq!(&buffer[..3], b"abc");
            (3, ())
        })
        .unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 6),
            window_len: 3,
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);
        s.recv(|buffer| {
            assert_eq!(buffer, b"def");
            (buffer.len(), ())
        })
        .unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 6),
            window_len: 6,
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_window_update_with_delay_ack() {
        let mut s = socket_established_with_buffer_sizes(6, 6);
        s.ack_delay = Some(Duration::from_millis(10));

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );

        recv_nothing!(s, time 5);

        s.recv(|buffer| {
            assert_eq!(&buffer[..2], b"ab");
            (2, ())
        })
        .unwrap();
        recv!(
            s,
            time 5,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 2,
                ..RECV_TEMPL
            })
        );

        s.recv(|buffer| {
            assert_eq!(&buffer[..1], b"c");
            (1, ())
        })
        .unwrap();
        recv_nothing!(s, time 5);

        s.recv(|buffer| {
            assert_eq!(&buffer[..1], b"d");
            (1, ())
        })
        .unwrap();
        recv!(
            s,
            time 5,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 4,
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_fill_peer_window() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef123456!@#$%^").unwrap();
        recv!(
            s,
            [
                TcpRepr {
                    seq_number: LOCAL_SEQ + 1,
                    ack_number: Some(REMOTE_SEQ + 1),
                    payload: &b"abcdef"[..],
                    ..RECV_TEMPL
                },
                TcpRepr {
                    seq_number: LOCAL_SEQ + 1 + 6,
                    ack_number: Some(REMOTE_SEQ + 1),
                    payload: &b"123456"[..],
                    ..RECV_TEMPL
                },
                TcpRepr {
                    seq_number: LOCAL_SEQ + 1 + 6 + 6,
                    ack_number: Some(REMOTE_SEQ + 1),
                    payload: &b"!@#$%^"[..],
                    ..RECV_TEMPL
                }
            ]
        );
    }

    #[test]
    fn test_announce_window_after_read() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                window_len: 3,
                ..RECV_TEMPL
            }]
        );
        // Test that `dispatch` updates `remote_last_win`
        assert_eq!(s.remote_last_win, s.rx_buffer.window() as u16);
        s.recv(|buffer| (buffer.len(), ())).unwrap();
        assert!(s.window_to_update());
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                window_len: 6,
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.remote_last_win, s.rx_buffer.window() as u16);
        // Provoke immediate ACK to test that `process` updates `remote_last_win`
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"def"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                window_len: 6,
                ..RECV_TEMPL
            })
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 3,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 9),
                window_len: 0,
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.remote_last_win, s.rx_buffer.window() as u16);
        s.recv(|buffer| (buffer.len(), ())).unwrap();
        assert!(s.window_to_update());
    }

    // =========================================================================================//
    // Tests for zero-window probes.
    // =========================================================================================//

    #[test]
    fn test_zero_window_probe_enter_on_win_update() {
        let mut s = socket_established();

        assert!(!s.timer.is_zero_window_probe());

        s.send_slice(b"abcdef123456!@#$%^").unwrap();

        assert!(!s.timer.is_zero_window_probe());

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        assert!(s.timer.is_zero_window_probe());
    }

    #[test]
    fn test_zero_window_probe_enter_on_send() {
        let mut s = socket_established();

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        assert!(!s.timer.is_zero_window_probe());

        s.send_slice(b"abcdef123456!@#$%^").unwrap();

        assert!(s.timer.is_zero_window_probe());
    }

    #[test]
    fn test_zero_window_probe_exit() {
        let mut s = socket_established();

        s.send_slice(b"abcdef123456!@#$%^").unwrap();

        assert!(!s.timer.is_zero_window_probe());

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        assert!(s.timer.is_zero_window_probe());

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 6,
                ..SEND_TEMPL
            }
        );

        assert!(!s.timer.is_zero_window_probe());
    }

    #[test]
    fn test_zero_window_probe_exit_ack() {
        let mut s = socket_established();

        s.send_slice(b"abcdef123456!@#$%^").unwrap();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        recv!(
            s,
            time 1000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );

        send!(
            s,
            time 1010,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 2),
                window_len: 6,
                ..SEND_TEMPL
            }
        );

        recv!(
            s,
            time 1010,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 2,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"bcdef1"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    #[cfg(feature = "socket-tcp-reno")]
    fn test_zero_window_probe_not_capped_by_cwnd() {
        let mut s = socket_established_with_buffer_sizes(8192, 64);
        s.set_congestion_control(CongestionControl::Reno);
        s.remote_win_len = 65535;
        s.remote_mss = 1024;

        let data = [b'x'; 4096];
        s.send_slice(&data[..]).unwrap();

        // Reno's initial cwnd is 2048: two segments fill the congestion window
        // exactly, leaving cwnd_remaining() == 0.
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 1024,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1024],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 0);

        // The remote closes its window without acknowledging anything new, so
        // no congestion window space is freed either.
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 0,
            ..SEND_TEMPL
        });

        // Arm the probe timer. (Set directly because the ACK above carries no
        // new data; in real traffic this state is reached e.g. when the
        // controller shrinks cwnd below the flight size while probing.)
        s.timer
            .set_for_zero_window_probe(Instant::from_millis(10), Duration::from_millis(100));

        // The probe must carry 1 byte of data past the window edge even though
        // the congestion window is exhausted: an empty probe occupies no
        // sequence space and elicits no reply, so the connection would stall
        // if the remote's window update got lost.
        recv!(s, time 110, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1 + 2048,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &data[..1],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_zero_window_probe_backoff_nack_reply() {
        let mut s = socket_established();
        s.send_slice(b"abcdef123456!@#$%^").unwrap();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        recv_nothing!(s, time 999);
        recv!(
            s,
            time 1000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            time 1100,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        recv_nothing!(s, time 2999);
        recv!(
            s,
            time 3000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            time 3100,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        recv_nothing!(s, time 6999);
        recv!(
            s,
            time 7000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_zero_window_probe_backoff_no_reply() {
        let mut s = socket_established();
        s.send_slice(b"abcdef123456!@#$%^").unwrap();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        recv_nothing!(s, time 999);
        recv!(
            s,
            time 1000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );

        recv_nothing!(s, time 2999);
        recv!(
            s,
            time 3000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_zero_window_probe_shift() {
        let mut s = socket_established();

        s.send_slice(b"abcdef123456!@#$%^").unwrap();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        recv_nothing!(s, time 999);
        recv!(
            s,
            time 1000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );

        recv_nothing!(s, time 2999);
        recv!(
            s,
            time 3000,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"a"[..],
                ..RECV_TEMPL
            }]
        );

        // ack the ZWP byte, but still advertise zero window.
        // this should restart the ZWP timer.
        send!(
            s,
            time 3100,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 2),
                window_len: 0,
                ..SEND_TEMPL
            }
        );

        // ZWP should be sent at 3100+1000 = 4100
        recv_nothing!(s, time 4099);
        recv!(
            s,
            time 4100,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 2,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"b"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_zero_window_reopens_inflight_data() {
        let mut s = socket_established();
        s.remote_mss = 6;

        s.send_slice(b"abcdef012345").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);

        // Acknowledge the first packet but set the window to zero.
        send!(s, time 100, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 0,
            ..SEND_TEMPL
        });
        // Retransmit timer is armed (RFC 6298 (5.3)).
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(1100))
        );

        recv_nothing!(s, time 1099);
        // Retransmit timer fires but the window is closed so nothing is received.
        recv_nothing!(s, time 1100);
        // Zero-window probe timer is armed (RFC 9293 §3.8.6.1)
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(3100))
        );

        // Reopen the window.
        send!(s, time 2000, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            window_len: 64,
            ..SEND_TEMPL
        });

        // The window is reopened, so the in-flight data is resent immediately.
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Now);
        recv!(s, time 2000, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // Retransmit timer is armed.
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(4000))
        );
    }

    #[test]
    fn test_zero_window_probe_after_rto() {
        let mut s = socket_established();

        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);

        // Retransmit timer is armed.
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(1000))
        );

        // Close the window, no ack.
        send!(s, time 600, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 0,
            ..SEND_TEMPL
        });
        // Retransmit timer is untouched as nothing was Ack'ed.
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(1000))
        );

        recv_nothing!(s, time 999);
        // Timer expires, but window is closed.
        recv_nothing!(s, time 1000);

        // Expect a zero-window probe to be scheduled.
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(3000))
        );

        // Per RFC 9293 §3.8.6.1 we expect a 1 byte probe to be sent.
        recv!(s, time 3000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"a"[..],
            ..RECV_TEMPL
        }), exact);
        // Exponential backoff of the zero-window probe timer.
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(7000))
        );
        recv!(s, time 7000, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"a"[..],
            ..RECV_TEMPL
        }), exact);

        // Open the window.
        send!(s, time 8000, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            window_len: 64,
            ..SEND_TEMPL
        });

        // Data is resent as the window is now open.
        recv!(s, time 8000, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // The retransmit timer is armed again.
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(10000))
        );
    }

    // =========================================================================================//
    // Tests for timeouts.
    // =========================================================================================//

    #[test]
    fn test_listen_timeout() {
        let mut s = socket_listen();
        s.set_timeout(Some(Duration::from_millis(100)));
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Ingress);
    }

    #[test]
    fn test_connect_timeout() {
        let mut s = socket();
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        s.set_timeout(Some(Duration::from_millis(100)));
        recv!(s, time 150, Ok(TcpRepr {
            control:    TcpControl::Syn,
            seq_number: LOCAL_SEQ,
            ack_number: None,
            max_seg_size: Some(BASE_MSS),
            window_scale: Some(0),
            sack_permitted: true,
            ..RECV_TEMPL
        }));
        assert_eq!(s.state, State::SynSent);
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(250))
        );
        recv!(s, time 250, Ok(TcpRepr {
            control:    TcpControl::Rst,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(TcpSeqNumber(0)),
            window_scale: None,
            ..RECV_TEMPL
        }));
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_established_timeout() {
        let mut s = socket_established();
        s.set_timeout(Some(Duration::from_millis(2000)));
        recv_nothing!(s, time 250);
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(2250))
        );
        s.send_slice(b"abcdef").unwrap();
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Now);
        recv!(s, time 255, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(1255))
        );
        recv!(s, time 1255, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }));
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(2255))
        );
        recv!(s, time 2255, Ok(TcpRepr {
            control:    TcpControl::Rst,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
        assert_eq!(s.state, State::Closed);
    }

    /// cmux patch: what the socket sends at `ms`, as (seq, payload length,
    /// control), every segment it has.
    fn sent_at(s: &mut TestSocket, ms: i64) -> Vec<(TcpSeqNumber, usize, TcpControl)> {
        s.cx.set_now(Instant::from_millis(ms));
        let mut out = Vec::new();
        while out.len() < 64 {
            let mut got = None;
            let _ = s.socket.dispatch(&mut s.cx, |_, _, (_, repr)| {
                got = Some((
                    repr.seq_number,
                    repr.payload.len(),
                    repr.control.quash_psh(),
                ));
                Ok::<(), ()>(())
            });
            match got {
                Some(segment) => out.push(segment),
                None => break,
            }
        }
        out
    }

    /// cmux patch: the user timeout (60 s, the link's) counts from the last
    /// segment the remote sent, so a transfer it keeps acknowledging for
    /// longer than that is never aborted, and one it stops acknowledging is
    /// aborted exactly 60 s after the first unacknowledged send.
    #[test]
    fn test_timeout_is_not_a_cap_on_an_acked_transfer() {
        let mut s = socket_established();
        s.set_timeout(Some(Duration::from_secs(60)));
        let mut acked = 0;
        for round in 0..15 {
            let at = 1_000 + round * 10_000;
            s.send_slice(b"abcdef").unwrap();
            let sent = sent_at(&mut s, at);
            assert_eq!(sent, vec![(LOCAL_SEQ + 1 + acked, 6, TcpControl::None)]);
            acked += 6;
            send!(s, time at + 50, TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + acked),
                ..SEND_TEMPL
            });
            assert_eq!(s.send_queue(), 0);
            assert_eq!(
                s.state,
                State::Established,
                "aborted at {at} ms with bytes acked"
            );
        }
        // 141 s of acknowledged transfer. Now the remote goes silent.
        let start = 160_000;
        s.send_slice(b"abcdef").unwrap();
        for at in (start..start + 60_000)
            .step_by(1_000)
            .chain([start + 59_999])
        {
            let sent = sent_at(&mut s, at);
            assert!(
                sent.iter()
                    .all(|(_, _, control)| *control != TcpControl::Rst)
            );
            assert_eq!(s.state, State::Established, "aborted early, at {at} ms");
        }
        let sent = sent_at(&mut s, start + 60_000);
        assert_eq!(sent, vec![(LOCAL_SEQ + 1 + acked + 6, 0, TcpControl::Rst)]);
        assert_eq!(s.state, State::Closed);
    }

    /// cmux patch: with our receive window closed, the remote's ACKs of our
    /// data ride on segments past that window (its own data). Their data is
    /// dropped and their ACK still counts, for the send queue and for the
    /// user timeout: past 60 s the connection lives while they acknowledge,
    /// and is aborted 60 s after they stop.
    #[test]
    fn test_timeout_counts_acks_past_a_zero_window() {
        let mut s = socket_established_with_buffer_sizes(64, 6);
        s.set_timeout(Some(Duration::from_secs(60)));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            }
        );
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            }]
        );
        let mut acked = 0;
        for round in 0..15 {
            let at = 1_000 + round * 10_000;
            s.send_slice(b"abcdef").unwrap();
            let sent = sent_at(&mut s, at);
            assert_eq!(sent, vec![(LOCAL_SEQ + 1 + acked, 6, TcpControl::None)]);
            acked += 6;
            // The remote's next data, past our closed window, acknowledges ours:
            // its data is dropped (the reply still advertises no window), its
            // ACK is taken.
            send!(s, time at + 50, TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1 + acked),
                payload: &b"123456"[..],
                ..SEND_TEMPL
            }, Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1 + acked,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 0,
                ..RECV_TEMPL
            }));
            assert_eq!(s.send_queue(), 0, "the ACK past the window was not taken");
            assert_eq!(s.recv_queue(), 6);
            assert_eq!(
                s.state,
                State::Established,
                "aborted at {at} ms with bytes acked"
            );
        }
        let start = 160_000;
        s.send_slice(b"abcdef").unwrap();
        for at in (start..start + 60_000)
            .step_by(1_000)
            .chain([start + 59_999])
        {
            let sent = sent_at(&mut s, at);
            assert!(
                sent.iter()
                    .all(|(_, _, control)| *control != TcpControl::Rst)
            );
            assert_eq!(s.state, State::Established, "aborted early, at {at} ms");
        }
        let sent = sent_at(&mut s, start + 60_000);
        assert_eq!(sent, vec![(LOCAL_SEQ + 1 + acked + 6, 0, TcpControl::Rst)]);
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_established_keep_alive_timeout() {
        let mut s = socket_established();
        s.set_keep_alive(Some(Duration::from_millis(50)));
        s.set_timeout(Some(Duration::from_millis(100)));
        recv!(s, time 100, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 100);
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(150))
        );
        send!(s, time 105, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(155))
        );
        recv!(s, time 155, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 155);
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(205))
        );
        recv_nothing!(s, time 200);
        recv!(s, time 205, Ok(TcpRepr {
            control:    TcpControl::Rst,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 205);
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_fin_wait_1_timeout() {
        let mut s = socket_fin_wait_1();
        s.set_timeout(Some(Duration::from_millis(1000)));
        recv!(s, time 100, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
        recv!(s, time 1100, Ok(TcpRepr {
            control:    TcpControl::Rst,
            seq_number: LOCAL_SEQ + 1 + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_last_ack_timeout() {
        let mut s = socket_last_ack();
        s.set_timeout(Some(Duration::from_millis(1000)));
        recv!(s, time 100, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 1),
            ..RECV_TEMPL
        }));
        recv!(s, time 1100, Ok(TcpRepr {
            control:    TcpControl::Rst,
            seq_number: LOCAL_SEQ + 1 + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 1),
            ..RECV_TEMPL
        }));
        assert_eq!(s.state, State::Closed);
    }

    #[test]
    fn test_closed_timeout() {
        let mut s = socket_established();
        s.set_timeout(Some(Duration::from_millis(200)));
        s.remote_last_ts = Some(Instant::from_millis(100));
        s.abort();
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Now);
        recv!(s, time 100, Ok(TcpRepr {
            control:    TcpControl::Rst,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Ingress);
    }

    // =========================================================================================//
    // Tests for keep-alive.
    // =========================================================================================//

    #[test]
    fn test_responds_to_keep_alive() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
    }

    // cmux patch: the remote's keep-alive counts for the timeout and defers
    // our own probe past its next one.
    #[test]
    fn test_remote_keep_alive_defers_ours_and_counts_as_heard() {
        let mut s = socket_established();
        // The passive side: it listened.
        s.listen_endpoint = LISTEN_END;
        s.set_keep_alive(Some(Duration::from_millis(100)));
        s.set_timeout(Some(Duration::from_millis(400)));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));
        send!(s, time 50, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(150))
        );
        // The remote probes first: it gets its ACK, and ours waits 125 ms.
        send!(
            s,
            time 140,
            TcpRepr {
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"\x00"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(265))
        );
        recv_nothing!(s, time 260);
        assert_eq!(s.remote_last_ts, Some(Instant::from_millis(140)));
        // Silent past it: our probe goes out as before.
        recv!(s, time 265, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));
    }

    // cmux patch: probes that crossed. The ACK to ours, arriving after the
    // remote's probe deferred our next one, does not pull it back.
    #[test]
    fn test_remote_keep_alive_deferral_survives_a_crossing_ack() {
        let mut s = socket_established();
        s.listen_endpoint = LISTEN_END;
        s.set_keep_alive(Some(Duration::from_millis(100)));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));
        send!(
            s,
            time 5,
            TcpRepr {
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"\x00"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(130))
        );
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(130))
        );
    }

    // cmux patch: the active side counts the remote's keep-alive but keeps
    // its own beat, so probes that cross do not defer both sides alike.
    #[test]
    fn test_remote_keep_alive_leaves_the_active_sides_beat() {
        let mut s = socket_established();
        s.set_keep_alive(Some(Duration::from_millis(100)));
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));
        send!(
            s,
            time 60,
            TcpRepr {
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"\x00"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        assert_eq!(s.remote_last_ts, Some(Instant::from_millis(60)));
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(100))
        );
    }

    #[test]
    fn test_sends_keep_alive() {
        let mut s = socket_established();
        s.set_keep_alive(Some(Duration::from_millis(100)));

        // drain the forced keep-alive packet
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Now);
        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));

        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(100))
        );
        recv_nothing!(s, time 95);
        recv!(s, time 100, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));

        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(200))
        );
        recv_nothing!(s, time 195);
        recv!(s, time 200, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));

        send!(s, time 250, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            ..SEND_TEMPL
        });
        assert_eq!(
            s.socket.poll_at(&mut s.cx),
            PollAt::Time(Instant::from_millis(350))
        );
        recv_nothing!(s, time 345);
        recv!(s, time 350, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"\x00"[..],
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_disable_keep_alive() {
        let mut s = socket_established();

        s.set_keep_alive(Some(Duration::from_millis(100)));

        recv!(s, time 0, Ok(TcpRepr {
            seq_number: LOCAL_SEQ,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &[0],
            ..RECV_TEMPL
        }));

        s.set_keep_alive(None);

        recv_nothing!(s, time 100);
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Ingress);
    }

    // =========================================================================================//
    // Tests for time-to-live configuration.
    // =========================================================================================//

    #[test]
    fn test_set_hop_limit() {
        let mut s = socket_syn_received();

        s.set_hop_limit(Some(0x2a));
        assert_eq!(
            s.socket.dispatch(&mut s.cx, |_, _, (ip_repr, _)| {
                assert_eq!(ip_repr.hop_limit(), 0x2a);
                Ok::<_, ()>(())
            }),
            Ok(())
        );

        // assert that user-configurable settings are kept,
        // see https://github.com/smoltcp-rs/smoltcp/issues/601.
        s.reset();
        assert_eq!(s.hop_limit(), Some(0x2a));
    }

    #[test]
    #[should_panic(expected = "the time-to-live value of a packet must not be zero")]
    fn test_set_hop_limit_zero() {
        let mut s = socket_syn_received();
        s.set_hop_limit(Some(0));
    }

    // =========================================================================================//
    // Tests for reassembly.
    // =========================================================================================//

    #[test]
    fn test_out_of_order() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 3,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"def"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                ..RECV_TEMPL
            })
        );
        s.recv(|buffer| {
            assert_eq!(buffer, b"");
            (buffer.len(), ())
        })
        .unwrap();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abcdef"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 6),
                window_len: 58,
                ..RECV_TEMPL
            })
        );
        s.recv(|buffer| {
            assert_eq!(buffer, b"abcdef");
            (buffer.len(), ())
        })
        .unwrap();
    }

    #[test]
    fn test_buffer_wraparound_rx() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        s.recv(|buffer| {
            assert_eq!(buffer, b"abc");
            (buffer.len(), ())
        })
        .unwrap();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 3,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"defghi"[..],
                ..SEND_TEMPL
            }
        );
        let mut data = [0; 6];
        assert_eq!(s.recv_slice(&mut data[..]), Ok(6));
        assert_eq!(data, &b"defghi"[..]);
    }

    #[test]
    fn test_buffer_wraparound_tx() {
        let mut s = socket_established();
        s.set_nagle_enabled(false);

        s.tx_buffer = SocketBuffer::new(vec![b'.'; 9]);
        assert_eq!(s.send_slice(b"xxxyyy"), Ok(6));
        assert_eq!(s.tx_buffer.dequeue_many(3), &b"xxx"[..]);
        assert_eq!(s.tx_buffer.len(), 3);

        // "abcdef" not contiguous in tx buffer
        assert_eq!(s.send_slice(b"abcdef"), Ok(6));
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"yyyabc"[..],
                ..RECV_TEMPL
            })
        );
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"def"[..],
                ..RECV_TEMPL
            })
        );
    }

    // =========================================================================================//
    // Tests for graceful vs ungraceful rx close
    // =========================================================================================//

    #[test]
    fn test_rx_close_fin() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        assert_eq!(s.recv(|_| (0, ())), Err(RecvError::Finished));
    }

    #[test]
    fn test_rx_close_fin_in_fin_wait_1() {
        let mut s = socket_fin_wait_1();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Closing);
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        assert_eq!(s.recv(|_| (0, ())), Err(RecvError::Finished));
    }

    #[test]
    fn test_rx_close_fin_in_fin_wait_2() {
        let mut s = socket_fin_wait_2();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::TimeWait);
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        assert_eq!(s.recv(|_| (0, ())), Err(RecvError::Finished));
    }

    #[test]
    fn test_rx_close_fin_with_hole() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Fin,
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"ghi"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                window_len: 61,
                ..RECV_TEMPL
            })
        );
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        s.recv(|data| {
            assert_eq!(data, b"");
            (0, ())
        })
        .unwrap();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1 + 9,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        // Error must be `Illegal` even if we've received a FIN,
        // because we are missing data.
        assert_eq!(s.recv(|_| (0, ())), Err(RecvError::InvalidState));
    }

    #[test]
    fn test_rx_close_rst() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1 + 3,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        assert_eq!(s.recv(|_| (0, ())), Err(RecvError::InvalidState));
    }

    #[test]
    fn test_rx_close_rst_with_hole() {
        let mut s = socket_established();
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + 6,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"ghi"[..],
                ..SEND_TEMPL
            },
            Some(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                window_len: 61,
                ..RECV_TEMPL
            })
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1 + 9,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();
        assert_eq!(s.recv(|_| (0, ())), Err(RecvError::InvalidState));
    }

    // =========================================================================================//
    // Tests for delayed ACK
    // =========================================================================================//

    #[test]
    fn test_delayed_ack() {
        let mut s = socket_established();
        s.set_ack_delay(Some(ACK_DELAY_DEFAULT));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );

        // No ACK is immediately sent.
        recv_nothing!(s);

        // After 10ms, it is sent.
        recv!(s, time 11, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 3),
            window_len: 61,
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_delayed_ack_win() {
        let mut s = socket_established();
        s.set_ack_delay(Some(ACK_DELAY_DEFAULT));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );

        // Reading the data off the buffer should cause a window update.
        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();

        // However, no ACK or window update is immediately sent.
        recv_nothing!(s);

        // After 10ms, it is sent.
        recv!(s, time 11, Ok(TcpRepr {
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1 + 3),
            ..RECV_TEMPL
        }));
    }

    #[test]
    fn test_delayed_ack_reply() {
        let mut s = socket_established();
        s.set_ack_delay(Some(ACK_DELAY_DEFAULT));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"abc"[..],
                ..SEND_TEMPL
            }
        );

        s.recv(|data| {
            assert_eq!(data, b"abc");
            (3, ())
        })
        .unwrap();

        s.send_slice(&b"xyz"[..]).unwrap();

        // Writing data to the socket causes ACK to not be delayed,
        // because it is immediately sent with the data.
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + 3),
                payload: &b"xyz"[..],
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_delayed_ack_every_rmss() {
        let mut s = socket_established_with_buffer_sizes(DEFAULT_MSS * 2, DEFAULT_MSS * 2);
        s.set_ack_delay(Some(ACK_DELAY_DEFAULT));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[0; DEFAULT_MSS - 1],
                ..SEND_TEMPL
            }
        );

        // No ACK is immediately sent.
        recv_nothing!(s);

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + (DEFAULT_MSS - 1),
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"a"[..],
                ..SEND_TEMPL
            }
        );

        // No ACK is immediately sent.
        recv_nothing!(s);

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + DEFAULT_MSS,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"a"[..],
                ..SEND_TEMPL
            }
        );

        // RMSS+1 bytes of data has been received, so ACK is sent without delay.
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + (DEFAULT_MSS + 1)),
                window_len: (DEFAULT_MSS - 1) as u16,
                ..RECV_TEMPL
            })
        );
    }

    #[test]
    fn test_delayed_ack_every_rmss_or_more() {
        let mut s = socket_established_with_buffer_sizes(DEFAULT_MSS * 2, DEFAULT_MSS * 2);
        s.set_ack_delay(Some(ACK_DELAY_DEFAULT));
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &[0; DEFAULT_MSS],
                ..SEND_TEMPL
            }
        );

        // No ACK is immediately sent.
        recv_nothing!(s);

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + DEFAULT_MSS,
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"a"[..],
                ..SEND_TEMPL
            }
        );

        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1 + (DEFAULT_MSS + 1),
                ack_number: Some(LOCAL_SEQ + 1),
                payload: &b"b"[..],
                ..SEND_TEMPL
            }
        );

        // RMSS+2 bytes of data has been received, so ACK is sent without delay.
        recv!(
            s,
            Ok(TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1 + (DEFAULT_MSS + 2)),
                window_len: (DEFAULT_MSS - 2) as u16,
                ..RECV_TEMPL
            })
        );
    }

    // =========================================================================================//
    // Tests for Nagle's Algorithm
    // =========================================================================================//

    #[test]
    fn test_nagle() {
        let mut s = socket_established();
        s.remote_mss = 6;

        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                ..RECV_TEMPL
            }]
        );

        // If there's data in flight, full segments get sent.
        s.send_slice(b"foobar").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"foobar"[..],
                ..RECV_TEMPL
            }]
        );

        s.send_slice(b"aaabbbccc").unwrap();
        // If there's data in flight, not-full segments don't get sent.
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"aaabbb"[..],
                ..RECV_TEMPL
            }]
        );

        // Data gets ACKd, so there's no longer data in flight
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 6 + 6),
                ..SEND_TEMPL
            }
        );

        // Now non-full segment gets sent.
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6 + 6 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"ccc"[..],
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_nagle_works_with_reduced_payload_from_options() {
        const EFFECTIVE_MSS: usize = 64;

        let mut s = socket_established_with_buffer_sizes(256, 64);
        s.set_nagle_enabled(true);
        s.set_tsval_generator(Some(|| 1));
        s.remote_mss = EFFECTIVE_MSS;

        // Send small segment to "arm" Nagle's
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );

        // A full segment (once options are accounted for) should not be delayed and contain 12 bytes less due to timestamp
        s.send_slice(&[0; EFFECTIVE_MSS - 12]).unwrap();
        recv!(
            s,
            time 0,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &[0; EFFECTIVE_MSS - 12],
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_final_packet_in_stream_doesnt_wait_for_nagle() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.send_slice(b"abcdef0").unwrap();
        s.socket.close();

        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"0"[..],
            ..RECV_TEMPL
        }), exact);
    }

    // =========================================================================================//
    // Tests for packet filtering.
    // =========================================================================================//

    #[test]
    fn test_doesnt_accept_wrong_port() {
        let mut s = socket_established();
        s.rx_buffer = SocketBuffer::new(vec![0; 6]);
        s.assembler = Assembler::new();

        let tcp_repr = TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            dst_port: LOCAL_PORT + 1,
            ..SEND_TEMPL
        };
        assert!(!s.socket.accepts(&mut s.cx, &SEND_IP_TEMPL, &tcp_repr));

        let tcp_repr = TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            src_port: REMOTE_PORT + 1,
            ..SEND_TEMPL
        };
        assert!(!s.socket.accepts(&mut s.cx, &SEND_IP_TEMPL, &tcp_repr));
    }

    #[test]
    fn test_doesnt_accept_wrong_ip() {
        let mut s = socket_established();

        let tcp_repr = TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            payload: &b"abcdef"[..],
            ..SEND_TEMPL
        };

        let ip_repr = IpReprIpvX(IpvXRepr {
            src_addr: REMOTE_ADDR,
            dst_addr: LOCAL_ADDR,
            next_header: IpProtocol::Tcp,
            payload_len: tcp_repr.buffer_len(),
            hop_limit: 64,
        });
        assert!(s.socket.accepts(&mut s.cx, &ip_repr, &tcp_repr));

        let ip_repr_wrong_src = IpReprIpvX(IpvXRepr {
            src_addr: OTHER_ADDR,
            dst_addr: LOCAL_ADDR,
            next_header: IpProtocol::Tcp,
            payload_len: tcp_repr.buffer_len(),
            hop_limit: 64,
        });
        assert!(!s.socket.accepts(&mut s.cx, &ip_repr_wrong_src, &tcp_repr));

        let ip_repr_wrong_dst = IpReprIpvX(IpvXRepr {
            src_addr: REMOTE_ADDR,
            dst_addr: OTHER_ADDR,
            next_header: IpProtocol::Tcp,
            payload_len: tcp_repr.buffer_len(),
            hop_limit: 64,
        });
        assert!(!s.socket.accepts(&mut s.cx, &ip_repr_wrong_dst, &tcp_repr));
    }

    // =========================================================================================//
    // Timer tests
    // =========================================================================================//

    #[test]
    fn test_timer_retransmit() {
        const RTO: Duration = Duration::from_millis(100);
        let mut r = Timer::new();
        assert!(!r.should_retransmit(Instant::from_secs(1)));
        r.set_for_retransmit(Instant::from_millis(1000), RTO);
        assert!(!r.should_retransmit(Instant::from_millis(1000)));
        assert!(!r.should_retransmit(Instant::from_millis(1050)));
        assert!(r.should_retransmit(Instant::from_millis(1101)));
        r.set_for_retransmit(Instant::from_millis(1101), RTO);
        assert!(!r.should_retransmit(Instant::from_millis(1101)));
        assert!(!r.should_retransmit(Instant::from_millis(1150)));
        assert!(!r.should_retransmit(Instant::from_millis(1200)));
        assert!(r.should_retransmit(Instant::from_millis(1301)));
        r.set_for_idle(Instant::from_millis(1301), None);
        assert!(!r.should_retransmit(Instant::from_millis(1350)));
    }

    #[test]
    fn test_rtt_estimator() {
        let mut r = RttEstimator::default();

        let rtos = &[
            6000, 5000, 4252, 3692, 3272, 2956, 2720, 2540, 2408, 2308, 2232, 2176, 2132, 2100,
            2076, 2060, 2048, 2036, 2028, 2024, 2020, 2016, 2012, 2012,
        ];

        for &rto in rtos {
            r.sample(2000);
            assert_eq!(r.retransmission_timeout(), Duration::from_millis(rto));
        }
    }

    #[test]
    fn test_rtt_estimator_min_rto() {
        let mut r = RttEstimator {
            min_rto: 10,
            initial_rto: 10,
            ..Default::default()
        };

        // Imitate a sub-millisecond link which samples as 0ms.
        r.sample(0);
        assert_eq!(r.retransmission_timeout(), Duration::from_millis(10));

        // With the RFC floor the same link gets a 1s RTO instead. Terrible.
        r.min_rto = 1000;
        r.sample(0);
        assert_eq!(r.retransmission_timeout(), Duration::from_millis(1000));
    }

    #[test]
    fn test_set_get_rto() {
        let mut s = socket_established();

        assert_eq!(s.min_rto(), Duration::from_millis(1000));
        assert_eq!(s.initial_rto(), Duration::from_millis(1000));

        s.set_min_rto(Duration::from_millis(20));
        s.set_initial_rto(Duration::from_millis(50));
        assert_eq!(s.min_rto(), Duration::from_millis(20));
        assert_eq!(s.initial_rto(), Duration::from_millis(50));

        // It gets the clamps (otherwise u16 is bad idea.)
        s.set_min_rto(Duration::from_millis(0));
        assert_eq!(s.min_rto(), Duration::from_millis(1));
        s.set_min_rto(Duration::from_secs(120));
        assert_eq!(s.min_rto(), Duration::from_millis(60_000));
    }

    #[test]
    fn test_set_min_rto_raises_current_rto() {
        let mut s = socket_established();
        s.set_min_rto(Duration::from_millis(20));

        s.rtte.sample(1);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(20));

        // Raising the floor applies to the connection in progress.
        s.set_min_rto(Duration::from_millis(500));
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(500));
    }

    #[test]
    fn test_set_initial_rto_does_not_undo_backoff() {
        let mut s = socket_established();
        s.set_initial_rto(Duration::from_millis(50));
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(50));

        // Three consecutive timeouts wrap rto_count back to zero, so the guard
        // cannot rely on it alone.
        for _ in 0..3 {
            s.rtte.on_rto();
        }
        assert_eq!(s.rtte.rto_count, 0);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(400));

        // The backed-off RTO must survive; RFC 6298 (5.5) makes the backoff a MUST.
        s.set_initial_rto(Duration::from_millis(50));
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(400));
        assert_eq!(s.initial_rto(), Duration::from_millis(50));
    }

    #[test]
    fn test_rto_config_survives_reset() {
        let mut s = socket_established();
        s.set_min_rto(Duration::from_millis(20));
        s.set_initial_rto(Duration::from_millis(50));
        s.rtte.sample(400);

        // listen() and connect() both go through reset().
        s.reset();

        assert_eq!(s.min_rto(), Duration::from_millis(20));
        assert_eq!(s.initial_rto(), Duration::from_millis(50));
        assert!(!s.rtte.have_measurement);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(50));
    }

    // cmux patch: path changes.

    #[test]
    fn test_path_changed_resends_at_once_without_backoff() {
        let mut s = socket_established();
        s.set_min_rto(Duration::from_millis(200));
        s.rtte.sample(40);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(200));
        s.send_slice(b"abcdef").unwrap();
        let segment = TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        };
        recv!(s, time 0, Ok(segment), exact);
        // The old path ate the send and its first retransmission, which
        // backed the RTO off to 400 ms: the next try would be at 600 ms.
        recv!(s, time 200, Ok(segment), exact);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(400));
        // The tunnel moved to another path at 250 ms: resend now, and the RTO
        // goes back to the estimate's 200 ms.
        s.path_changed();
        recv!(s, time 250, Ok(segment), exact);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(200));
        recv_nothing!(s, time 449);
        recv!(s, time 450, Ok(segment), exact);
    }

    #[cfg(feature = "socket-tcp-bbr")]
    #[test]
    fn test_path_changed_keeps_what_the_route_taught() {
        let mut s = socket_established();
        s.set_congestion_control(CongestionControl::Bbr);
        s.rtte.sample(6);
        let mut now = Instant::from_millis(0);
        for _ in 0..40 {
            now += Duration::from_millis(1);
            let rtte = s.rtte;
            s.congestion_controller
                .inner_mut()
                .on_ack(now, 1200, 12_000, &rtte);
        }
        let window = s.congestion_controller.inner().window();
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 40, Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // A silence ended on the same route (the tunnel heard its peer
        // again): the round trip and the window it learned still hold.
        s.path_changed();
        assert!(s.rtte.have_measurement);
        assert_eq!(s.rtte.latest_sample(), Some(6));
        assert_eq!(s.congestion_controller.inner().window(), window);
        assert!(s.loss_cuts_window());
        assert_eq!(s.path_change_resent, None);
    }

    #[test]
    fn test_route_changed_resends_at_once_and_starts_the_rto_over() {
        let mut s = socket_established();
        s.set_min_rto(Duration::from_millis(200));
        s.set_initial_rto(Duration::from_millis(300));
        s.rtte.sample(40);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(200));
        s.send_slice(b"abcdef").unwrap();
        let segment = TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        };
        recv!(s, time 0, Ok(segment), exact);
        // The old path ate the send and its first retransmission, which
        // backed the RTO off to 400 ms: the next try would be at 600 ms.
        recv!(s, time 200, Ok(segment), exact);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(400));
        // The tunnel moved to another path at 250 ms: resend now, and the RTO
        // is that of a path nothing is known about (1 s), not the backed-off
        // one, not the old path's estimate (40 ms says nothing about the new
        // path's round trip) and not the 300 ms sized for the old path.
        s.route_changed();
        assert!(!s.rtte.have_measurement);
        recv!(s, time 250, Ok(segment), exact);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(1000));
        // A later initial RTO from the caller (still the old path's) does
        // not shorten it.
        s.set_initial_rto(Duration::from_millis(250));
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(1000));
        recv_nothing!(s, time 1249);
        recv!(s, time 1250, Ok(segment), exact);
        // The new path's first measurement takes over.
        s.rtte.sample(300);
        assert!(!s.rtte.unknown_route);
        assert!(s.rtte.retransmission_timeout() >= Duration::from_millis(600));
    }

    /// An initial RTO of a second or more is itself the unknown route's
    /// timeout, so the caller lowering it later (the tunnel does at every
    /// pass, from the old route's round trip) must not drag the timeout
    /// under the floor.
    #[test]
    fn test_route_changed_keeps_its_floor_under_a_long_initial_rto() {
        let mut s = socket_established();
        s.set_initial_rto(Duration::from_millis(1500));
        s.rtte.sample(40);
        s.send_slice(b"abcdef").unwrap();
        let segment = TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        };
        recv!(s, time 0, Ok(segment), exact);
        s.route_changed();
        recv!(s, time 50, Ok(segment), exact);
        assert_eq!(s.retransmission_timeout(), Duration::from_millis(1500));
        s.set_initial_rto(Duration::from_millis(300));
        assert_eq!(s.retransmission_timeout(), Duration::from_millis(1000));
        // Without a route change a caller's shorter initial RTO is taken.
        let mut plain = socket_established();
        plain.set_initial_rto(Duration::from_millis(1500));
        plain.set_initial_rto(Duration::from_millis(300));
        assert_eq!(plain.retransmission_timeout(), Duration::from_millis(300));
    }

    /// An ACK already waiting when the route changes is read before the
    /// resend goes out. It must not put the resend a whole timeout away,
    /// nor leave the change's mark for a later, unrelated timeout.
    #[test]
    fn test_route_changed_resend_survives_an_ack_that_was_waiting() {
        let mut s = socket_established();
        s.set_nagle_enabled(false);
        s.rtte.sample(6);
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        s.send_slice(b"ghijkl").unwrap();
        let second = TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"ghijkl"[..],
            ..RECV_TEMPL
        };
        recv!(s, time 1, Ok(second), exact);
        s.route_changed();
        assert!(s.route_change_retransmit);
        // The ACK of the first segment was in the queue: it is read first.
        send!(s, time 2, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        // The rest is still resent at this poll, not a second later.
        recv!(s, time 2, Ok(second), exact);
        assert!(!s.route_change_retransmit && !s.path_change_retransmit);

        // And an ACK of everything leaves no mark behind.
        s.route_changed();
        assert!(s.route_change_retransmit);
        send!(s, time 3, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 12),
            ..SEND_TEMPL
        });
        assert!(!s.route_change_retransmit && !s.path_change_retransmit);
        // A change with nothing in flight marks nothing either.
        s.path_change_retransmit = true;
        s.route_changed();
        assert!(!s.route_change_retransmit && !s.path_change_retransmit);
    }

    #[test]
    fn test_route_changed_times_no_resend_of_the_old_route() {
        let mut s = socket_established();
        s.rtte.sample(6);
        s.send_slice(b"abcdef").unwrap();
        let segment = TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        };
        recv!(s, time 0, Ok(segment), exact);
        s.route_changed();
        recv!(s, time 100, Ok(segment), exact);
        // The ACK may be for the copy sent at 0 or the one sent at 100: no
        // sample (Karn), so the new route's first estimate is not a guess.
        send!(s, time 110, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        assert!(!s.rtte.have_measurement);
        assert_eq!(s.rtte.latest_sample(), None);
    }

    #[test]
    fn test_route_changed_resend_echoes_cut_no_window() {
        let mut s = socket_established();
        s.rtte.sample(6);
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        assert!(s.loss_cuts_window());
        s.window_before_cut = None;
        s.route_changed();
        // Marked at the change itself: the first ACKs on the new route may
        // show the old route's losses before any resend.
        assert!(!s.loss_cuts_window());
        recv!(s, time 100, Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // Duplicate ACKs for the copies that arrived twice are not a loss on
        // the new route.
        assert!(!s.loss_cuts_window());
        // Once what the old route carried is acknowledged, losses count again.
        send!(s, time 110, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        s.send_slice(b"ghijkl").unwrap();
        recv!(s, time 110, Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"ghijkl"[..],
            ..RECV_TEMPL
        }), exact);
        assert!(s.loss_cuts_window());
    }

    #[test]
    fn test_retransmit_paused_resends_nothing_until_resumed() {
        let mut s = socket_established();
        s.set_min_rto(Duration::from_millis(200));
        s.set_tail_loss_probe(Some(Duration::from_millis(25)));
        s.rtte.sample(40);
        s.send_slice(b"abcdef").unwrap();
        let segment = TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        };
        recv!(s, time 0, Ok(segment), exact);
        // The peer went silent on purpose: no probe, no RTO, and no poll due.
        s.set_retransmit_paused(true);
        for at in [100, 200, 1_000, 10_000, 60_000] {
            recv_nothing!(s, time at);
        }
        assert_eq!(s.socket.poll_at(&mut s.cx), PollAt::Ingress);
        // Back: resent at once, the RTO at the estimate's 200 ms.
        s.set_retransmit_paused(false);
        recv!(s, time 60_100, Ok(segment), exact);
        assert_eq!(s.rtte.retransmission_timeout(), Duration::from_millis(200));
    }

    #[cfg(feature = "socket-tcp-bbr")]
    #[test]
    fn test_route_changed_forgets_the_old_route_in_the_controller() {
        let mut s = socket_established();
        s.set_congestion_control(CongestionControl::Bbr);
        // A 6 ms LAN: ACKs of new data teach BBR its minimum RTT.
        s.rtte.sample(6);
        let mut now = Instant::from_millis(0);
        for _ in 0..40 {
            now += Duration::from_millis(1);
            let rtte = s.rtte;
            s.congestion_controller
                .inner_mut()
                .on_ack(now, 1200, 12_000, &rtte);
        }
        // The route changes with nothing in flight: the controller and the
        // estimator's raw sample are the old route's all the same.
        s.route_changed();
        assert_eq!(s.rtte.latest_sample(), None);
        assert!(!s.rtte.have_measurement);
        // The first ACK on the new route carries no RTT sample yet. Reading
        // the old one made the LAN's 6 ms the new route's minimum again, and
        // startup's cap (a multiple of rate x minimum RTT) held the window on
        // its floor.
        let before = s.congestion_controller.inner().window();
        for _ in 0..40 {
            now += Duration::from_millis(1);
            let rtte = s.rtte;
            s.congestion_controller
                .inner_mut()
                .on_ack(now, 1200, 12_000, &rtte);
        }
        let grown = s.congestion_controller.inner().window();
        assert!(grown >= before + 30 * 1200, "window {before} -> {grown}");
    }

    #[test]
    fn test_path_changed_with_nothing_in_flight_does_nothing() {
        let mut s = socket_established();
        s.path_changed();
        recv_nothing!(s, time 0);
        assert!(!s.path_change_retransmit);
        // All acknowledged: nothing to resend either.
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        send!(s, time 10, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        s.path_changed();
        recv_nothing!(s, time 20);
    }

    // cmux patch: black-hole fallback.

    /// The MSS black-hole fallback lowers to on the test tuple's family.
    fn black_hole_base() -> usize {
        let ip_header_len = match IpAddress::from(REMOTE_ADDR) {
            #[cfg(feature = "proto-ipv4")]
            IpAddress::Ipv4(_) => crate::wire::IPV4_HEADER_LEN,
            #[cfg(feature = "proto-ipv6")]
            IpAddress::Ipv6(_) => crate::wire::IPV6_HEADER_LEN,
        };
        BLACK_HOLE_BASE_MTU - ip_header_len - TCP_HEADER_LEN
    }

    /// An established socket on a 1500 byte interface with 3000 bytes queued,
    /// a peer that takes full segments, no congestion window, no Nagle, and a
    /// 200 ms RTO.
    fn socket_black_hole(enabled: bool) -> TestSocket {
        let mut s = socket_established_with_buffer_sizes(4096, 64);
        s.set_congestion_control(CongestionControl::None);
        s.set_nagle_enabled(false);
        s.set_black_hole_fallback(enabled);
        s.remote_mss = 1460;
        s.local_mss = 1460;
        s.remote_win_len = 4096;
        s.set_min_rto(Duration::from_millis(200));
        s.rtte.sample(40);
        s.send_slice(&[0x5a; 3000]).unwrap();
        s
    }

    /// The payload sizes of every segment the socket sends at `time_ms`.
    fn segment_sizes(s: &mut TestSocket, time_ms: i64) -> Vec<usize> {
        s.cx.set_now(Instant::from_millis(time_ms));
        let mut sizes = Vec::new();
        loop {
            let mut sent = None;
            let _: Result<(), ()> = s.socket.dispatch(&mut s.cx, |_, _, (_, repr)| {
                sent = Some(repr.payload.len());
                Ok(())
            });
            match sent {
                Some(size) => sizes.push(size),
                None => return sizes,
            }
        }
    }

    #[test]
    fn test_black_hole_fallback_lowers_the_mss_after_two_timeouts() {
        let mut s = socket_black_hole(true);
        let full = s.remote_mss;
        let base = black_hole_base();
        assert_eq!(segment_sizes(&mut s, 0), [full, full, 3000 - 2 * full]);
        // The path drops every full segment. The first timeout resends them
        // at full size: one timeout is an ordinary loss.
        assert_eq!(segment_sizes(&mut s, 200), [full, full, 3000 - 2 * full]);
        assert_eq!(s.black_hole_mss(), None);
        // The second, with no ACK between, is a black hole: the resend fits a
        // 1280 byte packet.
        assert_eq!(segment_sizes(&mut s, 600), [base, base, 3000 - 2 * base]);
        assert_eq!(s.black_hole_mss(), Some(base));
        // New data is sent that size too, once the resends are ACKed.
        send!(s, time 650, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 3000),
            window_len: 4096,
            ..SEND_TEMPL
        });
        s.send_slice(&[0x5a; 2000]).unwrap();
        assert_eq!(segment_sizes(&mut s, 650), [base, 2000 - base]);
        send!(s, time 700, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 5000),
            window_len: 4096,
            ..SEND_TEMPL
        });
        // A new path, even with nothing in flight, may carry full segments.
        s.path_changed();
        assert_eq!(s.black_hole_mss(), None);
        s.send_slice(&[0x5a; 2000]).unwrap();
        assert_eq!(segment_sizes(&mut s, 710), [full, 2000 - full]);
    }

    #[test]
    fn test_black_hole_fallback_needs_timeouts_in_a_row() {
        let mut s = socket_black_hole(true);
        let full = s.remote_mss;
        assert_eq!(segment_sizes(&mut s, 0), [full, full, 3000 - 2 * full]);
        assert_eq!(segment_sizes(&mut s, 200), [full, full, 3000 - 2 * full]);
        // An ACK of new data between the timeouts: the path carries full
        // segments, and the run starts over.
        send!(s, time 250, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + full),
            window_len: 4096,
            ..SEND_TEMPL
        });
        let resent = segment_sizes(&mut s, 2000);
        assert_eq!(resent, [full, 3000 - 2 * full]);
        assert_eq!(s.black_hole_mss(), None);
    }

    #[test]
    fn test_black_hole_fallback_ignores_small_segments_and_is_off_by_default() {
        // Timeouts of segments that already fit the base say nothing about
        // the path's MTU.
        let mut s = socket_black_hole(true);
        s.remote_mss = black_hole_base();
        let base = black_hole_base();
        for time in [0, 200, 600, 1400] {
            assert_eq!(segment_sizes(&mut s, time), [base, base, 3000 - 2 * base]);
        }
        assert_eq!(s.black_hole_mss(), None);

        let mut s = socket_black_hole(false);
        let full = s.remote_mss;
        for time in [0, 200, 600, 1400] {
            assert_eq!(segment_sizes(&mut s, time), [full, full, 3000 - 2 * full]);
        }
        assert_eq!(s.black_hole_mss(), None);
    }

    // cmux patch: tail-loss probes.

    /// An established socket that has measured a 40 ms RTT (so its RTO is the
    /// 1 s floor) and probes with a 10 ms delayed-ACK allowance: PTO 90 ms.
    fn socket_probing() -> TestSocket {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.set_tail_loss_probe(Some(Duration::from_millis(10)));
        s.rtte.sample(40);
        s
    }

    #[test]
    fn test_tail_loss_probe_resends_the_head_before_the_rto() {
        let mut s = socket_probing();
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv_nothing!(s, time 89);
        // 2 * 40 + 10 ms: the probe, long before the 1 s RTO.
        recv!(s, time 90, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // One probe only; the RTO keeps its deadline, 1 s after the first send.
        recv_nothing!(s, time 999);
        recv!(s, time 1000, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
    }

    #[test]
    fn test_tail_loss_probe_keeps_the_congestion_window() {
        let mut s = socket_probing();
        #[cfg(feature = "socket-tcp-cubic")]
        s.set_congestion_control(CongestionControl::Cubic);
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        let window = s.congestion_controller.inner().window();
        recv!(s, time 90, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        assert_eq!(s.congestion_controller.inner().window(), window);
    }

    #[test]
    fn test_tail_loss_probe_rearms_on_an_ack_of_new_data() {
        let mut s = socket_probing();
        s.send_slice(b"abcdef012345").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // The probe resends the oldest unacknowledged segment.
        recv!(s, time 90, Ok(TcpRepr {
            control:    TcpControl::None,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // The probe repaired the head: its ACK arms a new probe for the rest.
        send!(s, time 100, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        recv_nothing!(s, time 189);
        recv!(s, time 190, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
        // The RTO armed by the ACK at 100 ms still stands.
        recv_nothing!(s, time 1099);
        recv!(s, time 1100, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1 + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"012345"[..],
            ..RECV_TEMPL
        }), exact);
    }

    /// Six octets sent at 0, probed at 90 ms (the estimate is 40 ms), and
    /// the ACK of all of it at 300 ms.
    fn socket_probed_early() -> TestSocket {
        let mut s = socket_probing();
        s.remote_has_sack = true;
        s.set_sack_recovery(true);
        s.send_slice(b"abcdef").unwrap();
        let segment = Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        });
        recv!(s, time 0, segment, exact);
        recv!(s, time 90, segment, exact);
        send!(s, time 300, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        s
    }

    #[test]
    fn test_an_ack_after_a_probe_is_not_timed() {
        // Karn: the ACK may be the probe's.
        let s = socket_probed_early();
        assert_eq!(s.rtte.srtt, 40);
    }

    #[test]
    fn test_a_probe_reported_as_a_duplicate_restarts_the_rtt_estimate() {
        let mut s = socket_probed_early();
        // The peer had the first copy: the ACK at 300 ms was that copy's.
        let duplicate = Some(((LOCAL_SEQ + 1).0 as u32, (LOCAL_SEQ + 1 + 6).0 as u32));
        send!(s, time 390, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            sack_ranges: [duplicate, None, None],
            ..SEND_TEMPL
        });
        assert_eq!(s.rtte.srtt, 300);
        assert!(s.rtte.retransmission_timeout() >= Duration::from_millis(600));
    }

    #[test]
    fn test_a_duplicate_of_other_data_leaves_the_rtt_estimate() {
        let mut s = socket_probed_early();
        let other = Some(((LOCAL_SEQ + 1 - 6).0 as u32, (LOCAL_SEQ + 1).0 as u32));
        send!(s, time 390, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            sack_ranges: [other, None, None],
            ..SEND_TEMPL
        });
        assert_eq!(s.rtte.srtt, 40);
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_a_timeout_reported_as_a_duplicate_gives_the_window_back() {
        let mut s = socket_established();
        s.set_congestion_control(CongestionControl::Cubic);
        s.remote_mss = 6;
        s.remote_has_sack = true;
        s.set_sack_recovery(true);
        s.rtte.sample(40);
        s.send_slice(b"abcdef").unwrap();
        let segment = Ok(TcpRepr {
            control: TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &b"abcdef"[..],
            ..RECV_TEMPL
        });
        recv!(s, time 0, segment, exact);
        let window = s.congestion_controller.inner().window();
        let rto = s.rtte.retransmission_timeout().total_millis() as i64;
        recv!(s, time rto, segment, exact);
        assert!(s.congestion_controller.inner().window() < window);
        send!(s, time rto + 50, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            ..SEND_TEMPL
        });
        assert!(s.congestion_controller.inner().window() < window);
        let duplicate = Some(((LOCAL_SEQ + 1).0 as u32, (LOCAL_SEQ + 1 + 6).0 as u32));
        send!(s, time rto + 250, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1 + 6),
            sack_ranges: [duplicate, None, None],
            ..SEND_TEMPL
        });
        assert_eq!(s.congestion_controller.inner().window(), window);
        assert_eq!(s.rtte.srtt, rto as u32 + 50);
    }

    #[test]
    fn test_sack_receiver_reports_a_duplicate_segment_first() {
        let mut s = socket_established();
        s.remote_has_sack = true;
        let data = TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(LOCAL_SEQ + 1),
            payload: &b"abcdef"[..],
            ..SEND_TEMPL
        };
        // The first copy is taken (its ACK may be delayed).
        let _ = send(&mut s, Instant::from_millis(0), &data);
        let again = send(&mut s, Instant::from_millis(10), &data).unwrap();
        assert_eq!(again.ack_number, Some(REMOTE_SEQ + 1 + 6));
        let duplicate = Some(((REMOTE_SEQ + 1).0 as u32, (REMOTE_SEQ + 1 + 6).0 as u32));
        assert_eq!(again.sack_ranges, [duplicate, None, None]);
    }

    #[test]
    fn test_tail_loss_probe_turned_off_drops_an_armed_probe() {
        let mut s = socket_probing();
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        assert!(matches!(s.timer, Timer::TailLossProbe { .. }));
        s.set_tail_loss_probe(None);
        recv_nothing!(s, time 90);
        recv_nothing!(s, time 999);
        recv!(s, time 1000, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
    }

    #[test]
    fn test_tail_loss_probe_off_by_default() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.rtte.sample(40);
        assert_eq!(s.tail_loss_probe(), None);
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv_nothing!(s, time 999);
        recv!(s, time 1000, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
    }

    #[test]
    fn test_tail_loss_probe_waits_for_an_rtt_measurement() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.set_tail_loss_probe(Some(Duration::from_millis(10)));
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        // No SRTT yet: only the RTO.
        recv_nothing!(s, time 999);
    }

    #[test]
    fn test_tail_loss_probe_never_beats_a_shorter_rto() {
        let mut s = socket_probing();
        s.set_min_rto(Duration::from_millis(50));
        // A steady 40 ms: rttvar decays until RTO = 40 + 4 * rttvar is under
        // the 90 ms probe, so the RTO alone runs.
        for _ in 0..16 {
            s.rtte.sample(40);
        }
        let rto = s.rtte.retransmission_timeout().total_millis();
        assert!(rto < 90, "rto {rto}");
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        assert!(matches!(s.timer, Timer::Retransmit { .. }));
    }

    #[test]
    fn test_tail_loss_probe_leaves_a_lone_fin_to_the_rto() {
        let mut s = socket_probing();
        s.close();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Fin,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            ..RECV_TEMPL
        }));
        // FIN-WAIT-1 arms no probe.
        assert!(matches!(s.timer, Timer::Retransmit { .. }));
    }

    #[test]
    fn test_tail_loss_probe_floors_srtt_before_the_ack_delay() {
        let mut s = socket_established();
        s.remote_mss = 6;
        s.set_tail_loss_probe(Some(Duration::from_millis(10)));
        // A 2 ms link: max(2 * 2, 10) + 10 = 20 ms, not max(2 * 2 + 10, 10) = 14 ms.
        s.rtte.sample(2);
        s.send_slice(b"abcdef").unwrap();
        recv!(s, time 0, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
        recv_nothing!(s, time 19);
        recv!(s, time 20, Ok(TcpRepr {
            control:    TcpControl::Psh,
            seq_number: LOCAL_SEQ + 1,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"abcdef"[..],
            ..RECV_TEMPL
        }), exact);
    }

    #[test]
    fn test_tail_loss_probe_config_survives_reset() {
        let mut s = socket_probing();
        s.tail_loss_probe_sent = true;
        s.reset();
        assert_eq!(s.tail_loss_probe(), Some(Duration::from_millis(10)));
        assert!(!s.tail_loss_probe_sent);
    }

    // cmux patch: SACK loss recovery.

    const SACK_DATA: &[u8; 36] = b"aaaaaaBBBBBBccccccDDDDDDeeeeeeFFFFFF";

    /// The sequence number of byte `offset` of [`SACK_DATA`].
    fn sack_seq(offset: usize) -> TcpSeqNumber {
        LOCAL_SEQ + 1 + offset
    }

    /// The SACK block for bytes `from..to` of [`SACK_DATA`].
    fn sack_block(from: usize, to: usize) -> Option<(u32, u32)> {
        Some((sack_seq(from).0 as u32, sack_seq(to).0 as u32))
    }

    /// An established socket with SACK recovery on, a peer that permitted
    /// SACK, and [`SACK_DATA`] sent as six 6-byte segments.
    fn socket_sacking() -> TestSocket {
        socket_sacking_with(CongestionControl::None, SACK_DATA.len())
    }

    /// Like [`socket_sacking`], with this controller and the first `len`
    /// bytes of [`SACK_DATA`].
    fn socket_sacking_with(congestion: CongestionControl, len: usize) -> TestSocket {
        let mut s = socket_established();
        s.set_congestion_control(congestion);
        s.remote_mss = 6;
        s.remote_has_sack = true;
        s.set_sack_recovery(true);
        s.send_slice(&SACK_DATA[..len]).unwrap();
        for offset in (0..len).step_by(6) {
            recv!(s, time 0, Ok(TcpRepr {
                seq_number: sack_seq(offset),
                ack_number: Some(REMOTE_SEQ + 1),
                payload:    &SACK_DATA[offset..offset + 6],
                ..RECV_TEMPL
            }));
        }
        recv_nothing!(s, time 0);
        s
    }

    fn sack_ack(acked: usize, blocks: [Option<(u32, u32)>; 3]) -> TcpRepr<'static> {
        TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(sack_seq(acked)),
            sack_ranges: blocks,
            ..SEND_TEMPL
        }
    }

    fn sack_resent(offset: usize) -> Result<TcpRepr<'static>, ()> {
        Ok(TcpRepr {
            seq_number: sack_seq(offset),
            ack_number: Some(REMOTE_SEQ + 1),
            payload: &SACK_DATA[offset..offset + 6],
            ..RECV_TEMPL
        })
    }

    #[test]
    fn test_sack_scoreboard_merges_prunes_and_bounds() {
        let seq = |n: usize| TcpSeqNumber(1000) + n;
        let mut board = SackScoreboard::default();
        board.insert(seq(20), seq(30));
        board.insert(seq(0), seq(10));
        board.insert(seq(10), seq(15)); // touches the first range
        board.insert(seq(25), seq(40)); // overlaps the second
        board.insert(seq(5), seq(5)); // empty: ignored
        assert_eq!(board.ranges(), &[(seq(0), seq(15)), (seq(20), seq(40))]);
        assert_eq!(board.sacked_bytes(), 35);

        board.prune(seq(12));
        assert_eq!(board.ranges(), &[(seq(12), seq(15)), (seq(20), seq(40))]);
        board.prune(seq(20));
        assert_eq!(board.ranges(), &[(seq(20), seq(40))]);

        // A full board forgets its highest ranges, never its lowest.
        let mut board = SackScoreboard::default();
        for i in (0..SACK_SCOREBOARD_LEN + 2).rev() {
            board.insert(seq(i * 10), seq(i * 10 + 5));
        }
        assert_eq!(board.ranges().len(), SACK_SCOREBOARD_LEN);
        assert_eq!(board.ranges()[0], (seq(0), seq(5)));
        let last = (SACK_SCOREBOARD_LEN - 1) * 10;
        assert_eq!(
            board.ranges()[SACK_SCOREBOARD_LEN - 1],
            (seq(last), seq(last + 5))
        );
    }

    #[test]
    fn test_sack_resends_only_the_hole() {
        let mut s = socket_sacking();
        // The second segment was lost; everything after it arrived.
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        recv!(s, time 50, sack_resent(6));
        // Nothing else: the SACKed segments are not resent.
        recv_nothing!(s, time 50);
        // Its ACK ends recovery.
        send!(s, time 100, sack_ack(36, [None, None, None]));
        assert_eq!(s.sack_recovery_point, None);
        assert!(s.sack_scoreboard.is_empty());
    }

    #[test]
    fn test_sack_lost_resend_of_the_head_goes_again_once_later_data_is_sacked() {
        let mut s = socket_sacking_with(CongestionControl::None, 18);
        // The second segment was lost; the third arrived.
        send!(s, time 50, sack_ack(6, [sack_block(12, 18), None, None]));
        recv!(s, time 50, sack_resent(6));
        recv_nothing!(s, time 50);
        // New data goes out after the resend.
        s.send_slice(&SACK_DATA[18..]).unwrap();
        for offset in [18, 24, 30] {
            recv!(s, time 51, Ok(TcpRepr {
                seq_number: sack_seq(offset),
                ack_number: Some(REMOTE_SEQ + 1),
                payload:    &SACK_DATA[offset..offset + 6],
                ..RECV_TEMPL
            }));
        }
        // Two segments sent after the resend arrived: not yet proof.
        send!(s, time 100, sack_ack(6, [sack_block(12, 30), None, None]));
        recv_nothing!(s, time 100);
        // Three did, and the head is still missing: the resend was lost too.
        send!(s, time 101, sack_ack(6, [sack_block(12, 36), None, None]));
        recv!(s, time 101, sack_resent(6));
        recv_nothing!(s, time 101);
        // Once: the same proof does not resend it again.
        send!(s, time 102, sack_ack(6, [sack_block(12, 36), None, None]));
        recv_nothing!(s, time 102);
    }

    #[test]
    fn test_sack_resending_the_head_restarts_the_rto() {
        let mut s = socket_sacking();
        send!(s, time 50, sack_ack(6, [None, None, None]));
        // The SACK blocks arrive late in the RTO; the hole is resent then.
        send!(s, time 400, sack_ack(6, [sack_block(12, 36), None, None]));
        recv!(s, time 400, sack_resent(6));
        let rto = s.rtte.retransmission_timeout();
        assert_eq!(
            s.timer,
            Timer::Retransmit {
                expires_at: Instant::from_millis(400) + rto
            }
        );
    }

    #[test]
    fn test_sack_lost_repair_of_the_head_is_probed_before_the_rto() {
        let mut s = socket_sacking();
        s.set_tail_loss_probe(Some(Duration::from_millis(10)));
        send!(s, time 50, sack_ack(6, [None, None, None]));
        // The blocks arrive before the probe armed at 50 is due, so the
        // resend below is the SACK repair, not the probe.
        send!(s, time 100, sack_ack(6, [sack_block(12, 36), None, None]));
        recv!(s, time 100, sack_resent(6));
        let probe = s.probe_timeout().unwrap();
        let rto = s.rtte.retransmission_timeout();
        assert!(probe < rto);
        assert_eq!(
            s.timer,
            Timer::TailLossProbe {
                expires_at: Instant::from_millis(100) + probe,
                rto_at: Instant::from_millis(100) + rto,
            }
        );
        // The repair was lost: the probe resends it, well before the RTO.
        let at = (Instant::from_millis(100) + probe).total_millis();
        recv_nothing!(s, time at - 1);
        recv!(s, time at, sack_resent(6));
    }

    #[test]
    fn test_sack_resends_several_holes_in_one_round_trip() {
        let mut s = socket_sacking();
        // The second and fourth segments were lost.
        send!(s, time 50, sack_ack(6, [sack_block(12, 18), sack_block(24, 36), None]));
        recv!(s, time 50, sack_resent(6));
        recv!(s, time 50, sack_resent(18));
        recv_nothing!(s, time 50);
        // The first repair arrives: a partial ACK, the second hole already resent.
        send!(s, time 100, sack_ack(18, [sack_block(24, 36), None, None]));
        recv_nothing!(s, time 100);
        assert!(s.sack_recovery_point.is_some());
        send!(s, time 101, sack_ack(36, [None, None, None]));
        assert_eq!(s.sack_recovery_point, None);
    }

    #[test]
    fn test_sack_waits_for_three_segments_above_a_hole() {
        let mut s = socket_sacking();
        // Only one segment above the hole arrived so far, and more are on
        // their way: the hole may just be reordered.
        send!(s, time 50, sack_ack(6, [sack_block(12, 18), None, None]));
        recv_nothing!(s, time 50);
        assert_eq!(s.sack_recovery_point, None);
        // Three segments' worth above it: lost.
        send!(s, time 55, sack_ack(6, [sack_block(12, 30), None, None]));
        recv!(s, time 55, sack_resent(6));
        recv_nothing!(s, time 55);
    }

    #[test]
    fn test_sack_ignored_when_the_peer_did_not_permit_it() {
        let mut s = socket_sacking();
        s.remote_has_sack = false;
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        recv_nothing!(s, time 50);
        assert!(s.sack_scoreboard.is_empty());
    }

    #[test]
    fn test_sack_off_by_default() {
        let mut s = socket_sacking();
        s.set_sack_recovery(false);
        let fresh = socket_established();
        assert!(!fresh.sack_recovery());
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        recv_nothing!(s, time 50);
    }

    #[test]
    fn test_sack_ignores_blocks_outside_the_flight() {
        let mut s = socket_sacking();
        // Below the cumulative ACK, and past what was sent.
        send!(s, time 50, sack_ack(12, [sack_block(0, 6), sack_block(30, 40), None]));
        assert!(s.sack_scoreboard.is_empty());
        recv_nothing!(s, time 50);
    }

    #[test]
    fn test_sack_ignores_a_block_wider_than_half_the_space() {
        let mut s = socket_sacking();
        // Each edge compares as inside the flight, but the block spans more
        // than 2^31 bytes, so it is not a range of data sent.
        let at = |n: u32| (sack_seq(0).0 as u32).wrapping_add(n);
        send!(s, time 50, sack_ack(0, [Some((at(1_500_000_000), at(3_000_000_000))), None, None]));
        assert!(s.sack_scoreboard.is_empty());
        recv_nothing!(s, time 50);
    }

    #[test]
    fn test_sack_three_duplicate_acks_without_blocks_resend_the_head() {
        let mut s = socket_sacking();
        send!(s, time 50, sack_ack(0, [None, None, None]));
        for t in 51..54 {
            send!(s, time t, sack_ack(0, [None, None, None]));
        }
        recv!(s, time 54, sack_resent(0));
        recv_nothing!(s, time 54);
    }

    #[test]
    fn test_sack_route_change_resend_echoes_are_not_duplicate_acks() {
        let mut s = socket_sacking();
        // The route changes with the six segments in flight: all are resent.
        s.route_changed();
        for offset in (0..SACK_DATA.len()).step_by(6) {
            recv!(s, time 10, sack_resent(offset));
        }
        // The peer had them all (the tunnel replayed its datagrams on the
        // new route): one ACK for the lot, then a plain duplicate ACK for
        // each copy the resend delivered again.
        send!(s, time 50, sack_ack(36, [None, None, None]));
        s.send_slice(b"ghijkl").unwrap();
        recv!(s, time 50, Ok(TcpRepr {
            seq_number: sack_seq(36),
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &b"ghijkl"[..],
            ..RECV_TEMPL
        }));
        for t in 51..57 {
            send!(s, time t, sack_ack(36, [None, None, None]));
        }
        assert_eq!(s.local_rx_dup_acks, 0);
        // The new data is not declared lost.
        recv_nothing!(s, time 57);
        assert!(s.sack_recovery_point.is_none());
        // Once the ACK passes what was resent, duplicate ACKs count again.
        send!(s, time 60, sack_ack(42, [None, None, None]));
        assert_eq!(s.path_change_resent, None);
    }

    #[test]
    fn test_sack_scoreboard_dropped_on_rto() {
        let mut s = socket_sacking();
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        recv!(s, time 50, sack_resent(6));
        // The repair is lost too, and the RTO (the 1 s floor, re-armed by the
        // ACK at 50 ms) fires.
        recv_nothing!(s, time 1049);
        recv!(s, time 1050, sack_resent(6));
        assert!(s.sack_scoreboard.is_empty());
        assert_eq!(s.sack_recovery_point, None);
        // Go-back-N from the cumulative ACK, as without SACK.
        recv!(s, time 1050, sack_resent(12));
    }

    #[test]
    fn test_sack_recovery_config_survives_reset() {
        let mut s = socket_sacking();
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        s.reset();
        assert!(s.sack_recovery());
        assert!(s.sack_scoreboard.is_empty());
        assert_eq!(s.sack_recovery_point, None);
    }

    #[test]
    fn test_sack_one_episode_for_holes_found_later() {
        let mut s = socket_sacking();
        // The second segment is lost; three segments above it arrived.
        send!(s, time 50, sack_ack(6, [sack_block(12, 30), None, None]));
        let point = s.sack_recovery_point;
        assert_eq!(point, Some(sack_seq(36)));
        recv!(s, time 50, sack_resent(6));
        // Its repair arrives and the last segment turns out lost too: the same
        // episode, so no second window cut, and the new hole is resent.
        send!(s, time 100, sack_ack(30, [None, None, None]));
        assert_eq!(s.sack_recovery_point, point);
        send!(s, time 101, sack_ack(30, [None, None, None]));
        send!(s, time 102, sack_ack(30, [None, None, None]));
        send!(s, time 103, sack_ack(30, [None, None, None]));
        recv!(s, time 103, sack_resent(30));
        assert_eq!(s.sack_recovery_point, point);
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_sack_threshold_loss_cuts_the_window() {
        let mut s = socket_sacking_with(CongestionControl::Cubic, 36);
        let before = s.congestion_controller.inner().window();
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        assert!(s.congestion_controller.inner().window() < before);
        assert!(s.sack_window_cut);
        recv!(s, time 50, sack_resent(6));
    }

    #[test]
    fn test_sack_early_retransmit_waits_in_a_long_flight() {
        let mut s = socket_sacking();
        // Only the last of six segments arrived: five are missing, more than
        // early retransmit covers. Nothing is resent from the SACK alone.
        send!(s, time 50, sack_ack(0, [sack_block(30, 36), None, None]));
        recv_nothing!(s, time 50);
        assert_eq!(s.sack_recovery_point, None);
    }

    #[test]
    fn test_sack_early_retransmit_waits_for_a_lower_hole() {
        let mut s = socket_sacking();
        // The low hole (three segments, a long way from the tail) is not
        // lost yet, so the high one, a segment before the last, waits too:
        // resending it first would mark the low hole as already resent.
        send!(s, time 50, sack_ack(0, [sack_block(18, 24), sack_block(30, 36), None]));
        recv_nothing!(s, time 50);
        // The high hole's segment arrives late: three segments' worth is now
        // SACKed above the low hole, and it is resent.
        send!(s, time 60, sack_ack(0, [sack_block(18, 36), None, None]));
        recv!(s, time 60, sack_resent(0));
        recv!(s, time 60, sack_resent(6));
        recv!(s, time 60, sack_resent(12));
        recv_nothing!(s, time 60);
    }

    #[test]
    fn test_sack_early_retransmit_covers_a_short_tail() {
        let mut s = socket_sacking();
        // The fifth segment is lost and the sixth arrived: two segments are
        // outstanding from the hole on, so it is resent at once.
        send!(s, time 50, sack_ack(24, [sack_block(30, 36), None, None]));
        recv!(s, time 50, sack_resent(24));
        recv_nothing!(s, time 50);
    }

    /// [`socket_sacking`] with a measured 80 ms RTT and the six segments
    /// first sent 20 ms apart (0, 20, ..., 100 ms), as a typing user would.
    fn socket_racking() -> TestSocket {
        let mut s = socket_sacking();
        s.rtte.have_measurement = true;
        s.rtte.srtt = 80;
        assert_eq!(s.rack.len, 6);
        for i in 0..6 {
            s.rack.tx[i].2 = Instant::from_millis(i as i64 * 20);
        }
        s
    }

    #[test]
    fn test_rack_resends_a_segment_out_longer_than_the_rtt_before_three_dup_acks() {
        let mut s = socket_racking();
        // The second segment arrived (sent at 20 ms), the first did not.
        // Only one segment's worth is SACKed: no duplicate threshold applies.
        send!(s, time 90, sack_ack(0, [sack_block(6, 12), None, None]));
        recv_nothing!(s, time 90);
        assert_eq!(s.sack_recovery_point, None);
        // Out for srtt (80) + srtt/4 (20) = 100 ms: lost, resent at once.
        assert_eq!(s.rack_deadline(), Some(Instant::from_millis(100)));
        recv!(s, time 100, sack_resent(0));
        recv_nothing!(s, time 100);
        assert!(s.sack_recovery_point.is_some());
    }

    #[test]
    fn test_rack_does_not_resend_data_sent_after_what_was_delivered() {
        let mut s = socket_racking();
        // Segment 1 went out again at 110 ms (a probe, say), after segment 2
        // (sent at 40 ms) did.
        s.rack.tx[1].2 = Instant::from_millis(110);
        // Segment 2 arrives, out of order: segments 0 and 1 are outstanding
        // below it and 3 to 5 above it.
        send!(s, time 300, sack_ack(0, [sack_block(12, 18), None, None]));
        assert_eq!(s.sack_scoreboard.ranges(), &[(sack_seq(12), sack_seq(18))]);
        // Segment 0, sent before segment 2, is lost and resent. Segment 1 is
        // out longer than srtt + the reorder window too, but its latest
        // transmission went after segment 2's: segment 2 says nothing of it.
        recv!(s, time 300, sack_resent(0));
        recv_nothing!(s, time 300);
        // Data sent after segment 2 is not waiting on the clock either.
        assert_eq!(s.rack_deadline(), None);
    }

    #[test]
    fn test_rack_resends_only_the_records_whose_window_expired() {
        let mut s = socket_racking();
        // The path now takes bigger segments: a resend could cover the hole.
        s.remote_mss = 60;
        // Segment 3 (sent at 60 ms) arrived; 0, 1 and 2 are one hole.
        send!(s, time 110, sack_ack(0, [sack_block(18, 24), None, None]));
        // Only segment 0 has been out past srtt + the reorder window (100
        // ms); 1 (sent at 20 ms) is due at 120 ms, 2 at 140 ms.
        recv!(s, time 110, sack_resent(0));
        recv_nothing!(s, time 110);
        assert_eq!(s.rack_deadline(), Some(Instant::from_millis(120)));
        recv_nothing!(s, time 119);
        recv!(s, time 120, sack_resent(6));
        recv_nothing!(s, time 120);
        recv!(s, time 140, sack_resent(12));
        recv_nothing!(s, time 140);
    }

    #[test]
    fn test_rack_orders_a_burst_sent_at_once_by_sequence() {
        // All six segments went out in the same poll, at 0 ms.
        let mut s = socket_sacking();
        s.rtte.have_measurement = true;
        s.rtte.srtt = 80;
        // The second arrived: the first, sent before it in that burst, is
        // lost once out srtt + the reorder window.
        send!(s, time 50, sack_ack(0, [sack_block(6, 12), None, None]));
        recv_nothing!(s, time 50);
        assert_eq!(s.rack_deadline(), Some(Instant::from_millis(100)));
        recv!(s, time 100, sack_resent(0));
        recv_nothing!(s, time 100);
    }

    #[test]
    fn test_rack_resends_a_lost_repair_again() {
        // Five segments at 0 ms; all but the first arrive, so it is resent
        // at once (the duplicate threshold) and `sack_high_rxt` passes it.
        let mut s = socket_sacking_with(CongestionControl::None, 30);
        s.rtte.have_measurement = true;
        s.rtte.srtt = 80;
        send!(s, time 90, sack_ack(0, [sack_block(6, 30), None, None]));
        recv!(s, time 90, sack_resent(0));
        recv_nothing!(s, time 90);
        // New data goes out after the repair, and arrives; the repair does
        // not. It is lost once out srtt + the reorder window, at 190 ms.
        s.send_slice(&SACK_DATA[30..36]).unwrap();
        recv!(s, time 100, sack_resent(30));
        send!(s, time 150, sack_ack(0, [sack_block(6, 36), None, None]));
        recv_nothing!(s, time 150);
        assert_eq!(s.rack_deadline(), Some(Instant::from_millis(190)));
        recv!(s, time 190, sack_resent(0));
        recv_nothing!(s, time 190);
    }

    #[test]
    fn test_rack_resends_nothing_while_retransmission_is_paused() {
        let mut s = socket_racking();
        s.set_retransmit_paused(true);
        // A SACK arrives during the hold, past segment 0's reorder window.
        send!(s, time 110, sack_ack(0, [sack_block(6, 12), None, None]));
        recv_nothing!(s, time 110);
        recv_nothing!(s, time 200);
        // Back: resent from the oldest unacknowledged byte.
        s.set_retransmit_paused(false);
        recv!(s, time 300, sack_resent(0));
    }

    #[test]
    fn test_rack_reorder_window_grows_on_a_dsack() {
        let mut s = socket_racking();
        assert_eq!(s.rack.reo_mult, 1);
        // The cumulative ACK passes a first block below it: a duplicate.
        send!(s, time 10, sack_ack(12, [sack_block(0, 6), None, None]));
        assert_eq!(s.rack.reo_mult, 2);
        assert_eq!(
            s.rack_reo_wnd(),
            Duration::from_millis(s.rtte.srtt as u64 / 4 * 2)
        );
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_sack_counts_in_the_segments_actually_sent() {
        // The peer would take 60-byte segments, but our path takes 6: the
        // 24 bytes SACKed above the hole are four segments, past the
        // duplicate threshold, not a fraction of one.
        let mut s = socket_sacking_with(CongestionControl::Cubic, 36);
        s.remote_mss = 60;
        s.local_mss = 6;
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        assert!(s.sack_window_cut);
        recv!(s, time 50, sack_resent(6));
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_sack_early_retransmit_keeps_the_window() {
        // A three-segment frame whose first segment is lost: everything after
        // it arrived, but less than three segments' worth.
        let mut s = socket_sacking_with(CongestionControl::Cubic, 18);
        send!(s, time 50, sack_ack(0, [sack_block(6, 18), None, None]));
        let window = s.congestion_controller.inner().window();
        recv!(s, time 50, sack_resent(0));
        recv_nothing!(s, time 50);
        assert!(s.sack_recovery_point.is_some());
        assert!(!s.sack_window_cut);
        send!(s, time 100, sack_ack(18, [None, None, None]));
        assert!(s.congestion_controller.inner().window() >= window);
        assert_eq!(s.sack_recovery_point, None);
    }

    // cmux patch: a link that repairs its own losses from now on.

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_link_repairs_losses_undoes_the_cut_of_an_earlier_loss() {
        let mut s = socket_sacking_with(CongestionControl::Cubic, 36);
        let before = s.congestion_controller.inner().window();
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        assert!(s.congestion_controller.inner().window() < before);
        // The link starts repairing (the tunnel's repair data turned on): the
        // loss was the unrepaired link's, so its cut is undone, and the hole
        // is still resent.
        s.link_repairs_losses();
        // The window is back where it was, plus the ACKed segment's growth.
        assert!(s.congestion_controller.inner().window() >= before);
        recv!(s, time 50, sack_resent(6));
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_link_repairs_losses_spares_data_already_in_flight() {
        let mut s = socket_sacking_with(CongestionControl::Cubic, 36);
        let before = s.congestion_controller.inner().window();
        // Repair turns on before the loss is reported (the peer's hello came
        // ahead of its ACK): no cut at all, and the hole is resent.
        s.link_repairs_losses();
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        assert!(s.congestion_controller.inner().window() >= before);
        assert!(!s.sack_window_cut);
        recv!(s, time 50, sack_resent(6));
        // Once everything sent before it is ACKed, the mark is gone.
        send!(s, time 100, sack_ack(36, [None, None, None]));
        assert_eq!(s.repaired_below, None);
        assert!(s.window_before_cut.is_none());
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_link_repairs_losses_still_cuts_for_later_data() {
        let mut s = socket_sacking_with(CongestionControl::Cubic, 6);
        s.link_repairs_losses();
        send!(s, time 50, sack_ack(6, [None, None, None]));
        assert_eq!(s.repaired_below, None);
        // Data sent after the call and lost is a loss the repair did not
        // cover: it cuts the window as usual.
        s.send_slice(&SACK_DATA[6..]).unwrap();
        for offset in (6..36).step_by(6) {
            recv!(s, time 60, Ok(TcpRepr {
                seq_number: sack_seq(offset),
                ack_number: Some(REMOTE_SEQ + 1),
                payload:    &SACK_DATA[offset..offset + 6],
                ..RECV_TEMPL
            }));
        }
        let before = s.congestion_controller.inner().window();
        send!(s, time 100, sack_ack(6, [sack_block(12, 36), None, None]));
        assert!(s.congestion_controller.inner().window() < before);
        assert!(s.sack_window_cut);
    }

    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_link_repairs_losses_keeps_no_stale_cut() {
        let mut s = socket_sacking_with(CongestionControl::Cubic, 36);
        send!(s, time 50, sack_ack(6, [sack_block(12, 36), None, None]));
        recv!(s, time 50, sack_resent(6));
        // The episode ends: its cut is the window's history now, not undone.
        send!(s, time 100, sack_ack(36, [None, None, None]));
        assert!(s.window_before_cut.is_none());
        let window = s.congestion_controller.inner().window();
        s.link_repairs_losses();
        assert_eq!(s.congestion_controller.inner().window(), window);
        assert_eq!(s.repaired_below, None);
    }

    #[test]
    fn test_link_repairs_losses_cleared_by_reset() {
        let mut s = socket_sacking();
        s.link_repairs_losses();
        assert!(s.repaired_below.is_some());
        s.reset();
        assert_eq!(s.repaired_below, None);
    }

    #[test]
    fn test_sack_with_sequence_numbers_past_the_sign_bit() {
        // An initial sequence number in the upper half of the space, as a
        // random one is half the time: the scoreboard and the retransmit
        // mark must compare within the window, not against zero.
        let mut s = socket_established();
        s.set_congestion_control(CongestionControl::None);
        s.remote_mss = 6;
        s.remote_has_sack = true;
        s.set_sack_recovery(true);
        let base = TcpSeqNumber(i32::MIN + 1000);
        s.local_seq_no = base;
        s.remote_last_seq = base;
        s.send_slice(SACK_DATA).unwrap();
        for offset in (0..36).step_by(6) {
            recv!(s, time 0, Ok(TcpRepr {
                seq_number: base + offset,
                ack_number: Some(REMOTE_SEQ + 1),
                payload:    &SACK_DATA[offset..offset + 6],
                ..RECV_TEMPL
            }));
        }
        let at = |n: usize| (base + n).0 as u32;
        send!(s, time 50, TcpRepr {
            seq_number: REMOTE_SEQ + 1,
            ack_number: Some(base + 6),
            sack_ranges: [Some((at(12), at(36))), None, None],
            ..SEND_TEMPL
        });
        recv!(s, time 50, Ok(TcpRepr {
            seq_number: base + 6,
            ack_number: Some(REMOTE_SEQ + 1),
            payload:    &SACK_DATA[6..12],
            ..RECV_TEMPL
        }));
        recv_nothing!(s, time 50);
    }

    #[test]
    fn test_sack_receiver_reports_three_blocks() {
        let mut s = socket_established();
        s.remote_has_sack = true;
        let block = |from: usize, to: usize| {
            Some((
                (REMOTE_SEQ + 1 + from).0 as u32,
                (REMOTE_SEQ + 1 + to).0 as u32,
            ))
        };
        for (i, offset) in [10usize, 20, 30].into_iter().enumerate() {
            let reply = send(
                &mut s,
                Instant::from_millis(0),
                &TcpRepr {
                    seq_number: REMOTE_SEQ + 1 + offset,
                    ack_number: Some(LOCAL_SEQ + 1),
                    payload: &b"xxxxx"[..],
                    ..SEND_TEMPL
                },
            )
            .unwrap();
            assert_eq!(reply.ack_number, Some(REMOTE_SEQ + 1));
            // The block of the segment that triggered the ACK comes first, then
            // the others, lowest first.
            let expected = match i {
                0 => [block(10, 15), None, None],
                1 => [block(20, 25), block(10, 15), None],
                _ => [block(30, 35), block(10, 15), block(20, 25)],
            };
            assert_eq!(reply.sack_ranges, expected);
        }
    }

    #[test]
    fn test_set_get_congestion_control() {
        let mut s = socket_established();

        #[cfg(feature = "socket-tcp-reno")]
        {
            s.set_congestion_control(CongestionControl::Reno);
            assert_eq!(s.congestion_control(), CongestionControl::Reno);
        }

        #[cfg(feature = "socket-tcp-cubic")]
        {
            s.set_congestion_control(CongestionControl::Cubic);
            assert_eq!(s.congestion_control(), CongestionControl::Cubic);
        }

        s.set_congestion_control(CongestionControl::None);
        assert_eq!(s.congestion_control(), CongestionControl::None);
    }

    // cmux patch: CUBIC's initial window counts the segments this socket sends.
    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_cubic_initial_window_uses_sent_mss() {
        use super::congestion::Controller as _;

        // No MSS option: segments are 536 bytes, so ten of them.
        let mut s = socket_listen();
        s.set_congestion_control(CongestionControl::Cubic);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.congestion_controller.inner().window(), 10 * 536);

        // A peer MSS below the local one bounds the segments.
        let mut s = socket_listen();
        s.set_congestion_control(CongestionControl::Cubic);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(1000),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.congestion_controller.inner().window(), 10 * 1000);
    }

    // cmux patch: an RST in SYN-RECEIVED returns to LISTEN with no trace of that peer.
    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_listen_rst_restarts_congestion_controller() {
        use super::congestion::Controller as _;

        let mut s = socket_listen();
        s.set_congestion_control(CongestionControl::Cubic);
        let fresh = s.congestion_controller.inner().window();
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                max_seg_size: Some(1000),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::SynReceived);
        s.congestion_controller
            .inner_mut()
            .on_rto(Instant::from_millis(0), 10 * 1000);
        send!(
            s,
            TcpRepr {
                control: TcpControl::Rst,
                seq_number: REMOTE_SEQ + 1,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state, State::Listen);
        assert_eq!(s.remote_mss, DEFAULT_MSS);
        assert_eq!(s.congestion_control(), CongestionControl::Cubic);
        assert_eq!(s.congestion_controller.inner().window(), fresh);
    }

    // cmux patch: a reused socket's next connection starts from a fresh controller.
    #[cfg(feature = "socket-tcp-cubic")]
    #[test]
    fn test_reset_restarts_congestion_controller() {
        use super::congestion::Controller as _;

        let mut s = socket_established();
        s.set_congestion_control(CongestionControl::Cubic);
        let fresh = s.congestion_controller.inner().window();
        s.congestion_controller
            .inner_mut()
            .on_rto(Instant::from_millis(0), fresh);
        assert!(s.congestion_controller.inner().window() < fresh);

        s.reset();
        assert_eq!(s.congestion_control(), CongestionControl::Cubic);
        assert_eq!(s.congestion_controller.inner().window(), fresh);
    }

    // =========================================================================================//
    // Timestamp tests
    // =========================================================================================//

    #[test]
    fn test_tsval_established_connection() {
        let mut s = socket_established();
        s.set_tsval_generator(Some(|| 1));

        assert!(s.timestamp_enabled());

        // First roundtrip after establishing.
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );
        assert_eq!(s.tx_buffer.len(), 6);
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6),
                timestamp: Some(TcpTimestampRepr::new(500, 1)),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.tx_buffer.len(), 0);
        // Second roundtrip.
        s.send_slice(b"foobar").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1 + 6,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"foobar"[..],
                timestamp: Some(TcpTimestampRepr::new(1, 500)),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1 + 6 + 6),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.tx_buffer.len(), 0);
    }

    #[test]
    fn test_tsval_disabled_in_remote_client() {
        let mut s = socket_listen();
        s.set_tsval_generator(Some(|| 1));
        assert!(s.timestamp_enabled());
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::SynReceived);
        assert_eq!(s.tuple, Some(TUPLE));
        assert!(!s.timestamp_enabled());
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::Established);
        assert_eq!(s.local_seq_no, LOCAL_SEQ + 1);
        assert_eq!(s.remote_seq_no, REMOTE_SEQ + 1);
    }

    #[test]
    fn test_tsval_disabled_in_local_server() {
        let mut s = socket_listen();
        // s.set_timestamp(false); // commented to alert if the default state changes
        assert!(!s.timestamp_enabled());
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: None,
                timestamp: Some(TcpTimestampRepr::new(500, 0)),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::SynReceived);
        assert_eq!(s.tuple, Some(TUPLE));
        assert!(!s.timestamp_enabled());
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: Some(REMOTE_SEQ + 1),
                max_seg_size: Some(BASE_MSS),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                seq_number: REMOTE_SEQ + 1,
                ack_number: Some(LOCAL_SEQ + 1),
                ..SEND_TEMPL
            }
        );
        assert_eq!(s.state(), State::Established);
        assert_eq!(s.local_seq_no, LOCAL_SEQ + 1);
        assert_eq!(s.remote_seq_no, REMOTE_SEQ + 1);
    }

    #[test]
    fn test_tsval_disabled_in_remote_server() {
        let mut s = socket();
        s.set_tsval_generator(Some(|| 1));
        assert!(s.timestamp_enabled());
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        assert_eq!(s.tuple, Some(TUPLE));
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                timestamp: Some(TcpTimestampRepr::new(1, 0)),
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                timestamp: None,
                ..SEND_TEMPL
            }
        );
        assert!(!s.timestamp_enabled());
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                timestamp: None,
                ..RECV_TEMPL
            }]
        );
    }

    #[test]
    fn test_tsval_disabled_in_local_client() {
        let mut s = socket();
        // s.set_timestamp(false); // commented to alert if the default state changes
        assert!(!s.timestamp_enabled());
        s.local_seq_no = LOCAL_SEQ;
        s.socket
            .connect(&mut s.cx, REMOTE_END, LOCAL_END.port)
            .unwrap();
        assert_eq!(s.tuple, Some(TUPLE));
        recv!(
            s,
            [TcpRepr {
                control: TcpControl::Syn,
                seq_number: LOCAL_SEQ,
                ack_number: None,
                max_seg_size: Some(BASE_MSS),
                window_scale: Some(0),
                sack_permitted: true,
                ..RECV_TEMPL
            }]
        );
        send!(
            s,
            TcpRepr {
                control: TcpControl::Syn,
                seq_number: REMOTE_SEQ,
                ack_number: Some(LOCAL_SEQ + 1),
                max_seg_size: Some(BASE_MSS - 80),
                window_scale: Some(0),
                timestamp: Some(TcpTimestampRepr::new(500, 0)),
                ..SEND_TEMPL
            }
        );
        assert!(!s.timestamp_enabled());
        s.send_slice(b"abcdef").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abcdef"[..],
                timestamp: None,
                ..RECV_TEMPL
            }]
        );
    }

    // =========================================================================================//
    // Tests for source IP address change.
    // =========================================================================================//

    #[test]
    fn test_established_close_on_src_ip_change() {
        let mut s = socket_established();

        // Verify socket is working normally
        s.send_slice(b"abc").unwrap();
        recv!(
            s,
            [TcpRepr {
                seq_number: LOCAL_SEQ + 1,
                ack_number: Some(REMOTE_SEQ + 1),
                payload: &b"abc"[..],
                ..RECV_TEMPL
            }]
        );

        // Simulate interface IP change - remove the socket's source IP
        // and add a different one.
        let mut new_addrs = heapless::Vec::<IpCidr, IFACE_MAX_ADDR_COUNT>::new();
        new_addrs.push(IpCidr::new(OTHER_ADDR.into(), 24)).unwrap();
        s.cx.set_ip_addrs(new_addrs);

        // The socket's source IP is no longer on the interface.
        // When dispatch() runs, it should detect this and reset the socket
        // silently (no RST sent, since that would use the invalid source IP).
        s.send_slice(b"def").unwrap();
        recv_nothing!(s);
        assert_eq!(s.state, State::Closed);
    }
}
