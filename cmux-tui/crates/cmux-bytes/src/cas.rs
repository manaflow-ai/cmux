//! What the receiver already holds, by chunk hash: the VM's store, a cache,
//! or chunks sent earlier in this same transfer (so two equal files cost one).

use std::collections::HashSet;
use std::hash::{BuildHasherDefault, Hasher};

pub type Hash = [u8; 32];

pub fn hash(bytes: &[u8]) -> Hash {
    *blake3::hash(bytes).as_bytes()
}

/// Zero-cost hasher for 32-byte BLAKE3 digests: the digest bytes are already uniform, so the
/// first 8 bytes directly key the table without running SipHash-1-3 on every lookup/insert.
#[derive(Default)]
struct Blake3PrefixHasher(u64);

impl Hasher for Blake3PrefixHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        if bytes.len() >= 32
            && let Some(prefix) = bytes.get(..8).and_then(|s| <[u8; 8]>::try_from(s).ok())
        {
            self.0 = u64::from_ne_bytes(prefix);
        }
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }
}

/// The set of chunk hashes the receiver has. A transfer adds each chunk it sends.
#[derive(Default, Clone)]
pub struct Have {
    set: HashSet<Hash, BuildHasherDefault<Blake3PrefixHasher>>,
}

impl Have {
    pub fn contains(&self, h: &Hash) -> bool {
        self.set.contains(h)
    }
    pub fn insert(&mut self, h: Hash) -> bool {
        self.set.insert(h)
    }
    pub fn len(&self) -> usize {
        self.set.len()
    }
    pub fn is_empty(&self) -> bool {
        self.set.is_empty()
    }
}

/// Chunks under this size go as bytes: a reference frame costs 36 bytes, and a
/// lookup round trip is not worth saving less.
pub const MIN_REF_BYTES: usize = 256;
