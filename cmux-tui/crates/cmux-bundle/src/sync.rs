//! The have/want exchange, sans-io. Every message is `[u8 version = 1][u8 type][32-byte root]` and a body:
//!
//! | type | name | body |
//! |---|---|---|
//! | 1 | offer | the manifest ([`Manifest::encode`]) |
//! | 2 | want | a bitmap, one bit per manifest entry (bit `i % 8` of byte `i / 8`): set means "send it" |
//! | 3 | chunks | records `[32-byte id][u32 BE length][sealed chunk]`, the same records as the relay chunk cache's batch read |
//!
//! The sender offers; the receiver answers with what it lacks (after looking in its own store and, if it
//! likes, the relay's cache for the pair); the sender sends only those. A bundle the receiver already
//! holds costs the offer and an empty want: one round trip and no chunk bytes. A chunk from anywhere
//! (the peer, a relay, a disk) is opened and checked against its id before it is stored, so a copy
//! nobody can vouch for is still safe to take.
//!
//! An old peer answers an offer with nothing it can parse ([`Error::Version`], an unknown message): the
//! caller sends the bytes the old way.

use crate::key::ChunkIdBuildHasher;
use crate::store::Store;
use crate::{ChunkId, Error, Kind, Manifest, PairKey, Result, seal};

/// The exchange's version byte.
pub const VERSION: u8 = 1;
const OFFER: u8 = 1;
const WANT: u8 = 2;
const CHUNKS: u8 = 3;
const HEAD: usize = 2 + 32;
/// A chunks message's default size cap (one link frame is 256 KiB; several frames per message are fine).
pub const BATCH_BYTES: usize = 1 << 20;

fn head(kind: u8, root: &ChunkId, body_len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(HEAD.saturating_add(body_len));
    out.push(VERSION);
    out.push(kind);
    out.extend_from_slice(root);
    out
}

fn parse(msg: &[u8], want_kind: u8) -> Result<(ChunkId, &[u8])> {
    let (&version, _) = msg.split_first().ok_or(Error::Malformed("bundle message"))?;
    if version != VERSION {
        return Err(Error::Version(version));
    }
    let bad = || Error::Malformed("bundle message");
    let (head, rest) = msg.split_at_checked(HEAD).ok_or_else(bad)?;
    let (&[_, kind], root) = head.split_first_chunk::<2>().ok_or_else(bad)?;
    if kind != want_kind {
        return Err(bad());
    }
    let root: ChunkId = root.try_into().map_err(|_| bad())?;
    Ok((root, rest))
}

/// Encodes chunk records `[id][u32 BE len][sealed]` (the relay cache's batch body).
pub fn encode_records<'a>(
    records: impl IntoIterator<Item = (&'a ChunkId, &'a [u8])>,
    out: &mut Vec<u8>,
) {
    for (id, sealed) in records {
        out.extend_from_slice(id);
        let len = u32::try_from(sealed.len()).unwrap_or(u32::MAX);
        out.extend_from_slice(&len.to_be_bytes());
        out.extend_from_slice(sealed);
    }
}

fn validate_records(mut body: &[u8]) -> Result<()> {
    while !body.is_empty() {
        let bad = || Error::Malformed("chunk record");
        let (_, rest) = body.split_first_chunk::<32>().ok_or_else(bad)?;
        let (len, rest) = rest.split_first_chunk::<4>().ok_or_else(bad)?;
        let len = usize::try_from(u32::from_be_bytes(*len)).map_err(|_| bad())?;
        if len > seal::MAX_SEALED {
            return Err(bad());
        }
        let (_, rest) = rest.split_at_checked(len).ok_or_else(bad)?;
        body = rest;
    }
    Ok(())
}

fn for_each_record<'a>(
    mut body: &'a [u8],
    mut f: impl FnMut(&ChunkId, &'a [u8]) -> Result<()>,
) -> Result<()> {
    while !body.is_empty() {
        let bad = || Error::Malformed("chunk record");
        let (id, rest) = body.split_first_chunk::<32>().ok_or_else(bad)?;
        let (len, rest) = rest.split_first_chunk::<4>().ok_or_else(bad)?;
        let len = usize::try_from(u32::from_be_bytes(*len)).map_err(|_| bad())?;
        if len > seal::MAX_SEALED {
            return Err(bad());
        }
        let (sealed, rest) = rest.split_at_checked(len).ok_or_else(bad)?;
        f(id, sealed)?;
        body = rest;
    }
    Ok(())
}

/// The records in `body`, which must tile it.
pub fn decode_records(body: &[u8]) -> Result<Vec<(ChunkId, &[u8])>> {
    let mut out = Vec::new();
    for_each_record(body, |id, sealed| {
        out.push((*id, sealed));
        Ok(())
    })?;
    Ok(out)
}

/// The sending side of one bundle.
#[derive(Debug)]
pub struct Sender {
    manifest: Manifest,
    root: ChunkId,
}

impl Sender {
    /// Chunks and seals `data` into `store` and gets ready to offer it.
    pub fn new(key: &PairKey, kind: Kind, data: &[u8], store: &mut dyn Store) -> Result<Self> {
        let manifest = Manifest::build(key, kind, data, store)?;
        let root = manifest.root(key);
        Ok(Self { manifest, root })
    }

    /// The bundle's root id.
    pub fn root(&self) -> &ChunkId {
        &self.root
    }

    /// The manifest.
    pub fn manifest(&self) -> &Manifest {
        &self.manifest
    }

    /// The offer message.
    pub fn offer(&self) -> Vec<u8> {
        let mut out = head(OFFER, &self.root, self.manifest.encoded_len());
        self.manifest.encode_into(&mut out);
        out
    }

    /// The chunks messages that answer `want`, each at most about `batch_bytes`, empty when the
    /// receiver lacks nothing.
    pub fn on_want(
        &self,
        want: &[u8],
        store: &dyn Store,
        batch_bytes: usize,
    ) -> Result<Vec<Vec<u8>>> {
        let (root, bits) = parse(want, WANT)?;
        if root != self.root || bits.len() != self.manifest.chunks.len().div_ceil(8) {
            return Err(Error::Malformed("want"));
        }
        if bits.iter().all(|&b| b == 0) {
            return Ok(Vec::new());
        }
        let mut sent = std::collections::HashSet::with_capacity_and_hasher(
            self.manifest.chunks.len(),
            ChunkIdBuildHasher::default(),
        );
        let mut out = Vec::new();
        let initial_cap = batch_bytes.min(BATCH_BYTES);
        let mut cur: Option<Vec<u8>> = None;
        let mut scratch = Vec::new();
        for (group, &byte) in self.manifest.chunks.chunks(8).zip(bits.iter()) {
            if byte == 0 {
                continue;
            }
            for (bit, c) in group.iter().enumerate() {
                if byte & (1u8 << bit) == 0 || !sent.insert(c.id) {
                    continue;
                }
                if !store.get_into(&c.id, &mut scratch)? {
                    return Err(Error::Missing(c.id));
                }
                let buf = cur.get_or_insert_with(|| head(CHUNKS, &self.root, initial_cap));
                if buf.len() > HEAD
                    && buf.len().saturating_add(36).saturating_add(scratch.len()) > batch_bytes
                {
                    out.push(std::mem::replace(buf, head(CHUNKS, &self.root, initial_cap)));
                }
                encode_records([(&c.id, scratch.as_slice())], buf);
            }
        }
        if let Some(buf) = cur
            && buf.len() > HEAD
        {
            out.push(buf);
        }
        Ok(out)
    }
}

/// The receiving side of one bundle.
#[derive(Debug)]
pub struct Receiver {
    key: PairKey,
    manifest: Manifest,
    root: ChunkId,
    index: std::collections::HashMap<ChunkId, u32, ChunkIdBuildHasher>,
    first_missing: std::cell::Cell<usize>,
}

impl Receiver {
    /// Takes an offer; the manifest must hash to the offered root under the pair's key, so only the
    /// pair's other end can make one.
    pub fn on_offer(key: &PairKey, offer: &[u8]) -> Result<Self> {
        let (root, body) = parse(offer, OFFER)?;
        let manifest = Manifest::decode(body)?;
        let mut h = key.id_hasher();
        h.update(b"manifest");
        h.update(body);
        if *h.finalize().as_bytes() != root {
            return Err(Error::Seal);
        }
        let mut index = std::collections::HashMap::with_capacity_and_hasher(
            manifest.chunks.len(),
            ChunkIdBuildHasher::default(),
        );
        for c in &manifest.chunks {
            index.entry(c.id).or_insert(c.len);
        }
        Ok(Self { key: key.clone(), manifest, root, index, first_missing: std::cell::Cell::new(0) })
    }

    /// The manifest.
    pub fn manifest(&self) -> &Manifest {
        &self.manifest
    }

    /// The chunks `store` still lacks.
    pub fn missing(&self, store: &dyn Store) -> Vec<ChunkId> {
        self.manifest.lacking(store)
    }

    /// The want message for what `store` lacks now.
    pub fn want(&self, store: &dyn Store) -> Vec<u8> {
        let bitmap_len = self.manifest.chunks.len().div_ceil(8);
        let mut out = head(WANT, &self.root, bitmap_len);
        for group in self.manifest.chunks.chunks(8) {
            let mut byte = 0u8;
            for (bit, c) in group.iter().enumerate() {
                if !store.has(&c.id) {
                    byte |= 1u8 << bit;
                }
            }
            out.push(byte);
        }
        out
    }

    /// Checks one sealed chunk from any source and stores it. A chunk the manifest does not name, or
    /// that does not open to its id, is refused and not stored.
    pub fn accept(&self, id: &ChunkId, sealed: &[u8], store: &mut dyn Store) -> Result<()> {
        let Some(&expected_len) = self.index.get(id) else {
            return Err(Error::Malformed("chunk not in manifest"));
        };
        let expected_len =
            usize::try_from(expected_len).map_err(|_| Error::Malformed("chunk length"))?;
        seal::verify(&self.key, id, sealed, expected_len)?;
        store.put(id, sealed)
    }

    /// Takes a chunks message; true once the store holds every chunk.
    pub fn on_chunks(&self, msg: &[u8], store: &mut dyn Store) -> Result<bool> {
        let (root, body) = parse(msg, CHUNKS)?;
        if root != self.root {
            return Err(Error::Malformed("chunks root"));
        }
        validate_records(body)?;
        for_each_record(body, |id, sealed| self.accept(id, sealed, store))?;
        Ok(self.has_all_chunks(store))
    }

    fn has_all_chunks(&self, store: &dyn Store) -> bool {
        let chunks = &self.manifest.chunks;
        let start = self.first_missing.get().min(chunks.len());
        if let Some(tail) = chunks.get(start..) {
            for (offset, c) in tail.iter().enumerate() {
                if !store.has(&c.id) {
                    self.first_missing.set(start.saturating_add(offset));
                    return false;
                }
            }
        }
        // Verify earlier chunks before reporting complete (sound even if a different store is passed).
        if let Some(head) = chunks.get(..start) {
            for (idx, c) in head.iter().enumerate() {
                if !store.has(&c.id) {
                    self.first_missing.set(idx);
                    return false;
                }
            }
        }
        self.first_missing.set(chunks.len());
        true
    }

    /// The bundle's bytes.
    pub fn assemble(&self, store: &dyn Store) -> Result<Vec<u8>> {
        self.manifest.assemble(&self.key, store)
    }
}

#[cfg(test)]
#[path = "sync_tests.rs"]
mod tests;
