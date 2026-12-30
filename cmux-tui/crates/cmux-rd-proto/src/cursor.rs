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

use crate::datagram::{DatagramHeader, DatagramKind};
use crate::error::{DecodeError, Reader};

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
    pub fn encode(&self) -> [u8; CURSOR_POS_LEN] {
        let flags = if self.visible { cursor_flags::VISIBLE } else { 0 };
        let [s0, s1, s2, s3] = self.shape.to_le_bytes();
        let [x0, x1, x2, x3] = self.x.to_le_bytes();
        let [y0, y1, y2, y3] = self.y.to_le_bytes();
        [s0, s1, s2, s3, x0, x1, x2, x3, y0, y1, y2, y3, flags]
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let mut r = Reader::new(bytes);
        let shape = r.u32()?;
        let x = r.i32()?;
        let y = r.i32()?;
        let flags = r.u8()?;
        if !r.is_empty() || flags & !cursor_flags::ALL != 0 {
            return Err(DecodeError::Invalid("cursor position"));
        }
        Ok(Self { shape, x, y, visible: flags & cursor_flags::VISIBLE != 0 })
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
        let mut out = Vec::with_capacity(crate::HEADER_LEN + CURSOR_POS_LEN);
        header.encode_into(&mut out);
        out.extend_from_slice(&self.encode());
        out
    }

    /// Splits a `CursorPos` datagram into its sequence number and position.
    pub fn from_datagram(datagram: &[u8]) -> Result<(u32, Self), DecodeError> {
        let (header, payload) = DatagramHeader::decode(datagram)?;
        if header.kind != DatagramKind::CursorPos {
            return Err(DecodeError::Invalid("cursor position kind"));
        }
        Ok((header.frame, Self::decode(payload)?))
    }
}

/// Whether sequence `seq` is newer than `last` (wrapping, half the space ahead).
pub fn cursor_seq_newer(seq: u32, last: u32) -> bool {
    seq != last && seq.wrapping_sub(last) < 1 << 31
}

/// The id of a shape: FNV-1a over its size, hotspot and premultiplied RGBA pixels, never 0
/// (0 means unknown). The host keys its sent shapes by it, the viewer its cache.
pub fn shape_id(width: u32, height: u32, hot_x: u32, hot_y: u32, rgba: &[u8]) -> u32 {
    const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const PRIME: u64 = 0x0000_0100_0000_01b3;
    let mut hash = OFFSET;
    let mut eat = |bytes: &[u8]| {
        for &b in bytes {
            hash ^= u64::from(b);
            hash = hash.wrapping_mul(PRIME);
        }
    };
    for v in [width, height, hot_x, hot_y] {
        eat(&v.to_le_bytes());
    }
    eat(rgba);
    let folded = (hash ^ (hash >> 32)) as u32;
    if folded == 0 { 1 } else { folded }
}

const BASE64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

const B64_INVALID: u8 = 0xff;
#[rustfmt::skip]
const B64_DECODE: [u8; 256] = [
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,  62, 255, 255, 255,  63,
     52,  53,  54,  55,  56,  57,  58,  59,  60,  61, 255, 255, 255, 255, 255, 255,
    255,   0,   1,   2,   3,   4,   5,   6,   7,   8,   9,  10,  11,  12,  13,  14,
     15,  16,  17,  18,  19,  20,  21,  22,  23,  24,  25, 255, 255, 255, 255, 255,
    255,  26,  27,  28,  29,  30,  31,  32,  33,  34,  35,  36,  37,  38,  39,  40,
     41,  42,  43,  44,  45,  46,  47,  48,  49,  50,  51, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
];

/// Standard base64 with padding: a shape's pixels in its control message.
pub fn base64_encode(bytes: &[u8]) -> String {
    let mut out = Vec::with_capacity(bytes.len().div_ceil(3) * 4);
    let mut chunks = bytes.chunks_exact(3);
    for chunk in &mut chunks {
        if let [b0, b1, b2] = *chunk {
            let n = (u32::from(b0) << 16) | (u32::from(b1) << 8) | u32::from(b2);
            let a = BASE64.get(((n >> 18) & 63) as usize).copied().unwrap_or(b'=');
            let b = BASE64.get(((n >> 12) & 63) as usize).copied().unwrap_or(b'=');
            let c = BASE64.get(((n >> 6) & 63) as usize).copied().unwrap_or(b'=');
            let d = BASE64.get((n & 63) as usize).copied().unwrap_or(b'=');
            out.extend_from_slice(&[a, b, c, d]);
        }
    }
    match *chunks.remainder() {
        [b0] => {
            let n = u32::from(b0) << 16;
            let a = BASE64.get(((n >> 18) & 63) as usize).copied().unwrap_or(b'=');
            let b = BASE64.get(((n >> 12) & 63) as usize).copied().unwrap_or(b'=');
            out.extend_from_slice(&[a, b, b'=', b'=']);
        }
        [b0, b1] => {
            let n = (u32::from(b0) << 16) | (u32::from(b1) << 8);
            let a = BASE64.get(((n >> 18) & 63) as usize).copied().unwrap_or(b'=');
            let b = BASE64.get(((n >> 12) & 63) as usize).copied().unwrap_or(b'=');
            let c = BASE64.get(((n >> 6) & 63) as usize).copied().unwrap_or(b'=');
            out.extend_from_slice(&[a, b, c, b'=']);
        }
        _ => {}
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Decodes standard base64 with padding; `None` for anything else.
pub fn base64_decode(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if bytes.is_empty() {
        return Some(Vec::new());
    }
    if !bytes.len().is_multiple_of(4) {
        return None;
    }
    let lut = |c: u8| {
        let v = B64_DECODE.get(usize::from(c)).copied().unwrap_or(B64_INVALID);
        (v != B64_INVALID).then_some(u32::from(v))
    };
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    let body_len = bytes.len() - 4;
    for quad in bytes.get(..body_len).unwrap_or_default().chunks_exact(4) {
        let [c0, c1, c2, c3] = *quad else { return None };
        let (v0, v1, v2, v3) = (lut(c0)?, lut(c1)?, lut(c2)?, lut(c3)?);
        let n = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
        out.extend_from_slice(&[(n >> 16) as u8, (n >> 8) as u8, n as u8]);
    }
    let last = bytes.get(body_len..)?;
    let [c0, c1, c2, c3] = *last else { return None };
    let pad = if c3 == b'=' { if c2 == b'=' { 2 } else { 1 } } else { 0 };
    match pad {
        0 => {
            let (v0, v1, v2, v3) = (lut(c0)?, lut(c1)?, lut(c2)?, lut(c3)?);
            let n = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
            out.extend_from_slice(&[(n >> 16) as u8, (n >> 8) as u8, n as u8]);
        }
        1 => {
            let (v0, v1, v2) = (lut(c0)?, lut(c1)?, lut(c2)?);
            let n = (v0 << 18) | (v1 << 12) | (v2 << 6);
            out.extend_from_slice(&[(n >> 16) as u8, (n >> 8) as u8]);
        }
        _ => {
            let (v0, v1) = (lut(c0)?, lut(c1)?);
            let n = (v0 << 18) | (v1 << 12);
            out.push((n >> 16) as u8);
        }
    }
    Some(out)
}

#[cfg(test)]
#[path = "cursor_tests.rs"]
mod tests;
