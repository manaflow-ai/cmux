//! Crate-internal zero-allocation byte scanning, LUT hex encoding, and
//! poison-recovering mutex helpers.

use std::sync::{Mutex, MutexGuard};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn hex_nibble(nibble: u8) -> u8 {
    HEX_LOWER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
}

pub(crate) trait LockExt<T> {
    fn lock_or_recover(&self) -> MutexGuard<'_, T>;
}

impl<T> LockExt<T> for Mutex<T> {
    #[inline]
    fn lock_or_recover(&self) -> MutexGuard<'_, T> {
        self.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

/// 8-byte SWAR scan for `needle` in `haystack`.
#[inline]
pub(crate) fn find_byte(haystack: &[u8], needle: u8) -> Option<usize> {
    const LO_U64: u64 = 0x0101_0101_0101_0101;
    const HI_U64: u64 = 0x8080_8080_8080_8080;

    let mut offset = 0_usize;
    let needle_word = u64::from(needle).wrapping_mul(LO_U64);
    let mut chunks = haystack.chunks_exact(8);
    for chunk in &mut chunks {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
        let word = u64::from_ne_bytes(arr) ^ needle_word;
        let has_zero = word.wrapping_sub(LO_U64) & !word & HI_U64;
        if has_zero != 0 {
            let bit = if cfg!(target_endian = "little") {
                has_zero.trailing_zeros()
            } else {
                has_zero.leading_zeros()
            };
            return Some(offset.saturating_add((bit >> 3) as usize));
        }
        offset = offset.saturating_add(8);
    }
    for (i, &byte) in chunks.remainder().iter().enumerate() {
        if byte == needle {
            return Some(offset.saturating_add(i));
        }
    }
    None
}

/// SWAR-anchored ASCII case-insensitive substring search.
pub(crate) fn find_ascii_case_insensitive(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let &first = needle.first()?;
    let nlen = needle.len();
    if haystack.len() < nlen {
        return None;
    }
    let last_start = haystack.len().saturating_sub(nlen);
    let first_lo = first.to_ascii_lowercase();
    let first_hi = first.to_ascii_uppercase();
    if first_lo == first_hi {
        let mut pos = 0_usize;
        while pos <= last_start {
            let Some(tail) = haystack.get(pos..=last_start) else { break };
            let rel = find_byte(tail, first)?;
            let at = pos.saturating_add(rel);
            if haystack
                .get(at..at.saturating_add(nlen))
                .is_some_and(|w| w.eq_ignore_ascii_case(needle))
            {
                return Some(at);
            }
            pos = at.saturating_add(1);
        }
        return None;
    }
    let mut pos = 0_usize;
    while pos <= last_start {
        if haystack.get(pos).is_some_and(|&b| b == first_lo || b == first_hi)
            && haystack
                .get(pos..pos.saturating_add(nlen))
                .is_some_and(|w| w.eq_ignore_ascii_case(needle))
        {
            return Some(pos);
        }
        pos = pos.saturating_add(1);
    }
    None
}

/// Encode bytes as lowercase hex using a 16-byte lookup table.
pub(crate) fn hex_encode_lower(bytes: &[u8]) -> String {
    let mut out = Vec::with_capacity(bytes.len().saturating_mul(2));
    for &b in bytes {
        out.push(hex_nibble(b >> 4));
        out.push(hex_nibble(b));
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Encode 32 bytes (e.g. SHA-256 digest) into a 64-byte lowercase hex stack array.
pub(crate) fn hex_encode_32(bytes: &[u8]) -> [u8; 64] {
    let mut out = [b'0'; 64];
    for (slot, &b) in out.chunks_exact_mut(2).zip(bytes.iter()) {
        if let [hi, lo] = slot {
            *hi = hex_nibble(b >> 4);
            *lo = hex_nibble(b);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn swar_find_byte_matches_scalar_across_alignments() {
        let mut buf = vec![b'x'; 73];
        assert_eq!(find_byte(&buf, b'\n'), None);
        for pos in 0..buf.len() {
            buf.fill(b'x');
            buf[pos] = b'\n';
            assert_eq!(find_byte(&buf, b'\n'), Some(pos));
            for start in 0..=pos.min(15) {
                assert_eq!(find_byte(&buf[start..], b'\n'), Some(pos - start));
            }
        }
    }

    #[test]
    fn ascii_case_insensitive_search_handles_tags_and_boundaries() {
        assert_eq!(find_ascii_case_insensitive(b"<html></HEAD></html>", b"</head>"), Some(6));
        assert_eq!(find_ascii_case_insensitive(b"<a<b<BODY>", b"<body"), Some(4));
        assert_eq!(find_ascii_case_insensitive(b"short", b"longer"), None);
        assert_eq!(find_ascii_case_insensitive(b"abc", b""), None);
        assert_eq!(find_ascii_case_insensitive(b"fooBARbaz", b"bar"), Some(3));
    }

    #[test]
    fn hex_lut_matches_format_lower() {
        let sample: Vec<u8> = (0..=255).collect();
        let expected: String = sample.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex_encode_lower(&sample), expected);
        let d32 = &sample[..32];
        assert_eq!(std::str::from_utf8(&hex_encode_32(d32)).unwrap(), &expected[..64]);
    }

    #[test]
    fn f64_trunc_clamped_handles_edge_cases() {
        use crate::actions::f64_trunc_clamped_u64;
        assert_eq!(f64_trunc_clamped_u64(f64::NAN, 1, 5000), 1);
        assert_eq!(f64_trunc_clamped_u64(f64::INFINITY, 1, 5000), 1);
        assert_eq!(f64_trunc_clamped_u64(-50.0, 1, 5000), 1);
        assert_eq!(f64_trunc_clamped_u64(0.9, 1, 5000), 1);
        assert_eq!(f64_trunc_clamped_u64(199.99, 1, 5000), 199);
        assert_eq!(f64_trunc_clamped_u64(12345.0, 1, 5000), 5000);
        assert_eq!(f64_trunc_clamped_u64(1e30, 1, 5000), 5000);
    }
}
