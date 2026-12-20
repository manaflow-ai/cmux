//! Pure configuration types for ultra mode (`UltraMode` and `UltraChoice`).
//!
//! Kept free of `smoltcp`, `boringtun`, and the userspace TCP stack so callers
//! that only parse `WgConfig` and schedule idle timers (`cmux-wg-tun`) can
//! disable the default `stack` feature.

use std::sync::atomic::AtomicBool;

pub(crate) const MAX_GROUP: u8 = 32;
pub(crate) const MAX_PARITY: u8 = 15;
pub(crate) const MAX_COPIES: u8 = 4;
/// The most bytes per data byte a peer can ask this side to send: a peer's
/// mode is taken up only when its full groups cost at most this many
/// datagrams per data datagram, and in a mode taken up from the peer the
/// bytes of each group (its datagrams and their repair) stay within this
/// multiple of its data bytes.
pub(crate) const MAX_AGREED_OVERHEAD: u32 = 4;
/// The environment variable that turns the mode on.
pub const ENV: &str = "CMUX_WG_ULTRA";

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
        let text = text.trim().to_ascii_lowercase();
        match text.as_str() {
            "" | "off" | "0" | "false" => return Some(Self::Off),
            "dup" => return Some(Self::Duplicate { copies: 2 }),
            "fec" => return Some(Self::Fec { group: 8, parity: 2 }),
            "rs" => return Some(Self::Rs { group: 4, parity: 4 }),
            _ => {}
        }
        if let Some(copies) = text.strip_prefix("dup") {
            let copies: u8 = copies.trim_start_matches(':').parse().ok()?;
            return (2..=MAX_COPIES).contains(&copies).then_some(Self::Duplicate { copies });
        }
        let (rs, rest) = match text.strip_prefix("rs:") {
            Some(rest) => (true, rest),
            None => (false, text.strip_prefix("fec:")?),
        };
        let (group, parity) = rest.split_once(':')?;
        let (group, parity): (u8, u8) = (group.parse().ok()?, parity.parse().ok()?);
        if rs { Self::rs(group, parity) } else { Self::fec(group, parity) }
    }

    /// This mode within the limits [`UltraMode::parse`] accepts: a value
    /// built in code with out-of-range fields becomes the nearest valid mode,
    /// or off.
    pub(crate) fn normalized(self) -> Self {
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

    pub(crate) fn fec(group: u8, parity: u8) -> Option<Self> {
        ((1..=MAX_GROUP).contains(&group) && (1..=MAX_PARITY.min(group)).contains(&parity))
            .then_some(Self::Fec { group, parity })
    }

    /// The mode an app's "ultra mode" setting turns on: Reed-Solomon `rs:4:4`,
    /// which holds the lossless latency up to 10 % random loss on the desktop
    /// bench at about 2.4-2.9x the bytes (#38861).
    pub const SETTING: Self = Self::Rs { group: 4, parity: 4 };

    /// The mode a tunnel starts with: `CMUX_WG_ULTRA` when it is set and not empty
    /// (so `CMUX_WG_ULTRA=off` turns a setting's mode off for one run), else
    /// the app's `setting`, else off. An unreadable `CMUX_WG_ULTRA` is reported and
    /// the setting applies.
    pub fn resolve(setting: Option<Self>) -> Self {
        Self::resolve_with(std::env::var(ENV).ok().as_deref(), setting)
    }

    /// [`UltraMode::resolve`] with `CMUX_WG_ULTRA`'s value given.
    pub(crate) fn resolve_with(env: Option<&str>, setting: Option<Self>) -> Self {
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

    /// The mode in `CMUX_WG_ULTRA`, or off when it is unset or unreadable.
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
    /// `MAX_AGREED_OVERHEAD` times the datagrams is not taken up (this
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
    #[cfg(feature = "stack")]
    pub(crate) fn from_wire(kind: u8, a: u8, b: u8) -> Self {
        let mode = match kind {
            1 => Self::Duplicate { copies: a },
            2 => Self::Fec { group: a, parity: b },
            3 => Self::Rs { group: a, parity: b },
            _ => Self::Off,
        };
        mode.normalized()
    }
}

/// What a person's setting asks of a tunnel: Off, Auto or Always.
#[derive(Debug, Clone, Copy, Default)]
pub enum UltraChoice {
    /// No repair data.
    #[default]
    Off,
    /// No repair data on a clean link; [`UltraMode::SETTING`] from the first
    /// loss. While `metered` is set and true (the app says the network is
    /// cellular), repair bytes stay within the data bytes.
    Auto { metered: Option<&'static AtomicBool> },
    /// This mode on every datagram ("Always", or `CMUX_WG_ULTRA=rs:4:4`).
    Always(UltraMode),
}

impl PartialEq for UltraChoice {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Off, Self::Off) => true,
            (Self::Auto { metered: a }, Self::Auto { metered: b }) => match (a, b) {
                (None, None) => true,
                (Some(a), Some(b)) => std::ptr::eq(*a, *b),
                _ => false,
            },
            (Self::Always(a), Self::Always(b)) => a == b,
            _ => false,
        }
    }
}

impl Eq for UltraChoice {}

impl UltraChoice {
    /// Auto on a network that is never metered (a desktop).
    pub const AUTO: Self = Self::Auto { metered: None };
    /// What "Always" turns on.
    pub const ALWAYS: Self = Self::Always(UltraMode::SETTING);

    /// `auto`, `always`, or any [`UltraMode::parse`] mode (`off` is Off);
    /// `None` for anything else.
    pub fn parse(text: &str) -> Option<Self> {
        match text.trim().to_ascii_lowercase().as_str() {
            "auto" => Some(Self::AUTO),
            "always" | "on" => Some(Self::ALWAYS),
            other => UltraMode::parse(other).map(Self::from),
        }
    }

    /// The choice a tunnel starts with: `CMUX_WG_ULTRA` when it is set and not empty
    /// (`CMUX_WG_ULTRA=off` turns a setting off for one run, `auto` and any
    /// mode override it), else the app's `setting`. An unreadable `CMUX_WG_ULTRA` is
    /// reported and the setting applies.
    pub fn resolve(setting: Self) -> Self {
        Self::resolve_with(std::env::var(ENV).ok().as_deref(), setting)
    }

    pub(crate) fn resolve_with(env: Option<&str>, setting: Self) -> Self {
        match env.map(str::trim).filter(|text| !text.is_empty()) {
            None => setting,
            Some(text) => Self::parse(text).unwrap_or_else(|| {
                eprintln!(
                    "{ENV}={text:?} is not off, auto, always, dup, dupN, fec, fec:K:M, rs or rs:K:M; using {setting:?}"
                );
                setting
            }),
        }
    }
}

impl From<UltraMode> for UltraChoice {
    fn from(mode: UltraMode) -> Self {
        if mode == UltraMode::Off { Self::Off } else { Self::Always(mode) }
    }
}
