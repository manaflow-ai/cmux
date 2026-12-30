//! The gateway's key and token text: lowercase hex.

pub(super) fn encode_hex(bytes: &[u8]) -> String {
    crate::sha256::hex_lower(bytes)
}

#[inline]
fn decode_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub(super) fn decode_hex(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for pair in bytes.chunks_exact(2) {
        let &[hi_b, lo_b] = pair else { return None };
        let hi = decode_nibble(hi_b)?;
        let lo = decode_nibble(lo_b)?;
        out.push((hi << 4) | lo);
    }
    Some(out)
}
