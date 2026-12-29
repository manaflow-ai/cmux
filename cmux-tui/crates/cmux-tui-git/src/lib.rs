//! Daemon git operations, git seeding, filesystem service, blob fetch,
//! projection, and live sync extracted from `cmux-tui-core`.
//!
//! Zero dependency on `cmux-tui-core`, `cmux-tui-apps`, or `ghostty-vt`/Zig,
//! allowing parallel Rust compilation and fast standalone unit testing.

#[cfg(unix)]
pub mod blob_fetch;
#[cfg(all(test, unix))]
mod fork_tests;
#[cfg(unix)]
pub mod fs_ops;
pub mod git_ops;
#[cfg(unix)]
pub mod git_seed;
#[cfg(unix)]
pub mod live_sync;
#[cfg(all(test, unix))]
mod perf_parity_tests;
#[cfg(unix)]
pub mod projection;
#[cfg(unix)]
pub mod projection_ns;
pub mod wire_decimal;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn hex_digit_lower(nibble: u8) -> u8 {
    HEX_LOWER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
}

/// Encodes a 32-byte digest into 64 lowercase ASCII hex bytes on the stack.
#[cfg(unix)]
pub(crate) fn hex_lower_32(digest: &[u8; 32]) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (pair, &byte) in out.chunks_exact_mut(2).zip(digest.iter()) {
        if let [hi, lo] = pair {
            *hi = hex_digit_lower(byte >> 4);
            *lo = hex_digit_lower(byte & 0x0f);
        }
    }
    out
}

/// Appends `bytes` as lowercase ASCII hex to `out` without intermediate allocations.
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len().saturating_mul(2));
    let mut stack = [0u8; 128];
    for chunk in bytes.chunks(64) {
        for (pair, &byte) in stack.chunks_exact_mut(2).zip(chunk) {
            if let [hi, lo] = pair {
                *hi = hex_digit_lower(byte >> 4);
                *lo = hex_digit_lower(byte & 0x0f);
            }
        }
        if let Some(hex_bytes) = stack.get(..chunk.len().saturating_mul(2))
            && let Ok(text) = std::str::from_utf8(hex_bytes)
        {
            out.push_str(text);
        }
    }
}

/// Encodes `bytes` as lowercase ASCII hex in a single allocation.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex_lower(&mut out, bytes);
    out
}
