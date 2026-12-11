//! Per-connection pacing of what the TCP stack sends.
//!
//! smoltcp releases a whole congestion window at once, and after a loss it
//! rewinds and resends the window at once (go-back-N). Into a shallow router
//! queue those bursts lose segments every round trip, and smoltcp recovers
//! slowly (no SACK, 1 s minimum RTO). smoltcp exposes neither its window nor
//! its RTT, but every segment passes through the driver both ways, so the
//! pacer measures them itself, per TCP connection:
//!
//! - RTT: one timed segment at a time, from its departure to the first ACK
//!   that covers it; a retransmission cancels the sample (Karn).
//! - Flight: highest sequence the stack emitted (queued here or on the wire)
//!   minus highest acknowledged. Queued packets count: smoltcp already spent
//!   its window on them, and a rate from the wire flight alone would starve.
//!
//! Each connection then leaves at `GAIN * max(flight, MIN_FLIGHT) / srtt`,
//! with earliest-departure times, so a window spreads over about half a
//! round trip instead of leaving in one burst. Connections queue
//! separately and the shortest queue goes first, so a keystroke on an
//! interactive connection never waits behind a bulk connection's window.
//! Order inside a connection is kept.
//!
//! Strict priority between classes (transport.md 12a): interactive
//! datagrams and every connection with a short queue and a small flight
//! first, then
//! media datagrams (any older than [`MEDIA_MAX_AGE`] are dropped, oldest
//! first: media must never queue behind a stall), then bulk: paced
//! connections with long queues and bulk datagrams, which share the class
//! by bytes (whichever sent fewer bytes goes next, and a side with nothing
//! queued banks no credit), so neither starves the other while the backlog
//! waits here. Nothing is dropped: the queues are
//! bounded by the connections' TCP windows, and past `MAX_QUEUED` packets
//! the driver leaves smoltcp's output in the device, which then blocks TCP.
//!
//! A bulk connection is also held to a delay-based window on the wire
//! ([`crate::delay_window`]): from its own round-trip times it keeps the
//! path's queue near [`crate::delay_window::TARGET`] instead of full, so
//! what the classes above send never waits behind it in the path either.
//! Its backlog waits here, behind them. An interactive connection is never
//! held.
//!
//! Ranks between bulk connections ([`Pacer::set_port_rank`], off unless a
//! caller sets them): a caller that runs several streams to one peer gives
//! each stream's port a rank, lower first. Without them every delay window
//! takes about the same share of a slow path.
//!
//! - Ranks up to [`STRICT_RANKS`] are strict. While a connection of such a
//!   rank has a backlog here, every connection of a worse rank sends no
//!   fresh data.
//! - A strict rank past [`ABSOLUTE_RANKS`] leaves the strict ranks after it
//!   one byte in [`GUARD_PART`] (the guard): a long transfer of a better
//!   rank slows what the user looks at and never stops it. The weighted
//!   ranks get none of it.
//! - Ranks past [`STRICT_RANKS`] share what the strict ones leave, by weight
//!   ([`weight_of`]: 600 / rank, so ranks 100 and 200 share 6 : 3).
//!   Each has a virtual time, its bytes sent over its weight; the one that
//!   is ahead of another that could send now waits for it. A connection
//!   that had nothing to send banks no credit, and one its own delay window
//!   holds does not hold the others (the path is not left idle for it).
//! - Two things keep every held connection alive: what is not fresh data
//!   (ACKs, resends, probes) still leaves, and after [`STARVE_AFTER`]
//!   without sending data it sends one packet, so its TCP sees progress and
//!   it is never starved forever.

use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use tokio::time::Instant;

use crate::delay_window::DelayWindow;

/// Pacing gain over the measured rate (the usual slow-start pacing ratio).
const GAIN: f64 = 2.0;
/// The flight a connection is assumed to have at least, so a nearly idle
/// connection is never slowed: ten full-size segments.
const MIN_FLIGHT: u32 = 10 * 1200;
/// Departure credit a late connection may catch up on. Timers wake at
/// about 1 ms resolution; without credit a connection would send one packet
/// per wake, and the pace would be the timer's, not the network's.
const MAX_CREDIT: Duration = Duration::from_millis(2);
/// A connection with at most this many packets queued and less than
/// `MIN_FLIGHT` in flight is interactive: it leaves before media and bulk.
/// Every connection stays paced; the flight floor makes an interactive
/// connection's pace generous.
const INTERACTIVE_QUEUE: usize = 4;
/// Media datagrams older than this in the queue are dropped.
pub(crate) const MEDIA_MAX_AGE: Duration = Duration::from_millis(50);
/// Datagrams one class holds; past it media drops its oldest and the other
/// classes refuse the newest (datagrams are unreliable). Datagrams never
/// count toward [`MAX_QUEUED`], so a datagram flood cannot block the TCP
/// stack's output.
const MAX_DATAGRAMS: usize = 512;
/// The most bytes one side of the bulk class may be ahead of the other, so a
/// side that was paced or idle does not burst its whole debt at once.
const MAX_BULK_LEAD: i64 = 16 * 1024;
/// Packets the pacer holds in all before smoltcp is blocked instead.
const MAX_QUEUED: usize = 4096;
/// The longest the newest ACK the stack emitted may wait here for the
/// segment that carries it; past it the ACK leaves on its own
/// ([`Pacer::pop_held_ack`]).
const MAX_ACK_HOLD: Duration = Duration::from_millis(5);
/// A connection with nothing queued and no packet for this long is
/// forgotten (it closed, or it will measure afresh).
const FORGET_AFTER: Duration = Duration::from_secs(120);
/// The rank of a connection on a port [`Pacer::set_port_rank`] does not name.
pub const UNRANKED: u8 = 100;
/// How long a connection a better rank holds goes without sending data
/// before it sends one packet anyway (about 38 kbit/s at 1200 bytes).
pub(crate) const STARVE_AFTER: Duration = Duration::from_millis(250);
/// Ranks up to this one are strict; the ranks past it share by weight.
pub const STRICT_RANKS: u8 = 50;
/// Strict ranks up to this one hold every worse rank outright. A strict rank past it leaves
/// the strict ranks after it the guard's share.
pub const ABSOLUTE_RANKS: u8 = 25;
/// The guard: of the bytes a strict rank past [`ABSOLUTE_RANKS`] and the strict ranks it
/// holds send together, the held ones send one in this many (20%).
const GUARD_PART: u64 = 5;
/// The most the guard banks: two full packets, so the held ranks' share leaves spread out.
const GUARD_MAX: u64 = 3000;
/// Virtual time per byte at weight 1.
const VTIME_SCALE: u64 = 64;
/// How far ahead in virtual time a connection may be of one that could send: about one
/// packet at the smallest weight in use.
const VTIME_SLACK: u64 = 1500 * VTIME_SCALE / 3;

/// The weight of a rank past [`STRICT_RANKS`] among its like.
fn weight_of(rank: u8) -> u64 {
    (600 / u64::from(rank.max(1))).max(1)
}

/// What may hold a connection for its rank at one moment ([`Pacer::holders`]).
#[derive(Debug, Clone, Copy, Default)]
struct Holders {
    /// Bytes the guard has banked for the strict ranks `strict` holds ([`GUARD_PART`]).
    guard: u64,
    /// Whether a strict rank worse than `strict` has a backlog too.
    strict_waits: bool,
    /// The best strict rank with a backlog.
    strict: Option<u8>,
    /// The least virtual time among the weighted connections with a backlog that could send.
    vtime: Option<u64>,
}
const TCP: u8 = 6;

/// Local address and port, remote address and port.
type Flow = (IpAddr, u16, IpAddr, u16);

/// The parts of a TCP segment the pacer reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Segment {
    pub source: (IpAddr, u16),
    pub destination: (IpAddr, u16),
    pub seq: u32,
    pub ack: Option<u32>,
    /// Sequence space the segment occupies (payload, SYN and FIN).
    pub len: u32,
    pub reset: bool,
    pub syn: bool,
    /// The window field as sent (unscaled).
    pub window: u16,
}

/// Parse the TCP segment in an IPv4 or IPv6 packet.
pub(crate) fn segment(packet: &[u8]) -> Option<Segment> {
    let (source, destination, protocol, header_len, total): (IpAddr, IpAddr, u8, usize, usize) =
        match packet.first()? >> 4 {
            4 if packet.len() >= 20 => {
                let source: [u8; 4] = packet.get(12..16)?.try_into().ok()?;
                let destination: [u8; 4] = packet.get(16..20)?.try_into().ok()?;
                let total = usize::from(be16(packet, 2)?);
                let header_len = usize::from(packet.first()? & 0x0F) * 4;
                (source.into(), destination.into(), *packet.get(9)?, header_len, total)
            }
            6 if packet.len() >= 40 => {
                let source: [u8; 16] = packet.get(8..24)?.try_into().ok()?;
                let destination: [u8; 16] = packet.get(24..40)?.try_into().ok()?;
                let total = 40 + usize::from(be16(packet, 4)?);
                (source.into(), destination.into(), *packet.get(6)?, 40, total)
            }
            _ => return None,
        };
    let tcp = packet.get(header_len..total.min(packet.len()))?;
    if protocol != TCP {
        return None;
    }
    let (header, _) = tcp.split_first_chunk::<20>()?;
    let [s0, s1, d0, d1, q0, q1, q2, q3, a0, a1, a2, a3, offset, flags, w0, w1, ..] = *header;
    let data_offset = usize::from(offset >> 4) * 4;
    let payload = tcp.len().checked_sub(data_offset)?;
    let syn_fin = u32::from(flags & 0x02 != 0) + u32::from(flags & 0x01 != 0);
    Some(Segment {
        source: (source, u16::from_be_bytes([s0, s1])),
        destination: (destination, u16::from_be_bytes([d0, d1])),
        seq: u32::from_be_bytes([q0, q1, q2, q3]),
        ack: (flags & 0x10 != 0).then(|| u32::from_be_bytes([a0, a1, a2, a3])),
        len: u32::try_from(payload).ok()? + syn_fin,
        reset: flags & 0x04 != 0,
        syn: flags & 0x02 != 0,
        window: u16::from_be_bytes([w0, w1]),
    })
}

/// The big-endian `u16` at `at` in `bytes`, if both bytes are there.
fn be16(bytes: &[u8], at: usize) -> Option<u16> {
    let pair = bytes.get(at..at.checked_add(2)?)?;
    Some(u16::from_be_bytes(pair.try_into().ok()?))
}

/// A bare SYN (no ACK: a SYN-ACK answers a SYN this flow already restarted
/// for) that is not a retransmission of the one `seen_end` came from: a new
/// connection on this 4-tuple, which must not inherit the old one's numbers.
/// A retransmitted SYN keeps them, so its RTT sample stays Karn-safe.
fn opens_again(segment: &Segment, seen_end: Option<u32>) -> bool {
    segment.syn && segment.ack.is_none() && seen_end != Some(segment.seq.wrapping_add(1))
}

/// Where the TCP header of a packet [`segment`] parses starts.
fn tcp_offset(packet: &[u8]) -> Option<usize> {
    let offset = match packet.first()? >> 4 {
        4 => usize::from(packet.first()? & 0x0F) * 4,
        6 => 40,
        _ => return None,
    };
    (packet.len() >= offset.checked_add(20)?).then_some(offset)
}

/// A pure ACK (20-byte TCP header, no options) with `template`'s addresses
/// and ports.
fn pure_ack(template: &[u8], seq: u32, ack: u32, window: u16) -> Option<Vec<u8>> {
    let ip = tcp_offset(template)?;
    let mut packet = template.get(..ip + 20)?.to_vec();
    let mut sum = 0u32;
    let add = |sum: &mut u32, bytes: &[u8]| {
        for pair in bytes.chunks(2) {
            *sum += u32::from(u16::from_be_bytes([pair[0], *pair.get(1).unwrap_or(&0)]));
        }
    };
    if packet[0] >> 4 == 4 {
        let total = u16::try_from(ip + 20).ok()?;
        packet[2..4].copy_from_slice(&total.to_be_bytes());
        packet[10..12].fill(0);
        let mut header = 0u32;
        add(&mut header, &packet[..ip]);
        packet[10..12].copy_from_slice(&fold(header).to_be_bytes());
        add(&mut sum, &packet[12..20]);
    } else {
        packet[4..6].copy_from_slice(&20u16.to_be_bytes());
        add(&mut sum, &packet[8..40]);
    }
    sum += u32::from(TCP) + 20;
    let tcp = &mut packet[ip..];
    tcp[4..8].copy_from_slice(&seq.to_be_bytes());
    tcp[8..12].copy_from_slice(&ack.to_be_bytes());
    tcp[12] = 5 << 4;
    tcp[13] = 0x10;
    tcp[14..16].copy_from_slice(&window.to_be_bytes());
    tcp[16..20].fill(0);
    add(&mut sum, tcp);
    tcp[16..18].copy_from_slice(&fold(sum).to_be_bytes());
    Some(packet)
}

/// The one's-complement checksum of a 32-bit sum of 16-bit words.
fn fold(mut sum: u32) -> u16 {
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    !(sum as u16)
}

/// A one's-complement checksum after 16-bit words changed from `old` to
/// `new` (RFC 1624, eqn. 3).
fn checksum_replace(checksum: u16, old: &[u16], new: &[u16]) -> u16 {
    let mut sum = u32::from(!checksum);
    for (old, new) in old.iter().zip(new) {
        sum += u32::from(!*old) + u32::from(*new);
    }
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    !(sum as u16)
}

/// `a` is after `b` in sequence space.
fn after(a: u32, b: u32) -> bool {
    (a.wrapping_sub(b) as i32) > 0
}

#[derive(Debug)]
struct Connection {
    queue: VecDeque<Vec<u8>>,
    /// Earliest departure of the next packet.
    next_free: Instant,
    /// Highest sequence end the stack emitted, and highest that left.
    snd_emitted: Option<u32>,
    snd_max: Option<u32>,
    snd_una: Option<u32>,
    /// The window the peer advertised with its latest `snd_una`.
    una_window: Option<u16>,
    /// Sequence number of the segment `una_window` came from (RFC 9293
    /// SND.WL1): a reordered older segment with the same ACK does not
    /// replace it.
    una_window_seq: Option<u32>,
    /// Highest sequence end received from the peer.
    rcv_max: Option<u32>,
    timed: Option<(u32, Instant)>,
    srtt: Option<Duration>,
    last_seen: Instant,
    /// The delay-based window on the wire (bulk only).
    delay: DelayWindow,
    /// The newest ACK the stack emitted on this connection, with the window
    /// it advertised, and the newest ACK that left on the wire. A segment
    /// queued here carries the ACK of when it was emitted; the pacer sends
    /// the newest one instead (see [`Pacer::pop_connection`] and
    /// [`Pacer::pop_held_ack`]).
    ack_out: Option<(u32, u16)>,
    ack_left: Option<u32>,
    /// Its place among the bulk connections ([`Pacer::set_port_rank`]); lower goes first.
    rank: u8,
    /// When data last left on it (its creation before any did).
    data_left: Instant,
    /// Its bytes sent over its weight, for a rank past [`STRICT_RANKS`].
    vtime: u64,
}

impl Connection {
    fn new(now: Instant) -> Self {
        Self {
            rank: UNRANKED,
            data_left: now,
            vtime: 0,
            queue: VecDeque::new(),
            next_free: now,
            snd_emitted: None,
            snd_max: None,
            snd_una: None,
            una_window: None,
            una_window_seq: None,
            rcv_max: None,
            timed: None,
            srtt: None,
            last_seen: now,
            delay: DelayWindow::default(),
            ack_out: None,
            ack_left: None,
        }
    }

    /// Bytes emitted and not yet acknowledged.
    fn flight(&self) -> u32 {
        match (self.snd_emitted, self.snd_una) {
            (Some(max), Some(una)) if after(max, una) => max.wrapping_sub(una),
            _ => 0,
        }
    }

    /// Bytes on the wire: sent and not yet acknowledged.
    fn wire_flight(&self) -> u32 {
        match (self.snd_max, self.snd_una) {
            (Some(max), Some(una)) if after(max, una) => max.wrapping_sub(una),
            _ => 0,
        }
    }

    /// Whether the delay window lets the queue's head leave: anything but
    /// fresh data does, and so does fresh data that fits the window (or
    /// with nothing on the wire). An interactive connection is never held.
    fn window_open(&self) -> bool {
        let Some(window) = self.delay.window() else { return true };
        if self.interactive() {
            return true;
        }
        let Some(head) = self.fresh_head() else { return true };
        let flight = self.wire_flight();
        flight == 0 || flight.saturating_add(head) <= window
    }

    /// The length of the queue's head when it is fresh data (never on the wire before).
    fn fresh_head(&self) -> Option<u32> {
        let head = self.queue.front().and_then(|packet| segment(packet))?;
        let end = head.seq.wrapping_add(head.len);
        (head.len > 0 && self.snd_max.is_none_or(|max| after(end, max))).then_some(head.len)
    }

    /// Whether this one's rank has it wait now: a strict rank better than its own has a
    /// backlog, or it shares by weight and is ahead of one that could send.
    fn held_by(&self, holders: Holders) -> bool {
        if holders.strict.is_some_and(|strict| self.rank > strict) {
            return !self.on_guard(holders);
        }
        self.rank > STRICT_RANKS
            && holders.vtime.is_some_and(|least| self.vtime > least.saturating_add(VTIME_SLACK))
    }

    /// Whether the guard lets this one's head leave although a better strict rank has a
    /// backlog: a strict rank, held by one past [`ABSOLUTE_RANKS`], with the head's bytes banked.
    fn on_guard(&self, holders: Holders) -> bool {
        holders.strict.is_some_and(|strict| strict > ABSOLUTE_RANKS && self.rank > strict)
            && self.rank <= STRICT_RANKS
            && self.queue.front().is_some_and(|head| holders.guard >= head.len() as u64)
    }

    /// Whether its rank holds this one's head now ([`Self::held_by`]): its head is fresh data
    /// and it sent data within [`STARVE_AFTER`].
    fn outranked(&self, holders: Holders, now: Instant) -> bool {
        self.held_by(holders)
            && !self.interactive()
            && self.fresh_head().is_some()
            && now.saturating_duration_since(self.data_left) < STARVE_AFTER
    }

    /// Whether the connection is interactive now (see `INTERACTIVE_QUEUE`).
    fn interactive(&self) -> bool {
        self.queue.len() <= INTERACTIVE_QUEUE && self.flight() < MIN_FLIGHT
    }

    /// Bytes per second, or `None` before the first RTT sample (unpaced).
    fn rate(&self) -> Option<f64> {
        let srtt = self.srtt?.as_secs_f64().max(1e-6);
        // Held to a window, the backlog queued here is not flight.
        let flight = match self.delay.window() {
            Some(window) => self.flight().min(window),
            None => self.flight(),
        };
        Some(GAIN * f64::from(flight.max(MIN_FLIGHT)) / srtt)
    }

    /// Record a segment the stack emitted; true when it carries sequence
    /// space never emitted before (not a retransmission or a keepalive).
    fn emitted(&mut self, segment: &Segment) -> bool {
        let end = segment.seq.wrapping_add(segment.len);
        let fresh = segment.len > 0 && self.snd_emitted.is_none_or(|max| after(end, max));
        if fresh {
            self.snd_emitted = Some(end);
        }
        fresh
    }

    fn sent(&mut self, segment: &Segment, len: usize, now: Instant) {
        self.last_seen = now;
        if segment.len > 0 {
            self.data_left = now;
            let end = segment.seq.wrapping_add(segment.len);
            if self.snd_max.is_none_or(|max| after(end, max)) {
                self.snd_max = Some(end);
                if self.timed.is_none() {
                    self.timed = Some((end, now));
                }
                // Not a SYN: a repeated SYN restarts the connection here,
                // so the next SYN-ACK copy would look fresh and the first
                // copy's ACK would time it at zero, a base no queue exceeds.
                if !segment.syn {
                    let flight = self.wire_flight();
                    self.delay.departed(end, flight, now);
                }
            } else if self.timed.is_some_and(|(timed, _)| !after(end, timed)) {
                // A retransmission: its ACK cannot be timed (Karn).
                self.timed = None;
            }
        }
        if let Some(rate) = self.rate() {
            let start = self.next_free.max(now.checked_sub(MAX_CREDIT).unwrap_or(now));
            self.next_free = start + Duration::from_secs_f64(len as f64 / rate);
        }
    }

    /// A new connection on a 4-tuple this one used (within
    /// [`FORGET_AFTER`]) starts the sequence spaces again (see
    /// [`opens_again`]). The smoothed RTT is kept: same path.
    fn restart(&mut self) {
        self.snd_emitted = None;
        self.snd_max = None;
        self.snd_una = None;
        self.una_window = None;
        self.una_window_seq = None;
        self.rcv_max = None;
        self.timed = None;
        self.delay.restart();
        self.ack_out = None;
        self.ack_left = None;
    }

    /// The position of the first queued segment with sequence space that
    /// never left.
    fn first_unsent(&self) -> Option<usize> {
        self.queue.iter().position(|waiting| {
            segment(waiting).is_some_and(|queued| {
                queued.len > 0
                    && self
                        .snd_max
                        .is_none_or(|max| after(queued.seq.wrapping_add(queued.len), max))
            })
        })
    }

    /// Record the ACK of a segment the stack emitted.
    fn emitted_ack(&mut self, segment: &Segment) {
        if let (Some(ack), false) = (segment.ack, segment.reset)
            && self.ack_out.is_none_or(|(newest, _)| !after(newest, ack))
        {
            self.ack_out = Some((ack, segment.window));
        }
    }

    /// Whether the newest ACK the stack emitted waits here behind a head
    /// that cannot leave soon: held by the delay window for an ACK of its
    /// own, or paced past [`MAX_ACK_HOLD`]. Held there, the peer hears no
    /// ACK; if its own data waits on its delay window for that ACK, both
    /// ends wait on each other and only retransmissions move (the
    /// upload-under-duress stall: smoltcp ignores a retransmission below
    /// its window and the ACK it carries, and the link times out).
    fn ack_held(&self, now: Instant, holders: Holders) -> bool {
        let Some((ack, _)) = self.ack_out else { return false };
        !self.queue.is_empty()
            && self.ack_left.is_none_or(|left| after(ack, left))
            && (!self.window_open()
                || self.next_free > now + MAX_ACK_HOLD
                || self.outranked(holders, now))
    }

    /// Bring a departing segment's ACK and window up to the newest the stack
    /// emitted, and a pure ACK's sequence number up to what already left
    /// (smoltcp rewinds SND.NXT to SND.UNA on a timeout, and a pure ACK
    /// below the peer's RCV.NXT fails its acceptability test, ACK and
    /// all). A keepalive probe (below SND.UNA) keeps its sequence number.
    fn freshen(&mut self, packet: &mut [u8], segment: &Segment) {
        let Some(tcp) = tcp_offset(packet) else { return };
        let (mut seq, mut ack, mut window) = (segment.seq, segment.ack, segment.window);
        if let (Some(old), Some((newest, newest_window))) = (ack, self.ack_out)
            && !after(old, newest)
            && newest.wrapping_sub(old) < 1 << 30
            && !segment.reset
        {
            ack = Some(newest);
            window = newest_window;
        }
        if segment.len == 0
            && !segment.reset
            && let (Some(una), Some(max)) = (self.snd_una, self.snd_max)
            && !after(una, seq)
            && after(max, seq)
            && max.wrapping_sub(seq) < 1 << 30
        {
            seq = max;
        }
        if let Some(ack) = ack
            && self.ack_left.is_none_or(|left| after(ack, left))
        {
            self.ack_left = Some(ack);
        }
        if (seq, ack, window) == (segment.seq, segment.ack, segment.window) {
            return;
        }
        let Some(header) = packet.get_mut(tcp..).and_then(|tcp| tcp.first_chunk_mut::<20>()) else {
            return;
        };
        let ack = ack.unwrap_or(0);
        let old_ack = segment.ack.unwrap_or(0);
        let old = [
            (segment.seq >> 16) as u16,
            segment.seq as u16,
            (old_ack >> 16) as u16,
            old_ack as u16,
            segment.window,
        ];
        let new = [(seq >> 16) as u16, seq as u16, (ack >> 16) as u16, ack as u16, window];
        let [_, _, _, _, q0, q1, q2, q3, a0, a1, a2, a3, _, _, w0, w1, c0, c1, _, _] = header;
        let checksum = checksum_replace(u16::from_be_bytes([*c0, *c1]), &old, &new);
        [*q0, *q1, *q2, *q3] = seq.to_be_bytes();
        [*a0, *a1, *a2, *a3] = ack.to_be_bytes();
        [*w0, *w1] = window.to_be_bytes();
        [*c0, *c1] = checksum.to_be_bytes();
    }

    /// A pure ACK carrying the newest ACK, built from a queued segment's
    /// addresses, at the sequence number that already left.
    fn held_ack(&mut self) -> Option<Vec<u8>> {
        let (ack, window) = self.ack_out?;
        let template = self.queue.back()?;
        let segment = segment(template)?;
        let seq = self.snd_max.unwrap_or(segment.seq);
        let packet = pure_ack(template, seq, ack, window)?;
        self.ack_left = Some(ack);
        Some(packet)
    }

    fn acked(&mut self, ack: u32, seq: u32, window: u16, now: Instant) {
        self.last_seen = now;
        let newer = self.snd_una.is_none_or(|una| after(ack, una));
        let same_later =
            self.snd_una == Some(ack) && self.una_window_seq.is_none_or(|wl1| !after(wl1, seq));
        if newer || same_later {
            self.snd_una = Some(ack);
            self.una_window = Some(window);
            self.una_window_seq = Some(seq);
        }
        if newer && let Some(max) = self.snd_max {
            self.delay.acked(ack, max, now);
        }
        if let Some((timed, sent)) = self.timed
            && !after(timed, ack)
        {
            let sample = now.saturating_duration_since(sent);
            self.srtt = Some(match self.srtt {
                Some(srtt) => (srtt * 7 + sample) / 8,
                None => sample,
            });
            self.timed = None;
        }
    }
}

/// The scheduling class of a datagram (transport.md 12a).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Priority {
    /// Terminal screen state (the link's class-1 datagrams): ahead of every
    /// other datagram and the TCP stack's interactive connections, unpaced.
    /// Each message is a whole state, so a full queue refuses the newest.
    /// Ultra Mode repairs it only above 1 % measured loss (input is
    /// repaired at any loss).
    Screen,
    /// Control and terminal bytes: before everything else but screen state.
    Interactive,
    /// Remote desktop media: after interactive traffic, dropped when stale.
    Media,
    /// Everything that can wait: after media.
    Bulk,
}

impl Priority {
    /// The Braid class this priority schedules (RFD 0164 B5).
    pub const fn braid_class(self) -> cmux_braid_class::Class {
        use cmux_braid_class::Class;
        match self {
            Self::Screen | Self::Media => Class::State,
            Self::Interactive => Class::Input,
            Self::Bulk => Class::Bulk,
        }
    }
}

/// Datagrams the datagram service dropped, by reason, since the tunnel
/// started. Shared between the driver and [`crate::WgNet::datagram_drops`].
#[derive(Debug, Default)]
pub(crate) struct DropCounters {
    pub(crate) media_stale: AtomicU64,
    pub(crate) media_full: AtomicU64,
    pub(crate) interactive_full: AtomicU64,
    pub(crate) screen_full: AtomicU64,
    pub(crate) bulk_full: AtomicU64,
    pub(crate) inbox_full: AtomicU64,
}

impl DropCounters {
    pub(crate) fn count(counter: &AtomicU64) {
        counter.fetch_add(1, Ordering::Relaxed);
    }
}

#[derive(Debug, Default)]
pub(crate) struct Pacer {
    /// Datagrams dropped (stale media, a full class queue).
    pub(crate) drops: Arc<DropCounters>,
    connections: HashMap<Flow, Connection>,
    /// Packets from the TCP stack that are not TCP (rare): first, unpaced.
    other: VecDeque<Vec<u8>>,
    /// Screen-state datagrams: right after `other`, unpaced.
    screen: VecDeque<Vec<u8>>,
    /// Interactive datagrams: right after `screen`, unpaced.
    interactive: VecDeque<Vec<u8>>,
    media: VecDeque<(Instant, Vec<u8>)>,
    bulk: VecDeque<Vec<u8>>,
    /// Earliest departure of the next bulk datagram: bulk datagrams are
    /// paced at the floor rate of a connection with the largest smoothed RTT.
    bulk_next_free: Option<Instant>,
    /// Bytes the bulk connections sent minus bytes the bulk datagrams sent,
    /// while both had something queued: positive means the datagrams go
    /// next.
    bulk_lead: i64,
    /// Packets from the TCP stack (connection queues and `other`).
    queued: usize,
    /// Segments the stack sent again (lost, or so TCP thinks) since the last
    /// [`Pacer::take_resent`]; a keepalive is not one.
    resent: u64,
    /// The stack was told the path changed (see [`Pacer::path_changed`]):
    /// what it sends again now is forced, not lost.
    forced: bool,
    /// Ranks by TCP port, either end's ([`Pacer::set_port_rank`]). Empty: every connection
    /// is [`UNRANKED`], and nothing is held for rank.
    port_ranks: Vec<(u16, u8)>,
    /// The virtual time of the weighted connection that sent last: where one that had
    /// nothing to send starts from.
    vclock: u64,
    /// Bytes banked for the strict ranks a strict rank past [`ABSOLUTE_RANKS`] holds.
    guard: u64,
}

impl Pacer {
    /// Rank the bulk connections with `port` at either end (lower goes first, a port not
    /// named is [`UNRANKED`]): see the module documentation. A port named again takes the new
    /// rank, and connections open now are ranked again. With no port named (the default)
    /// nothing is held for rank.
    pub(crate) fn set_port_rank(&mut self, port: u16, rank: u8) {
        self.port_ranks.retain(|(named, _)| *named != port);
        self.port_ranks.push((port, rank));
        let ranks = &self.port_ranks;
        for (flow, connection) in &mut self.connections {
            connection.rank = rank_of(ranks, flow.1, flow.3);
        }
    }

    /// What holds connections for rank now; nothing when no rank is set.
    fn holders(&self) -> Holders {
        let mut holders = Holders { guard: self.guard, ..Holders::default() };
        if self.port_ranks.is_empty() {
            return holders;
        }
        let mut worst = None::<u8>;
        for connection in self.connections.values() {
            if connection.queue.is_empty() || connection.interactive() {
                continue;
            }
            if connection.rank <= STRICT_RANKS {
                holders.strict =
                    Some(holders.strict.map_or(connection.rank, |best| best.min(connection.rank)));
                worst = Some(worst.map_or(connection.rank, |worst| worst.max(connection.rank)));
            } else if connection.window_open() {
                // One its own delay window holds waits for an ACK: the others go on meanwhile.
                holders.vtime = Some(
                    holders.vtime.map_or(connection.vtime, |least| least.min(connection.vtime)),
                );
            }
        }
        holders.strict_waits = worst > holders.strict;
        holders
    }

    /// Trace only (`CMUX_WG_STALL_TRACE`): what the pacer holds, one line.
    pub(crate) fn trace_state(&self, now: Instant) -> String {
        use std::fmt::Write as _;
        let mut out = format!(
            "queued={} other={} screen={} interactive={} media={} bulk={}",
            self.queued,
            self.other.len(),
            self.screen.len(),
            self.interactive.len(),
            self.media.len(),
            self.bulk.len()
        );
        for (flow, c) in &self.connections {
            let _ = write!(
                out,
                " [{}:{}->{}:{} q={} free_in_ms={} emitted={:?} max={:?} una={:?} una_win={:?} rcv_max={:?} dwin={:?} srtt={:?} seen_ago_ms={}]",
                flow.0,
                flow.1,
                flow.2,
                flow.3,
                c.queue.len(),
                c.next_free.saturating_duration_since(now).as_millis(),
                c.snd_emitted,
                c.snd_max,
                c.snd_una,
                c.una_window,
                c.rcv_max,
                c.delay.window(),
                c.srtt,
                now.saturating_duration_since(c.last_seen).as_millis()
            );
        }
        out
    }

    /// Test support: the delay window's base delay of the connection from
    /// port `local` to port `remote`.
    #[cfg(test)]
    pub(crate) fn delay_base(&self, local: u16, remote: u16) -> Option<Duration> {
        self.connections
            .iter()
            .find(|(flow, _)| flow.1 == local && flow.3 == remote)
            .and_then(|(_, connection)| connection.delay.base())
    }

    pub(crate) fn has_room(&self) -> bool {
        self.queued < MAX_QUEUED
    }

    /// Fresh bytes of the connection from `local` to `remote` that the stack
    /// emitted and that still wait here, held by the pace or the delay
    /// window. To smoltcp they are sent; to a frame written after them they
    /// are a queue like its socket's unsent bytes ([`crate::send_gate`]).
    pub(crate) fn held(&self, local: SocketAddr, remote: SocketAddr) -> usize {
        let flow = (local.ip(), local.port(), remote.ip(), remote.port());
        self.connections
            .get(&flow)
            .and_then(|connection| {
                let emitted = connection.snd_emitted?;
                let left = connection.snd_max?;
                after(emitted, left).then(|| emitted.wrapping_sub(left) as usize)
            })
            .unwrap_or(0)
    }

    /// The peer was silent and is heard again (a parked phone woke, a
    /// blackout ended): a segment timed before or during the silence would
    /// time the silence as a round trip. One such sample after a 60 s sleep
    /// put the smoothed RTT at about 7.5 s, so a resumed backlog left at a
    /// hundredth of the path's rate for seconds. Every connection's sample
    /// in flight is dropped; its next new segment starts another.
    pub(crate) fn forget_samples(&mut self) {
        for connection in self.connections.values_mut() {
            connection.timed = None;
        }
    }

    /// The largest smoothed RTT among the connections, if any measured one.
    pub(crate) fn srtt(&self) -> Option<Duration> {
        self.connections.values().filter_map(|connection| connection.srtt).max()
    }

    pub(crate) fn has_queued(&self) -> bool {
        self.queued > 0
            || !self.screen.is_empty()
            || !self.interactive.is_empty()
            || !self.media.is_empty()
            || !self.bulk.is_empty()
    }

    /// Everything queued, unpaced and in order per connection (shutdown).
    pub(crate) fn drain(&mut self) -> Vec<Vec<u8>> {
        self.queued = 0;
        let mut packets: Vec<Vec<u8>> = self.other.drain(..).collect();
        packets.extend(self.screen.drain(..));
        packets.extend(self.interactive.drain(..));
        packets.extend(self.media.drain(..).map(|(_, packet)| packet));
        packets.extend(self.bulk.drain(..));
        for connection in self.connections.values_mut() {
            packets.extend(connection.queue.drain(..));
        }
        packets
    }

    /// Queue one datagram of the datagram service in its class, within the
    /// class bound (see [`MAX_DATAGRAMS`]).
    pub(crate) fn push_datagram(&mut self, packet: Vec<u8>, priority: Priority, now: Instant) {
        match priority {
            Priority::Screen if self.screen.len() < MAX_DATAGRAMS => self.screen.push_back(packet),
            Priority::Screen => DropCounters::count(&self.drops.screen_full),
            Priority::Interactive if self.interactive.len() < MAX_DATAGRAMS => {
                self.interactive.push_back(packet);
            }
            Priority::Bulk if self.bulk.len() < MAX_DATAGRAMS => self.bulk.push_back(packet),
            Priority::Interactive => DropCounters::count(&self.drops.interactive_full),
            Priority::Bulk => DropCounters::count(&self.drops.bulk_full),
            Priority::Media => {
                self.expire_media(now);
                if self.media.len() >= MAX_DATAGRAMS {
                    self.media.pop_front();
                    DropCounters::count(&self.drops.media_full);
                }
                self.media.push_back((now, packet));
            }
        }
    }

    /// Drop media datagrams older than [`MEDIA_MAX_AGE`], oldest first.
    fn expire_media(&mut self, now: Instant) {
        while self
            .media
            .front()
            .is_some_and(|(queued_at, _)| now.saturating_duration_since(*queued_at) > MEDIA_MAX_AGE)
        {
            self.media.pop_front();
            DropCounters::count(&self.drops.media_stale);
        }
    }

    /// Queue one packet the stack wants sent. True when it is new traffic
    /// (new sequence space, or not TCP), which keeps the session's timers
    /// running; a pure ACK, retransmission or keepalive is not.
    pub(crate) fn push(&mut self, packet: Vec<u8>, now: Instant) -> bool {
        self.queued += 1;
        let Some(segment) = segment(&packet) else {
            self.other.push_back(packet);
            return true;
        };
        let flow =
            (segment.source.0, segment.source.1, segment.destination.0, segment.destination.1);
        if !self.connections.contains_key(&flow) {
            self.connections.retain(|_, connection| {
                !connection.queue.is_empty()
                    || now.saturating_duration_since(connection.last_seen) < FORGET_AFTER
            });
        }
        let rank = rank_of(&self.port_ranks, flow.1, flow.3);
        let vclock = self.vclock;
        let connection = self.connections.entry(flow).or_insert_with(|| {
            let mut connection = Connection::new(now);
            connection.rank = rank;
            connection
        });
        // One that had no backlog banks no credit for the time it sent nothing.
        if connection.queue.is_empty() || connection.interactive() {
            connection.vtime = connection.vtime.max(vclock);
        }
        if opens_again(&segment, connection.snd_emitted) {
            connection.restart();
        }
        let fresh = connection.emitted(&segment);
        connection.emitted_ack(&segment);
        // Old sequence space past what the peer acknowledged: TCP sends it
        // again. A keepalive repeats the byte before `snd_una`, so it is not.
        let end = segment.seq.wrapping_add(segment.len);
        if !fresh
            && !self.forced
            && segment.len > 0
            && connection.snd_una.is_some_and(|una| after(end, una))
        {
            self.resent += 1;
            connection.delay.resent();
        }
        // Everything but fresh data goes ahead of the fresh data queued here
        // (TCP takes it in any order): the delay window holds that data until
        // an ACK arrives, and the peer's window waits on the ACKs, resends
        // and challenge ACKs this side sends. Queued behind held data, both
        // ends held each other's ACKs after a roam, and only one segment per
        // backed-off RTO got through (an airplane-mode resume stalled 10 s
        // instead of 5). A reset stays in order: it ends the data before it.
        if !fresh
            && !segment.reset
            && let Some(max) = connection.snd_max
            && let Some(at) = connection.queue.iter().position(|waiting| {
                self::segment(waiting).is_some_and(|queued| {
                    queued.len > 0 && after(queued.seq.wrapping_add(queued.len), max)
                })
            })
        {
            connection.queue.insert(at, packet);
            return fresh;
        }
        // A pure ACK (or window update, or keepalive probe) does not wait
        // behind fresh data the delay window may hold for an ACK from the
        // peer: the peer may be waiting for this one.
        if segment.len == 0
            && !segment.reset
            && let Some(at) = connection.first_unsent()
        {
            connection.queue.insert(at, packet);
            return fresh;
        }
        connection.queue.push_back(packet);
        fresh
    }

    /// Until [`Pacer::path_settled`], segments sent again are not counted
    /// in [`Pacer::take_resent`]: the stack resends what is in flight because
    /// it was told the path changed (or a silence ended), not because the
    /// segments were lost. Counted, an idle link whose ends send at the same
    /// moment took it as loss and turned ultra mode's Auto on.
    ///
    /// On another route (`route`) each connection's delay window starts
    /// over too: its base delay was the old route's
    /// ([`DelayWindow::path_changed`]). A silence that ended on the same
    /// route keeps it.
    pub(crate) fn path_changed(&mut self, route: bool) {
        self.forced = true;
        if route {
            for connection in self.connections.values_mut() {
                connection.delay.path_changed();
            }
        }
    }

    /// The resends forced by [`Pacer::path_changed`] were pushed.
    pub(crate) fn path_settled(&mut self) {
        self.forced = false;
    }

    /// Segments sent again since the last call (for ultra mode's Auto).
    pub(crate) fn take_resent(&mut self) -> u64 {
        std::mem::take(&mut self.resent)
    }

    /// A packet the stack received: its ACK feeds the sending connection.
    /// True when it is new traffic (new sequence space from the peer, or not
    /// TCP); a keepalive probe or a pure ACK is not.
    pub(crate) fn received(&mut self, packet: &[u8], now: Instant) -> bool {
        let Some(segment) = segment(packet) else { return true };
        let flow =
            (segment.destination.0, segment.destination.1, segment.source.0, segment.source.1);
        let Some(connection) = self.connections.get_mut(&flow) else {
            return segment.len > 0;
        };
        if opens_again(&segment, connection.rcv_max) {
            connection.restart();
        }
        if let Some(ack) = segment.ack {
            connection.acked(ack, segment.seq, segment.window, now);
        }
        let end = segment.seq.wrapping_add(segment.len);
        let fresh = segment.len > 0 && connection.rcv_max.is_none_or(|max| after(end, max));
        if fresh {
            connection.rcv_max = Some(end);
        }
        fresh
    }

    /// Raise the ACK of a received data segment that is below what the peer
    /// already acknowledged to that ACK, with the window the peer sent with
    /// it (fixing the TCP checksum), so the stack keeps its data. True when
    /// the packet changed.
    ///
    /// A segment overtaken by newer ones of its connection (a roam, a relay
    /// copy racing a direct copy, a carrier resending what went into a dead
    /// route) arrives with an ACK below SND.UNA. RFC 9293 3.10.7.4 ignores
    /// such an ACK and keeps the segment's data; smoltcp drops the whole
    /// segment. With data flowing both ways no pure duplicate ACKs trigger a
    /// fast retransmit, so the hole would wait for the 1 s minimum RTO. The
    /// new ACK is one the peer did send, so it says nothing new; the window
    /// goes with it, because smoltcp takes the window of every segment it
    /// accepts and an old one may be smaller (RFC 9293's SND.WL1/WL2 rule
    /// would skip it). An ACK more than 2^30 behind is not this
    /// connection's and stays as it is. Pure ACKs
    /// are left alone (raised, they would count as duplicate ACKs), and so
    /// are SYN and RST segments.
    pub(crate) fn refresh_stale_ack(&self, packet: &mut [u8]) -> bool {
        let Some(segment) = segment(packet) else { return false };
        let (Some(ack), true, false, false) =
            (segment.ack, segment.len > 0, segment.syn, segment.reset)
        else {
            return false;
        };
        let flow =
            (segment.destination.0, segment.destination.1, segment.source.0, segment.source.1);
        let Some(connection) = self.connections.get(&flow) else { return false };
        let (Some(una), Some(window)) = (connection.snd_una, connection.una_window) else {
            return false;
        };
        if !after(una, ack) || una.wrapping_sub(ack) >= 1 << 30 {
            return false;
        }
        let Some(tcp) = tcp_offset(packet) else { return false };
        let old = [(ack >> 16) as u16, ack as u16, segment.window];
        let new = [(una >> 16) as u16, una as u16, window];
        // The header bytes rewritten below: ack (8..12), window (14..16)
        // and checksum (16..18).
        let Some(header) = packet.get_mut(tcp..).and_then(|tcp| tcp.first_chunk_mut::<20>()) else {
            return false;
        };
        let [.., a0, a1, a2, a3, _, _, w0, w1, c0, c1, _, _] = header;
        let checksum = checksum_replace(u16::from_be_bytes([*c0, *c1]), &old, &new);
        [*a0, *a1, *a2, *a3] = una.to_be_bytes();
        [*w0, *w1] = window.to_be_bytes();
        [*c0, *c1] = checksum.to_be_bytes();
        true
    }

    /// The next packet allowed to leave at `now`, by class (see the module
    /// documentation). `Err` holds the earliest time a queued packet may
    /// leave.
    pub(crate) fn pop(&mut self, now: Instant) -> Result<Option<Vec<u8>>, Instant> {
        self.pop_classified(now).map(|popped| popped.map(|(packet, _)| packet))
    }

    /// [`pop`](Self::pop), with the class the packet left in: packets the
    /// stack emitted that are not TCP, interactive datagrams and connections
    /// are [`Priority::Interactive`], screen datagrams [`Priority::Screen`], paced bulk connections and bulk
    /// datagrams [`Priority::Bulk`].
    pub(crate) fn pop_classified(
        &mut self,
        now: Instant,
    ) -> Result<Option<(Vec<u8>, Priority)>, Instant> {
        if let Some(packet) = self.other.pop_front() {
            self.queued = self.queued.saturating_sub(1);
            return Ok(Some((packet, Priority::Interactive)));
        }
        if let Some(packet) = self.screen.pop_front() {
            return Ok(Some((packet, Priority::Screen)));
        }
        if let Some(packet) = self.interactive.pop_front() {
            return Ok(Some((packet, Priority::Interactive)));
        }
        if let Some(packet) = self.pop_connection(now, true) {
            return Ok(Some((packet, Priority::Interactive)));
        }
        if let Some(packet) = self.pop_held_ack(now) {
            return Ok(Some((packet, Priority::Interactive)));
        }
        self.expire_media(now);
        if let Some((_, packet)) = self.media.pop_front() {
            return Ok(Some((packet, Priority::Media)));
        }
        let datagram_turn = self.bulk_lead > 0;
        if !datagram_turn && let Some(packet) = self.pop_connection(now, false) {
            self.charge_bulk(packet.len());
            return Ok(Some((packet, Priority::Bulk)));
        }
        if let Some(packet) = self.pop_bulk_datagram(now) {
            self.charge_bulk_datagram(packet.len());
            return Ok(Some((packet, Priority::Bulk)));
        }
        if datagram_turn && let Some(packet) = self.pop_connection(now, false) {
            self.charge_bulk(packet.len());
            return Ok(Some((packet, Priority::Bulk)));
        }
        let bulk_free = self.bulk_next_free.filter(|_| !self.bulk.is_empty());
        let full = !self.has_room();
        let holders = self.holders();
        let earliest = self
            .connections
            .values()
            // One the window holds waits for an ACK, not a time (unless the
            // pacer is full; see `pop_connection`).
            .filter(|connection| !connection.queue.is_empty() && (full || connection.window_open()))
            // One a better rank holds waits for its one packet of the starve rule (or for
            // the better one's backlog to leave, which is a pop).
            .map(|connection| {
                if !full && connection.outranked(holders, now) {
                    connection.next_free.max(connection.data_left + STARVE_AFTER)
                } else {
                    connection.next_free
                }
            })
            .chain(bulk_free)
            .min();
        earliest.map_or(Ok(None), Err)
    }

    /// The next bulk datagram, if its pace allows it at `now`. Bulk datagrams
    /// leave at the floor rate of a connection with the largest smoothed RTT.
    fn pop_bulk_datagram(&mut self, now: Instant) -> Option<Vec<u8>> {
        let bulk_free = self.bulk_next_free.filter(|_| !self.bulk.is_empty());
        if self.bulk.is_empty() || bulk_free.is_some_and(|free| free > now) {
            return None;
        }
        let packet = self.bulk.pop_front()?;
        if let Some(srtt) = self.srtt() {
            let rate = GAIN * f64::from(MIN_FLIGHT) / srtt.as_secs_f64().max(1e-6);
            let start =
                bulk_free.map_or(now, |free| free.max(now.checked_sub(MAX_CREDIT).unwrap_or(now)));
            self.bulk_next_free = Some(start + Duration::from_secs_f64(packet.len() as f64 / rate));
        }
        Some(packet)
    }

    /// A bulk connection sent `bytes`.
    fn charge_bulk(&mut self, bytes: usize) {
        self.shift_bulk_lead(i64::try_from(bytes).unwrap_or(MAX_BULK_LEAD));
    }

    /// A bulk datagram of `bytes` left.
    fn charge_bulk_datagram(&mut self, bytes: usize) {
        self.shift_bulk_lead(-i64::try_from(bytes).unwrap_or(MAX_BULK_LEAD));
    }

    /// Move the bulk lead by `delta` while both sides have something queued;
    /// otherwise the sides start even next time.
    fn shift_bulk_lead(&mut self, delta: i64) {
        let connections_queued = self
            .connections
            .values()
            .any(|connection| !connection.queue.is_empty() && !connection.interactive());
        self.bulk_lead = if connections_queued && !self.bulk.is_empty() {
            (self.bulk_lead + delta).clamp(-MAX_BULK_LEAD, MAX_BULK_LEAD)
        } else {
            0
        };
    }

    /// The head of the shortest eligible queue among the interactive or the
    /// bulk connections; both are paced.
    ///
    /// A full pacer ([`MAX_QUEUED`]) sends its heads paced, delay window or
    /// not. Full, it refuses the stack, so a retransmission (the only thing
    /// that brings the ACK the window waits for once the flight was lost)
    /// cannot get in until something leaves: held, both wait on each other
    /// until the user timeout closes the link (the phone upload under duress
    /// sat at 4096 packets with nothing leaving for 60 s).
    fn pop_connection(&mut self, now: Instant, interactive: bool) -> Option<Vec<u8>> {
        let full = !self.has_room();
        let holders = if interactive { Holders::default() } else { self.holders() };
        let flow = self
            .connections
            .iter()
            .filter(|(_, connection)| {
                !connection.queue.is_empty()
                    && connection.interactive() == interactive
                    && connection.next_free <= now
                    && (full || (connection.window_open() && !connection.outranked(holders, now)))
            })
            // One its rank holds that may leave all the same (the starve rule, or a head
            // that is not fresh data) goes first: it is one packet. Then the strict ranks in
            // order, then the weighted ones by virtual time, then the shortest queue.
            // One on the guard goes before the rank that holds it: its share is banked.
            .min_by_key(|(_, connection)| {
                let tier = connection.rank.min(STRICT_RANKS.saturating_add(1));
                let vtime = if connection.rank > STRICT_RANKS { connection.vtime } else { 0 };
                let first = connection.held_by(holders) || connection.on_guard(holders);
                (!first, tier, vtime, connection.queue.len())
            })
            .map(|(flow, _)| *flow)?;
        let ranked = !self.port_ranks.is_empty();
        let connection = self.connections.get_mut(&flow)?;
        let on_guard = connection.on_guard(holders);
        let mut packet = connection.queue.pop_front()?;
        if on_guard {
            self.guard = self.guard.saturating_sub(packet.len() as u64);
        } else if !interactive
            && holders.strict == Some(connection.rank)
            && connection.rank > ABSOLUTE_RANKS
        {
            // What the holder sends banks the held strict ranks their part; with none
            // waiting nothing is banked.
            self.guard = if holders.strict_waits {
                (self.guard + packet.len() as u64 / (GUARD_PART - 1)).min(GUARD_MAX)
            } else {
                0
            };
        }
        if ranked && !interactive && connection.rank > STRICT_RANKS {
            self.vclock = connection.vtime;
            connection.vtime = connection
                .vtime
                .saturating_add(packet.len() as u64 * VTIME_SCALE / weight_of(connection.rank));
        }
        // Only packets `segment` parsed are queued on a connection.
        if let Some(segment) = segment(&packet) {
            connection.sent(&segment, packet.len(), now);
            connection.freshen(&mut packet, &segment);
        }
        self.queued = self.queued.saturating_sub(1);
        Some(packet)
    }

    /// A pure ACK for a connection whose newest ACK waits behind a head
    /// that cannot leave soon ([`Connection::ack_held`]); it leaves with
    /// the interactive class, unpaced (one per new ACK).
    fn pop_held_ack(&mut self, now: Instant) -> Option<Vec<u8>> {
        let holders = self.holders();
        let connection =
            self.connections.values_mut().find(|connection| connection.ack_held(now, holders))?;
        connection.held_ack()
    }
}

/// The rank of a connection between `local` and `remote` ports: the better one when both
/// ports are named.
fn rank_of(ranks: &[(u16, u8)], local: u16, remote: u16) -> u8 {
    ranks
        .iter()
        .filter(|(port, _)| *port == local || *port == remote)
        .map(|(_, rank)| *rank)
        .min()
        .unwrap_or(UNRANKED)
}

#[cfg(test)]
#[path = "pacing_rank_tests.rs"]
mod rank_tests;
