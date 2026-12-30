//! Reading a segment by path, local or cold: [`open_segment`] and [`ColdFile`], which decodes a
//! cold archive's chunks as reads reach them (split out of `cold_segments.rs`, which writes and
//! commits the archives).

use super::*;
use std::io::{Seek, SeekFrom};

/// A segment's file, local or cold.
pub enum SegmentFile {
    Local(File),
    Cold(Box<ColdFile>),
}

impl SegmentFile {
    /// The local file, for the readers that key a copy on its inode (`Stamp::of`).
    pub fn local(&self) -> Option<&File> {
        match self {
            Self::Local(file) => Some(file),
            Self::Cold(_) => None,
        }
    }

    /// The segment's length in raw bytes.
    #[allow(clippy::len_without_is_empty)]
    pub fn len(&self) -> std::io::Result<u64> {
        match self {
            Self::Local(file) => Ok(file.metadata()?.len()),
            Self::Cold(cold) => Ok(cold.index.raw_len),
        }
    }

    /// The file's metadata: the archive's for a cold segment (its identity, never its length).
    pub fn metadata(&self) -> std::io::Result<std::fs::Metadata> {
        match self {
            Self::Local(file) => file.metadata(),
            Self::Cold(cold) => cold.file.metadata(),
        }
    }

    /// Reads bytes starting at `offset` into `out` without issuing `lseek` on Unix local files.
    pub fn read_at(&mut self, offset: u64, out: &mut [u8]) -> std::io::Result<usize> {
        match self {
            Self::Local(file) => read_file_at(file, offset, out),
            Self::Cold(cold) => {
                cold.pos = offset;
                let mut filled = 0usize;
                while let Some(rest) = out.get_mut(filled..).filter(|r| !r.is_empty()) {
                    let n = cold.read(rest)?;
                    if n == 0 {
                        break;
                    }
                    filled = filled.saturating_add(n);
                }
                Ok(filled)
            }
        }
    }
}

/// Reads from `file` at `offset` up to `out.len()` bytes (short only at EOF), using `pread64`
/// on Unix to avoid an extra `lseek` syscall per random-access read.
pub(crate) fn read_file_at(file: &mut File, offset: u64, out: &mut [u8]) -> std::io::Result<usize> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileExt;
        let mut filled = 0usize;
        while let Some(rest) = out.get_mut(filled..).filter(|r| !r.is_empty()) {
            let at = offset.saturating_add(u64::try_from(filled).unwrap_or(u64::MAX));
            let n = file.read_at(rest, at)?;
            if n == 0 {
                break;
            }
            filled = filled.saturating_add(n);
        }
        Ok(filled)
    }
    #[cfg(not(unix))]
    {
        file.seek(SeekFrom::Start(offset))?;
        let mut filled = 0usize;
        while let Some(rest) = out.get_mut(filled..).filter(|r| !r.is_empty()) {
            let n = file.read(rest)?;
            if n == 0 {
                break;
            }
            filled = filled.saturating_add(n);
        }
        Ok(filled)
    }
}

impl Read for SegmentFile {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            Self::Local(f) => f.read(buf),
            Self::Cold(f) => f.read(buf),
        }
    }
}

impl Seek for SegmentFile {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        match self {
            Self::Local(f) => f.seek(pos),
            Self::Cold(f) => f.seek(pos),
        }
    }
}

/// Opens a path a listing gave: the archive when it is a cold segment's, and the archive too when
/// a `.ndjson` the listing named went cold since (its index is committed: the move removes the
/// segment only after).
pub fn open_segment(path: &Path) -> Result<SegmentFile> {
    if is_cold(path) {
        return match ColdFile::open(path) {
            Ok(cold) => Ok(SegmentFile::Cold(Box::new(cold))),
            // Warmed since it was listed (`cmux chats warm`): its `.ndjson` is in place before its
            // index and archive go, so it is the segment now.
            Err(e) => match session_and_index(path) {
                Some((session, index))
                    if crate::home_fs::try_exists_nofollow(ndjson_path(session, index))
                        .unwrap_or(false) =>
                {
                    Ok(SegmentFile::Local(crate::config::private_state_file(&ndjson_path(
                        session, index,
                    ))?))
                }
                _ => Err(e),
            },
        };
    }
    match crate::config::private_state_file(path) {
        Ok(file) => Ok(SegmentFile::Local(file)),
        Err(e)
            if e.downcast_ref::<std::io::Error>()
                .is_some_and(|io| io.kind() == std::io::ErrorKind::NotFound) =>
        {
            match session_and_index(path) {
                Some((session, index))
                    if crate::home_fs::try_exists_nofollow(idx_path(session, index))
                        .unwrap_or(false) =>
                {
                    Ok(SegmentFile::Cold(Box::new(ColdFile::open(&zst_path(session, index))?)))
                }
                _ => Err(e),
            }
        }
        Err(e) => Err(e),
    }
}

/// A cold segment's raw bytes, `Read + Seek`, decoding a chunk when a read reaches it.
pub struct ColdFile {
    file: File,
    path: PathBuf,
    index: std::sync::Arc<Index>,
    pos: u64,
    /// The last two chunks decoded, `(chunk, bytes)`: a backwards block read that spans two
    /// chunks decodes each once.
    held: [Option<(usize, Vec<u8>)>; 2],
    next: usize,
    decoder: ChunkDecoder,
}

impl ColdFile {
    fn open(path: &Path) -> Result<Self> {
        let (session, index) = session_and_index(path)
            .ok_or_else(|| anyhow::anyhow!("{} is not a cold segment", path.display()))?;
        let index = read_index_cached(session, index)?;
        let file = crate::config::private_state_file(path)
            .with_context(|| format!("open cold segment {}", path.display()))?;
        let decoder = ChunkDecoder::new(&file)
            .with_context(|| format!("open cold segment {}", path.display()))?;
        Ok(Self {
            file,
            path: path.to_owned(),
            index,
            pos: 0,
            held: [None, None],
            next: 0,
            decoder,
        })
    }

    /// `log_line::offset_of_seq` from the index: the chunks' first seqs name the one chunk the
    /// offset is in, and only that one is decoded.
    pub fn offset_of_seq(&mut self, before: u64) -> Result<u64> {
        if self.index.chunks.iter().any(|c| c[4] == 0) {
            return log_line::offset_of_seq(self, before);
        }
        // The first chunk that starts at or past `before`: the offset is in the one before it.
        let next = self.index.chunks.partition_point(|c| c[4] < before);
        let Some(i) = next.checked_sub(1) else { return Ok(0) };
        let Some(&[start, ..]) = self.index.chunks.get(i) else { return Ok(0) };
        let fallback = self.index.chunks.get(next).map_or(self.index.raw_len, |c| c[0]);
        let bytes = self.chunk(i)?;
        let mut off = 0usize;
        for nl in memchr::memchr_iter(b'\n', bytes) {
            let end = nl.saturating_add(1);
            if bytes.get(off..end).and_then(record_seq).is_some_and(|seq| seq >= before) {
                return Ok(start.saturating_add(u64::try_from(off).unwrap_or(u64::MAX)));
            }
            off = end;
        }
        if off < bytes.len()
            && bytes.get(off..).and_then(record_seq).is_some_and(|seq| seq >= before)
        {
            return Ok(start.saturating_add(u64::try_from(off).unwrap_or(u64::MAX)));
        }
        Ok(fallback)
    }

    /// Raw byte offset of the last chunk whose first seq is strictly below `from`, or `0` when
    /// any chunk lacks a first seq or `from` falls in the first chunk. Lets forward scans skip
    /// earlier chunks without decoding them.
    pub(crate) fn chunk_start_for_seq(&self, from: u64) -> u64 {
        if from == 0 || self.index.chunks.iter().any(|c| c[4] == 0) {
            return 0;
        }
        let next = self.index.chunks.partition_point(|c| c[4] < from);
        next.checked_sub(1).and_then(|i| self.index.chunks.get(i)).map_or(0, |c| c[0])
    }

    /// Its index: what names its bytes (`kind_index::Stamp::cold`).
    pub fn index(&self) -> &Index {
        &self.index
    }

    /// The segment's first seq, from its index: nothing decoded.
    pub fn first_seq(&self) -> Option<u64> {
        self.index.chunks.first().map(|c| c[4]).filter(|s| *s > 0)
    }

    fn chunk(&mut self, i: usize) -> std::io::Result<&[u8]> {
        let slot = match self.held.iter().position(|h| h.as_ref().is_some_and(|(c, _)| *c == i)) {
            Some(slot) => slot,
            None => {
                let damaged = |e: &dyn std::fmt::Display| {
                    std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        format!(
                            "cold segment {} is damaged at chunk {i}: {e}",
                            self.path.display()
                        ),
                    )
                };
                let chunk = *self.index.chunks.get(i).ok_or_else(|| damaged(&"no such chunk"))?;
                let slot = self.next;
                let mut raw = self
                    .held
                    .get_mut(slot)
                    .and_then(Option::take)
                    .map_or_else(Vec::new, |(_, b)| b);
                self.decoder
                    .decode_into(&mut self.file, &chunk, &mut raw)
                    .map_err(|e| damaged(&e))?;
                self.next ^= 1;
                if let Some(held) = self.held.get_mut(slot) {
                    *held = Some((i, raw));
                }
                slot
            }
        };
        let held = self.held.get(slot).and_then(Option::as_ref);
        Ok(held.map(|(_, b)| b.as_slice()).unwrap_or_default())
    }
}

/// The longest log line a cold segment takes. A line is never cut across chunks, so a chunk holds
/// at most [`CHUNK_RAW`] raw bytes or one line longer than that, on its own (`write_archive`).
/// Prompts with images inline run to megabytes, and a long-lived chat holds many such lines.
pub(super) const LINE_MAX: u64 = 64 << 20;

/// The most bytes one chunk's frame may name: a chunk holds about [`CHUNK_RAW`] raw bytes cut at a
/// line end, or one line of at most [`LINE_MAX`], and zstd never grows data by more than a small
/// fraction. It was `4 * CHUNK_RAW + 1 MiB` (1.5 MiB): a segment with one longer line wrote an
/// archive that failed its own read-back, so the segment never went cold, and the budget pass,
/// which moves a chat's oldest segments first, stopped at it on every pass: a long-lived chat
/// kept growing past its budget with nearly all of its segments plain.
pub(super) const CHUNK_MAX: u64 =
    (CHUNK_RAW as u64).saturating_mul(4).saturating_add(LINE_MAX).saturating_add(1 << 20);

/// Reusable zstd chunk decoder: keeps one `DCtx`, one compressed scratch buffer, and the
/// archive's length across sequential reads (eliminating per-chunk `fstat`, `ZSTD_createDCtx`,
/// and repeated buffer allocations).
const COLD_DECOMPRESSOR_POOL_CAP: usize = 16;

static COLD_DECOMPRESSOR_POOL: std::sync::Mutex<Vec<zstd::bulk::Decompressor<'static>>> =
    std::sync::Mutex::new(Vec::new());

fn take_cold_decompressor() -> std::io::Result<zstd::bulk::Decompressor<'static>> {
    if let Ok(mut pool) = COLD_DECOMPRESSOR_POOL.lock()
        && let Some(dec) = pool.pop()
    {
        return Ok(dec);
    }
    zstd::bulk::Decompressor::new()
}

pub(super) struct ChunkDecoder {
    decompressor: Option<zstd::bulk::Decompressor<'static>>,
    comp: Vec<u8>,
    file_len: u64,
}

impl Drop for ChunkDecoder {
    fn drop(&mut self) {
        if let Some(dec) = self.decompressor.take()
            && let Ok(mut pool) = COLD_DECOMPRESSOR_POOL.lock()
            && pool.len() < COLD_DECOMPRESSOR_POOL_CAP
        {
            pool.push(dec);
        }
    }
}

impl ChunkDecoder {
    pub(super) fn new(file: &File) -> std::io::Result<Self> {
        let file_len = file.metadata()?.len();
        Ok(Self { decompressor: Some(take_cold_decompressor()?), comp: Vec::new(), file_len })
    }

    /// Decodes one chunk into `raw`, checking its frame checksum and exact length. A length the
    /// index names past [`CHUNK_MAX`] or past the archive's end is damage, never an allocation
    /// (#43562 review F4), and a frame that expands past `raw_len` fails without allocating past
    /// `raw_len + 1` (#43562 review F5).
    pub(super) fn decode_into(
        &mut self,
        file: &mut File,
        chunk: &[u64; 5],
        raw: &mut Vec<u8>,
    ) -> std::io::Result<()> {
        let [_, raw_len, comp_off, comp_len, _] = *chunk;
        if comp_len > CHUNK_MAX
            || raw_len > CHUNK_MAX
            || comp_off.checked_add(comp_len).is_none_or(|end| end > self.file_len)
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!(
                    "the index names {comp_len} bytes at {comp_off} ({raw_len} raw) in a {}-byte archive",
                    self.file_len
                ),
            ));
        }
        #[cfg(any(test, feature = "test-support"))]
        DECODED.with(|n| n.set(n.get().saturating_add(raw_len)));
        let comp_len_usize = usize::try_from(comp_len)
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "chunk too large"))?;
        let raw_len_usize = usize::try_from(raw_len)
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "chunk too large"))?;
        self.comp.resize(comp_len_usize, 0);
        #[cfg(unix)]
        {
            use std::os::unix::fs::FileExt;
            file.read_exact_at(&mut self.comp, comp_off)?;
        }
        #[cfg(not(unix))]
        {
            file.seek(SeekFrom::Start(comp_off))?;
            file.read_exact(&mut self.comp)?;
        }
        let cap = raw_len_usize.saturating_add(1);
        raw.resize(cap, 0);
        let decompressor = self
            .decompressor
            .as_mut()
            .ok_or_else(|| std::io::Error::other("cold segment decompressor already released"))?;
        let n = decompressor.decompress_to_buffer(&self.comp, raw)?;
        if n as u64 != raw_len {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("{n} bytes where the index says {raw_len}"),
            ));
        }
        raw.truncate(n);
        Ok(())
    }
}

impl Read for ColdFile {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.pos >= self.index.raw_len || buf.is_empty() {
            return Ok(0);
        }
        let pos = self.pos;
        let i = self.index.chunks.partition_point(|c| c[0] <= pos).saturating_sub(1);
        let Some(&[start, ..]) = self.index.chunks.get(i) else { return Ok(0) };
        let bytes = self.chunk(i)?;
        let from = usize::try_from(pos.saturating_sub(start)).unwrap_or(usize::MAX);
        let rest = bytes.get(from..).unwrap_or_default();
        let n = buf.len().min(rest.len());
        let (Some(to), Some(rest)) = (buf.get_mut(..n), rest.get(..n)) else { return Ok(0) };
        to.copy_from_slice(rest);
        self.pos = self.pos.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
        Ok(n)
    }
}

impl Seek for ColdFile {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        let to = match pos {
            SeekFrom::Start(n) => i128::from(n),
            SeekFrom::End(d) => i128::from(self.index.raw_len).saturating_add(i128::from(d)),
            SeekFrom::Current(d) => i128::from(self.pos).saturating_add(i128::from(d)),
        };
        if to < 0 {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "seek before 0"));
        }
        self.pos = u64::try_from(to).unwrap_or(u64::MAX);
        Ok(self.pos)
    }
}

/// Reusable zstd chunk encoder: keeps one `CCtx` and one compressed scratch buffer across all
/// chunks of a segment, avoiding per-chunk `ZSTD_createCCtx`/`ZSTD_freeCCtx` and buffer churn.
pub(super) struct ChunkEncoder {
    compressor: zstd::bulk::Compressor<'static>,
    comp: Vec<u8>,
}

impl ChunkEncoder {
    pub(super) fn new(level: i32) -> std::io::Result<Self> {
        let mut compressor = zstd::bulk::Compressor::new(level)?;
        compressor.include_checksum(true)?;
        Ok(Self {
            compressor,
            comp: Vec::with_capacity(zstd::zstd_safe::compress_bound(
                CHUNK_RAW.saturating_add(64 * 1024),
            )),
        })
    }

    pub(super) fn encode(&mut self, raw: &[u8]) -> std::io::Result<&[u8]> {
        let bound = zstd::zstd_safe::compress_bound(raw.len());
        if self.comp.len() < bound {
            self.comp.resize(bound, 0);
        }
        let n = self.compressor.compress_to_buffer(raw, &mut self.comp)?;
        self.comp.get(..n).ok_or_else(|| std::io::Error::other("compressed length exceeds buffer"))
    }
}
