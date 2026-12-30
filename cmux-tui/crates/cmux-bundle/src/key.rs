use crate::{Error, Result};
use std::hash::{BuildHasherDefault, Hasher};

/// A chunk's id: BLAKE3 keyed by the pair's id key, over the chunk's plaintext.
pub type ChunkId = [u8; 32];

/// Fast pass-through hasher for [`ChunkId`] keys in internal maps and sets.
///
/// Every `ChunkId` is already a 32-byte keyed BLAKE3 digest under the pair's secret `id` key, so
/// its leading 8 bytes are uniformly distributed and unpredictable to untrusted parties without
/// running SipHash-1-3 on every table probe.
#[derive(Debug, Default, Clone)]
pub(crate) struct ChunkIdHasher(u64);

impl Hasher for ChunkIdHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        if let Some((head, _)) = bytes.split_first_chunk::<8>() {
            self.0 = u64::from_ne_bytes(*head);
        } else {
            let mut acc = self.0;
            for &b in bytes {
                acc = acc.rotate_left(8) ^ u64::from(b);
            }
            self.0 = acc;
        }
    }
}

pub(crate) type ChunkIdBuildHasher = BuildHasherDefault<ChunkIdHasher>;

const ID_CONTEXT: &str = "cmux-bundle v1 2026-11-24 chunk id key";
#[cfg(any(test, feature = "seal"))]
const SEAL_CONTEXT: &str = "cmux-bundle v1 2026-11-24 chunk seal key";
const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

/// A pair's two bundle keys, derived from a secret only the pair's two ends hold (for the phone
/// link, the WireGuard pair's shared secret or the pairing secret). Neither key ever reaches a relay.
#[derive(Clone)]
pub struct PairKey {
    id: [u8; 32],
    #[cfg(any(test, feature = "seal"))]
    seal: [u8; 32],
}

impl PairKey {
    /// The keys for the pair holding `secret` (at least 32 bytes of key material).
    pub fn derive(secret: &[u8]) -> Self {
        Self {
            id: blake3::derive_key(ID_CONTEXT, secret),
            #[cfg(any(test, feature = "seal"))]
            seal: blake3::derive_key(SEAL_CONTEXT, secret),
        }
    }

    /// The id of a chunk holding `bytes`.
    pub fn chunk_id(&self, bytes: &[u8]) -> ChunkId {
        *blake3::keyed_hash(&self.id, bytes).as_bytes()
    }

    pub(crate) fn id_hasher(&self) -> blake3::Hasher {
        blake3::Hasher::new_keyed(&self.id)
    }

    #[cfg(feature = "seal")]
    pub(crate) fn seal_key(&self) -> &[u8; 32] {
        &self.seal
    }
}

impl std::fmt::Debug for PairKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PairKey(..)")
    }
}

#[inline]
fn nibble_hex(n: u8) -> u8 {
    HEX_DIGITS.get(usize::from(n & 0x0f)).copied().unwrap_or(b'0')
}

/// An id as 64 lowercase ASCII hex bytes on the stack (zero heap allocations).
pub(crate) fn hex_bytes(id: &ChunkId) -> [u8; 64] {
    let mut out = [0u8; 64];
    let (pairs, _) = out.as_chunks_mut::<2>();
    for (&b, [hi, lo]) in id.iter().zip(pairs) {
        *hi = nibble_hex(b >> 4);
        *lo = nibble_hex(b & 0x0f);
    }
    out
}

/// An id as 64 lowercase hex digits (the relay cache's URL form).
pub fn hex(id: &ChunkId) -> String {
    let bytes = hex_bytes(id);
    String::from_utf8(bytes.to_vec()).unwrap_or_default()
}

/// The id 64 hex digits name.
pub fn unhex(s: &str) -> Result<ChunkId> {
    let b = s.as_bytes();
    if b.len() != 64 {
        return Err(Error::Malformed("chunk id"));
    }
    let digit = |c: u8| match c {
        b'0'..=b'9' => Ok(c.wrapping_sub(b'0')),
        b'a'..=b'f' => Ok(c.wrapping_sub(b'a').wrapping_add(10)),
        _ => Err(Error::Malformed("chunk id")),
    };
    let mut id = [0u8; 32];
    let (pairs, _) = b.as_chunks::<2>();
    for (slot, &[hi, lo]) in id.iter_mut().zip(pairs) {
        *slot = (digit(hi)? << 4) | digit(lo)?;
    }
    Ok(id)
}

#[cfg(test)]
#[path = "key_tests.rs"]
mod tests;
