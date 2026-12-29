//! Which leg won each race, and why each loser lost, counted per dial for the whole process:
//! "how often does each leg win" as a number. A leg is a coarse name for a target ([`Leg`]:
//! `v6` or `v4` for an address, the scheme for a route), never the address itself. Each race
//! records one [`Outcome`] per leg it dialed: [`Outcome::Won`] for the winner,
//! [`Outcome::Outrun`] for one still dialing when the winner answered, and the failure's kind
//! for one that failed ([`Outcome::of`]). [`snapshot`] is what a reader counts; [`render`] is
//! its one-line text form (`dial leg outcome=n ...`).

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::io;
use std::net::SocketAddr;
use std::sync::Mutex;

/// Why a leg ended the way it did.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Outcome {
    /// It connected first.
    Won,
    /// It was still dialing when another leg won.
    Outrun,
    /// No answer in time (a black hole, or UDP dropped on the way: what a blocked UDP leg
    /// looks like).
    Timeout,
    /// The far end refused or reset it.
    Refused,
    /// No route to the host or network (unreachable, address not available).
    Unreachable,
    /// The TLS (or Noise) handshake failed.
    Tls,
    /// Anything else.
    Other,
}

impl Outcome {
    /// The name a reader counts.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Won => "won",
            Self::Outrun => "outrun",
            Self::Timeout => "timeout",
            Self::Refused => "refused",
            Self::Unreachable => "unreachable",
            Self::Tls => "tls",
            Self::Other => "other",
        }
    }

    const ALL: [Self; 7] = [
        Self::Won,
        Self::Outrun,
        Self::Timeout,
        Self::Refused,
        Self::Unreachable,
        Self::Tls,
        Self::Other,
    ];

    const fn index(self) -> usize {
        match self {
            Self::Won => 0,
            Self::Outrun => 1,
            Self::Timeout => 2,
            Self::Refused => 3,
            Self::Unreachable => 4,
            Self::Tls => 5,
            Self::Other => 6,
        }
    }

    /// The kind of a failed attempt's `error`.
    #[must_use]
    pub fn of(error: &io::Error) -> Self {
        match error.kind() {
            io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock => Self::Timeout,
            io::ErrorKind::ConnectionRefused
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionAborted => Self::Refused,
            io::ErrorKind::NetworkUnreachable
            | io::ErrorKind::HostUnreachable
            | io::ErrorKind::AddrNotAvailable
            | io::ErrorKind::NetworkDown => Self::Unreachable,
            _ => {
                let mut stack = StackStr::new();
                if write!(stack, "{error}").is_ok() {
                    Self::of_text(stack.as_str())
                } else {
                    Self::of_text(&error.to_string())
                }
            }
        }
    }

    /// The kind a failure's text names (a route's error is often only text).
    #[must_use]
    pub fn of_text(text: &str) -> Self {
        if !text.bytes().any(|b| b.is_ascii_uppercase()) {
            return classify_lower(text);
        }
        let mut stack = [0u8; 256];
        if let Some(dst) = stack.get_mut(..text.len()) {
            for (d, &s) in dst.iter_mut().zip(text.as_bytes()) {
                *d = s.to_ascii_lowercase();
            }
            if let Ok(lower) = std::str::from_utf8(dst) {
                return classify_lower(lower);
            }
        }
        classify_lower(&text.to_ascii_lowercase())
    }
}

/// A coarse name for a race target, counted in place of the target.
pub trait Leg {
    /// The leg's name (`v6`, `v4`, `wss`, `quic`, ...).
    fn leg(&self) -> String;
}

impl Leg for SocketAddr {
    fn leg(&self) -> String {
        if self.is_ipv6() { "v6" } else { "v4" }.to_string()
    }
}

impl Leg for &str {
    fn leg(&self) -> String {
        (*self).to_string()
    }
}

impl Leg for String {
    fn leg(&self) -> String {
        self.clone()
    }
}

/// Counts per (dial, leg, outcome).
pub type Snapshot = BTreeMap<(String, String, Outcome), u64>;

struct StackStr {
    buf: [u8; 256],
    len: usize,
}

impl StackStr {
    const fn new() -> Self {
        Self { buf: [0; 256], len: 0 }
    }

    fn as_str(&self) -> &str {
        self.buf.get(..self.len).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("")
    }
}

impl std::fmt::Write for StackStr {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        let bytes = s.as_bytes();
        let end = self.len.saturating_add(bytes.len());
        let Some(dst) = self.buf.get_mut(self.len..end) else {
            return Err(std::fmt::Error);
        };
        dst.copy_from_slice(bytes);
        self.len = end;
        Ok(())
    }
}

#[inline]
fn classify_lower(text: &str) -> Outcome {
    let has = |words: &[&str]| words.iter().any(|word| text.contains(word));
    if has(&["timed out", "timeout", "no answer within"]) {
        Outcome::Timeout
    } else if has(&["refused", "reset by peer", "connection reset"]) {
        Outcome::Refused
    } else if has(&["unreachable", "no route to host", "not available"]) {
        Outcome::Unreachable
    } else if has(&["tls", "certificate", "handshake", "noise"]) {
        Outcome::Tls
    } else {
        Outcome::Other
    }
}

static TALLY: Mutex<BTreeMap<String, BTreeMap<String, [u64; 7]>>> = Mutex::new(BTreeMap::new());

/// Counts one `outcome` of `leg` in a race of `dial` (`cmux-remote.tcp`, `remote.route`, ...).
pub fn record(dial: &str, leg: &str, outcome: Outcome) {
    let mut tally = TALLY.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let idx = outcome.index();
    if let Some(legs) = tally.get_mut(dial) {
        if let Some(counts) = legs.get_mut(leg) {
            if let Some(slot) = counts.get_mut(idx) {
                *slot = slot.saturating_add(1);
            }
            return;
        }
        let mut counts = [0u64; 7];
        if let Some(slot) = counts.get_mut(idx) {
            *slot = 1;
        }
        legs.insert(leg.to_owned(), counts);
        return;
    }
    let mut counts = [0u64; 7];
    if let Some(slot) = counts.get_mut(idx) {
        *slot = 1;
    }
    let mut legs = BTreeMap::new();
    legs.insert(leg.to_owned(), counts);
    tally.insert(dial.to_owned(), legs);
}

/// Every count so far in this process.
#[must_use]
pub fn snapshot() -> Snapshot {
    let tally = TALLY.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut out = Snapshot::new();
    for (dial, legs) in tally.iter() {
        for (leg, counts) in legs {
            for (outcome, &count) in Outcome::ALL.iter().zip(counts.iter()) {
                if count > 0 {
                    out.insert((dial.clone(), leg.clone(), *outcome), count);
                }
            }
        }
    }
    out
}

/// `snapshot`'s counts, one line per (dial, leg): `remote.route wss won=12 timeout=1`.
#[must_use]
pub fn render(snapshot: &Snapshot) -> String {
    if snapshot.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(snapshot.len().saturating_mul(24));
    let mut current: Option<(&str, &str)> = None;
    for ((dial, leg, outcome), count) in snapshot {
        let key = (dial.as_str(), leg.as_str());
        if current != Some(key) {
            if current.is_some() {
                out.push('\n');
            }
            out.push_str(dial);
            out.push(' ');
            out.push_str(leg);
            current = Some(key);
        }
        let _ = write!(out, " {}={count}", outcome.as_str());
    }
    out
}

#[cfg(test)]
#[path = "legs_tests.rs"]
mod tests;
