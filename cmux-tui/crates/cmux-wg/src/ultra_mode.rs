//! Ultra repair mode parsing and congestion-control selection.

use super::{CC_ENV, ENV, MAX_AGREED_OVERHEAD, MAX_COPIES, MAX_GROUP, MAX_PARITY, bulk_parity};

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
        if text.len() > 3
            && text.as_bytes().get(..3).is_some_and(|p| p.eq_ignore_ascii_case(b"dup"))
        {
            let copies: u8 = text.get(3..)?.trim_start_matches(':').parse().ok()?;
            return (2..=MAX_COPIES).contains(&copies).then_some(Self::Duplicate { copies });
        }
        let (rs, rest) = if text.as_bytes().get(..3).is_some_and(|p| p.eq_ignore_ascii_case(b"rs:"))
        {
            (true, text.get(3..)?)
        } else if text.as_bytes().get(..4).is_some_and(|p| p.eq_ignore_ascii_case(b"fec:")) {
            (false, text.get(4..)?)
        } else {
            return None;
        };
        let (group, parity) = rest.split_once(':')?;
        let (group, parity): (u8, u8) = (group.parse().ok()?, parity.parse().ok()?);
        if rs { Self::rs(group, parity) } else { Self::fec(group, parity) }
    }

    /// This mode within the limits [`UltraMode::parse`] accepts: a value
    /// built in code with out-of-range fields becomes the nearest valid mode,
    /// or off.
    pub(super) fn normalized(self) -> Self {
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
    pub(super) fn rs(group: u8, parity: u8) -> Option<Self> {
        ((1..=MAX_GROUP).contains(&group) && (1..=MAX_PARITY).contains(&parity))
            .then_some(Self::Rs { group, parity })
    }

    pub(super) fn fec(group: u8, parity: u8) -> Option<Self> {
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
    pub(super) fn resolve_with(env: Option<&str>, setting: Option<Self>) -> Self {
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
                f64::from(group.saturating_add(parity)) / f64::from(group)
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
    pub(super) fn strength_cmp(self, other: Self) -> std::cmp::Ordering {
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
    pub(super) fn for_bulk(self) -> Self {
        let cut = |parity: u8| parity.min(bulk_parity());
        match self {
            Self::Fec { group, parity } => Self::Fec { group, parity: cut(parity) },
            Self::Rs { group, parity } => Self::Rs { group, parity: cut(parity) },
            other => other,
        }
    }

    /// Parities for a group of `members`: in proportion to `parity / group`,
    /// at least one, so a small group pays no more than a full one would.
    pub(super) fn parities_for(group: u8, parity: u8, members: usize) -> usize {
        let wanted =
            members.saturating_mul(usize::from(parity)).div_ceil(usize::from(group).max(1));
        wanted.clamp(1, usize::from(parity).min(members.max(1)))
    }

    /// Reed-Solomon parities for a group of `members`: in proportion like
    /// [`Self::parities_for`], not capped at the member count, and at least
    /// two (when `parity` allows), so a pass's lone datagram survives any two
    /// of its three datagrams being lost.
    pub(super) fn rs_parities_for(group: u8, parity: u8, members: usize) -> usize {
        let wanted =
            members.saturating_mul(usize::from(parity)).div_ceil(usize::from(group).max(1));
        wanted.clamp(usize::from(parity).clamp(1, 2), usize::from(parity).max(1))
    }
}
