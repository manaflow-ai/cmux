//! Base64 (RFC 4648) for the device hub's keys and signatures, and base64url for its JWS
//! tickets. Small enough to keep the lockfile free of another crate.

const STD: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

const INV: u8 = 0xff;
const PAD: u8 = 0xfe;

const DEC: [u8; 256] = [
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 62, 0xff, 62, 0xff, 63, 52,
    53, 54, 55, 56, 57, 58, 59, 60, 61, 0xff, 0xff, 0xff, 0xfe, 0xff, 0xff, 0xff, 0, 1, 2, 3, 4, 5,
    6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 0xff, 0xff, 0xff,
    0xff, 63, 0xff, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45,
    46, 47, 48, 49, 50, 51, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
];

#[inline]
fn enc_byte(idx: u32) -> u8 {
    STD.get(usize::try_from(idx & 63).unwrap_or(0)).copied().unwrap_or(b'A')
}

/// Standard base64 with padding.
pub fn encode(bytes: &[u8]) -> String {
    let cap = bytes.len().div_ceil(3).saturating_mul(4);
    let mut out = Vec::with_capacity(cap);
    let mut chunks = bytes.chunks_exact(3);
    for chunk in chunks.by_ref() {
        let &[b0, b1, b2] = chunk else { continue };
        let n = (u32::from(b0) << 16) | (u32::from(b1) << 8) | u32::from(b2);
        out.extend_from_slice(&[
            enc_byte(n >> 18),
            enc_byte(n >> 12),
            enc_byte(n >> 6),
            enc_byte(n),
        ]);
    }
    match *chunks.remainder() {
        [b0] => {
            let n = u32::from(b0) << 16;
            out.extend_from_slice(&[enc_byte(n >> 18), enc_byte(n >> 12), b'=', b'=']);
        }
        [b0, b1] => {
            let n = (u32::from(b0) << 16) | (u32::from(b1) << 8);
            out.extend_from_slice(&[enc_byte(n >> 18), enc_byte(n >> 12), enc_byte(n >> 6), b'=']);
        }
        _ => {}
    }
    String::from_utf8(out).unwrap_or_default()
}

#[inline]
fn dec_byte(b: u8) -> u8 {
    DEC.get(usize::from(b)).copied().unwrap_or(INV)
}

/// Decodes standard or URL-safe base64, padded or not. None on any other character.
pub fn decode(text: &str) -> Option<Vec<u8>> {
    let trimmed = text.trim().as_bytes();
    let cap = trimmed.len().saturating_mul(3) >> 2;
    let mut out = Vec::with_capacity(cap);
    let mut chunks = trimmed.chunks_exact(4);
    let mut tail: &[u8] = &[];
    for chunk in chunks.by_ref() {
        let &[c0, c1, c2, c3] = chunk else { continue };
        let v0 = dec_byte(c0);
        let v1 = dec_byte(c1);
        let v2 = dec_byte(c2);
        let v3 = dec_byte(c3);
        if (v0 | v1 | v2 | v3) < 64 {
            let n = (u32::from(v0) << 18)
                | (u32::from(v1) << 12)
                | (u32::from(v2) << 6)
                | u32::from(v3);
            let [_, b0, b1, b2] = n.to_be_bytes();
            out.extend_from_slice(&[b0, b1, b2]);
        } else {
            tail = chunk;
            break;
        }
    }
    let rem = if tail.is_empty() { chunks.remainder() } else { tail };
    let mut acc = 0u32;
    let mut bits = 0u32;
    for &c in rem {
        let v = dec_byte(c);
        if v == PAD {
            break;
        }
        if v >= 64 {
            return None;
        }
        acc = (acc << 6) | u32::from(v);
        bits = bits.saturating_add(6);
        if bits >= 8 {
            bits = bits.saturating_sub(8);
            out.push(u8::try_from((acc >> bits) & 0xff).unwrap_or(0));
            acc &= (1u32 << bits).wrapping_sub(1);
        }
    }
    Some(out)
}

#[cfg(test)]
#[path = "b64_tests.rs"]
mod tests;
