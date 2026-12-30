//! The frontend install-key proof (identity.md section 3, P8 slice 3b-2).
//!
//! The Mac app keeps a 32-byte install key in its Keychain and hands it to
//! the daemon it starts over an inherited pipe (never argv or env). On every
//! connection the daemon sends a fresh nonce; the app answers with
//! `HMAC-SHA256(key, CONTEXT || 0 || install_id || 0 || nonce)`. This module
//! is the pure half: the message layout, the MAC, hex coding and the
//! constant-time check. It holds no key and does no I/O.

use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

/// Install key length in bytes.
pub const INSTALL_KEY_LEN: usize = 32;
/// Nonce length in bytes.
pub const NONCE_LEN: usize = 32;
/// Domain separation for the hello proof; a MAC made for another purpose
/// with the same key never verifies here.
pub const CONTEXT: &[u8] = b"cmux-frontend-hello-v1";
/// Longest install id the daemon accepts.
pub const MAX_INSTALL_ID_LEN: usize = 128;

/// 256-entry lowercase hex pair lookup table (zero unsafe, zero UTF-8 recheck).
const HEX_PAIRS: [&str; 256] = [
    "00", "01", "02", "03", "04", "05", "06", "07", "08", "09", "0a", "0b", "0c", "0d", "0e", "0f",
    "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "1a", "1b", "1c", "1d", "1e", "1f",
    "20", "21", "22", "23", "24", "25", "26", "27", "28", "29", "2a", "2b", "2c", "2d", "2e", "2f",
    "30", "31", "32", "33", "34", "35", "36", "37", "38", "39", "3a", "3b", "3c", "3d", "3e", "3f",
    "40", "41", "42", "43", "44", "45", "46", "47", "48", "49", "4a", "4b", "4c", "4d", "4e", "4f",
    "50", "51", "52", "53", "54", "55", "56", "57", "58", "59", "5a", "5b", "5c", "5d", "5e", "5f",
    "60", "61", "62", "63", "64", "65", "66", "67", "68", "69", "6a", "6b", "6c", "6d", "6e", "6f",
    "70", "71", "72", "73", "74", "75", "76", "77", "78", "79", "7a", "7b", "7c", "7d", "7e", "7f",
    "80", "81", "82", "83", "84", "85", "86", "87", "88", "89", "8a", "8b", "8c", "8d", "8e", "8f",
    "90", "91", "92", "93", "94", "95", "96", "97", "98", "99", "9a", "9b", "9c", "9d", "9e", "9f",
    "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "aa", "ab", "ac", "ad", "ae", "af",
    "b0", "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9", "ba", "bb", "bc", "bd", "be", "bf",
    "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9", "ca", "cb", "cc", "cd", "ce", "cf",
    "d0", "d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8", "d9", "da", "db", "dc", "dd", "de", "df",
    "e0", "e1", "e2", "e3", "e4", "e5", "e6", "e7", "e8", "e9", "ea", "eb", "ec", "ed", "ee", "ef",
    "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "fa", "fb", "fc", "fd", "fe", "ff",
];

/// 256-entry hex nibble decode lookup table (`0..=15` valid, `0xff` invalid).
const HEX_DECODE: [u8; 256] = [
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
];

const SHA256_BLOCK_LEN: usize = 64;

/// Streaming RFC 2104 HMAC-SHA256 with an infallible constructor (HMAC accepts
/// keys of any length, avoiding `KeyInit::new_from_slice`'s fallible wrapper).
struct HmacSha256 {
    inner: Sha256,
    opad: [u8; SHA256_BLOCK_LEN],
}

impl HmacSha256 {
    #[inline]
    fn new(key: &[u8]) -> Self {
        let mut key_block = [0u8; SHA256_BLOCK_LEN];
        if key.len() > SHA256_BLOCK_LEN {
            let hashed = Sha256::digest(key);
            for (dst, &src) in key_block.iter_mut().zip(hashed.iter()) {
                *dst = src;
            }
        } else {
            for (dst, &src) in key_block.iter_mut().zip(key.iter()) {
                *dst = src;
            }
        }
        let mut ipad = [0x36u8; SHA256_BLOCK_LEN];
        let mut opad = [0x5cu8; SHA256_BLOCK_LEN];
        for ((ip, op), &kb) in ipad.iter_mut().zip(opad.iter_mut()).zip(key_block.iter()) {
            *ip ^= kb;
            *op ^= kb;
        }
        let mut inner = Sha256::new();
        inner.update(ipad);
        Self { inner, opad }
    }

    #[inline]
    fn update(&mut self, data: &[u8]) {
        self.inner.update(data);
    }

    #[inline]
    fn finalize(self) -> [u8; 32] {
        let inner_digest = self.inner.finalize();
        let mut outer = Sha256::new();
        outer.update(self.opad);
        outer.update(inner_digest);
        outer.finalize().into()
    }
}

/// HMAC-SHA256 of `message` under `key` (RFC 2104 over `sha2::Sha256`).
pub fn hmac_sha256(key: &[u8], message: &[u8]) -> [u8; 32] {
    let mut mac = HmacSha256::new(key);
    mac.update(message);
    mac.finalize()
}

/// An install id is 1..=128 ASCII letters, digits, `-` or `_`, so it can
/// never smuggle a separator into the MAC input or a log line.
pub fn valid_install_id(install_id: &str) -> bool {
    !install_id.is_empty()
        && install_id.len() <= MAX_INSTALL_ID_LEN
        && install_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

/// Streaming HMAC-SHA256 fed directly with `CONTEXT || 0 || install_id || 0 || nonce`
/// without allocating an intermediate message buffer.
#[inline]
fn compute_proof_digest(key: &[u8], install_id: &str, nonce: &[u8; NONCE_LEN]) -> [u8; 32] {
    let mut mac = HmacSha256::new(key);
    mac.update(CONTEXT);
    mac.update(&[0]);
    mac.update(install_id.as_bytes());
    mac.update(&[0]);
    mac.update(nonce);
    mac.finalize()
}

/// The proof the app sends, as lowercase hex.
pub fn hello_proof(key: &[u8], install_id: &str, nonce: &[u8; NONCE_LEN]) -> String {
    let digest = compute_proof_digest(key, install_id, nonce);
    hex(&digest)
}

/// Checks `proof` (hex) in constant time. A malformed proof, a wrong key, a
/// wrong install id or another nonce all return false.
pub fn verify_hello_proof(
    key: &[u8],
    install_id: &str,
    nonce: &[u8; NONCE_LEN],
    proof: &str,
) -> bool {
    if !valid_install_id(install_id) {
        return false;
    }
    let Some(provided) = unhex::<32>(proof) else { return false };
    let expected = compute_proof_digest(key, install_id, nonce);
    bool::from(expected.ct_eq(&provided))
}

/// Lowercase hex.
pub fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &byte in bytes {
        if let Some(&pair) = HEX_PAIRS.get(usize::from(byte)) {
            out.push_str(pair);
        }
    }
    out
}

/// Exactly `N` bytes of lowercase or uppercase hex, else `None`.
pub fn unhex<const N: usize>(text: &str) -> Option<[u8; N]> {
    let bytes = text.as_bytes();
    if bytes.len() != N.saturating_mul(2) {
        return None;
    }
    let mut out = [0u8; N];
    for (slot, pair) in out.iter_mut().zip(bytes.chunks_exact(2)) {
        let [b0, b1] = *pair else { return None };
        let hi = HEX_DECODE.get(usize::from(b0)).copied().unwrap_or(0xff);
        let lo = HEX_DECODE.get(usize::from(b1)).copied().unwrap_or(0xff);
        if (hi | lo) >= 16 {
            return None;
        }
        *slot = (hi << 4) | lo;
    }
    Some(out)
}

#[cfg(test)]
#[path = "frontend_proof_tests.rs"]
mod tests;
