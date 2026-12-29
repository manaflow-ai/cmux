//! The braid session layer (RFD 0164, slice B8).
//!
//! A braid session is one static key per peer, kept across every path and carrier the session
//! ever uses. This crate holds the two things every client of that key has to agree on:
//!
//! - which Noise pattern a link's handshake runs ([`choose`]), and
//! - the resume ticket a client keeps once it has met a peer ([`ResumeTicket`]), the same bytes
//!   on the Mac, the phone and the daemon's own dialers, and
//! - which static keys a responder accepts across a rotation or a revoke ([`KeyRing`]).
//!
//! A first meeting runs XX (`-> e`, `<- e ee s es`, `-> s se`): the client learns the peer's key
//! from the handshake, and the peer's first answer (its welcome) reaches the client two round
//! trips after the client spoke. Once the client holds the peer's key and the peer has said it
//! takes IK, a link runs IK (`-> e es s ss`, `<- e ee se`): the client's hello rides the first
//! message, encrypted to the peer's key, and the answer is back after one round trip. A link's
//! setup is the handshake plus the welcome plus the session's link-ready, so every lane link of
//! a reconnect saves one round trip, and a reconnect that opens its first link and then the rest
//! saves two.
//!
//! IK's first message is not forward secret: someone who later steals the peer's static key can
//! read it. It carries only the device name and resume cursors, never a bearer secret (a carrier
//! grant, an invitation's PSK), so [`choose`] keeps those on XX.
//!
//! Lockstep: the pattern a client picks is named in its plaintext prelude, which is the Noise
//! prologue, so a relay that rewrites it breaks the handshake rather than downgrading it. A peer
//! that never said it takes IK never gets an IK message: the offer travels in the welcome, and a
//! client that has not seen it runs XX.

use serde::{Deserialize, Serialize};

pub mod rotation;

pub use rotation::{KeyEpoch, KeyRing, RotationError, RotationPolicy, Standing};

/// A first meeting, or a link whose client does not hold the peer's key.
pub const NOISE_XX: &str = "Noise_XX_25519_ChaChaPoly_BLAKE2s";
/// An invitation's first meeting: XX with the invitation's secret mixed in after the third message.
pub const NOISE_XX_PSK3: &str = "Noise_XXpsk3_25519_ChaChaPoly_BLAKE2s";
/// A link to a peer the client already holds the key of, and which said it takes IK.
pub const NOISE_IK: &str = "Noise_IK_25519_ChaChaPoly_BLAKE2s";

/// The Noise pattern of one link's handshake, as the client's prelude names it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Pattern {
    Xx,
    XxPsk3,
    Ik,
}

impl Pattern {
    pub fn noise_name(self) -> &'static str {
        match self {
            Self::Xx => NOISE_XX,
            Self::XxPsk3 => NOISE_XX_PSK3,
            Self::Ik => NOISE_IK,
        }
    }

    /// Round trips from the client's first byte to the peer's first answer (its welcome).
    pub fn round_trips_to_welcome(self) -> u32 {
        match self {
            Self::Xx | Self::XxPsk3 => 2,
            Self::Ik => 1,
        }
    }
}

/// What a client knows when it opens one link.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct LinkFacts {
    /// The link enrolls with an invitation secret.
    pub invitation: bool,
    /// The client holds the peer's static key and will refuse any other.
    pub pinned_peer: bool,
    /// The peer said, in a welcome on this session or in a ticket, that it takes IK.
    pub peer_takes_ik: bool,
    /// The hello carries a bearer secret (a carrier grant) that must stay forward secret.
    pub carries_bearer_secret: bool,
}

/// The pattern a link runs.
pub fn choose(facts: LinkFacts) -> Pattern {
    if facts.invitation {
        return Pattern::XxPsk3;
    }
    if facts.pinned_peer && facts.peer_takes_ik && !facts.carries_bearer_secret {
        return Pattern::Ik;
    }
    Pattern::Xx
}

/// Whether a connect opens every lane link at once instead of its first link and then the rest.
///
/// A client that pins the peer's key needs nothing from the first link's welcome: every link can
/// authenticate against that key on its own, so waiting for the first welcome only costs a whole
/// link's setup (a relay allocation, a circuit join and a handshake). That holds on a first
/// connect too: a carrier dial always pins the daemon key, and without the peer's IK offer each
/// link runs XX, which is still one handshake in parallel instead of two in a row. A client with
/// no pinned key (TOFU) learns it from the first welcome, so that link goes alone. An invitation
/// never opens at once: its welcome waits on a person's approval, and the other links enroll
/// after it.
pub fn open_lanes_at_once(facts: LinkFacts) -> bool {
    !facts.invitation && facts.pinned_peer
}

/// The most replay bytes a link's first message carries as early data ([`may_send_early`]): well
/// under the handshake's 16 KiB payload cap once base64 and the hello's other fields are added, so
/// a big replay buffer never makes the first message the one that fails.
pub const EARLY_DATA_MAX_BYTES: usize = 4 * 1024;

/// Whether a link's first message may carry early data: the client's replay of reliable Control
/// frames, so a reconnect's first answer is not held behind the link's setup and the replay that
/// follows it.
///
/// Only an IK link of a reconnect (generation 1 or later) to a peer that said it takes it. IK's
/// first message is not forward secret, so it never carries a bearer secret (a grant or an
/// invitation's secret), and it is open to replay until the handshake finishes, so it never
/// carries a first meeting (generation 0, where nothing is yet there to dedupe against). Early
/// data is Control frames only: never Tunnel (which does not replay across generations) and never
/// Interactive keystrokes, which wait on a forward secrecy sign-off.
pub fn may_send_early(facts: LinkFacts, generation: u64, peer_takes_early_data: bool) -> bool {
    choose(facts) == Pattern::Ik
        && generation >= 1
        && peer_takes_early_data
        && !facts.invitation
        && !facts.carries_bearer_secret
}

/// What a peer said it can do, in its welcome. Every field is optional on the wire, so a peer
/// that predates a capability reads as not having it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Capabilities {
    /// The peer's responder takes [`Pattern::Ik`].
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub ik: bool,
    /// The peer keeps a WireGuard session dormant after its link drops, so a client can resume
    /// it without a fresh dial (the phone's handshake-first redial).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub wg_resume: bool,
    /// The peer's responder takes early data in an IK link's first message ([`may_send_early`])
    /// and applies it when the link group commits, through the session's usual dedupe.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub early_data: bool,
}

/// The ticket format this build writes.
pub const TICKET_VERSION: u8 = 1;

/// What a client keeps once it has met a peer: the peer's static key and what the peer said it
/// can do, so the next link (this process's next reconnect, or the next launch) can start with
/// IK. A ticket is a hint, never a credential: the handshake still proves the peer holds the key,
/// and a link that fails with IK is retried with XX.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResumeTicket {
    pub peer_static: [u8; 32],
    pub capabilities: Capabilities,
    /// When the peer last said so, in milliseconds since the Unix epoch.
    pub issued_unix_ms: u64,
    /// How long the peer holds a dormant session after the link drops, in milliseconds.
    /// `None`: no dormant hold, so the client makes the full dial.
    pub dormant_hold_ms: Option<u64>,
    /// When the session went dormant, in milliseconds since the Unix epoch.
    pub dormant_since_unix_ms: Option<u64>,
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

struct Hex32([u8; 32]);

impl<'de> Deserialize<'de> for Hex32 {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct Hex32Visitor;
        impl serde::de::Visitor<'_> for Hex32Visitor {
            type Value = Hex32;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("a 64-character hex string")
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                unhex32_bytes(v.as_bytes())
                    .map(Hex32)
                    .ok_or_else(|| E::custom("invalid 32-byte hex key"))
            }
        }
        deserializer.deserialize_str(Hex32Visitor)
    }
}

#[derive(Deserialize)]
struct WireTicket {
    v: u8,
    peer_static: Hex32,
    #[serde(default)]
    caps: Capabilities,
    issued_unix_ms: u64,
    #[serde(default)]
    dormant_hold_ms: Option<u64>,
    #[serde(default)]
    dormant_since_unix_ms: Option<u64>,
}

impl ResumeTicket {
    /// The ticket as JSON: `{"v":1,"peer_static":"<64 hex>","caps":{"ik":true},"issued_unix_ms":N}`,
    /// plus `dormant_hold_ms` and `dormant_since_unix_ms` when the peer holds a dormant session.
    pub fn encode(&self) -> Vec<u8> {
        // Strings, bools and integers only: serializing it cannot fail.
        // Max encoded ticket is 264 bytes; serialize into a stack buffer first so only one
        // exact-sized Vec allocation and memcpy occurs.
        let mut buf = [0_u8; 288];
        let mut writer = StackWriter::new(&mut buf);
        writer.put_bytes(b"{\"v\":");
        writer.put_u64(u64::from(TICKET_VERSION));
        writer.put_bytes(b",\"peer_static\":\"");
        writer.put_hex32(&self.peer_static);
        writer.put_bytes(b"\",\"caps\":{");
        let mut any_cap = false;
        if self.capabilities.ik {
            writer.put_bytes(b"\"ik\":true");
            any_cap = true;
        }
        if self.capabilities.wg_resume {
            if any_cap {
                writer.put_byte(b',');
            }
            writer.put_bytes(b"\"wg_resume\":true");
            any_cap = true;
        }
        if self.capabilities.early_data {
            if any_cap {
                writer.put_byte(b',');
            }
            writer.put_bytes(b"\"early_data\":true");
        }
        writer.put_bytes(b"},\"issued_unix_ms\":");
        writer.put_u64(self.issued_unix_ms);
        if let Some(hold) = self.dormant_hold_ms {
            writer.put_bytes(b",\"dormant_hold_ms\":");
            writer.put_u64(hold);
        }
        if let Some(since) = self.dormant_since_unix_ms {
            writer.put_bytes(b",\"dormant_since_unix_ms\":");
            writer.put_u64(since);
        }
        writer.put_byte(b'}');
        let len = writer.written();
        buf.get(..len).unwrap_or(&[]).to_vec()
    }

    /// A ticket this build can use, or `None` for one it cannot read (garbage, or a newer
    /// version): the client then meets the peer again with XX and writes a fresh one.
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if let Some(ticket) = decode_canonical(bytes) {
            return Some(ticket);
        }
        decode_serde(bytes)
    }

    /// Whether the peer still holds the dormant session at `now_unix_ms`, so a WireGuard resume
    /// can skip the full dial. A ticket without a hold, or one past it, takes the full dial.
    pub fn dormant_resumable(&self, now_unix_ms: u64) -> bool {
        match (self.capabilities.wg_resume, self.dormant_hold_ms, self.dormant_since_unix_ms) {
            (true, Some(hold), Some(since)) => now_unix_ms.saturating_sub(since) < hold,
            _ => false,
        }
    }

    /// Whether this ticket lets a link to `peer` start with IK.
    pub fn takes_ik_for(&self, peer: &[u8; 32]) -> bool {
        self.capabilities.ik && &self.peer_static == peer
    }
}

/// Fast single-pass decoder for the canonical compact JSON emitted by [`ResumeTicket::encode`].
/// Any non-canonical formatting (whitespace, reordered/extra fields, escapes, other versions)
/// returns `None` and falls back to [`decode_serde`].
fn decode_canonical(bytes: &[u8]) -> Option<ResumeTicket> {
    let rest = bytes.strip_prefix(b"{\"v\":1,\"peer_static\":\"")?;
    let (hex_bytes, rest) = rest.split_first_chunk::<64>()?;
    let peer_static = unhex32_array(hex_bytes)?;
    let mut rest = rest.strip_prefix(b"\",\"caps\":{")?;
    let mut capabilities = Capabilities::default();
    let mut need_comma = false;
    if let Some(after) = rest.strip_prefix(b"\"ik\":true") {
        capabilities.ik = true;
        rest = after;
        need_comma = true;
    }
    if need_comma {
        if let Some(after) = rest.strip_prefix(b",\"wg_resume\":true") {
            capabilities.wg_resume = true;
            rest = after;
        }
    } else if let Some(after) = rest.strip_prefix(b"\"wg_resume\":true") {
        capabilities.wg_resume = true;
        rest = after;
        need_comma = true;
    }
    if need_comma {
        if let Some(after) = rest.strip_prefix(b",\"early_data\":true") {
            capabilities.early_data = true;
            rest = after;
        }
    } else if let Some(after) = rest.strip_prefix(b"\"early_data\":true") {
        capabilities.early_data = true;
        rest = after;
    }
    let rest = rest.strip_prefix(b"},\"issued_unix_ms\":")?;
    let (issued_unix_ms, mut rest) = parse_json_u64(rest)?;
    let mut dormant_hold_ms = None;
    if let Some(after) = rest.strip_prefix(b",\"dormant_hold_ms\":") {
        let (hold, next) = parse_json_u64(after)?;
        dormant_hold_ms = Some(hold);
        rest = next;
    }
    let mut dormant_since_unix_ms = None;
    if let Some(after) = rest.strip_prefix(b",\"dormant_since_unix_ms\":") {
        let (since, next) = parse_json_u64(after)?;
        dormant_since_unix_ms = Some(since);
        rest = next;
    }
    if rest != b"}" {
        return None;
    }
    Some(ResumeTicket {
        peer_static,
        capabilities,
        issued_unix_ms,
        dormant_hold_ms,
        dormant_since_unix_ms,
    })
}

fn decode_serde(bytes: &[u8]) -> Option<ResumeTicket> {
    let wire: WireTicket = serde_json::from_slice(bytes).ok()?;
    if wire.v != TICKET_VERSION {
        return None;
    }
    Some(ResumeTicket {
        peer_static: wire.peer_static.0,
        capabilities: wire.caps,
        issued_unix_ms: wire.issued_unix_ms,
        dormant_hold_ms: wire.dormant_hold_ms,
        dormant_since_unix_ms: wire.dormant_since_unix_ms,
    })
}

fn parse_json_u64(bytes: &[u8]) -> Option<(u64, &[u8])> {
    let (&first, tail) = bytes.split_first()?;
    if first == b'0' {
        if tail.first().is_some_and(u8::is_ascii_digit) {
            return None;
        }
        return Some((0, tail));
    }
    if !first.is_ascii_digit() {
        return None;
    }
    let mut value = u64::from(first.saturating_sub(b'0'));
    let mut rest = tail;
    while let Some((&b, next)) = rest.split_first() {
        if !b.is_ascii_digit() {
            break;
        }
        value = value.checked_mul(10)?.checked_add(u64::from(b.saturating_sub(b'0')))?;
        rest = next;
    }
    Some((value, rest))
}

struct StackWriter<'a> {
    rest: &'a mut [u8],
    cap: usize,
}

impl<'a> StackWriter<'a> {
    #[inline]
    fn new(buf: &'a mut [u8]) -> Self {
        let cap = buf.len();
        Self { rest: buf, cap }
    }

    #[inline]
    fn written(&self) -> usize {
        self.cap.saturating_sub(self.rest.len())
    }

    #[inline]
    fn put_byte(&mut self, b: u8) {
        let slice = std::mem::take(&mut self.rest);
        if let Some((slot, tail)) = slice.split_first_mut() {
            *slot = b;
            self.rest = tail;
        }
    }

    #[inline]
    fn put_bytes(&mut self, src: &[u8]) {
        let slice = std::mem::take(&mut self.rest);
        if let Some((dst, tail)) = slice.split_at_mut_checked(src.len()) {
            dst.copy_from_slice(src);
            self.rest = tail;
        }
    }

    #[inline]
    fn put_hex32(&mut self, bytes: &[u8; 32]) {
        let slice = std::mem::take(&mut self.rest);
        if let Some((dst, tail)) = slice.split_at_mut_checked(64) {
            for (pair, &byte) in dst.chunks_exact_mut(2).zip(bytes.iter()) {
                if let [hi, lo] = pair {
                    *hi = HEX_LOWER.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
                    *lo = HEX_LOWER.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
                }
            }
            self.rest = tail;
        }
    }

    #[inline]
    fn put_u64(&mut self, mut n: u64) {
        if n == 0 {
            self.put_byte(b'0');
            return;
        }
        let mut buf = [0_u8; 20];
        let mut written = 0_usize;
        for slot in buf.iter_mut().rev() {
            if n == 0 {
                break;
            }
            *slot = b'0' | u8::try_from(n % 10).unwrap_or(0);
            n /= 10;
            written = written.saturating_add(1);
        }
        if let Some(digits) = buf.get(buf.len().saturating_sub(written)..) {
            self.put_bytes(digits);
        }
    }
}

const HEX_DECODE: [u8; 256] = [
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
];

#[inline]
fn unhex32_array(bytes: &[u8; 64]) -> Option<[u8; 32]> {
    let mut out = [0_u8; 32];
    let mut invalid = 0_u8;
    for (slot, pair) in out.iter_mut().zip(bytes.chunks_exact(2)) {
        let [hi, lo] = pair else { return None };
        let h = HEX_DECODE.get(usize::from(*hi)).copied().unwrap_or(0xFF);
        let l = HEX_DECODE.get(usize::from(*lo)).copied().unwrap_or(0xFF);
        invalid |= h | l;
        *slot = (h << 4) | l;
    }
    (invalid & 0xF0 == 0).then_some(out)
}

fn unhex32_bytes(bytes: &[u8]) -> Option<[u8; 32]> {
    let arr: &[u8; 64] = bytes.try_into().ok()?;
    unhex32_array(arr)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ik_needs_a_pinned_key_the_peers_offer_and_no_bearer_secret() {
        let resume = LinkFacts { pinned_peer: true, peer_takes_ik: true, ..LinkFacts::default() };
        assert_eq!(choose(resume), Pattern::Ik);
        assert_eq!(choose(LinkFacts { pinned_peer: false, ..resume }), Pattern::Xx);
        assert_eq!(choose(LinkFacts { peer_takes_ik: false, ..resume }), Pattern::Xx);
        assert_eq!(choose(LinkFacts { carries_bearer_secret: true, ..resume }), Pattern::Xx);
        assert_eq!(choose(LinkFacts { invitation: true, ..resume }), Pattern::XxPsk3);
        assert_eq!(choose(LinkFacts::default()), Pattern::Xx);
    }

    #[test]
    fn lanes_open_at_once_with_a_pinned_key_unless_invited() {
        let resume = LinkFacts { pinned_peer: true, peer_takes_ik: true, ..LinkFacts::default() };
        assert!(open_lanes_at_once(resume));
        // A grant keeps each link on XX, but the key is known: still at once.
        assert!(open_lanes_at_once(LinkFacts { carries_bearer_secret: true, ..resume }));
        assert!(!open_lanes_at_once(LinkFacts { pinned_peer: false, ..resume }));
        // A first connect that pins the key but has no IK offer yet: XX on every link, at once.
        assert!(open_lanes_at_once(LinkFacts { peer_takes_ik: false, ..resume }));
        assert!(!open_lanes_at_once(LinkFacts { invitation: true, ..resume }));
        assert!(!open_lanes_at_once(LinkFacts::default()));
    }

    #[test]
    fn early_data_rides_only_an_ik_reconnect_with_no_bearer_secret() {
        let resume = LinkFacts { pinned_peer: true, peer_takes_ik: true, ..LinkFacts::default() };
        assert!(may_send_early(resume, 1, true));
        assert!(may_send_early(resume, 9, true));
        // A first meeting, a peer that never said it takes it, and an XX link: never.
        assert!(!may_send_early(resume, 0, true));
        assert!(!may_send_early(resume, 1, false));
        assert!(!may_send_early(LinkFacts { peer_takes_ik: false, ..resume }, 1, true));
        assert!(!may_send_early(LinkFacts { pinned_peer: false, ..resume }, 1, true));
        // A grant or an invitation: never (both also keep the link off IK).
        assert!(!may_send_early(LinkFacts { carries_bearer_secret: true, ..resume }, 1, true));
        assert!(!may_send_early(LinkFacts { invitation: true, ..resume }, 1, true));
    }

    #[test]
    fn tickets_read_across_the_early_data_capability_in_both_directions() {
        // A ticket from a build before early data: no `early_data`, so the client sends none.
        let key = "ef".repeat(32);
        let old =
            format!(r#"{{"v":1,"peer_static":"{key}","caps":{{"ik":true}},"issued_unix_ms":1}}"#);
        let read = ResumeTicket::decode(old.as_bytes()).unwrap();
        assert!(read.capabilities.ik && !read.capabilities.early_data);
        // A new ticket read by a build before early data: `Capabilities` as it was then.
        #[derive(Deserialize)]
        struct OldCapabilities {
            #[serde(default)]
            ik: bool,
        }
        #[derive(Deserialize)]
        struct OldTicket {
            v: u8,
            caps: OldCapabilities,
        }
        let new = ResumeTicket {
            peer_static: [0xef; 32],
            capabilities: Capabilities { ik: true, early_data: true, ..Capabilities::default() },
            issued_unix_ms: 1,
            dormant_hold_ms: None,
            dormant_since_unix_ms: None,
        };
        let bytes = new.encode();
        assert!(std::str::from_utf8(&bytes).unwrap().contains(r#""early_data":true"#));
        let old: OldTicket = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(old.v, TICKET_VERSION);
        assert!(old.caps.ik);
        assert_eq!(ResumeTicket::decode(&bytes), Some(new));
    }

    #[test]
    fn ik_saves_a_round_trip_to_the_welcome() {
        assert_eq!(Pattern::Xx.round_trips_to_welcome(), 2);
        assert_eq!(Pattern::Ik.round_trips_to_welcome(), 1);
    }

    #[test]
    fn a_ticket_round_trips_and_names_its_version() {
        let ticket = ResumeTicket {
            peer_static: [0xab; 32],
            capabilities: Capabilities { ik: true, ..Capabilities::default() },
            issued_unix_ms: 1_795_000_000_000,
            dormant_hold_ms: None,
            dormant_since_unix_ms: None,
        };
        let bytes = ticket.encode();
        let text = std::str::from_utf8(&bytes).unwrap();
        assert!(text.starts_with(r#"{"v":1,"peer_static":"abab"#), "{text}");
        assert!(text.contains(r#""caps":{"ik":true}"#), "{text}");
        assert_eq!(ResumeTicket::decode(&bytes), Some(ticket.clone()));
        assert!(ticket.takes_ik_for(&[0xab; 32]));
        assert!(!ticket.takes_ik_for(&[0xac; 32]));
    }

    #[test]
    fn a_newer_or_broken_ticket_reads_as_none_and_unknown_fields_are_ignored() {
        let key = "cd".repeat(32);
        let newer = format!(r#"{{"v":2,"peer_static":"{key}","issued_unix_ms":1}}"#);
        assert_eq!(ResumeTicket::decode(newer.as_bytes()), None);
        assert_eq!(ResumeTicket::decode(b"not json"), None);
        let short = r#"{"v":1,"peer_static":"cdcd","issued_unix_ms":1}"#;
        assert_eq!(ResumeTicket::decode(short.as_bytes()), None);
        // A v1 ticket from a newer writer that added fields, and one from a writer with no caps.
        let extra = format!(
            r#"{{"v":1,"peer_static":"{key}","caps":{{"ik":true,"later":7}},"issued_unix_ms":1,"x":0}}"#
        );
        assert!(ResumeTicket::decode(extra.as_bytes()).unwrap().capabilities.ik);
        let bare = format!(r#"{{"v":1,"peer_static":"{key}","issued_unix_ms":1}}"#);
        assert!(!ResumeTicket::decode(bare.as_bytes()).unwrap().capabilities.ik);
    }

    #[test]
    fn a_dormant_hold_round_trips_and_lapses() {
        let ticket = ResumeTicket {
            peer_static: [0x11; 32],
            capabilities: Capabilities { ik: true, wg_resume: true, ..Capabilities::default() },
            issued_unix_ms: 1_000,
            dormant_hold_ms: Some(150_000),
            dormant_since_unix_ms: Some(2_000),
        };
        let bytes = ticket.encode();
        assert_eq!(ResumeTicket::decode(&bytes), Some(ticket.clone()));
        assert!(ticket.dormant_resumable(2_000 + 149_999));
        assert!(!ticket.dormant_resumable(2_000 + 150_000));
        // No hold (an older writer, or a peer without it): the full dial.
        let plain = ResumeTicket { dormant_hold_ms: None, ..ticket };
        assert!(!plain.dormant_resumable(2_001));
        let text = String::from_utf8(plain.encode()).unwrap();
        assert!(!text.contains("dormant_hold_ms"), "{text}");
        assert!(
            !ResumeTicket { capabilities: Capabilities::default(), ..ticket }
                .dormant_resumable(2_001)
        );
    }

    #[derive(Serialize, Deserialize)]
    struct RefWireTicket {
        v: u8,
        peer_static: String,
        #[serde(default)]
        caps: Capabilities,
        issued_unix_ms: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dormant_hold_ms: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dormant_since_unix_ms: Option<u64>,
    }

    fn ref_encode(t: &ResumeTicket) -> Vec<u8> {
        use std::fmt::Write as _;
        let mut peer_static = String::with_capacity(64);
        for b in t.peer_static {
            let _ = write!(peer_static, "{b:02x}");
        }
        serde_json::to_vec(&RefWireTicket {
            v: TICKET_VERSION,
            peer_static,
            caps: t.capabilities,
            issued_unix_ms: t.issued_unix_ms,
            dormant_hold_ms: t.dormant_hold_ms,
            dormant_since_unix_ms: t.dormant_since_unix_ms,
        })
        .unwrap_or_default()
    }

    fn ref_decode(bytes: &[u8]) -> Option<ResumeTicket> {
        let wire: RefWireTicket = serde_json::from_slice(bytes).ok()?;
        if wire.v != TICKET_VERSION {
            return None;
        }
        let raw = wire.peer_static.as_bytes();
        if raw.len() != 64 {
            return None;
        }
        let mut peer_static = [0_u8; 32];
        for (slot, pair) in peer_static.iter_mut().zip(raw.chunks_exact(2)) {
            let hi = (pair[0] as char).to_digit(16)? as u8;
            let lo = (pair[1] as char).to_digit(16)? as u8;
            *slot = (hi << 4) | lo;
        }
        Some(ResumeTicket {
            peer_static,
            capabilities: wire.caps,
            issued_unix_ms: wire.issued_unix_ms,
            dormant_hold_ms: wire.dormant_hold_ms,
            dormant_since_unix_ms: wire.dormant_since_unix_ms,
        })
    }

    #[test]
    fn encode_decode_differential_parity_all_combinations_and_edges() {
        let mut opt_fnv = 0xcbf2_9ce4_8422_2325_u64;
        let mut ref_fnv = 0xcbf2_9ce4_8422_2325_u64;
        let mix = |h: &mut u64, bytes: &[u8]| {
            for &b in bytes {
                *h ^= u64::from(b);
                *h = h.wrapping_mul(0x0000_0100_0000_01b3);
            }
        };
        let timestamps = [0_u64, 1, 9, 10, 123_456_789, u64::MAX];
        for cap_bits in 0_u8..8 {
            let caps = Capabilities {
                ik: cap_bits & 1 != 0,
                wg_resume: cap_bits & 2 != 0,
                early_data: cap_bits & 4 != 0,
            };
            for (idx, &ts) in timestamps.iter().enumerate() {
                for hold in [None, Some(0), Some(150_000), Some(u64::MAX)] {
                    for since in [None, Some(0), Some(2_000), Some(u64::MAX)] {
                        let mut key = [0_u8; 32];
                        for (k, slot) in key.iter_mut().enumerate() {
                            *slot =
                                ((k as u8).wrapping_mul(17)).wrapping_add(cap_bits ^ (idx as u8));
                        }
                        let ticket = ResumeTicket {
                            peer_static: key,
                            capabilities: caps,
                            issued_unix_ms: ts,
                            dormant_hold_ms: hold,
                            dormant_since_unix_ms: since,
                        };
                        let opt_bytes = ticket.encode();
                        let ref_bytes = ref_encode(&ticket);
                        assert_eq!(opt_bytes, ref_bytes);
                        mix(&mut opt_fnv, &opt_bytes);
                        mix(&mut ref_fnv, &ref_bytes);
                        assert_eq!(ResumeTicket::decode(&opt_bytes), Some(ticket.clone()));
                        assert_eq!(ResumeTicket::decode(&opt_bytes), ref_decode(&opt_bytes));
                    }
                }
            }
        }
        assert_eq!(opt_fnv, ref_fnv);

        // Non-canonical JSON inputs: whitespace, reordered keys, uppercase hex, escapes, invalids.
        let upper = "AB".repeat(32);
        let escaped = "\\u0061b".to_owned() + &"ab".repeat(31);
        let cases = [
            format!(r#" {{ "issued_unix_ms" : 42 , "peer_static" : "{upper}" , "v" : 1 }} "#),
            format!(
                r#"{{"v":1,"peer_static":"{escaped}","caps":{{"ik":true}},"issued_unix_ms":7}}"#
            ),
            format!(
                r#"{{"v":1,"peer_static":"{upper}","caps":{{"ik":false,"early_data":true}},"issued_unix_ms":0,"dormant_hold_ms":null}}"#
            ),
            format!(r#"{{"v":1,"peer_static":"{upper}","caps":{{}},"issued_unix_ms":01}}"#),
            format!(
                r#"{{"v":1,"peer_static":"{upper}","caps":{{}},"issued_unix_ms":999999999999999999999}}"#
            ),
            format!(r#"{{"v":1,"peer_static":"{upper}","caps":{{}},"issued_unix_ms":1}}trailing"#),
            format!(
                r#"{{"v":1,"peer_static":"{}zz","caps":{{}},"issued_unix_ms":1}}"#,
                "ab".repeat(31)
            ),
            format!(r#"{{"v":0,"peer_static":"{upper}","caps":{{}},"issued_unix_ms":1}}"#),
        ];
        for raw in &cases {
            assert_eq!(
                ResumeTicket::decode(raw.as_bytes()),
                ref_decode(raw.as_bytes()),
                "decode mismatch on {raw}"
            );
        }
    }
}
