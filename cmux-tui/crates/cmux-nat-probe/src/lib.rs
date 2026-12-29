//! NAT traversal between two real hosts, measured: the NAT-traversal ledger's probe.
//!
//! Leo, 2026-11-25: "why don't we do mac side connect + measure more numbers and do more stuff".
//! Our mesh had no hole-punching success numbers. This probe produces them on real pairs: each
//! side learns its reflexive addresses over STUN (RFC 5389) from the socket it then punches
//! from, the two sides swap candidates through a signalling channel the runner provides (stdin
//! and stdout, carried over ssh), both punch at once, and the probe records whether a direct
//! path opened, how long it took, its round-trip times, and how long a side that moved to a new
//! socket (a new NAT mapping, as after a network change) takes to be heard directly again.
//!
//! Pure pieces live here (STUN encoding, the probe's wire format, percentiles), so they are
//! tested without a network; `main.rs` is the event loop.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

/// RFC 5389's magic cookie.
pub const STUN_MAGIC: u32 = 0x2112_A442;

/// The `N` bytes of `buf` at `at`, or None when `buf` is too short.
fn bytes_at<const N: usize>(buf: &[u8], at: usize) -> Option<[u8; N]> {
    buf.get(at..at.checked_add(N)?)?.try_into().ok()
}

fn be_u16(buf: &[u8], at: usize) -> Option<u16> {
    bytes_at(buf, at).map(u16::from_be_bytes)
}

fn be_u32(buf: &[u8], at: usize) -> Option<u32> {
    bytes_at(buf, at).map(u32::from_be_bytes)
}

fn be_u64(buf: &[u8], at: usize) -> Option<u64> {
    bytes_at(buf, at).map(u64::from_be_bytes)
}

/// A STUN Binding request with the given transaction id.
#[must_use]
pub fn stun_request(txid: [u8; 12]) -> [u8; 20] {
    let mut out = [0u8; 20];
    out[0..2].copy_from_slice(&0x0001u16.to_be_bytes());
    // Message length 0: no attributes.
    out[4..8].copy_from_slice(&STUN_MAGIC.to_be_bytes());
    out[8..20].copy_from_slice(&txid);
    out
}

/// The mapped address of a STUN Binding success response for `txid`, or None for anything else.
/// XOR-MAPPED-ADDRESS wins over MAPPED-ADDRESS when both are present.
#[must_use]
pub fn stun_mapped(buf: &[u8], txid: [u8; 12]) -> Option<SocketAddr> {
    if be_u16(buf, 0)? != 0x0101 || be_u32(buf, 4)? != STUN_MAGIC || bytes_at::<12>(buf, 8)? != txid
    {
        return None;
    }
    let key: [u8; 16] = bytes_at(buf, 4)?;
    let len = usize::from(be_u16(buf, 2)?);
    let body = buf.get(20..20usize.checked_add(len)?)?;
    let mut plain = None;
    let mut rest = body;
    while let (Some(kind), Some(alen)) = (be_u16(rest, 0), be_u16(rest, 2)) {
        let alen = usize::from(alen);
        let value = rest.get(4..4usize.checked_add(alen)?)?;
        match kind {
            0x0020 => return decode_addr(value, Some(&key)),
            0x0001 => plain = decode_addr(value, None),
            _ => {}
        }
        let step = alen.div_ceil(4).checked_mul(4)?.checked_add(4)?;
        let Some(next) = rest.get(step..) else { break };
        rest = next;
    }
    plain
}

fn decode_addr(value: &[u8], xor: Option<&[u8; 16]>) -> Option<SocketAddr> {
    let key = xor.copied().unwrap_or([0u8; 16]);
    let mut port = be_u16(value, 2)?;
    if xor.is_some() {
        port ^= be_u16(&key, 0)?;
    }
    match *value.get(1)? {
        0x01 => {
            let mut ip: [u8; 4] = bytes_at(value, 4)?;
            for (b, k) in ip.iter_mut().zip(key) {
                *b ^= k;
            }
            Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::from(ip)), port))
        }
        0x02 => {
            let mut ip: [u8; 16] = bytes_at(value, 4)?;
            for (b, k) in ip.iter_mut().zip(key) {
                *b ^= k;
            }
            Some(SocketAddr::new(IpAddr::V6(Ipv6Addr::from(ip)), port))
        }
        _ => None,
    }
}

/// The probe's packets: 4-byte magic, kind, a session token both sides share, a sequence
/// number and the sender's send time (echoed back in a pong).
pub const PROBE_MAGIC: [u8; 4] = *b"CNP1";
pub const PACKET_LEN: usize = 4 + 1 + 8 + 4 + 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A hole punch. `heard` (bit 0x80 of the kind byte) says the sender has heard the peer.
    Punch {
        heard: bool,
    },
    Ping,
    Pong,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Packet {
    pub kind: Kind,
    pub token: u64,
    pub seq: u32,
    pub sent_us: u64,
}

impl Packet {
    #[must_use]
    pub fn encode(&self) -> [u8; PACKET_LEN] {
        let mut out = [0u8; PACKET_LEN];
        out[0..4].copy_from_slice(&PROBE_MAGIC);
        out[4] = match self.kind {
            Kind::Punch { heard } => 1 | if heard { 0x80 } else { 0 },
            Kind::Ping => 2,
            Kind::Pong => 3,
        };
        out[5..13].copy_from_slice(&self.token.to_be_bytes());
        out[13..17].copy_from_slice(&self.seq.to_be_bytes());
        out[17..25].copy_from_slice(&self.sent_us.to_be_bytes());
        out
    }

    /// A packet of this session, or None (a stray datagram, another run's token).
    #[must_use]
    pub fn decode(buf: &[u8], token: u64) -> Option<Self> {
        if buf.len() != PACKET_LEN || bytes_at::<4>(buf, 0)? != PROBE_MAGIC {
            return None;
        }
        let k = *buf.get(4)?;
        let kind = match k & 0x7f {
            1 => Kind::Punch { heard: k & 0x80 != 0 },
            2 => Kind::Ping,
            3 => Kind::Pong,
            _ => return None,
        };
        if be_u64(buf, 5)? != token {
            return None;
        }
        Some(Self { kind, token, seq: be_u32(buf, 13)?, sent_us: be_u64(buf, 17)? })
    }
}

/// The `q` quantile (0..=1) of `samples` by nearest rank, or None when empty.
#[must_use]
pub fn quantile(samples: &[f64], q: f64) -> Option<f64> {
    let len = samples.len();
    if len == 0 {
        return None;
    }
    if len == 1 {
        return samples.first().copied();
    }
    let rank = (q * len as f64).ceil().max(1.0) as usize;
    let idx = rank.min(len).saturating_sub(1);
    const STACK_CAP: usize = 64;
    if len <= STACK_CAP {
        let mut stack = [0.0_f64; STACK_CAP];
        let slice = stack.get_mut(..len)?;
        slice.copy_from_slice(samples);
        let (_, nth, _) = slice.select_nth_unstable_by(idx, f64::total_cmp);
        return Some(*nth);
    }
    let mut v = samples.to_vec();
    let (_, nth, _) = v.select_nth_unstable_by(idx, f64::total_cmp);
    Some(*nth)
}

/// Whether an address is worth offering as a candidate: not loopback, not unspecified, not
/// IPv6 link-local (which needs a scope the peer cannot know).
#[must_use]
pub fn usable_candidate(addr: &SocketAddr) -> bool {
    let ip = addr.ip();
    if ip.is_loopback() || ip.is_unspecified() || addr.port() == 0 {
        return false;
    }
    match ip {
        IpAddr::V6(v6) => !v6.is_unicast_link_local(),
        IpAddr::V4(_) => true,
    }
}

/// One `tailscale ping` run's replies: each pong's round trip, and whether it came on a direct path (an `IP:port`)
/// rather than through a DERP relay or a peer relay.
#[derive(Debug, Default, PartialEq)]
pub struct TailscalePings {
    pub rtt_ms: Vec<f64>,
    pub direct: Vec<bool>,
    pub last_via: Option<String>,
}

/// Exact powers of 10 in IEEE-754 `f64` (10^0..=10^15 are all < 2^53, so exact).
const POW10_F64: [f64; 16] =
    [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15];

/// Clinger exact fast path for plain positive ASCII decimals with <= 15 total digits
/// (both significand and `10^frac` are exact in IEEE 754 `f64`, so one IEEE-754 division is
/// bit-for-bit identical to `str::parse::<f64>()`). Falls back to `str::parse::<f64>()`.
#[inline]
fn parse_ms(text: &str) -> Option<f64> {
    let bytes = text.as_bytes();
    if !bytes.is_empty() && bytes.len() <= 16 {
        let mut mantissa = 0_u64;
        let mut digits = 0_usize;
        let mut frac_digits = 0_usize;
        let mut seen_dot = false;
        let mut fast_ok = true;
        for &b in bytes {
            if b.is_ascii_digit() {
                digits = digits.saturating_add(1);
                if digits > 15 {
                    fast_ok = false;
                    break;
                }
                mantissa =
                    mantissa.saturating_mul(10).saturating_add(u64::from(b.saturating_sub(b'0')));
                if seen_dot {
                    frac_digits = frac_digits.saturating_add(1);
                }
            } else if b == b'.' && !seen_dot {
                seen_dot = true;
            } else {
                fast_ok = false;
                break;
            }
        }
        if fast_ok
            && digits > 0
            && let Some(&scale) = POW10_F64.get(frac_digits)
        {
            return Some(if frac_digits == 0 {
                mantissa as f64
            } else {
                (mantissa as f64) / scale
            });
        }
    }
    text.parse::<f64>().ok()
}

/// Fast-path validator for `a.b.c.d:port` IPv4 socket addresses (exact parity with
/// `str::parse::<SocketAddr>().is_ok()`).
#[inline]
fn is_direct_socket_addr(via: &str) -> bool {
    let bytes = via.as_bytes();
    match bytes.first() {
        Some(b'0'..=b'9') => is_ipv4_socket_addr(bytes),
        Some(b'[') => via.parse::<SocketAddr>().is_ok(),
        _ => false,
    }
}

#[inline]
fn is_ipv4_socket_addr(mut rest: &[u8]) -> bool {
    for octet in 0..4_u8 {
        let Some((&first, after_first)) = rest.split_first() else { return false };
        if !first.is_ascii_digit() {
            return false;
        }
        let mut val = u16::from(first.saturating_sub(b'0'));
        rest = after_first;
        if first == b'0' {
            if rest.first().is_some_and(u8::is_ascii_digit) {
                return false;
            }
        } else {
            let mut digits = 1_u8;
            while let Some((&b, next)) = rest.split_first() {
                if !b.is_ascii_digit() {
                    break;
                }
                digits = digits.saturating_add(1);
                if digits > 3 {
                    return false;
                }
                val = val.saturating_mul(10).saturating_add(u16::from(b.saturating_sub(b'0')));
                rest = next;
            }
            if val > 255 {
                return false;
            }
        }
        let expected_sep = if octet < 3 { b'.' } else { b':' };
        let Some((&sep, next)) = rest.split_first() else { return false };
        if sep != expected_sep {
            return false;
        }
        rest = next;
    }
    let Some(&first_p) = rest.first() else { return false };
    if first_p == b'0' && rest.len() > 1 {
        return std::str::from_utf8(rest).is_ok_and(|s| s.parse::<u16>().is_ok());
    }
    let mut port = 0_u32;
    let mut digits = 0_usize;
    for &b in rest {
        if !b.is_ascii_digit() {
            return false;
        }
        digits = digits.saturating_add(1);
        if digits > 5 {
            return false;
        }
        port = port.saturating_mul(10).saturating_add(u32::from(b.saturating_sub(b'0')));
    }
    port <= u32::from(u16::MAX)
}

/// Trims ASCII whitespace first without UTF-8 whitespace table lookups on the common ASCII path.
#[inline]
fn trim_fast(s: &str) -> &str {
    let b = s.as_bytes();
    let needs_unicode =
        b.first().is_some_and(|&c| c >= 0x80) || b.last().is_some_and(|&c| c >= 0x80);
    if needs_unicode { s.trim() } else { s.trim_ascii() }
}

/// Byte-level search for `" via "` avoiding generic Two-Way substring setup per line.
#[inline]
fn split_once_via(s: &str) -> Option<&str> {
    let b = s.as_bytes();
    let mut i = 0_usize;
    while let Some(w) = b.get(i..i.saturating_add(5)) {
        if w == b" via " {
            return s.get(i.saturating_add(5)..);
        }
        i = i.saturating_add(1);
    }
    None
}

/// Reverse byte-level search for `" in "` avoiding generic Two-Way reverse setup per line.
#[inline]
fn rsplit_once_in(s: &str) -> Option<(&str, &str)> {
    let b = s.as_bytes();
    let mut i = b.len().checked_sub(4)?;
    loop {
        if b.get(i..i.saturating_add(4)) == Some(b" in ".as_slice()) {
            return Some((s.get(..i)?, s.get(i.saturating_add(4)..)?));
        }
        let prev = i.checked_sub(1)?;
        i = prev;
    }
}

/// Parses `tailscale ping` output: lines like `pong from host (100.x) via DERP(sfo) in 45ms` or
/// `... via 203.0.113.9:41641 in 3ms`. Other lines (timeouts, notes) are skipped.
#[must_use]
pub fn parse_tailscale_ping(text: &str) -> TailscalePings {
    let mut out = TailscalePings::default();
    let est = (text.len() / 64).min(256);
    if est > 0 {
        out.rtt_ms.reserve(est);
        out.direct.reserve(est);
    }
    let mut last_via: Option<&str> = None;
    for line in text.lines() {
        let Some(rest) = trim_fast(line).strip_prefix("pong from ") else { continue };
        let Some(after) = split_once_via(rest) else { continue };
        let Some((via, rtt)) = rsplit_once_in(after) else { continue };
        let Some(ms) = trim_fast(rtt).strip_suffix("ms").and_then(|v| parse_ms(trim_fast(v)))
        else {
            continue;
        };
        out.direct.push(is_direct_socket_addr(via));
        out.rtt_ms.push(ms);
        last_via = Some(via);
    }
    out.last_via = last_via.map(str::to_owned);
    out
}

#[cfg(test)]
mod tests;
