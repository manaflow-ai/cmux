//! The identity of a problem: FNV-1a 64 over its source, message template and top frame.

const FNV_OFFSET_BASIS: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;
const HEX: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn fnv1a_update(mut hash: u64, bytes: &[u8]) -> u64 {
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(FNV_PRIME);
    }
    hash
}

/// 16 lowercase hex digits of FNV-1a 64 over `source \u{1f} template \u{1f} top_frame`.
pub fn fingerprint(source: &str, template: &str, top_frame: Option<&str>) -> String {
    let mut hash = fnv1a_update(FNV_OFFSET_BASIS, source.as_bytes());
    hash = fnv1a_update(hash, &[0x1f]);
    hash = fnv1a_update(hash, template.as_bytes());
    hash = fnv1a_update(hash, &[0x1f]);
    if let Some(frame) = top_frame {
        hash = fnv1a_update(hash, frame.as_bytes());
    }
    let mut out = String::with_capacity(16);
    for byte in hash.to_be_bytes() {
        out.push(char::from(HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0')));
        out.push(char::from(HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0')));
    }
    out
}
