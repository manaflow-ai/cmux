//! A cold segment's kind copy (`store/kind_index.rs`), compressed. A cold segment is never
//! written again (`store/cold_segments.rs`), so neither is its copy: the copy keeps its header as
//! a plain copy's (same fields, same seal, schema [`SCHEMA_ZST`]), then a table of its chunks,
//! then its lines cut at line ends into chunks of about [`CHUNK_RAW`] bytes, each its own zstd
//! frame with its checksum. A read of the whole copy ([`lines_of`]) gives back the very bytes the
//! plain copy held, checked against the header's length and FNV-1a hash as a plain copy's are; a
//! read by window ([`Lines`]) decodes only the chunks that hold the lines it reads, one held at a
//! time.
//!
//! Plain copies of cold segments made before this, the bulk of a long chat's `events-index`
//! (nearly all of it on a long chat), are compressed by each settle
//! of the chat's cold segments ([`LocalStore::seal_cold_copies`]), a bounded number at a time.
//! Leo: "flat or no growth in cpu/memory/even disk", "we need tohave infinitely sustaining
//! cleanups that automatically go".

use super::*;
use std::io::{Seek as _, SeekFrom};

/// A compressed copy's schema; a plain copy's is `SCHEMA`.
pub(super) const SCHEMA_ZST: &str = "acpmux.kind-index.v7.zst";
/// About how many bytes of lines one chunk holds: a page reads a few lines of one or two.
const CHUNK_RAW: usize = 64 * 1024;
const LEVEL: i32 = 3;
/// The longest chunk table a read takes: a copy of an 8 MiB segment has at most a few hundred.
const TABLE_MAX: u64 = 4 << 20;
/// The largest decoded chunk a read accepts: well past [`CHUNK_RAW`] plus a single `LINE_MAX`
/// (64 MiB) record, while preventing a corrupted chunk table from triggering multi-GB allocations.
const CHUNK_RAW_MAX: u64 = 128 << 20;

/// One chunk: where its lines start among the copy's lines and how many, and where its frame is in
/// the file and how long.
#[derive(Clone, Copy, Debug)]
pub(super) struct Chunk {
    raw_at: u64,
    raw_len: u64,
    comp_at: u64,
    comp_len: u64,
}

/// The end of the first chunk of `rest`: the end of the line that reaches [`CHUNK_RAW`], or all.
fn chunk_end(rest: &[u8]) -> usize {
    match rest.get(CHUNK_RAW..) {
        None => rest.len(),
        Some(past) => past
            .iter()
            .position(|b| *b == b'\n')
            .map_or(rest.len(), |at| CHUNK_RAW.saturating_add(at).saturating_add(1)),
    }
}

/// The compressed copy of `lines`, the indexed lines of the first `len` bytes of the cold segment
/// named `id` (`Stamp::cold`); `parsed`: every line of those bytes read as a record.
pub(super) fn encode(id: (u64, u64, u64), len: u64, parsed: bool, lines: &[u8]) -> Result<Vec<u8>> {
    let mut table: Vec<[u64; 2]> = Vec::new();
    let mut frames = Vec::new();
    let mut rest = lines;
    while !rest.is_empty() {
        let (raw, tail) = rest.split_at_checked(chunk_end(rest)).unwrap_or((rest, &[]));
        let mut encoder = zstd::stream::write::Encoder::new(Vec::new(), LEVEL)?;
        encoder.include_checksum(true)?;
        encoder.write_all(raw)?;
        let frame = encoder.finish()?;
        table.push([raw.len() as u64, frame.len() as u64]);
        frames.extend_from_slice(&frame);
        rest = tail;
    }
    let table = serde_json::to_vec(&table)?;
    let mut header = Header::new(id, len, parsed, lines.len() as u64, fnv_on(FNV_START, lines));
    header.schema = SCHEMA_ZST.into();
    header.table = table.len() as u64;
    let mut out = header.line().ok_or_else(|| anyhow::anyhow!("kind index header too long"))?;
    out.reserve(table.len().saturating_add(frames.len()));
    out.extend_from_slice(&table);
    out.extend_from_slice(&frames);
    Ok(out)
}

/// The chunks of a compressed copy with header `header`, from its table `bytes`; None when the
/// table does not read or its chunks do not add up to the header's lines.
fn chunks_of(bytes: &[u8], header: &Header) -> Option<Vec<Chunk>> {
    let pairs: Vec<[u64; 2]> = serde_json::from_slice(bytes).ok()?;
    let mut chunks = Vec::with_capacity(pairs.len());
    let (mut raw_at, mut comp_at) = (0u64, (HEADER_WIDTH as u64).checked_add(header.table)?);
    for [raw_len, comp_len] in pairs {
        if raw_len == 0 {
            return None;
        }
        chunks.push(Chunk { raw_at, raw_len, comp_at, comp_len });
        raw_at = raw_at.checked_add(raw_len)?;
        comp_at = comp_at.checked_add(comp_len)?;
    }
    (raw_at == header.lines_len).then_some(chunks)
}

/// The lines of `frame`, which must decode to `raw_len` bytes with its checksum.
fn decode(frame: &[u8], raw_len: u64) -> Option<Vec<u8>> {
    if raw_len > CHUNK_RAW_MAX {
        return None;
    }
    let mut raw = Vec::with_capacity(usize::try_from(raw_len.min(CHUNK_RAW as u64)).ok()?);
    zstd::stream::Decoder::new(frame)
        .ok()?
        .take(raw_len.saturating_add(1))
        .read_to_end(&mut raw)
        .ok()?;
    (raw.len() as u64 == raw_len).then_some(raw)
}

/// Every line of the compressed copy `bytes` (the whole file) with header `header`, as the plain
/// copy held them; None when any chunk does not decode whole. The caller checks the lines against
/// the header's length and hash, as for a plain copy.
pub(super) fn lines_of(bytes: &[u8], header: &Header) -> Option<Vec<u8>> {
    let table_end = HEADER_WIDTH.checked_add(usize::try_from(header.table).ok()?)?;
    let chunks = chunks_of(bytes.get(HEADER_WIDTH..table_end)?, header)?;
    let mut lines = Vec::with_capacity(usize::try_from(header.lines_len).ok()?);
    for chunk in chunks {
        let at = usize::try_from(chunk.comp_at).ok()?;
        let frame = bytes.get(at..at.checked_add(usize::try_from(chunk.comp_len).ok()?)?)?;
        lines.extend_from_slice(&decode(frame, chunk.raw_len)?);
    }
    Some(lines)
}

/// The lines of a compressed copy, open, read as if it were the plain copy: its header's bytes,
/// then its lines from [`HEADER_WIDTH`] on (`Window`). A read decodes the chunk that holds its
/// first byte and keeps it for the next read.
pub(in crate::store) struct Lines {
    file: std::fs::File,
    head: Vec<u8>,
    chunks: Vec<Chunk>,
    end: u64,
    pos: u64,
    held: Option<(usize, Vec<u8>)>,
}

impl Lines {
    /// The compressed copy `file` whose first [`HEADER_WIDTH`] bytes are `head`, parsed as
    /// `header`; None when its table does not read.
    pub(super) fn open(mut file: std::fs::File, head: Vec<u8>, header: &Header) -> Option<Self> {
        let file_len = file.metadata().ok()?.len();
        if header.table == 0
            || header.table > TABLE_MAX
            || (HEADER_WIDTH as u64).checked_add(header.table).is_none_or(|end| end > file_len)
        {
            return None;
        }
        file.seek(SeekFrom::Start(HEADER_WIDTH as u64)).ok()?;
        let mut table = vec![0u8; usize::try_from(header.table).ok()?];
        file.read_exact(&mut table).ok()?;
        let chunks = chunks_of(&table, header)?;
        if chunks.iter().any(|c| c.raw_len > CHUNK_RAW_MAX)
            || chunks
                .last()
                .is_some_and(|c| c.comp_at.checked_add(c.comp_len).is_none_or(|end| end > file_len))
        {
            return None;
        }
        let end = (HEADER_WIDTH as u64).checked_add(header.lines_len)?;
        Some(Self { file, head, chunks, end, pos: 0, held: None })
    }

    fn chunk(&mut self, at: usize) -> std::io::Result<&[u8]> {
        let bad = || {
            std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "a kind copy's chunk does not decode",
            )
        };
        if self.held.as_ref().is_none_or(|(held, _)| *held != at) {
            let chunk = *self.chunks.get(at).ok_or_else(bad)?;
            self.file.seek(SeekFrom::Start(chunk.comp_at))?;
            let mut frame = vec![0u8; usize::try_from(chunk.comp_len).map_err(|_| bad())?];
            self.file.read_exact(&mut frame)?;
            self.held = Some((at, decode(&frame, chunk.raw_len).ok_or_else(bad)?));
        }
        Ok(self.held.as_ref().map(|(_, raw)| raw.as_slice()).unwrap_or_default())
    }
}

impl std::io::Read for Lines {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if buf.is_empty() || self.pos >= self.end {
            return Ok(0);
        }
        let header = HEADER_WIDTH as u64;
        let src: &[u8] = if self.pos < header {
            let from = usize::try_from(self.pos).unwrap_or(usize::MAX);
            self.head.get(from..).unwrap_or_default()
        } else {
            let at = self.pos.saturating_sub(header);
            let index = self.chunks.partition_point(|c| c.raw_at.saturating_add(c.raw_len) <= at);
            let raw_at = self.chunks.get(index).map_or(0, |c| c.raw_at);
            let from = usize::try_from(at.saturating_sub(raw_at)).unwrap_or(usize::MAX);
            self.chunk(index)?.get(from..).unwrap_or_default()
        };
        let n = src.len().min(buf.len());
        if let (Some(to), Some(from)) = (buf.get_mut(..n), src.get(..n)) {
            to.copy_from_slice(from);
        }
        self.pos = self.pos.saturating_add(n as u64);
        Ok(n)
    }
}

impl std::io::Seek for Lines {
    fn seek(&mut self, to: SeekFrom) -> std::io::Result<u64> {
        let pos = match to {
            SeekFrom::Start(at) => Some(at),
            SeekFrom::End(by) => self.end.checked_add_signed(by),
            SeekFrom::Current(by) => self.pos.checked_add_signed(by),
        };
        self.pos = pos.ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "seek before a kind copy's start")
        })?;
        Ok(self.pos)
    }
}

/// How many plain copies of cold segments one settle compresses at most: a few hundred MiB of
/// old copies are compressed over a few passes, none of them long.
pub(in crate::store) const SEAL_PER_PASS: usize = 64;

/// The `events-index` folders whose copies a settle found all compressed, at the folder's modify
/// time then: a settle of an unchanged folder reads no header again.
static SEALED_AT: std::sync::LazyLock<Mutex<HashMap<PathBuf, std::time::SystemTime>>> =
    std::sync::LazyLock::new(Default::default);

impl Stamp {
    /// Whether an index header's `(dev, ino, born_ns)` matches this segment's identity.
    ///
    /// Cold segments use [`COLD_DEV`] (`u64::MAX`) with SHA-256 hash halves, so all three words
    /// must match exactly. Local segment files live in the same session folder on one volume,
    /// where macOS APFS dynamically reassigns `st_dev` across reboots while `(ino, born_ns)`
    /// remain invariant.
    pub(in crate::store) fn matches_file_id(&self, header_id: (u64, u64, u64)) -> bool {
        if header_id.0 == COLD_DEV || self.id.0 == COLD_DEV {
            header_id == self.id
        } else {
            header_id.1 == self.id.1 && header_id.2 == self.id.2
        }
    }
}

impl LocalStore {
    /// Compresses at most `max` plain copies of chat `id`'s cold segments (module docs), each
    /// checked whole before and written under a temporary name and renamed into place, as any copy
    /// is: the bytes it saved. A copy of anything else stays as it is.
    pub(in crate::store) fn seal_cold_copies(&self, id: &str, max: usize) -> Result<u64> {
        let dir = self.dir(id).join(DIR);
        let Ok(stamp) = crate::home_fs::symlink_metadata(&dir).and_then(|m| m.modified()) else {
            return Ok(0);
        };
        if SEALED_AT.lock().unwrap_or_else(|e| e.into_inner()).get(&dir) == Some(&stamp) {
            return Ok(0);
        }
        let _sealed = self.unsealed(id)?;
        let entries = match crate::home_fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(0),
            Err(e) => return Err(e.into()),
        };
        let (mut saved, mut done) = (0u64, 0usize);
        for entry in entries {
            if done >= max {
                return Ok(saved);
            }
            let name = entry.name.to_string_lossy();
            let Some(index) = name
                .strip_suffix(".ndjson")
                .filter(|n| n.len() == 6)
                .and_then(|n| n.parse::<u32>().ok())
            else {
                continue;
            };
            let path = dir.join(&entry.name);
            let Some((header, before)) = read_header(&path) else { continue };
            if header.schema != SCHEMA || header.dev != COLD_DEV {
                continue;
            }
            let stamp = Stamp { id: (header.dev, header.ino, header.born_ns), len: header.len };
            let Some(copy) = self.read_kind_index(id, index, &stamp) else { continue };
            let check =
                self.write_kind_index(id, index, &stamp, copy.len, copy.parsed, &copy.lines)?;
            self.kind_lines.forget_segment(id, index);
            match check {
                Some(check) => {
                    self.kind_index_checks.set(id, index, check);
                    saved = saved.saturating_add(before.saturating_sub(check.len));
                }
                None => self.kind_index_checks.forget_segment(id, index),
            }
            done = done.saturating_add(1);
        }
        // Every copy read: the folder as it is now needs no other pass until it changes.
        if let Ok(now) = crate::home_fs::symlink_metadata(&dir).and_then(|m| m.modified()) {
            let mut sealed = SEALED_AT.lock().unwrap_or_else(|e| e.into_inner());
            if sealed.len() > 4096 {
                sealed.clear();
            }
            sealed.insert(dir, now);
        }
        Ok(saved)
    }
}

/// Opens the copy at `path` for random-access line reads (`Read + Seek`), transparently decoding
/// `SCHEMA_ZST` compressed copies as if plain (header at `0..HEADER_WIDTH`, lines from
/// `HEADER_WIDTH` onward). None when the copy does not open or its header/table does not read.
pub(in crate::store) fn open_copy(path: &Path) -> Option<Source> {
    let mut file = crate::config::private_state_file(path).ok()?;
    let mut head = Vec::with_capacity(HEADER_WIDTH);
    (&mut file).take(HEADER_WIDTH as u64).read_to_end(&mut head).ok()?;
    let end = head.iter().position(|b| *b == b'\n')?;
    let header: Header = serde_json::from_slice(head.get(..end)?).ok()?;
    let file_of = (header.dev, header.ino, header.born_ns);
    if header.kinds != kinds()
        || seal(
            file_of,
            header.len,
            header.kinds,
            header.parsed,
            header.lines_len,
            header.lines_hash,
        ) != header.seal
    {
        return None;
    }
    if header.schema == SCHEMA_ZST {
        if head.len() != HEADER_WIDTH || end + 1 != HEADER_WIDTH {
            return None;
        }
        Some(Source::Sealed(Box::new(Lines::open(file, head, &header)?)))
    } else if header.schema == SCHEMA {
        Some(Source::Plain(file))
    } else {
        None
    }
}

/// The header of the copy at `path` and the copy's length; None when it does not read.
fn read_header(path: &Path) -> Option<(Header, u64)> {
    let mut file = crate::config::private_state_file(path).ok()?;
    let len = file.metadata().ok()?.len();
    let mut head = Vec::with_capacity(HEADER_WIDTH);
    (&mut file).take(HEADER_WIDTH as u64).read_to_end(&mut head).ok()?;
    let end = head.iter().position(|b| *b == b'\n')?;
    Some((serde_json::from_slice(head.get(..end)?).ok()?, len))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "kind_index_sealed_tests.rs"]
mod tests;
