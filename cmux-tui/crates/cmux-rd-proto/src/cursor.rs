//! The remote cursor as metadata (cap `cursor`): the host leaves the cursor out of its
//! pictures and reports it instead, so the viewer shows one cursor that moves with no
//! round trip (the local pointer wears the remote shape) and draws the remote one only
//! where the two differ.
//!
//! Position and visibility ride `DatagramKind::CursorPos` datagrams, latest wins: the
//! header's `frame` field is a sender-wide sequence number and a viewer drops a datagram
//! older than the newest it applied. A shape is an image plus hotspot in stream pixels,
//! sent once per new shape on the reliable control stream (`Control::CursorShape`) and
//! named by [`shape_id`]; a position names the shape the cursor wears.

use base64::Engine as _;
use base64::alphabet::STANDARD as B64_ALPHABET;
use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};

use crate::datagram::{DatagramHeader, DatagramKind};
use crate::error::DecodeError;

const B64_CURSOR: GeneralPurpose = GeneralPurpose::new(
    &B64_ALPHABET,
    GeneralPurposeConfig::new()
        .with_encode_padding(true)
        .with_decode_allow_trailing_bits(true)
        .with_decode_padding_mode(DecodePaddingMode::RequireCanonical),
);

/// Bits of a [`CursorPos`]'s flags byte.
pub mod cursor_flags {
    /// The cursor is shown (an app may hide it, for example while typing).
    pub const VISIBLE: u8 = 0b0001;
    /// Every defined flag.
    pub const ALL: u8 = VISIBLE;
}

/// Most pixels on either side of a cursor shape; a larger cursor is scaled down to fit.
pub const MAX_CURSOR_SIDE: u32 = 256;

/// Size of a [`CursorPos`] payload on the wire.
pub const CURSOR_POS_LEN: usize = 13;

/// `DatagramKind::CursorPos` payload: `u32 shape`, `i32 x`, `i32 y`, `u8 flags`. `x` and
/// `y` are the hotspot in stream pixels (outside the frame when the cursor is on another
/// display); `shape` is the [`shape_id`] of the shape it wears, 0 when unknown.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct CursorPos {
    pub shape: u32,
    pub x: i32,
    pub y: i32,
    pub visible: bool,
}

impl CursorPos {
    #[inline]
    pub fn encode(&self) -> [u8; CURSOR_POS_LEN] {
        let flags = if self.visible { cursor_flags::VISIBLE } else { 0 };
        let [s0, s1, s2, s3] = self.shape.to_le_bytes();
        let [x0, x1, x2, x3] = self.x.to_le_bytes();
        let [y0, y1, y2, y3] = self.y.to_le_bytes();
        [s0, s1, s2, s3, x0, x1, x2, x3, y0, y1, y2, y3, flags]
    }

    #[inline]
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let Some((&[s0, s1, s2, s3, x0, x1, x2, x3, y0, y1, y2, y3, flags], rest)) =
            bytes.split_first_chunk::<CURSOR_POS_LEN>()
        else {
            return Err(DecodeError::Truncated { need: CURSOR_POS_LEN, have: bytes.len() });
        };
        if !rest.is_empty() || flags & !cursor_flags::ALL != 0 {
            return Err(DecodeError::Invalid("cursor position"));
        }
        Ok(Self {
            shape: u32::from_le_bytes([s0, s1, s2, s3]),
            x: i32::from_le_bytes([x0, x1, x2, x3]),
            y: i32::from_le_bytes([y0, y1, y2, y3]),
            visible: flags & cursor_flags::VISIBLE != 0,
        })
    }

    /// The whole datagram (header and payload), sequence `seq`.
    pub fn datagram(&self, seq: u32) -> Vec<u8> {
        let header = DatagramHeader {
            flags: 0,
            kind: DatagramKind::CursorPos,
            stream: 0,
            frame: seq,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        };
        let mut out = Vec::with_capacity(crate::HEADER_LEN.saturating_add(CURSOR_POS_LEN));
        header.encode_into(&mut out);
        out.extend_from_slice(&self.encode());
        out
    }

    /// Splits a `CursorPos` datagram into its sequence number and position.
    #[inline]
    pub fn from_datagram(datagram: &[u8]) -> Result<(u32, Self), DecodeError> {
        let (header, payload) = DatagramHeader::decode(datagram)?;
        if header.kind != DatagramKind::CursorPos {
            return Err(DecodeError::Invalid("cursor position kind"));
        }
        Ok((header.frame, Self::decode(payload)?))
    }
}

/// Whether sequence `seq` is newer than `last` (wrapping, half the space ahead).
#[inline]
pub fn cursor_seq_newer(seq: u32, last: u32) -> bool {
    seq != last && seq.wrapping_sub(last) < 1 << 31
}

#[inline(always)]
fn fnv1a_byte(hash: u64, b: u8) -> u64 {
    const PRIME: u64 = 0x0000_0100_0000_01b3;
    (hash ^ u64::from(b)).wrapping_mul(PRIME)
}

#[inline]
fn fnv1a_slice(mut hash: u64, bytes: &[u8]) -> u64 {
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk else { continue };
        hash = fnv1a_byte(hash, b0);
        hash = fnv1a_byte(hash, b1);
        hash = fnv1a_byte(hash, b2);
        hash = fnv1a_byte(hash, b3);
        hash = fnv1a_byte(hash, b4);
        hash = fnv1a_byte(hash, b5);
        hash = fnv1a_byte(hash, b6);
        hash = fnv1a_byte(hash, b7);
    }
    for &b in chunks.remainder() {
        hash = fnv1a_byte(hash, b);
    }
    hash
}

/// The id of a shape: FNV-1a over its size, hotspot and premultiplied RGBA pixels, never 0
/// (0 means unknown). The host keys its sent shapes by it, the viewer its cache.
pub fn shape_id(width: u32, height: u32, hot_x: u32, hot_y: u32, rgba: &[u8]) -> u32 {
    const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    let [w0, w1, w2, w3] = width.to_le_bytes();
    let [h0, h1, h2, h3] = height.to_le_bytes();
    let [x0, x1, x2, x3] = hot_x.to_le_bytes();
    let [y0, y1, y2, y3] = hot_y.to_le_bytes();
    let header = [w0, w1, w2, w3, h0, h1, h2, h3, x0, x1, x2, x3, y0, y1, y2, y3];
    let hash = fnv1a_slice(fnv1a_slice(OFFSET, &header), rgba);
    let [a0, a1, a2, a3, b0, b1, b2, b3] = hash.to_le_bytes();
    let folded = u32::from_le_bytes([a0 ^ b0, a1 ^ b1, a2 ^ b2, a3 ^ b3]);
    if folded == 0 { 1 } else { folded }
}

/// Standard base64 with padding: a shape's pixels in its control message.
pub fn base64_encode(bytes: &[u8]) -> String {
    B64_CURSOR.encode(bytes)
}

/// Decodes standard base64 with padding; `None` for anything else.
pub fn base64_decode(text: &str) -> Option<Vec<u8>> {
    B64_CURSOR.decode(text.as_bytes()).ok()
}

#[cfg(test)]
#[path = "cursor_tests.rs"]
mod tests;
