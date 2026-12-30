use crate::{Error, Result};

/// A chunk's id: BLAKE3 keyed by the pair's id key, over the chunk's plaintext.
pub type ChunkId = [u8; 32];

const ID_CONTEXT: &str = "cmux-bundle v1 2026-11-24 chunk id key";
#[cfg(any(test, feature = "seal"))]
const SEAL_CONTEXT: &str = "cmux-bundle v1 2026-11-24 chunk seal key";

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
const fn nibble_hex(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'a' + (n - 10) }
}

/// An id as 64 lowercase ASCII hex bytes on the stack (zero heap allocations).
pub(crate) fn hex_bytes(id: &ChunkId) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (&b, pair) in id.iter().zip(out.chunks_exact_mut(2)) {
        if let [hi, lo] = pair {
            *hi = nibble_hex(b >> 4);
            *lo = nibble_hex(b & 0x0f);
        }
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
        b'0'..=b'9' => Ok(c - b'0'),
        b'a'..=b'f' => Ok(c - b'a' + 10),
        _ => Err(Error::Malformed("chunk id")),
    };
    let mut id = [0u8; 32];
    for (slot, pair) in id.iter_mut().zip(b.chunks_exact(2)) {
        let &[hi, lo] = pair else {
            return Err(Error::Malformed("chunk id"));
        };
        *slot = digit(hi)? << 4 | digit(lo)?;
    }
    Ok(id)
}

#[cfg(test)]
#[path = "key_tests.rs"]
mod tests;
