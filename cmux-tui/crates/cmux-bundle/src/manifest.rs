//! A bundle's manifest: what it is, how long, and its chunks in order.
//!
//! Wire form: `[u8 version = 1][u8 kind][u64 BE total length][u32 BE chunk count]` and then, per chunk,
//! `[32-byte id][u32 BE length]`. The bundle's root id is the pair's keyed hash of those bytes, so two
//! ends name the same bundle the same way and nobody else can.

use crate::key::ChunkIdBuildHasher;
#[cfg(feature = "seal")]
use crate::seal;
use crate::store::Store;
use crate::{ChunkId, Error, PairKey, Result, cdc};

/// The manifest's version byte.
pub const VERSION: u8 = 1;
const HEADER: usize = 1 + 1 + 8 + 4;
const ENTRY: usize = 32 + 4;
/// The most chunks one manifest lists (16 GiB at the largest chunk size).
pub const MAX_CHUNKS: usize = 1 << 16;

/// What a bundle carries. Unknown kinds decode (a newer peer's kind) and are carried as `Other`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A file or attachment.
    Attachment,
    /// A page of a session's history.
    HistoryPage,
    /// A projectionfs block run.
    ProjectionBlocks,
    /// A checkpoint (a VM resume image, a session pack).
    Checkpoint,
    /// A kind this build does not name.
    Other(u8),
}

impl Kind {
    fn byte(self) -> u8 {
        match self {
            Self::Attachment => 1,
            Self::HistoryPage => 2,
            Self::ProjectionBlocks => 3,
            Self::Checkpoint => 4,
            Self::Other(b) => b,
        }
    }

    fn from_byte(b: u8) -> Self {
        match b {
            1 => Self::Attachment,
            2 => Self::HistoryPage,
            3 => Self::ProjectionBlocks,
            4 => Self::Checkpoint,
            b => Self::Other(b),
        }
    }
}

/// One chunk of a bundle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChunkRef {
    /// The chunk's id.
    pub id: ChunkId,
    /// Its content length.
    pub len: u32,
}

/// A bundle's manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Manifest {
    /// What the bundle carries.
    pub kind: Kind,
    /// The bundle's length.
    pub total: u64,
    /// Its chunks in order.
    pub chunks: Vec<ChunkRef>,
}

impl Manifest {
    /// Cuts `data` into chunks, seals each one into `store` (skipping those it already holds), and returns
    /// the manifest.
    #[cfg(feature = "seal")]
    pub fn build(key: &PairKey, kind: Kind, data: &[u8], store: &mut dyn Store) -> Result<Self> {
        let est = data.len().checked_div(cdc::AVG).unwrap_or(0).saturating_add(2);
        let mut chunks = Vec::with_capacity(est);
        for piece in cdc::chunks(data) {
            let id = key.chunk_id(piece);
            if !store.has(&id) {
                store.put(&id, &seal::seal_with_id(key, &id, piece))?;
            }
            let len = u32::try_from(piece.len()).map_err(|_| Error::Malformed("chunk length"))?;
            chunks.push(ChunkRef { id, len });
        }
        if chunks.len() > MAX_CHUNKS {
            return Err(Error::Malformed("bundle too large"));
        }
        let total = u64::try_from(data.len()).map_err(|_| Error::Malformed("bundle too large"))?;
        Ok(Self { kind, total, chunks })
    }

    pub(crate) fn encoded_len(&self) -> usize {
        HEADER.saturating_add(ENTRY.saturating_mul(self.chunks.len()))
    }

    /// Appends the manifest's wire form to `out`.
    pub(crate) fn encode_into(&self, out: &mut Vec<u8>) {
        out.reserve(self.encoded_len());
        out.push(VERSION);
        out.push(self.kind.byte());
        out.extend_from_slice(&self.total.to_be_bytes());
        let count = u32::try_from(self.chunks.len()).unwrap_or(u32::MAX);
        out.extend_from_slice(&count.to_be_bytes());
        for c in &self.chunks {
            out.extend_from_slice(&c.id);
            out.extend_from_slice(&c.len.to_be_bytes());
        }
    }

    /// The manifest's wire form.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.encoded_len());
        self.encode_into(&mut out);
        out
    }

    /// The manifest `bytes` hold; the chunk lengths must sum to the total.
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let (&version, _) = bytes.split_first().ok_or(Error::Malformed("manifest"))?;
        if version != VERSION {
            return Err(Error::Version(version));
        }
        let [kind] = field::<1>(bytes, 1)?;
        let kind = Kind::from_byte(kind);
        let total = u64::from_be_bytes(field(bytes, 2)?);
        let count = usize::try_from(u32::from_be_bytes(field(bytes, 10)?))
            .map_err(|_| Error::Malformed("manifest length"))?;
        let expected_len = count
            .checked_mul(ENTRY)
            .and_then(|n| n.checked_add(HEADER))
            .ok_or(Error::Malformed("manifest length"))?;
        if count > MAX_CHUNKS || bytes.len() != expected_len {
            return Err(Error::Malformed("manifest length"));
        }
        let mut chunks = Vec::with_capacity(count);
        let mut sum = 0u64;
        let entries = bytes.get(HEADER..).ok_or(Error::Malformed("manifest"))?;
        let (entry_chunks, rem) = entries.as_chunks::<ENTRY>();
        if !rem.is_empty() {
            return Err(Error::Malformed("manifest length"));
        }
        for entry in entry_chunks {
            let (&id, len_slice) =
                entry.split_first_chunk::<32>().ok_or(Error::Malformed("manifest"))?;
            let len_arr: [u8; 4] =
                len_slice.try_into().map_err(|_| Error::Malformed("manifest"))?;
            let len = u32::from_be_bytes(len_arr);
            let len_usize = usize::try_from(len).map_err(|_| Error::Malformed("chunk length"))?;
            if len == 0 || len_usize > cdc::MAX {
                return Err(Error::Malformed("chunk length"));
            }
            sum = sum.checked_add(u64::from(len)).ok_or(Error::Malformed("manifest total"))?;
            chunks.push(ChunkRef { id, len });
        }
        if sum != total {
            return Err(Error::Malformed("manifest total"));
        }
        Ok(Self { kind, total, chunks })
    }

    /// The bundle's root id under `key`.
    pub fn root(&self, key: &PairKey) -> ChunkId {
        let mut h = key.id_hasher();
        h.update(b"manifest");
        h.update(&[VERSION, self.kind.byte()]);
        h.update(&self.total.to_be_bytes());
        let count = u32::try_from(self.chunks.len()).unwrap_or(u32::MAX);
        h.update(&count.to_be_bytes());
        let mut buf = [[0u8; ENTRY]; 28];
        for batch in self.chunks.chunks(28) {
            for (slot, c) in buf.iter_mut().zip(batch) {
                if let Some((id_dst, len_dst)) = slot.split_first_chunk_mut::<32>() {
                    *id_dst = c.id;
                    len_dst.copy_from_slice(&c.len.to_be_bytes());
                }
            }
            if let Some(filled) = buf.get(..batch.len()) {
                h.update(filled.as_flattened());
            }
        }
        *h.finalize().as_bytes()
    }

    /// The chunks `store` lacks, in manifest order, each once.
    pub fn lacking(&self, store: &dyn Store) -> Vec<ChunkId> {
        let mut seen = std::collections::HashSet::with_capacity_and_hasher(
            self.chunks.len(),
            ChunkIdBuildHasher::default(),
        );
        self.chunks
            .iter()
            .filter(|c| seen.insert(c.id) && !store.has(&c.id))
            .map(|c| c.id)
            .collect()
    }

    /// The bundle's bytes, opened from `store`; every chunk is checked against its id.
    #[cfg(feature = "seal")]
    pub fn assemble(&self, key: &PairKey, store: &dyn Store) -> Result<Vec<u8>> {
        let mut out = Vec::with_capacity(usize::try_from(self.total).unwrap_or(0));
        for c in &self.chunks {
            let expected_len =
                usize::try_from(c.len).map_err(|_| Error::Malformed("chunk length"))?;
            seal::open_from_store_into(key, &c.id, store, expected_len, &mut out)?;
        }
        Ok(out)
    }
}

/// The `N` bytes of `bytes` at `at`, or a malformed-manifest error when they run short.
fn field<const N: usize>(bytes: &[u8], at: usize) -> Result<[u8; N]> {
    bytes
        .get(at..at.saturating_add(N))
        .and_then(|s| s.try_into().ok())
        .ok_or(Error::Malformed("manifest"))
}

#[cfg(all(test, feature = "seal"))]
#[path = "manifest_tests.rs"]
mod tests;
