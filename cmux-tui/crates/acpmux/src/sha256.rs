//! SHA-256 and lowercase hex encoding helpers (`sha2`, already in the workspace).

use sha2::{Digest, Sha256};

#[inline]
fn hex_digit(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'a' + (nibble - 10) }
}

/// Appends `bytes` as lowercase ASCII hex to `out` without intermediate allocations.
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len().saturating_mul(2));
    let mut stack = [0u8; 128];
    for chunk in bytes.chunks(64) {
        for (dst, &b) in stack.chunks_exact_mut(2).zip(chunk) {
            if let [hi, lo] = dst {
                *hi = hex_digit(b >> 4);
                *lo = hex_digit(b & 0x0f);
            }
        }
        if let Some(hex_bytes) = stack.get(..chunk.len() * 2)
            && let Ok(s) = std::str::from_utf8(hex_bytes)
        {
            out.push_str(s);
        }
    }
}

/// Encodes `bytes` as a lowercase ASCII hex string in one allocation.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex_lower(&mut out, bytes);
    out
}

/// The lowercase hex SHA-256 of `bytes`.
pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest: [u8; 32] = Sha256::digest(bytes).into();
    hex_lower(&digest)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "sha256_tests.rs"]
mod tests;
