//! Content-addressed blobs of a cold segment's long strings: each JSON string of at least
//! [`BLOB_MIN`] bytes in a line going cold is kept once per chat, zstd-compressed, in
//! `<session>/cold-blobs/<2 hex>/<sha256>.zst`, and the archived line holds a 66-byte reference in
//! its place (`\x01` + the SHA-256 in hex + `\x01`). A raw `\x01` byte is never in a log line
//! (JSON escapes every control character), so a reference never reads as the chat's own text.
//!
//! Why (measured on cosmic-gray 2026-12-15, the 3.35 GB chat Leo saw warned, 10.76 GB raw log):
//! strings of 4 KiB and more were 2.15 GB of it (base64 screenshots in prompts and in tool results,
//! long tool outputs), and 695 MB of that were exact repeats of an earlier one (the same screenshot
//! in `session/prompt` and again in `claude.stdin`, the same file read twice). A repeat is now one
//! more 66-byte reference, and each blob is compressed on its own.
//!
//! Lossless by construction: the segment's archive is decoded back from the disk, blobs and all,
//! and checked against the segment's SHA-256 before it replaces the segment
//! (`cold_segments::write_archive`); a blob read later is checked against its own name. A line is
//! packed whole or not at all: one that would still need cutting into pieces after packing, or that
//! holds a `\x01` byte, is archived as it is, and so is a chunk holding such a line. A chunk with
//! references decodes to fewer bytes than its raw length, which is how a reader knows to expand it.
//!
//! `ACPMUX_COLD_BLOBS=0` in the daemon's env archives lines whole as before; archives written with
//! blobs still read.

use super::*;
use anyhow::Context as _;
use sha2::{Digest, Sha256};
use std::collections::{BTreeSet, HashSet};
use std::io::{Read as _, Write as _};

/// The folder beside `events/` that holds the blobs.
pub(crate) const BLOBS_DIR: &str = "cold-blobs";
/// The shortest string body kept as a blob: well past the 66 bytes of its reference, and the size
/// where a screenshot, a file read or a long command's output starts.
pub(crate) const BLOB_MIN: usize = 8 * 1024;
/// The reference's delimiter: a byte no JSON text holds raw.
pub(crate) const MARK: u8 = 0x01;
const HASH_HEX: usize = 64;
/// A reference's length: `MARK`, the hash, `MARK`.
pub(crate) const REF_LEN: usize = HASH_HEX + 2;
/// A blob older than this that no index names is swept ([`sweep`]); a younger one may belong to an
/// archive being written.
const SWEEP_GRACE: std::time::Duration = std::time::Duration::from_secs(3600);

#[cfg(test)]
thread_local! {
    /// Tests: archives written on this thread keep lines whole, as `ACPMUX_COLD_BLOBS=0` does.
    pub(crate) static OFF: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Whether lines going cold have their long strings kept as blobs (on unless set to 0).
pub(crate) fn on() -> bool {
    #[cfg(test)]
    if OFF.with(std::cell::Cell::get) {
        return false;
    }
    std::env::var("ACPMUX_COLD_BLOBS").map_or(true, |v| v.trim() != "0")
}

pub(crate) fn dir(session: &Path) -> PathBuf {
    session.join(BLOBS_DIR)
}

fn path(dir: &Path, hash: &str) -> PathBuf {
    dir.join(hash.get(..2).unwrap_or("00")).join(format!("{hash}.zst"))
}

fn is_hash(bytes: &[u8]) -> bool {
    bytes.len() == HASH_HEX && bytes.iter().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// The JSON string bodies of `line` at least [`BLOB_MIN`] long, as byte ranges, or None when the
/// line cannot be packed (it holds a [`MARK`] byte, or a string that does not end: a piece).
fn long_strings(line: &[u8]) -> Option<Vec<std::ops::Range<usize>>> {
    if memchr::memchr(MARK, line).is_some() {
        return None;
    }
    let mut spans = Vec::new();
    let mut i = 0usize;
    while let Some(q) = memchr::memchr(b'"', line.get(i..)?) {
        let start = i + q + 1;
        let mut j = start;
        let end = loop {
            let at = j + memchr::memchr2(b'"', b'\\', line.get(j..)?)?;
            if line.get(at) == Some(&b'\\') {
                j = at + 2;
            } else {
                break at;
            }
        };
        if end - start >= BLOB_MIN {
            spans.push(start..end);
        }
        i = end + 1;
    }
    Some(spans)
}

/// Packs lines going cold, writing each new blob once (module docs).
pub(crate) struct Packer {
    dir: PathBuf,
    level: i32,
    /// Blobs known to be on disk, written or found by this packer.
    known: HashSet<String>,
    /// The blobs the current chunk's packed lines name.
    pub(crate) chunk: BTreeSet<String>,
    /// String bytes this packer replaced by references, repeats included.
    pub(crate) replaced: u64,
}

impl Packer {
    pub(crate) fn new(session: &Path, level: i32) -> Self {
        Self {
            dir: dir(session),
            level,
            known: HashSet::new(),
            chunk: BTreeSet::new(),
            replaced: 0,
        }
    }

    /// `line` with each long string's body replaced by its blob's reference, the blobs written
    /// and synced first; None when nothing would change or the packed line would still be longer
    /// than `max` (archived as it is: a line is never cut inside a reference).
    pub(crate) fn pack(&mut self, line: &[u8], max: usize) -> Result<Option<Vec<u8>>> {
        if line.len() < BLOB_MIN {
            return Ok(None);
        }
        let Some(spans) = long_strings(line) else { return Ok(None) };
        if spans.is_empty() {
            return Ok(None);
        }
        let cut: usize = spans.iter().map(|s| s.end - s.start).sum();
        let packed_len = line.len() - cut + spans.len() * REF_LEN;
        if packed_len > max {
            return Ok(None);
        }
        let mut out = Vec::with_capacity(packed_len);
        let mut last = 0usize;
        for span in spans {
            let body = line.get(span.clone()).unwrap_or_default();
            let hash = self.put(body)?;
            out.extend_from_slice(line.get(last..span.start).unwrap_or_default());
            out.push(MARK);
            out.extend_from_slice(hash.as_bytes());
            out.push(MARK);
            self.replaced += body.len() as u64;
            self.chunk.insert(hash);
            last = span.end;
        }
        out.extend_from_slice(line.get(last..).unwrap_or_default());
        Ok(Some(out))
    }

    /// Writes `body` as a blob unless it is there already: compressed under a temporary name,
    /// synced, renamed into place, its folder synced. Its name.
    fn put(&mut self, body: &[u8]) -> Result<String> {
        let hash = hex(&Sha256::digest(body));
        if self.known.contains(&hash) {
            return Ok(hash);
        }
        let to = path(&self.dir, &hash);
        if !crate::home_fs::try_exists_nofollow(&to)? {
            let parent = to.parent().context("a blob has no folder")?;
            crate::home_fs::create_dirs(parent)?;
            let mut compressor = zstd::bulk::Compressor::new(self.level)?;
            compressor.include_checksum(true)?;
            let comp = compressor.compress(body)?;
            let tmp = parent.join(format!("{hash}.zst.tmp-{}", std::process::id()));
            let written = (|| -> Result<()> {
                let mut file = open_private_append(&tmp)?;
                file.write_all(&comp)?;
                file.sync_all().map_err(SyncFailed)?;
                crate::home_fs::rename(&tmp, &to)?;
                sync_directory(parent)?;
                Ok(())
            })();
            if let Err(e) = written {
                let _ = crate::home_fs::remove_file(&tmp);
                return Err(e);
            }
        }
        self.known.insert(hash.clone());
        Ok(hash)
    }
}

/// Appends blob `hash`'s bytes to `out`, reading at most `limit` of them, and checks them against
/// the name.
fn read_into(dir: &Path, hash: &str, limit: u64, out: &mut Vec<u8>) -> std::io::Result<()> {
    let bad = |what: String| std::io::Error::new(std::io::ErrorKind::InvalidData, what);
    let file = crate::config::private_state_file(&path(dir, hash))
        .map_err(|e| bad(format!("blob {hash}: {e:#}")))?;
    let start = out.len();
    let mut decoder = zstd::stream::read::Decoder::new(file)?;
    std::io::copy(&mut (&mut decoder).take(limit.saturating_add(1)), out)?;
    let body = out.get(start..).unwrap_or_default();
    if body.len() as u64 > limit {
        return Err(bad(format!("blob {hash} is longer than its chunk leaves room for")));
    }
    if hex(&Sha256::digest(body)) != hash {
        return Err(bad(format!("blob {hash} does not hash to its name")));
    }
    Ok(())
}

/// Expands `packed`, a chunk whose lines name blobs in `dir`, into `out`: exactly `raw_len`
/// bytes, or an error.
pub(crate) fn expand(
    dir: &Path,
    packed: &[u8],
    raw_len: u64,
    out: &mut Vec<u8>,
) -> std::io::Result<()> {
    let bad = |what: &str| std::io::Error::new(std::io::ErrorKind::InvalidData, what.to_owned());
    out.clear();
    out.reserve(usize::try_from(raw_len).unwrap_or(0));
    let mut i = 0usize;
    while let Some(k) = memchr::memchr(MARK, packed.get(i..).unwrap_or_default()) {
        let at = i + k;
        out.extend_from_slice(packed.get(i..at).unwrap_or_default());
        let hash =
            packed.get(at + 1..at + 1 + HASH_HEX).ok_or_else(|| bad("a cut blob reference"))?;
        if !is_hash(hash) || packed.get(at + 1 + HASH_HEX) != Some(&MARK) {
            return Err(bad("a damaged blob reference"));
        }
        let hash = std::str::from_utf8(hash).map_err(|_| bad("a damaged blob reference"))?;
        read_into(dir, hash, raw_len.saturating_sub(out.len() as u64), out)?;
        i = at + REF_LEN;
    }
    out.extend_from_slice(packed.get(i..).unwrap_or_default());
    if out.len() as u64 != raw_len {
        return Err(bad(&format!("{} bytes expanded where the index says {raw_len}", out.len())));
    }
    Ok(())
}

/// Removes the blobs of `session` that no committed index names and that are older than
/// [`SWEEP_GRACE`], and the folder once it is empty: after a warm brings segments back plain. A
/// blob an index names, or one too young to tell, stays. The bytes removed.
pub(crate) fn sweep(session: &Path) -> Result<u64> {
    let dir = dir(session);
    let Ok(shards) = crate::home_fs::read_dir(&dir) else { return Ok(0) };
    let mut named = HashSet::new();
    for entry in crate::home_fs::read_dir(session.join("events")).unwrap_or_default() {
        let Some(index) = entry.name.to_str().and_then(idx_index) else { continue };
        // An index that does not read may name blobs: keep every blob then.
        named.extend(read_index(session, index)?.blobs);
    }
    let mut removed = 0u64;
    for shard in shards {
        let shard = dir.join(&shard.name);
        for entry in crate::home_fs::read_dir(&shard).unwrap_or_default() {
            let name = entry.name.to_string_lossy();
            let Some(hash) = name.strip_suffix(".zst") else { continue };
            if named.contains(hash) {
                continue;
            }
            let file = shard.join(&entry.name);
            let Ok(meta) = std::fs::symlink_metadata(&file) else { continue };
            if meta
                .modified()
                .ok()
                .and_then(|m| m.elapsed().ok())
                .is_none_or(|age| age < SWEEP_GRACE)
            {
                continue;
            }
            if crate::home_fs::remove_file(&file).is_ok() {
                removed += meta.len();
            }
        }
        let _ = crate::home_fs::remove_dir(&shard);
    }
    let _ = crate::home_fs::remove_dir(&dir);
    Ok(removed)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "blobs_tests.rs"]
mod tests;
