//! Where sealed chunks live. A store holds only ciphertext, keyed by chunk id; it never needs the pair's
//! key, so the same trait backs a phone's cache, a Mac's disk and a client for the relay's chunk cache.

use crate::key::ChunkIdBuildHasher;
use crate::{ChunkId, Result};
use std::collections::HashMap;
use std::io::Read as _;
use std::path::PathBuf;

/// A store of sealed chunks.
pub trait Store {
    /// Whether the store holds `id`.
    fn has(&self, id: &ChunkId) -> bool;
    /// The sealed chunk filed under `id`, if any.
    fn get(&self, id: &ChunkId) -> Result<Option<Vec<u8>>>;
    /// Reads the sealed chunk filed under `id` into `buf` (cleared first), returning `Ok(true)` if
    /// present or `Ok(false)` if absent. Reuses `buf`'s allocation across reads when supported.
    fn get_into(&self, id: &ChunkId, buf: &mut Vec<u8>) -> Result<bool> {
        match self.get(id)? {
            Some(bytes) => {
                *buf = bytes;
                Ok(true)
            }
            None => {
                buf.clear();
                Ok(false)
            }
        }
    }
    /// Files `sealed` under `id` (a second put of the same id may be skipped).
    fn put(&mut self, id: &ChunkId, sealed: &[u8]) -> Result<()>;
}

/// Sealed chunks in memory.
#[derive(Debug, Default, Clone)]
pub struct MemStore {
    chunks: HashMap<ChunkId, Vec<u8>, ChunkIdBuildHasher>,
}

impl MemStore {
    /// How many chunks it holds.
    pub fn len(&self) -> usize {
        self.chunks.len()
    }

    /// Whether it holds none.
    pub fn is_empty(&self) -> bool {
        self.chunks.is_empty()
    }

    /// Sealed bytes it holds in total.
    pub fn bytes(&self) -> usize {
        self.chunks.values().map(Vec::len).sum()
    }
}

impl Store for MemStore {
    fn has(&self, id: &ChunkId) -> bool {
        self.chunks.contains_key(id)
    }

    fn get(&self, id: &ChunkId) -> Result<Option<Vec<u8>>> {
        Ok(self.chunks.get(id).cloned())
    }

    fn get_into(&self, id: &ChunkId, buf: &mut Vec<u8>) -> Result<bool> {
        buf.clear();
        match self.chunks.get(id) {
            Some(bytes) => {
                buf.extend_from_slice(bytes);
                Ok(true)
            }
            None => Ok(false),
        }
    }

    fn put(&mut self, id: &ChunkId, sealed: &[u8]) -> Result<()> {
        self.chunks.entry(*id).or_insert_with(|| sealed.to_vec());
        Ok(())
    }
}

/// Sealed chunks as files: `<root>/<first two hex digits>/<64 hex digits>`, written beside their name
/// and renamed into place, never changed after.
#[derive(Debug, Clone)]
pub struct DirStore {
    root: PathBuf,
    pid_suffix: String,
    buckets: [u64; 4],
}

impl DirStore {
    /// A store under `root` (made on the first put).
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into(), pid_suffix: format!(".{}", std::process::id()), buckets: [0; 4] }
    }

    #[inline]
    fn bucket_known(&self, first_byte: u8) -> bool {
        let word = usize::from(first_byte >> 6);
        let mask = 1u64 << (first_byte & 63);
        self.buckets.get(word).is_some_and(|bits| bits & mask != 0)
    }

    #[inline]
    fn mark_bucket(&mut self, first_byte: u8) {
        let word = usize::from(first_byte >> 6);
        let mask = 1u64 << (first_byte & 63);
        if let Some(bits) = self.buckets.get_mut(word) {
            *bits |= mask;
        }
    }

    fn path(&self, id: &ChunkId) -> PathBuf {
        let bytes = crate::key::hex_bytes(id);
        let name = std::str::from_utf8(&bytes).unwrap_or_default();
        let bucket = name.get(..2).unwrap_or("00");
        let mut p = PathBuf::with_capacity(self.root.as_os_str().len().saturating_add(68));
        p.push(&self.root);
        p.push(bucket);
        p.push(name);
        p
    }
}

impl Store for DirStore {
    fn has(&self, id: &ChunkId) -> bool {
        self.path(id).is_file()
    }

    fn get(&self, id: &ChunkId) -> Result<Option<Vec<u8>>> {
        match std::fs::read(self.path(id)) {
            Ok(b) => Ok(Some(b)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    fn get_into(&self, id: &ChunkId, buf: &mut Vec<u8>) -> Result<bool> {
        buf.clear();
        match std::fs::File::open(self.path(id)) {
            Ok(mut file) => {
                if let Ok(meta) = file.metadata()
                    && let Ok(len) = usize::try_from(meta.len())
                {
                    buf.reserve(len);
                }
                file.read_to_end(buf)?;
                Ok(true)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(e.into()),
        }
    }

    fn put(&mut self, id: &ChunkId, sealed: &[u8]) -> Result<()> {
        let bytes = crate::key::hex_bytes(id);
        let name = std::str::from_utf8(&bytes).unwrap_or_default();
        let bucket = name.get(..2).unwrap_or("00");
        let mut dir = PathBuf::with_capacity(self.root.as_os_str().len().saturating_add(3));
        dir.push(&self.root);
        dir.push(bucket);
        let mut path = PathBuf::with_capacity(dir.as_os_str().len().saturating_add(65));
        path.push(&dir);
        path.push(name);
        if path.is_file() {
            return Ok(());
        }
        let first_byte = id.first().copied().unwrap_or(0);
        if !self.bucket_known(first_byte) {
            std::fs::create_dir_all(&dir)?;
            self.mark_bucket(first_byte);
        }
        let mut tmp = PathBuf::with_capacity(
            dir.as_os_str().len().saturating_add(66).saturating_add(self.pid_suffix.len()),
        );
        tmp.push(&dir);
        tmp.push(".");
        tmp.as_mut_os_string().push(name);
        tmp.as_mut_os_string().push(&self.pid_suffix);
        match std::fs::write(&tmp, sealed) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                std::fs::create_dir_all(&dir)?;
                std::fs::write(&tmp, sealed)?;
            }
            Err(e) => return Err(e.into()),
        }
        std::fs::rename(&tmp, &path)?;
        Ok(())
    }
}

#[cfg(test)]
#[path = "store_tests.rs"]
mod tests;
