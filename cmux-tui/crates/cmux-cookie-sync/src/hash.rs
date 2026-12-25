//! FNV-1a, 64 bits: a hash that is the same in every process and on every
//! launch (std's hasher is seeded per process, so a saved fingerprint could
//! never match it again).

const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const PRIME: u64 = 0x0000_0100_0000_01b3;

/// One running FNV-1a hash.
pub(crate) struct Fnv(u64);

impl Fnv {
    #[inline]
    pub(crate) fn new() -> Self {
        Self(OFFSET)
    }

    #[inline]
    #[cfg(feature = "full")]
    pub(crate) fn byte(&mut self, byte: u8) {
        self.0 ^= u64::from(byte);
        self.0 = self.0.wrapping_mul(PRIME);
    }

    #[inline]
    pub(crate) fn bytes(&mut self, bytes: &[u8]) {
        let mut h = self.0;
        for &byte in bytes {
            h ^= u64::from(byte);
            h = h.wrapping_mul(PRIME);
        }
        self.0 = h;
    }

    #[inline]
    #[cfg(any(test, feature = "full"))]
    pub(crate) fn u64(&mut self, value: u64) {
        self.bytes(&value.to_le_bytes());
    }

    /// A length-prefixed field, so ("ab", "c") and ("a", "bc") differ.
    #[inline]
    #[cfg(any(test, feature = "full"))]
    pub(crate) fn field(&mut self, bytes: &[u8]) {
        self.u64(u64::try_from(bytes.len()).unwrap_or(u64::MAX));
        self.bytes(bytes);
    }

    #[inline]
    pub(crate) fn finish(&self) -> u64 {
        self.0
    }
}

#[cfg(test)]
#[path = "hash_tests.rs"]
mod tests;
