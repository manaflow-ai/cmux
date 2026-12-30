//! Ultra mode: spend extra bandwidth so a lossy link stops costing time.
//!
//! Every stream in the tunnel is TCP inside WireGuard, and smoltcp has no
//! SACK, so one lost datagram stalls its stream for a fast retransmit (one
//! round trip) or a retransmission timeout (200 ms to over 1 s). On a link
//! that drops 1 to 10 % of packets at random (cellular, hotel Wi-Fi, a long
//! international path) that is most of the latency. Ultra mode sends the
//! repair data up front, below WireGuard, so the receiver rebuilds a lost
//! datagram from what did arrive instead of waiting for TCP:
//!
//! - `dup` / `dupN` sends every datagram N times (default 2). The receiver
//!   needs no support: WireGuard's replay window drops the extra copies.
//!   Costs N times the bytes.
//! - `fec` / `fec:K:M` closes a group after K data datagrams or at the end of
//!   each driver pass, whichever comes first, and sends up to M parity
//!   datagrams after it. Parity `j` is the XOR of the ciphertexts of members
//!   `j, j + P, j + 2P, ...` (P parities in the group), so the receiver
//!   rebuilds any one lost member per parity, and a burst of up to P
//!   consecutive losses. Groups end at each pass so a lone keystroke is
//!   protected at once instead of waiting for K-1 more packets. Handshake
//!   messages are sent twice. A full group costs (K+M)/K of its datagrams;
//!   a parity is as long as the longest member it covers, and short groups
//!   (a pass with few datagrams) get a parity of their own, so bytes run
//!   higher in practice (1.25-1.35x for `fec:8:2` on the desktop bench) and
//!   never above twice the data bytes.
//! - `rs` / `rs:K:M` (default `rs:4:4`) groups datagrams the same way, but its
//!   parities are Reed-Solomon over GF(2^8) ([`crate::ultra_rs`]): any `n` of
//!   a group's parities rebuild any `n` of its lost members, wherever they
//!   fall, where XOR parity loses a group to two losses in one subgroup. A
//!   group of `n` members gets `ceil(n * M / K)` parities, and at least two
//!   (one when M is 1): most groups are a pass's one or two datagrams, and
//!   with one parity those are what still stall TCP at 10 % loss. Each parity
//!   is as long as the longest member, so a full group costs (K+M)/K and a
//!   lone datagram 3x; bytes stay under (1+M)x. It holds at loss rates where
//!   XOR parity collapses (10 %).
//!
//! A parity datagram is a header plus the XOR of ciphertexts; the WireGuard
//! header of a rebuilt datagram comes from the parity header, so a parity is
//! never larger than the largest member and fits the same path MTU. It
//! starts with [`TAG`], which no WireGuard or STUN message starts with: a
//! peer without ultra mode hands it to boringtun, which refuses it, so turning
//! the mode on never breaks an older peer, it only wastes the parity bytes.
//! Parity itself is not authenticated, so a receiver acts on parity only from
//! an origin (path and address) WireGuard has already authenticated a datagram
//! from, and keeps a data datagram (received or rebuilt) for rebuilding only
//! once WireGuard has authenticated that datagram itself. Rebuilding is
//! automatic: any side rebuilds from trusted parity, whatever its own mode.
//! Sending repair data is not learned from parity: the parity header is not
//! authenticated, and an on-path attacker could rewrap a genuine ciphertext as
//! parity whose rebuilt datagram authenticates, so a mode learned from parity
//! would be the attacker's choice. The two sides agree on the mode inside the
//! tunnel instead ([`crate::ultra_hello`]): each sends the mode it was started
//! with in an authenticated hello, and both send in the stronger of the two
//! ([`UltraMode::agree`]), so turning the mode on at one end protects both
//! directions.
//!
//! The mode is the `CMUX_WG_ULTRA` environment variable (`off`, `auto`, `dup`,
//! `dup3`, `fec`, `fec:8:2`, `rs`, `rs:8:4`), read when a tunnel starts, else
//! the app's setting in [`crate::WgConfig::ultra`] (desktop `remote.ultra`,
//! the iPhone's Settings → Transport → Ultra mode: Off, Auto or Always). Auto,
//! the default, sends no repair data until it sees loss ([`crate::ultra_auto`]).

use std::collections::VecDeque;
use std::io;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll, ready};

use cmux_transport::{DatagramClass, PathId, classify};
use tokio::time::Instant;

use crate::pacing::Priority;
use crate::ultra_auto::{LossMeter, LossSample};
use crate::ultra_loss::InboundLoss;
use crate::underlay::{DueProbes, Origin, Received, Underlay};

/// First byte of a parity datagram. WireGuard messages start with 1 to 4 and
/// STUN messages with two zero bits.
pub const TAG: u8 = 0xCF;
/// Parity header version for XOR parity.
const VERSION: u8 = 1;
/// Parity header version for Reed-Solomon parity: the same 16-byte layout,
/// with bytes 6-7 carrying the Reed-Solomon code of the members' lengths
/// instead of their XOR. A receiver that knows only version 1 ignores it.
const VERSION_RS: u8 = 2;
const PARITY_HEADER: usize = 16;
/// Type, receiver index and counter in front of a WireGuard data message's
/// ciphertext.
const WG_DATA_HEADER: usize = 16;
/// A WireGuard keepalive: a data message with an empty payload, so its
/// ciphertext is only the 16-byte Poly1305 tag.
const WG_KEEPALIVE_LEN: usize = WG_DATA_HEADER + 16;
/// Received data datagrams kept for rebuilding. Parity follows its group
/// within one pass, so a few groups' worth is enough.
const KEEP: usize = 256;
/// Longest ciphertext kept: a path MTU's worth with room to spare. Bigger
/// datagrams are not kept, so the kept set stays under 512 KiB.
const MAX_KEPT: usize = 2048;
/// Parities waiting for a late (reordered) member or for more parities of
/// their group, newest last.
const PENDING: usize = 64;
/// Longest parity kept waiting: a parity covers members no longer than
/// [`MAX_KEPT`], so the waiting set stays under 132 KiB.
const MAX_PENDING_PARITY: usize = PARITY_HEADER + MAX_KEPT;
/// Origins WireGuard authenticated, newest last (paths of a multipath carrier,
/// and the address after a roam).
const TRUSTED: usize = 8;
/// Parity datagrams one `poll_recv` reads before it yields, so a flood of them
/// (trusted or not) cannot keep the driver from its other work.
const PARITY_PER_POLL: usize = 64;
const MAX_GROUP: u8 = 32;
const MAX_PARITY: u8 = 15;
const MAX_COPIES: u8 = 4;
/// The most bytes per data byte a peer can ask this side to send: a peer's
/// mode is taken up only when its full groups cost at most this many
/// datagrams per data datagram, and in a mode taken up from the peer the
/// bytes of each group (its datagrams and their repair) stay within this
/// multiple of its data bytes ([`rs_parity_datagrams`]).
const MAX_AGREED_OVERHEAD: u32 = 4;
/// Auto's floor under its first loss. Auto starts with repair off, so the
/// first loss of a keystroke's echo (and any after Auto turned itself off)
/// waits for TCP: a round trip when later segments draw a SACK, a 200 ms or
/// longer timeout when none does. At 1 % loss that is a stall every second or
/// two on a cellular path. While repair is off, each interactive datagram of at
/// most [`FLOOR_MAX_DATAGRAM`] bytes (a keystroke, its echo, an ACK) is
/// grouped with the ones sent in the same pass and followed by one
/// Reed-Solomon parity, which rebuilds one lost member of the group a one-way
/// delay after the loss. Bulk datagrams and anything bigger send nothing
/// extra, so a clean download still sends the bytes it sends with repair off.
/// The wire is unchanged: the receiver rebuilds from trusted parity
/// whatever its own mode (a build without ultra mode refuses the parity).
pub(crate) const FLOOR_MODE: UltraMode = UltraMode::Rs { group: FLOOR_GROUP, parity: 1 };
const FLOOR_GROUP: u8 = 4;
/// Longest datagram (header included) the floor protects.
const FLOOR_MAX_DATAGRAM: usize = 256;
/// The environment variable that turns the mode on.
pub const ENV: &str = "CMUX_WG_ULTRA";
/// The tunnel's TCP congestion control. Unset or `bbr`: the model-based
/// controller (RFD 0142 O1), whose window follows the measured bottleneck
/// rate and minimum RTT, so random loss does not shrink it. `cubic`: the
/// loss-based controller cmux-wg used before. `none`: no congestion control,
/// so each stream runs at what its window and the pacer allow (bounded by the
/// stream window); for benches, as it is unfair to other traffic on a
/// congested link.
pub const CC_ENV: &str = "CMUX_WG_ULTRA_CC";

/// Parities per group for bulk data (the pacer's bulk class: paced TCP
/// transfers), at most the mode's own. Bulk needs its repair at any loss (a
/// loss gate cut 50 ms / 2 % echo-flood goodput from 18.1 to 2.1 Mbit/s,
/// RFD 0164 row 106), but not the four parities per four data datagrams
/// input gets: a lost bulk datagram costs TCP a fast retransmit, a lost
/// keystroke costs a visible stall. Two parities rebuild any two losses of a
/// group of four. Measured at 50 ms (median of 3, echo-flood goodput in
/// Mbit/s, bulk parity 4 / 2 / 1): 0.5 % loss 70.5 / 82.4 / 75.8, 1 % loss
/// 68.5 / 74.4 / 45.5, 2 % loss 49.1 / 55.6 / 33.6; one parity loses goodput
/// from 1 % loss up, two match four at half the parity bytes.
const BULK_PARITY: u8 = 2;
/// Benches only: the cap on bulk parities per group (1 to 15), in place of
/// [`BULK_PARITY`]. A cap, not a count: a bulk group sends the smaller of
/// this and the mode's own parities, so a value above the mode's changes
/// nothing (`Fec { group: 4, parity: 4 }` with 8 still sends 4).
pub const BULK_PARITY_ENV: &str = "CMUX_WG_ULTRA_BULK_PARITY";

/// Bulk parities per group: [`BULK_PARITY_ENV`] when set and in range, else
/// [`BULK_PARITY`]. Read once per process.
fn bulk_parity() -> u8 {
    static PARITY: std::sync::OnceLock<u8> = std::sync::OnceLock::new();
    *PARITY.get_or_init(|| bulk_parity_from(std::env::var(BULK_PARITY_ENV).ok().as_deref()))
}

pub(crate) fn bulk_parity_from(value: Option<&str>) -> u8 {
    value
        .and_then(|value| value.trim().parse::<u8>().ok())
        .filter(|parity| (1..=MAX_PARITY).contains(parity))
        .unwrap_or(BULK_PARITY)
}

/// Benches only: `class` makes remote desktop media (`Priority::Media`) follow
/// its Braid class's repair rule (class 1, state: copies or parity only above
/// 1 % measured loss) instead of being repaired at any loss, so the two can be
/// measured against each other (RFD 0164 B6; numbers at [`UltraUnderlay::repairs`]).
/// Anything else, or unset, keeps media repaired at any loss.
pub const MEDIA_REPAIR_ENV: &str = "CMUX_WG_ULTRA_MEDIA_REPAIR";

/// Whether media follows its class's repair rule ([`MEDIA_REPAIR_ENV`]). Read
/// once per process.
pub(crate) fn media_follows_class() -> bool {
    static CLASS: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *CLASS.get_or_init(|| media_follows_class_from(std::env::var(MEDIA_REPAIR_ENV).ok().as_deref()))
}

pub(crate) fn media_follows_class_from(value: Option<&str>) -> bool {
    value.is_some_and(|value| value.trim() == "class")
}

/// Whether `datagram` is an ultra-mode parity datagram. A carrier that
/// classifies datagrams by shape should give parity the class the tunnel's
/// pacer sent it in, not treat it as control.
pub fn is_parity(datagram: &[u8]) -> bool {
    datagram.first() == Some(&TAG)
}

/// The congestion control [`CC_ENV`] asks for; BBR when unset or unknown.
pub(crate) fn congestion_from_env() -> smoltcp::socket::tcp::CongestionControl {
    if crate::testing::CUBIC_PINNED.get() {
        return smoltcp::socket::tcp::CongestionControl::Cubic;
    }
    congestion_from(std::env::var(CC_ENV).ok().as_deref())
}

pub(crate) fn congestion_from(value: Option<&str>) -> smoltcp::socket::tcp::CongestionControl {
    use smoltcp::socket::tcp::CongestionControl;
    match value.map(str::trim) {
        Some(v) if v.eq_ignore_ascii_case("none") => CongestionControl::None,
        Some(v) if v.eq_ignore_ascii_case("cubic") => CongestionControl::Cubic,
        _ => CongestionControl::Bbr,
    }
}

/// How much repair data a tunnel sends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum UltraMode {
    #[default]
    Off,
    /// Every datagram `copies` times.
    Duplicate { copies: u8 },
    /// Up to `parity` XOR parities per group of up to `group` data datagrams.
    Fec { group: u8, parity: u8 },
    /// Up to `parity` Reed-Solomon parities per group of up to `group` data
    /// datagrams: any `parity` losses in a full group are rebuilt.
    Rs { group: u8, parity: u8 },
}

impl UltraMode {
    /// `off`, `dup`, `dupN`, `fec`, `fec:K:M`, `rs` or `rs:K:M`; `None` for
    /// anything else.
    fn strip_prefix_ignore_ascii_case<'a>(text: &'a str, prefix: &str) -> Option<&'a str> {
        let head = text.get(..prefix.len())?;
        head.eq_ignore_ascii_case(prefix).then(|| text.get(prefix.len()..)).flatten()
    }

    pub fn parse(text: &str) -> Option<Self> {
        let text = text.trim();
        if text.is_empty()
            || text == "0"
            || text.eq_ignore_ascii_case("off")
            || text.eq_ignore_ascii_case("false")
        {
            return Some(Self::Off);
        }
        if text.eq_ignore_ascii_case("dup") {
            return Some(Self::Duplicate { copies: 2 });
        }
        if text.eq_ignore_ascii_case("fec") {
            return Some(Self::Fec { group: 8, parity: 2 });
        }
        if text.eq_ignore_ascii_case("rs") {
            return Some(Self::Rs { group: 4, parity: 4 });
        }
        if let Some(copies) = Self::strip_prefix_ignore_ascii_case(text, "dup") {
            let copies: u8 = copies.trim_start_matches(':').parse().ok()?;
            return (2..=MAX_COPIES).contains(&copies).then_some(Self::Duplicate { copies });
        }
        let (rs, rest) = match Self::strip_prefix_ignore_ascii_case(text, "rs:") {
            Some(rest) => (true, rest),
            None => (false, Self::strip_prefix_ignore_ascii_case(text, "fec:")?),
        };
        let (group, parity) = rest.split_once(':')?;
        let (group, parity): (u8, u8) = (group.parse().ok()?, parity.parse().ok()?);
        if rs { Self::rs(group, parity) } else { Self::fec(group, parity) }
    }

    /// This mode within the limits [`UltraMode::parse`] accepts: a value
    /// built in code with out-of-range fields becomes the nearest valid mode,
    /// or off.
    fn normalized(self) -> Self {
        match self {
            Self::Off => Self::Off,
            Self::Duplicate { copies } if copies < 2 => Self::Off,
            Self::Duplicate { copies } => Self::Duplicate { copies: copies.min(MAX_COPIES) },
            Self::Fec { group, parity } => Self::fec(group, parity).unwrap_or(Self::Off),
            Self::Rs { group, parity } => Self::rs(group, parity).unwrap_or(Self::Off),
        }
    }

    /// Reed-Solomon parity may outnumber a group's members (a lone datagram
    /// with two parities survives any two of the three being lost).
    fn rs(group: u8, parity: u8) -> Option<Self> {
        ((1..=MAX_GROUP).contains(&group) && (1..=MAX_PARITY).contains(&parity))
            .then_some(Self::Rs { group, parity })
    }

    fn fec(group: u8, parity: u8) -> Option<Self> {
        ((1..=MAX_GROUP).contains(&group) && (1..=MAX_PARITY.min(group)).contains(&parity))
            .then_some(Self::Fec { group, parity })
    }

    /// The mode an app's "ultra mode" setting turns on: Reed-Solomon `rs:4:4`,
    /// which holds the lossless latency up to 10 % random loss on the desktop
    /// bench at about 2.4-2.9x the bytes (#38861).
    pub const SETTING: Self = Self::Rs { group: 4, parity: 4 };

    /// The mode a tunnel starts with: [`ENV`] when it is set and not empty
    /// (so `CMUX_WG_ULTRA=off` turns a setting's mode off for one run), else
    /// the app's `setting`, else off. An unreadable [`ENV`] is reported and
    /// the setting applies.
    pub fn resolve(setting: Option<Self>) -> Self {
        Self::resolve_with(std::env::var(ENV).ok().as_deref(), setting)
    }

    /// [`UltraMode::resolve`] with [`ENV`]'s value given.
    fn resolve_with(env: Option<&str>, setting: Option<Self>) -> Self {
        let fallback = setting.unwrap_or(Self::Off);
        match env.map(str::trim).filter(|text| !text.is_empty()) {
            None => fallback,
            Some(text) => Self::parse(text).unwrap_or_else(|| {
                eprintln!(
                    "{ENV}={text:?} is not off, dup, dupN, fec, fec:K:M, rs or rs:K:M; using {fallback:?}"
                );
                fallback
            }),
        }
    }

    /// The mode in [`ENV`], or off when it is unset or unreadable.
    pub fn from_env() -> Self {
        match std::env::var(ENV) {
            Ok(text) => Self::parse(&text).unwrap_or_else(|| {
                eprintln!(
                    "{ENV}={text:?} is not off, dup, dupN, fec, fec:K:M, rs or rs:K:M; ultra mode is off"
                );
                Self::Off
            }),
            Err(_) => Self::Off,
        }
    }

    /// Datagrams sent per data datagram: for FEC with full groups (bytes can
    /// run higher, at most 2x), and in every case for duplication.
    pub fn overhead_under_load(self) -> f64 {
        match self {
            Self::Off => 1.0,
            Self::Duplicate { copies } => f64::from(copies),
            Self::Fec { group, parity } | Self::Rs { group, parity } => {
                f64::from(group + parity) / f64::from(group)
            }
        }
    }

    /// The mode a side started with `own` sends in once the peer says it
    /// started with `peer`: the one that sends more repair data (ties go to
    /// the stronger code: Reed-Solomon, then XOR, then copies), so both sides
    /// land on the same mode. A peer's mode costing more than
    /// [`MAX_AGREED_OVERHEAD`] times the datagrams is not taken up (this
    /// side keeps `own`). Reed-Solomon parity is as long as a group's longest
    /// datagram, so the datagram count alone would let bytes run higher when
    /// sizes differ; a side sending in a mode it took up from the peer also
    /// caps each group's repair bytes, so an authenticated peer can ask this
    /// side for up to 4x the bytes, no more.
    pub fn agree(own: Self, peer: Self) -> Self {
        let (own, peer) = (own.normalized(), peer.normalized());
        let costly = peer.overhead_under_load() > f64::from(MAX_AGREED_OVERHEAD);
        if costly || own.strength_cmp(peer).is_ge() { own } else { peer }
    }

    /// A total order on modes: bytes sent, then the code, then its numbers.
    fn strength_cmp(self, other: Self) -> std::cmp::Ordering {
        let key = |mode: Self| {
            let (kind, a, b) = mode.wire();
            let rank = match mode {
                Self::Off => 0,
                Self::Duplicate { .. } => 1,
                Self::Fec { .. } => 2,
                Self::Rs { .. } => 3,
            };
            (mode.overhead_under_load(), rank, kind, b, a)
        };
        let ((left, l1, l2, l3, l4), (right, r1, r2, r3, r4)) = (key(self), key(other));
        left.total_cmp(&right).then((l1, l2, l3, l4).cmp(&(r1, r2, r3, r4)))
    }

    /// The mode as the hello carries it: a kind byte and two numbers.
    pub(crate) fn wire(self) -> (u8, u8, u8) {
        match self {
            Self::Off => (0, 0, 0),
            Self::Duplicate { copies } => (1, copies, 0),
            Self::Fec { group, parity } => (2, group, parity),
            Self::Rs { group, parity } => (3, group, parity),
        }
    }

    /// The mode a hello carries, within limits; off for a kind this side does
    /// not know.
    pub(crate) fn from_wire(kind: u8, a: u8, b: u8) -> Self {
        let mode = match kind {
            1 => Self::Duplicate { copies: a },
            2 => Self::Fec { group: a, parity: b },
            3 => Self::Rs { group: a, parity: b },
            _ => Self::Off,
        };
        mode.normalized()
    }

    /// The mode a bulk group closes in: the same code and group, at most
    /// [`bulk_parity`] parities. Copies are not cut: duplicating bulk is a
    /// mode someone chose by hand.
    fn for_bulk(self) -> Self {
        let cut = |parity: u8| parity.min(bulk_parity());
        match self {
            Self::Fec { group, parity } => Self::Fec { group, parity: cut(parity) },
            Self::Rs { group, parity } => Self::Rs { group, parity: cut(parity) },
            other => other,
        }
    }

    /// Parities for a group of `members`: in proportion to `parity / group`,
    /// at least one, so a small group pays no more than a full one would.
    fn parities_for(group: u8, parity: u8, members: usize) -> usize {
        let wanted = (members * usize::from(parity)).div_ceil(usize::from(group).max(1));
        wanted.clamp(1, usize::from(parity).min(members.max(1)))
    }

    /// Reed-Solomon parities for a group of `members`: in proportion like
    /// [`Self::parities_for`], not capped at the member count, and at least
    /// two (when `parity` allows), so a pass's lone datagram survives any two
    /// of its three datagrams being lost.
    fn rs_parities_for(group: u8, parity: u8, members: usize) -> usize {
        let wanted = (members * usize::from(parity)).div_ceil(usize::from(group).max(1));
        wanted.clamp(usize::from(parity).clamp(1, 2), usize::from(parity).max(1))
    }
}

/// What ultra mode did, for benches and diagnostics.
#[derive(Debug, Default)]
pub struct UltraCounters {
    /// Extra copies sent in duplicate mode, and handshakes sent twice.
    pub copies_sent: AtomicU64,
    pub parity_sent: AtomicU64,
    pub parity_received: AtomicU64,
    /// Datagrams rebuilt from parity.
    pub recovered: AtomicU64,
    /// Repair bytes sent beyond the data itself.
    pub overhead_bytes: AtomicU64,
    /// Bytes of the datagrams themselves, once each: the base the repair
    /// bytes are an overhead on.
    pub data_bytes: AtomicU64,
    /// Times Auto turned the repair data on.
    pub auto_on: AtomicU64,
    /// Segments the stack sent again that Auto was told of, and those of them taken back as
    /// not loss after all; counters skipped and known lost on the way in. All since the
    /// tunnel started ([`UltraUnderlay::note_pass`]).
    pub resent: AtomicU64,
    pub taken_back: AtomicU64,
    pub lost: AtomicU64,
    pub gaps: AtomicU64,
    /// The connection with the most data queued behind its delay window, as of the last
    /// pass: that window, its bytes on the wire and its segments queued (zero with none).
    pub held_window: AtomicU64,
    pub held_flight: AtomicU64,
    pub held_queued: AtomicU64,
    /// The repair data's turns, on or off, numbered and kept ([`RepairState`]).
    pub repair: tokio::sync::watch::Sender<pass::RepairTurns>,
}

/// A snapshot of [`UltraCounters`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct UltraStats {
    pub copies_sent: u64,
    pub parity_sent: u64,
    pub parity_received: u64,
    pub recovered: u64,
    pub overhead_bytes: u64,
    pub data_bytes: u64,
    pub auto_on: u64,
    pub resent: u64,
    pub taken_back: u64,
    pub lost: u64,
    pub gaps: u64,
    pub held_window: u64,
    pub held_flight: u64,
    pub held_queued: u64,
}

impl UltraCounters {
    pub fn snapshot(&self) -> UltraStats {
        UltraStats {
            copies_sent: self.copies_sent.load(Ordering::Relaxed),
            parity_sent: self.parity_sent.load(Ordering::Relaxed),
            parity_received: self.parity_received.load(Ordering::Relaxed),
            recovered: self.recovered.load(Ordering::Relaxed),
            overhead_bytes: self.overhead_bytes.load(Ordering::Relaxed),
            data_bytes: self.data_bytes.load(Ordering::Relaxed),
            auto_on: self.auto_on.load(Ordering::Relaxed),
            resent: self.resent.load(Ordering::Relaxed),
            taken_back: self.taken_back.load(Ordering::Relaxed),
            lost: self.lost.load(Ordering::Relaxed),
            gaps: self.gaps.load(Ordering::Relaxed),
            held_window: self.held_window.load(Ordering::Relaxed),
            held_flight: self.held_flight.load(Ordering::Relaxed),
            held_queued: self.held_queued.load(Ordering::Relaxed),
        }
    }

    fn add(counter: &AtomicU64, by: u64) {
        counter.fetch_add(by, Ordering::Relaxed);
    }
}

/// The receiver index and counter of a WireGuard data message.
pub(crate) fn data_id(datagram: &[u8]) -> Option<([u8; 4], u64)> {
    if classify(datagram) != DatagramClass::WireGuardData {
        return None;
    }
    let index: [u8; 4] = datagram.get(4..8)?.try_into().ok()?;
    let counter: [u8; 8] = datagram.get(8..16)?.try_into().ok()?;
    Some((index, u64::from_le_bytes(counter)))
}

/// A WireGuard keepalive past a session's first message: it carries nothing,
/// and a lost one is replaced by the next (the air floor sends one every few
/// seconds on an idle link), so it gets no copies, parity or group. Before,
/// Auto's floor or repair made each idle keepalive its own group with one or
/// two 32-byte parities: two or three datagrams per keepalive on the radio.
/// Counter 0 keeps its repair: an initiator's first keepalive confirms a new
/// handshake, and the responder cannot send until it arrives.
fn is_idle_keepalive(datagram: &[u8]) -> bool {
    datagram.len() == WG_KEEPALIVE_LEN && data_id(datagram).is_some_and(|(_, counter)| counter > 0)
}

#[path = "ultra_codec.rs"]
mod codec;
#[cfg(test)]
use codec::widen;
use codec::{
    Code, Group, GroupKey, Kept, Parity, Rebuild, parity_datagrams, parse_parity,
    rs_parity_datagrams,
};

/// The driver's underlay: the carrier it was given, plus ultra mode's repair
/// data on the way out and rebuilding on the way in. With the mode off and no
/// parity from the peer it only forwards.
pub(crate) struct UltraUnderlay {
    inner: Box<dyn Underlay>,
    mode: UltraMode,
    /// The mode this side was started with; a different `mode` was taken up
    /// from the peer, and its repair bytes are capped.
    configured: UltraMode,
    /// The network is metered (or the peer's is): repair bytes stay within
    /// `ultra_auto::METERED_OVERHEAD` times the data.
    metered: bool,
    /// Auto's floor: while repair data is off, a tiny interactive datagram
    /// still gets one parity ([`FLOOR_MODE`]). See [`UltraUnderlay::set_floor`].
    floor: bool,
    /// Loss on the way in, for Auto.
    meter: LossMeter,
    /// Loss on the way in over about the last 1000 datagrams: what the
    /// screen class's repair threshold reads.
    /// It also holds the loss reports each way (RFD 0164 B6).
    window: InboundLoss,
    /// What the meter saw since Auto last read it (`take_loss`).
    unread: LossSample,
    group: Option<Group>,
    /// The pacer holds data it will release on its own clock ([`UltraUnderlay::hold_bulk`]).
    holding: bool,
    /// Repair bytes the bulk class may still send ([`UltraUnderlay::bulk_parities`]).
    bulk_credit: i64,
    received: Kept,
    /// Rebuild from parity: on when this side sends FEC or the peer does.
    /// While off, only datagrams Auto's floor protects are kept.
    decoding: bool,
    /// Parities still waiting for a member, with where they came from.
    pending: VecDeque<(Vec<u8>, Origin)>,
    /// Origins WireGuard authenticated a datagram from.
    trusted: VecDeque<Origin>,
    /// Rebuilt datagrams for the tunnel, with where their parity came from.
    rebuilt: VecDeque<(Vec<u8>, Origin)>,
    /// The data datagram just handed to the tunnel: kept for rebuilding only
    /// once WireGuard authenticates it, so a forged one cannot move a
    /// session's counter epoch or fill the kept set.
    /// Staged whatever the mode, so a hello that turns rebuilding on can
    /// still keep the datagram that carried it.
    staged: Option<([u8; 4], u64)>,
    staged_bytes: Vec<u8>,
    /// The staged datagram was rebuilt from parity.
    staged_rebuilt: bool,
    counters: Arc<UltraCounters>,
    /// Measurement only (`testing::set_receive_tap`): the wire size of each
    /// parity datagram consumed here since the driver last took them.
    tapped_parity: Vec<usize>,
}

impl UltraUnderlay {
    pub(crate) fn new(
        inner: Box<dyn Underlay>,
        mode: UltraMode,
        counters: Arc<UltraCounters>,
    ) -> Self {
        let mode = mode.normalized();
        let reorders = inner.reorders();
        Self {
            inner,
            decoding: matches!(mode, UltraMode::Fec { .. } | UltraMode::Rs { .. }),
            mode,
            configured: mode,
            metered: false,
            floor: false,
            meter: LossMeter::on_carrier(reorders),
            window: InboundLoss::default(),
            unread: LossSample::default(),
            group: None,
            holding: false,
            bulk_credit: 0,
            received: Kept::default(),
            pending: VecDeque::new(),
            trusted: VecDeque::new(),
            rebuilt: VecDeque::new(),
            staged: None,
            staged_bytes: Vec::new(),
            staged_rebuilt: false,
            counters,
            tapped_parity: Vec::new(),
        }
    }

    /// Carry on over a new carrier after a network change; the mode stays.
    pub(crate) fn replace(&mut self, inner: Box<dyn Underlay>) {
        self.close_group();
        self.meter.set_reorders(inner.reorders());
        self.inner = inner;
        self.rebuilt.clear();
        self.pending.clear();
        self.trusted.clear();
    }

    fn forward(&mut self, datagram: &[u8], priority: Option<Priority>) {
        // Screen is Interactive to the carrier; only repair tells them apart.
        let priority =
            priority.map(|p| if p == Priority::Screen { Priority::Interactive } else { p });
        match priority {
            Some(priority) => self.inner.send_classified(datagram, priority),
            None => self.inner.send(datagram),
        }
    }

    /// Move what the meter saw into the window and the unread sample.
    fn fold_loss(&mut self) {
        let sample = self.meter.take();
        self.window.add(sample);
        self.unread.gaps += sample.gaps;
        self.unread.late += sample.late;
        self.unread.lost += sample.lost;
        self.unread.received += sample.received;
    }

    /// Whether a datagram of this class gets copies or parity: input at any
    /// loss (Auto decides when repair is on at all), screen state only above
    /// 1 % measured loss. Bulk keeps repair, with fewer parities per group
    /// ([`BULK_PARITY`]): the pacer's bulk
    /// class is mostly paced TCP connections, and with no repair their
    /// goodput at 50 ms / 2 % loss fell from 16.8 to 2.1 Mbit/s
    /// (`link_stream_bench --workload echo-flood`). Datagrams of no class
    /// (handshakes, the tunnel's own) keep the mode's repair too.
    fn repairs(&mut self, priority: Option<Priority>) -> bool {
        match priority {
            // Remote desktop media keeps its repair at any loss. Measured under the 1 %
            // rule (RFD 0164 B6, MEDIA_REPAIR_ENV=class; 50 ms, 10 s, 60 fps): the rule
            // never turns repair on, since the window reads loss on the way in after
            // repair, not the media direction's; 5 % loss then lost 101 of 596 frames
            // (49.5 on-time fps) against 2 (59.4) for 1.8x to 2x parity bytes.
            None => true,
            Some(Priority::Media) if !media_follows_class() => true,
            Some(priority) => priority.braid_class().repairs_at(|| self.class_loss(priority)),
        }
    }

    /// The loss a class's repair rule reads: above 1 % on the way in, and
    /// for media (only under [`MEDIA_REPAIR_ENV`]) also the peer's report.
    fn class_loss(&mut self, priority: Priority) -> bool {
        self.fold_loss();
        self.window.lossy_for(priority == Priority::Media)
    }

    /// Take the peer's latest report of its loss on the way in, and return
    /// whether to tell the peer this side loses media on the way in (media's line)
    /// ([`InboundLoss::report`]).
    pub(crate) fn trade_loss(&mut self, peer_lossy: bool) -> bool {
        self.fold_loss();
        self.window.set_peer(peer_lossy);
        self.window.report()
    }

    fn send_with(&mut self, datagram: &[u8], priority: Option<Priority>) {
        match priority {
            // Class 0 (input) goes on the best two paths; its repair below does not.
            Some(p) if p.braid_class().duplicates() => self.inner.send_duplicated(datagram, p),
            _ => self.forward(datagram, priority),
        }
        UltraCounters::add(&self.counters.data_bytes, datagram.len() as u64);
        if is_idle_keepalive(datagram) || !self.repairs(priority) {
            return;
        }
        // Repaired screen state groups with input.
        let priority =
            priority.map(|p| if p == Priority::Screen { Priority::Interactive } else { p });
        match self.mode {
            UltraMode::Off => {
                if self.floor
                    && priority == Some(Priority::Interactive)
                    && datagram.len() <= FLOOR_MAX_DATAGRAM
                    && let Some((index, counter)) = data_id(datagram)
                {
                    self.add_member(index, counter, datagram, priority, FLOOR_GROUP);
                }
            }
            UltraMode::Duplicate { copies } => {
                for _ in 1..copies {
                    self.forward(datagram, priority);
                }
                let extra = u64::from(copies - 1);
                UltraCounters::add(&self.counters.copies_sent, extra);
                UltraCounters::add(&self.counters.overhead_bytes, extra * datagram.len() as u64);
            }
            UltraMode::Fec { group, .. } | UltraMode::Rs { group, .. } => match data_id(datagram) {
                Some((index, counter)) => {
                    self.add_member(index, counter, datagram, priority, group);
                }
                None => {
                    // A lost handshake costs WireGuard a 5 s retry.
                    if matches!(
                        classify(datagram),
                        DatagramClass::WireGuardInitiation | DatagramClass::WireGuardResponse
                    ) {
                        self.forward(datagram, priority);
                        UltraCounters::add(&self.counters.copies_sent, 1);
                        UltraCounters::add(&self.counters.overhead_bytes, datagram.len() as u64);
                    }
                }
            },
        }
    }

    fn add_member(
        &mut self,
        index: [u8; 4],
        counter: u64,
        datagram: &[u8],
        priority: Option<Priority>,
        k: u8,
    ) {
        // One class per group: parity takes its group's class, so repair for
        // input never waits behind bulk data, and never hangs on it arriving.
        let follows = self.group.as_ref().is_some_and(|group| {
            group.index == index
                && group.first.wrapping_add(group.ciphertexts.len() as u64) == counter
                && (priority.is_none() || group.priority.is_none() || group.priority == priority)
        });
        if !follows {
            self.close_group();
        }
        let group = self.group.get_or_insert_with(|| Group {
            index,
            first: counter,
            ciphertexts: Vec::with_capacity(usize::from(k)),
            priority,
        });
        group.ciphertexts.push(datagram.get(WG_DATA_HEADER..).unwrap_or_default().to_vec());
        group.priority = priority.or(group.priority);
        if group.ciphertexts.len() >= usize::from(k) {
            self.close_group();
        }
    }

    fn close_group(&mut self) {
        self.close_group_at(false);
    }

    /// The most parities a bulk group cut short by another class may send, and the charge
    /// for them.
    ///
    /// A group holds consecutive datagrams of one class, so a transfer whose datagrams leave
    /// between others (the ACKs of what the peer sends, keystrokes) is cut into groups of one
    /// or two, and each was sent the two parities a short group gets: twice a lone
    /// datagram's bytes. Measured on a 1.5 Mbit/s path with nothing lost: 5.07 MB of repair
    /// beside 3.57 MB of an upload, which took 79.8 s for 27 s. So a group another class cut
    /// pays its parity from what the transfer's data earned, the mode's `parity / group` of
    /// its bytes (a half): a full group still gets its two parities, a lone datagram one every
    /// second time.
    ///
    /// A group that closes at the end of a pass with nothing held by the pacer is not one of
    /// those and is not charged ([`Self::close_group_at`]).
    fn bulk_parities(&mut self, group: &Group, k: u8, m: u8) -> usize {
        let parity = (PARITY_HEADER + group.ciphertexts.iter().map(Vec::len).max().unwrap_or(0))
            .max(1) as i64;
        let earned: usize =
            group.ciphertexts.iter().map(|member| PARITY_HEADER + member.len()).sum();
        self.bulk_credit += (earned * usize::from(m) / usize::from(k).max(1)) as i64;
        let most = usize::try_from(self.bulk_credit / parity).unwrap_or(0).min(usize::from(m));
        self.bulk_credit = (self.bulk_credit - most as i64 * parity).min(2 * parity);
        most
    }

    /// [`Self::close_group`]; `end`: the pass ended with nothing more of the flow held. Such a
    /// group gets the parities a group of its size always got, outside the bulk class's budget:
    /// they are the last of a flight, where a loss otherwise waits for a timeout. Paid from
    /// the budget instead (one parity, lent), a download through a link it fills took 1.98
    /// times as long as with repair off where it had taken 1.38 (`tests/ultra_saturated.rs`).
    fn close_group_at(&mut self, end: bool) {
        let Some(group) = self.group.take() else { return };
        let mode = if self.mode == UltraMode::Off && self.floor { FLOOR_MODE } else { self.mode };
        let mode = if group.priority == Some(Priority::Bulk) { mode.for_bulk() } else { mode };
        let parities = match mode {
            UltraMode::Fec { group: k, parity: m } => parity_datagrams(&group, k, m),
            UltraMode::Rs { group: k, parity: m } => {
                let cap = if self.metered {
                    Some(crate::ultra_auto::METERED_OVERHEAD)
                } else {
                    (self.mode != self.configured).then_some(MAX_AGREED_OVERHEAD)
                };
                let most = if group.priority == Some(Priority::Bulk) && !end {
                    self.bulk_parities(&group, k, m)
                } else {
                    usize::MAX
                };
                rs_parity_datagrams(&group, k, m, cap, most)
            }
            UltraMode::Off | UltraMode::Duplicate { .. } => return,
        };
        for parity in parities {
            UltraCounters::add(&self.counters.parity_sent, 1);
            UltraCounters::add(&self.counters.overhead_bytes, parity.len() as u64);
            self.forward(&parity, group.priority);
        }
    }

    fn trusts(&self, origin: Origin) -> bool {
        self.trusted.contains(&origin)
    }

    /// Hold a data datagram handed to the tunnel until WireGuard says whether
    /// it is genuine (see [`Underlay::authenticated`]).
    fn stage(&mut self, datagram: &[u8]) {
        if let Some((index, counter)) = data_id(datagram) {
            let ciphertext = datagram.get(WG_DATA_HEADER..).unwrap_or_default();
            self.staged_bytes.clear();
            self.staged_bytes.extend_from_slice(ciphertext);
            self.staged = Some((index, counter));
        }
    }

    /// Send in `mode` from now on: the mode the two sides agreed inside the
    /// tunnel. A mode that sends parity also means the peer sends it, so
    /// rebuilding starts now, before the peer's first parity arrives.
    /// True when this turned repair on (the mode was off): the tunnel's TCP
    /// then stops counting losses of what was already in flight as
    /// congestion ([`crate::tcp_stack::TcpStack::link_repairs_losses`]).
    pub(super) fn switch_mode(&mut self, mode: UltraMode) -> bool {
        let mode = mode.normalized();
        if mode == self.mode {
            return false;
        }
        let turned_on = self.mode == UltraMode::Off;
        self.close_group();
        self.mode = mode;
        self.decoding |= matches!(mode, UltraMode::Fec { .. } | UltraMode::Rs { .. });
        turned_on
    }

    /// Auto's floor on or off (see [`FLOOR_MODE`]): set for a tunnel in Auto.
    pub(crate) fn set_floor(&mut self, floor: bool) {
        if floor != self.floor {
            self.close_group();
            self.floor = floor;
        }
    }

    /// Keep repair bytes within the metered cap, or stop keeping them.
    pub(crate) fn set_metered(&mut self, metered: bool) {
        if metered != self.metered {
            self.close_group();
            self.metered = metered;
        }
    }

    /// Loss on the way in since the last call (for Auto).
    pub(crate) fn take_loss(&mut self) -> LossSample {
        self.fold_loss();
        std::mem::take(&mut self.unread)
    }

    /// The peer's note, carried by the datagram the tunnel is handling, that
    /// `counters` of that datagram's session went out on another path: the
    /// meter does not count them as loss.
    pub(crate) fn off_path(&mut self, counters: &[u64]) {
        if let Some((index, _)) = self.staged {
            self.meter.off_path(index, counters);
        }
    }

    fn on_parity(&mut self, datagram: &[u8], origin: Origin) {
        // Parity is not authenticated: from anyone else it could make this
        // side buffer datagrams or spend bytes on parity of its own.
        if !self.trusts(origin) {
            return;
        }
        let Some(parity) = parse_parity(datagram) else { return };
        UltraCounters::add(&self.counters.parity_received, 1);
        // Every datagram is kept from the first trusted parity on; before
        // it only small ones were, so a first group of those is rebuilt.
        self.decoding = true;
        if parity.code == Code::ReedSolomon {
            if self.pending.is_empty() && self.received.group_is_whole(&parity) {
                return;
            }
            let key = parity.group_key();
            self.retry_rs_group(key, Some((datagram, origin)));
            return;
        }
        match self.received.rebuild(&parity) {
            Rebuild::Done(rebuilt) => self.on_rebuilt(rebuilt, origin),
            Rebuild::DoneAll(_) | Rebuild::Whole => {}
            Rebuild::Waiting => self.wait(datagram.to_vec(), origin),
        }
    }

    /// Keep a parity until a late member or a sibling parity arrives; the
    /// oldest goes when the waiting set is full.
    fn wait(&mut self, datagram: Vec<u8>, origin: Origin) {
        if datagram.len() > MAX_PENDING_PARITY {
            return;
        }
        while self.pending.len() >= PENDING {
            self.pending.pop_front();
        }
        self.pending.push_back((datagram, origin));
    }

    /// Try to rebuild the Reed-Solomon group `key` from every parity of it
    /// that arrived (the waiting ones and `new`): its parities go once the
    /// group is whole or rebuilt, and wait otherwise.
    fn retry_rs_group(&mut self, key: GroupKey, new: Option<(&[u8], Origin)>) {
        let mut siblings: Vec<(Vec<u8>, Origin)> = Vec::new();
        if !self.pending.is_empty() {
            let mut remaining = VecDeque::with_capacity(self.pending.len());
            for item in std::mem::take(&mut self.pending) {
                if parse_parity(&item.0).is_some_and(|parity| {
                    parity.code == Code::ReedSolomon && parity.group_key() == key
                }) {
                    siblings.push(item);
                } else {
                    remaining.push_back(item);
                }
            }
            self.pending = remaining;
        }
        let outcome = {
            let mut parsed: Vec<Parity<'_>> =
                Vec::with_capacity(siblings.len() + usize::from(new.is_some()));
            for (datagram, _) in &siblings {
                if let Some(parity) = parse_parity(datagram) {
                    parsed.push(parity);
                }
            }
            if let Some((datagram, _)) = new
                && let Some(parity) = parse_parity(datagram)
            {
                parsed.push(parity);
            }
            self.received.rebuild_rs(&parsed)
        };
        match outcome {
            Rebuild::DoneAll(rebuilt) => {
                // Every sibling came from a trusted origin; the newest's is
                // where the tunnel would have received the lost ones.
                let Some(origin) = new.map(|(_, o)| o).or_else(|| siblings.last().map(|&(_, o)| o))
                else {
                    return;
                };
                for datagram in rebuilt {
                    self.on_rebuilt(datagram, origin);
                }
            }
            Rebuild::Done(_) | Rebuild::Whole => {}
            Rebuild::Waiting => {
                for (datagram, origin) in siblings {
                    self.wait(datagram, origin);
                }
                if let Some((datagram, origin)) = new {
                    self.wait(datagram.to_vec(), origin);
                }
            }
        }
    }

    fn on_rebuilt(&mut self, rebuilt: Vec<u8>, origin: Origin) {
        UltraCounters::add(&self.counters.recovered, 1);
        self.rebuilt.push_back((rebuilt, origin));
    }

    /// WireGuard authenticated a data datagram: keep it, and retry the
    /// waiting parities whose subgroup it belongs to.
    fn on_data(&mut self, index: [u8; 4], counter: u64, ciphertext: &[u8]) {
        // The session's first datagram fixes its counter epoch, which a
        // parity that arrived before it needed to place its group.
        let new_epoch = !self.received.newest.contains_key(&index);
        self.received.keep(index, counter, ciphertext);
        if self.pending.is_empty() {
            return;
        }
        let mut waiting = std::mem::take(&mut self.pending);
        let mut done = Vec::new();
        let mut rs_groups: Vec<GroupKey> = Vec::new();
        waiting.retain(|(datagram, origin)| {
            let Some(parity) = parse_parity(datagram) else { return false };
            if parity.code == Code::ReedSolomon {
                let covers = parity.index == index
                    && (new_epoch
                        || self.received.first(&parity).is_some_and(|first| {
                            counter.wrapping_sub(first) < parity.members as u64
                        }));
                if covers && !rs_groups.contains(&parity.group_key()) {
                    rs_groups.push(parity.group_key());
                }
                return true;
            }
            let covers = parity.index == index
                && (new_epoch
                    || self.received.first(&parity).is_some_and(|first| {
                        let offset = counter.wrapping_sub(first);
                        offset < parity.members as u64
                            && offset as usize % parity.parities == parity.j
                    }));
            if !covers {
                return true;
            }
            match self.received.rebuild(&parity) {
                Rebuild::Done(rebuilt) => {
                    done.push((rebuilt, *origin));
                    false
                }
                Rebuild::DoneAll(_) | Rebuild::Whole => false,
                Rebuild::Waiting => true,
            }
        });
        self.pending = waiting;
        for (rebuilt, origin) in done {
            self.on_rebuilt(rebuilt, origin);
        }
        for key in rs_groups {
            self.retry_rs_group(key, None);
        }
    }
}

impl Underlay for UltraUnderlay {
    fn send(&mut self, datagram: &[u8]) {
        self.send_with(datagram, None);
    }

    fn send_classified(&mut self, datagram: &[u8], priority: Priority) {
        self.send_with(datagram, Some(priority));
    }

    fn send_on(&mut self, path: PathId, datagram: &[u8]) {
        self.inner.send_on(path, datagram);
    }

    /// Alone and unrepaired: no copies, no parity, and no group (a group
    /// it opened would close behind it with parity of its own).
    fn send_liveness(&mut self, datagram: &[u8], answer: bool) {
        self.inner.send_liveness(datagram, answer);
        UltraCounters::add(&self.counters.data_bytes, datagram.len() as u64);
    }

    fn hold_routine_probes(&mut self, floor: Option<Instant>) {
        self.inner.hold_routine_probes(floor);
    }

    fn poll_probes(&mut self, now: Instant) -> DueProbes {
        self.inner.poll_probes(now)
    }

    fn on_pong(&mut self, path: PathId, id: u64, now: Instant) {
        self.inner.on_pong(path, id, now);
    }

    fn set_max_datagram(&mut self, bytes: usize) {
        self.inner.set_max_datagram(bytes);
    }

    /// The driver flushes at the end of every pass: a pass's datagrams are
    /// one group, so its parity leaves right behind them.
    fn flush(&mut self) {
        self.end_pass();
        self.inner.flush();
    }

    fn backlogged(&self) -> bool {
        self.inner.backlogged()
    }

    fn poll_flush(&mut self, cx: &mut Context<'_>) -> Poll<()> {
        self.inner.poll_flush(cx)
    }

    fn poll_recv(&mut self, cx: &mut Context<'_>, buffer: &mut [u8]) -> Poll<io::Result<Received>> {
        // Whatever the tunnel received last was authenticated by now, or not.
        self.staged = None;
        self.staged_rebuilt = false;
        let mut parities = 0;
        loop {
            if let Some((datagram, origin)) = self.rebuilt.pop_front() {
                if let Some(slot) = buffer.get_mut(..datagram.len()) {
                    slot.copy_from_slice(&datagram);
                    self.stage(&datagram);
                    self.staged_rebuilt = true;
                    return Poll::Ready(Ok(Received { len: datagram.len(), origin }));
                }
                continue;
            }
            let received = ready!(self.inner.poll_recv(cx, buffer))?;
            let Some(datagram) = buffer.get(..received.len) else {
                return Poll::Ready(Ok(received));
            };
            if datagram.first() == Some(&TAG) {
                // Parity from an origin WireGuard never authenticated is
                // dropped unread and uncopied.
                if self.trusts(received.origin) {
                    self.on_parity(datagram, received.origin);
                }
                if crate::testing::tapping() {
                    self.tapped_parity.push(received.len);
                }
                parities += 1;
                if parities >= PARITY_PER_POLL {
                    cx.waker().wake_by_ref();
                    return Poll::Pending;
                }
                continue;
            }
            self.stage(datagram);
            return Poll::Ready(Ok(received));
        }
    }

    /// The driver calls this right after handling the datagram `poll_recv`
    /// returned, when WireGuard authenticated it.
    fn authenticated(&mut self, origin: Origin) {
        let staged = self.staged.take();
        if let Some((index, counter)) = staged {
            self.meter.observe(index, counter, self.staged_rebuilt);
        }
        // Before the first trusted parity, small datagrams are kept anyway:
        // they are what Auto's floor protects, and a sender whose first
        // protected keystroke is lost sends that parity right behind it, so
        // its group (often of one) must already be kept to be rebuilt. Bulk
        // datagrams are not copied until parity shows the peer sends it.
        if let Some((index, counter)) = staged
            && (self.decoding || WG_DATA_HEADER + self.staged_bytes.len() <= FLOOR_MAX_DATAGRAM)
        {
            let ciphertext = std::mem::take(&mut self.staged_bytes);
            self.on_data(index, counter, &ciphertext);
            self.staged_bytes = ciphertext;
        }
        if !self.trusts(origin) {
            if self.trusted.len() >= TRUSTED {
                self.trusted.pop_front();
            }
            self.trusted.push_back(origin);
        }
        self.inner.authenticated(origin);
    }

    fn has_peer(&self) -> bool {
        self.inner.has_peer()
    }

    fn take_path_change(&mut self) -> bool {
        self.inner.take_path_change()
    }

    fn moved_to_new_route(&self) -> bool {
        self.inner.moved_to_new_route()
    }

    fn reorders(&self) -> bool {
        self.inner.reorders()
    }

    fn peer_hint(&self) -> Option<SocketAddr> {
        self.inner.peer_hint()
    }
}

#[path = "ultra_pass.rs"]
mod pass;
pub use pass::{RepairState, RepairWatch, RepairWhy};

#[cfg(test)]
#[path = "ultra_tests.rs"]
mod tests;
