//! Bounded-memory external run sorter for projection discovery records.
//!
//! Records are ordered by `(nul_key, priority)` where `nul_key` replaces `'/'` with `0x00`.
//! Because valid path components never contain `0x00`, every directory's subtree is contiguous and
//! every fixed-depth subsequence is already in exact breadth-first manifest order.

use std::cmp::Ordering;
use std::collections::BinaryHeap;
use std::collections::binary_heap::PeekMut;
use std::fs::File;
use std::io::{self, BufRead, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::PathBuf;

use anyhow::Context as _;

/// In-memory sort chunk budget before spilling a sorted run to disk (not a folder-size cap).
/// 32 MiB halves spilled runs on multi-million-entry folders while keeping peak VmHWM well below
/// the 160 MiB streaming memory bound.
const SORT_CHUNK_BYTES: usize = 32 * 1024 * 1024;
/// Maximum sorted runs merged in a single K-way pass so file descriptors stay bounded while
/// avoiding a multi-gigabyte intermediate coalesce rewrite on ~10M-entry folders.
const MAX_MERGE_FANIN: usize = 128;

pub(super) const PRIO_REAL: u8 = 0;
pub(super) const PRIO_UNTRACKED: u8 = 1;
pub(super) const PRIO_GIT_OWN: u8 = 2;
pub(super) const PRIO_GIT_COMMON: u8 = 3;
pub(super) const PRIO_BORROWED: u8 = 4;
pub(super) const PRIO_CARRY: u8 = 5;
pub(super) const PRIO_EXPLICIT_DIR: u8 = 6;
pub(super) const PRIO_KEPT: u8 = 7;

pub(super) const REC_FILE: u8 = 0;
pub(super) const REC_DIR: u8 = 1;
pub(super) const REC_LINK: u8 = 2;
pub(super) const REC_KEPT_FILE: u8 = 3;

pub(super) const ORIGIN_NONE: u8 = 0;
pub(super) const ORIGIN_ROOT: u8 = 1;
pub(super) const ORIGIN_ALT: u8 = 2;
pub(super) const ORIGIN_MADE: u8 = 3;

/// One discovered entry staged for external sorting and streaming manifest construction.
#[derive(Clone, Debug)]
pub(super) struct StagedRecord {
    /// Relative path with `'/'` replaced by `0x00`.
    pub nul_key: Vec<u8>,
    pub priority: u8,
    pub rec_kind: u8,
    pub origin_kind: u8,
    pub has_id: bool,
    pub mode: u32,
    pub size: u64,
    pub mtime_ns: i64,
    pub dev: u64,
    pub ino: u64,
    /// `alt_root_id` for `ORIGIN_ALT`; byte offset in `made_bytes` for `ORIGIN_MADE`; kept reason
    /// tag for `REC_KEPT_FILE`.
    pub aux_a: u64,
    /// Byte length in `made_bytes` for `ORIGIN_MADE`.
    pub aux_b: u64,
    /// Subpath under `alt_root` (`ORIGIN_ALT`), symlink target (`REC_LINK`), or kept reason text
    /// (`REC_KEPT_FILE`).
    pub text_a: Vec<u8>,
    /// Optional Mac-side symlink target (`Linked.here`) for `REC_LINK`.
    pub text_b: Vec<u8>,
}

impl StagedRecord {
    pub(super) fn empty() -> Self {
        Self {
            nul_key: Vec::new(),
            priority: 0,
            rec_kind: 0,
            origin_kind: 0,
            has_id: false,
            mode: 0,
            size: 0,
            mtime_ns: 0,
            dev: 0,
            ino: 0,
            aux_a: 0,
            aux_b: 0,
            text_a: Vec::new(),
            text_b: Vec::new(),
        }
    }

    pub(super) fn key_bytes(relative: &str) -> Vec<u8> {
        relative.bytes().map(|b| if b == b'/' { 0 } else { b }).collect()
    }

    pub(super) fn approx_bytes(&self) -> usize {
        96usize
            .saturating_add(self.nul_key.len())
            .saturating_add(self.text_a.len())
            .saturating_add(self.text_b.len())
    }

    pub(super) fn cmp_order(&self, other: &Self) -> Ordering {
        self.nul_key.cmp(&other.nul_key).then_with(|| self.priority.cmp(&other.priority))
    }

    pub(super) fn write_to(&self, out: &mut impl Write) -> io::Result<()> {
        let key_len = u32::try_from(self.nul_key.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "key too long"))?;
        let text_a_len = u32::try_from(self.text_a.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "text_a too long"))?;
        let text_b_len = u32::try_from(self.text_b.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "text_b too long"))?;
        let flags_u32 = u32::from_le_bytes([
            self.priority,
            self.rec_kind,
            self.origin_kind,
            u8::from(self.has_id),
        ]);
        let aux_b_u32 = u32::try_from(self.aux_b).unwrap_or(u32::MAX);
        let words: [[u8; 8]; 8] = [
            ((u64::from(flags_u32) << 32) | u64::from(key_len)).to_le_bytes(),
            ((u64::from(text_a_len) << 32) | u64::from(self.mode)).to_le_bytes(),
            self.size.to_le_bytes(),
            self.mtime_ns.to_le_bytes(),
            self.dev.to_le_bytes(),
            self.ino.to_le_bytes(),
            self.aux_a.to_le_bytes(),
            ((u64::from(text_b_len) << 32) | u64::from(aux_b_u32)).to_le_bytes(),
        ];
        let mut header = [0u8; 64];
        for (dst, src) in header.chunks_exact_mut(8).zip(words) {
            dst.copy_from_slice(&src);
        }
        out.write_all(&header)?;
        if !self.nul_key.is_empty() {
            out.write_all(&self.nul_key)?;
        }
        if !self.text_a.is_empty() {
            out.write_all(&self.text_a)?;
        }
        if !self.text_b.is_empty() {
            out.write_all(&self.text_b)?;
        }
        Ok(())
    }

    /// Reads the next staged record into `self`, reusing the existing `nul_key`, `text_a`, and
    /// `text_b` allocations across calls. Returns `Ok(false)` on clean EOF.
    pub(super) fn read_into(&mut self, input: &mut impl Read) -> io::Result<bool> {
        let mut header = [0u8; 64];
        if !read_exact_or_eof(input, &mut header)? {
            return Ok(false);
        }
        let (chunks, _) = header.as_chunks::<8>();
        let [c0, c1, c2, c3, c4, c5, c6, c7] =
            *chunks.first_chunk::<8>().ok_or_else(|| io::Error::other("short header"))?;
        let w0 = u64::from_le_bytes(c0);
        let w1 = u64::from_le_bytes(c1);
        let w7 = u64::from_le_bytes(c7);
        let key_len = (w0 as u32) as usize;
        let flags = (w0 >> 32) as u32;
        self.priority = flags as u8;
        self.rec_kind = (flags >> 8) as u8;
        self.origin_kind = (flags >> 16) as u8;
        self.has_id = (flags >> 24) as u8 != 0;
        self.mode = w1 as u32;
        let text_a_len = (w1 >> 32) as usize;
        self.size = u64::from_le_bytes(c2);
        self.mtime_ns = i64::from_le_bytes(c3);
        self.dev = u64::from_le_bytes(c4);
        self.ino = u64::from_le_bytes(c5);
        self.aux_a = u64::from_le_bytes(c6);
        self.aux_b = u64::from(w7 as u32);
        let text_b_len = (w7 >> 32) as usize;

        read_vec_exact(input, &mut self.nul_key, key_len)?;
        read_vec_exact(input, &mut self.text_a, text_a_len)?;
        read_vec_exact(input, &mut self.text_b, text_b_len)?;
        Ok(true)
    }

    pub(super) fn read_from(input: &mut impl Read) -> io::Result<Option<Self>> {
        let mut rec = Self::empty();
        if rec.read_into(input)? { Ok(Some(rec)) } else { Ok(None) }
    }
}

#[inline]
fn read_vec_exact(input: &mut impl Read, buf: &mut Vec<u8>, len: usize) -> io::Result<()> {
    buf.resize(len, 0);
    if len > 0 {
        input.read_exact(buf)?;
    }
    Ok(())
}

/// Total payload bytes (`nul_key` + `text_a` + `text_b`) encoded after a 64-byte record header.
#[inline]
fn header_body_len(header: &[u8; 64]) -> usize {
    let (chunks, _) = header.as_chunks::<8>();
    let Some([c0, c1, _, _, _, _, _, c7]) = chunks.first_chunk::<8>() else {
        return 0;
    };
    let key_len = (u64::from_le_bytes(*c0) as u32) as usize;
    let text_a_len = (u64::from_le_bytes(*c1) >> 32) as usize;
    let text_b_len = (u64::from_le_bytes(*c7) >> 32) as usize;
    key_len.saturating_add(text_a_len).saturating_add(text_b_len)
}

/// Buffers staged records up to [`SORT_CHUNK_BYTES`], spills sorted runs to unlinked temp files,
/// and provides a replayable sorted stream via [`SortedRuns`].
pub(super) struct RunSorter {
    chunk: Vec<StagedRecord>,
    chunk_bytes: usize,
    runs: Vec<File>,
    made_bytes: BufWriter<File>,
    made_len: u64,
    alt_roots: Vec<PathBuf>,
}

impl RunSorter {
    pub(super) fn new() -> anyhow::Result<Self> {
        Ok(Self {
            chunk: Vec::new(),
            chunk_bytes: 0,
            runs: Vec::new(),
            made_bytes: BufWriter::with_capacity(64 * 1024, tempfile::tempfile()?),
            made_len: 0,
            alt_roots: Vec::new(),
        })
    }

    pub(super) fn register_alt_root(&mut self, dir: PathBuf) -> anyhow::Result<u32> {
        if let Some(pos) = self.alt_roots.iter().position(|existing| existing == &dir) {
            return Ok(u32::try_from(pos)?);
        }
        let id = u32::try_from(self.alt_roots.len()).context("too many alternate roots")?;
        self.alt_roots.push(dir);
        Ok(id)
    }

    pub(super) fn append_made_bytes(&mut self, bytes: &[u8]) -> anyhow::Result<(u64, u64)> {
        let off = self.made_len;
        let len = u64::try_from(bytes.len())?;
        self.made_bytes.write_all(bytes)?;
        self.made_len = self.made_len.saturating_add(len);
        Ok((off, len))
    }

    pub(super) fn push(&mut self, record: StagedRecord) -> anyhow::Result<()> {
        self.chunk_bytes = self.chunk_bytes.saturating_add(record.approx_bytes());
        self.chunk.push(record);
        if self.chunk_bytes >= SORT_CHUNK_BYTES {
            self.spill()?;
        }
        Ok(())
    }

    #[cfg(test)]
    pub(super) fn spill_now(&mut self) -> anyhow::Result<()> {
        self.spill()
    }

    fn spill(&mut self) -> anyhow::Result<()> {
        if self.chunk.is_empty() {
            return Ok(());
        }
        self.chunk.sort_unstable_by(StagedRecord::cmp_order);
        let mut writer = BufWriter::with_capacity(128 * 1024, tempfile::tempfile()?);
        for rec in &self.chunk {
            rec.write_to(&mut writer)?;
        }
        self.chunk.clear();
        writer.flush()?;
        let mut file = writer.into_inner().map_err(|err| err.into_error())?;
        file.seek(SeekFrom::Start(0))?;
        self.runs.push(file);
        self.chunk_bytes = 0;
        Ok(())
    }

    pub(super) fn finish(mut self) -> anyhow::Result<SortedRuns> {
        let in_memory = if self.runs.is_empty() {
            self.chunk.sort_unstable_by(StagedRecord::cmp_order);
            std::mem::take(&mut self.chunk)
        } else {
            self.spill()?;
            Vec::new()
        };
        self.made_bytes.flush()?;
        let made_bytes = self.made_bytes.into_inner().map_err(|err| err.into_error())?;
        let runs = coalesce_runs(self.runs)?;
        Ok(SortedRuns {
            in_memory,
            runs,
            made_bytes,
            made_len: self.made_len,
            alt_roots: self.alt_roots,
        })
    }
}

/// Replayable sorted stream over all discovered records, plus the shared `made_bytes` file and
/// `alt_roots` table.
pub(super) struct SortedRuns {
    in_memory: Vec<StagedRecord>,
    runs: Vec<File>,
    made_bytes: File,
    made_len: u64,
    alt_roots: Vec<PathBuf>,
}

impl SortedRuns {
    pub(super) fn append_made_bytes(&mut self, bytes: &[u8]) -> anyhow::Result<(u64, u64)> {
        let off = self.made_len;
        let len = u64::try_from(bytes.len())?;
        self.made_bytes.seek(SeekFrom::End(0))?;
        self.made_bytes.write_all(bytes)?;
        self.made_bytes.flush()?;
        self.made_len = self.made_len.saturating_add(len);
        Ok((off, len))
    }

    pub(super) fn clone_made_bytes(&self) -> io::Result<File> {
        self.made_bytes.try_clone()
    }

    pub(super) fn alt_roots(&self) -> &[PathBuf] {
        &self.alt_roots
    }

    pub(super) fn iter(&mut self) -> anyhow::Result<MergeIter<'_>> {
        if self.runs.is_empty() {
            return Ok(MergeIter::Memory { slice: &self.in_memory, pos: 0 });
        }
        let mut readers = Vec::with_capacity(self.runs.len());
        let mut heap = BinaryHeap::with_capacity(self.runs.len());
        for (idx, file) in self.runs.iter_mut().enumerate() {
            file.seek(SeekFrom::Start(0))?;
            let mut reader = BufReader::with_capacity(64 * 1024, file);
            if let Some(rec) = StagedRecord::read_from(&mut reader)? {
                heap.push(HeapEntry { record: rec, run: idx });
            }
            readers.push(reader);
        }
        Ok(MergeIter::Disk { readers, heap })
    }
}

pub(super) struct HeapEntry {
    record: StagedRecord,
    run: usize,
}

impl PartialEq for HeapEntry {
    fn eq(&self, other: &Self) -> bool {
        self.record.cmp_order(&other.record) == Ordering::Equal && self.run == other.run
    }
}

impl Eq for HeapEntry {}

impl PartialOrd for HeapEntry {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for HeapEntry {
    fn cmp(&self, other: &Self) -> Ordering {
        // Reverse order for BinaryHeap (min-heap).
        other.record.cmp_order(&self.record).then_with(|| other.run.cmp(&self.run))
    }
}

pub(super) enum MergeIter<'a> {
    Memory { slice: &'a [StagedRecord], pos: usize },
    Disk { readers: Vec<BufReader<&'a mut File>>, heap: BinaryHeap<HeapEntry> },
}

impl MergeIter<'_> {
    pub(super) fn next_record(&mut self) -> anyhow::Result<Option<StagedRecord>> {
        match self {
            Self::Memory { slice, pos } => {
                let Some(rec) = slice.get(*pos) else {
                    return Ok(None);
                };
                *pos = pos.saturating_add(1);
                Ok(Some(rec.clone()))
            }
            Self::Disk { readers, heap } => {
                let Some(mut top) = heap.peek_mut() else {
                    return Ok(None);
                };
                let run = top.run;
                if let Some(reader) = readers.get_mut(run)
                    && let Some(mut next) = StagedRecord::read_from(reader)?
                {
                    std::mem::swap(&mut top.record, &mut next);
                    drop(top);
                    return Ok(Some(next));
                }
                let popped = PeekMut::pop(top);
                Ok(Some(popped.record))
            }
        }
    }
}

fn coalesce_runs(mut runs: Vec<File>) -> anyhow::Result<Vec<File>> {
    while runs.len() > MAX_MERGE_FANIN {
        let mut next_level = Vec::with_capacity(runs.len().div_ceil(MAX_MERGE_FANIN));
        let mut iter = runs.into_iter();
        loop {
            let mut batch: Vec<File> = iter.by_ref().take(MAX_MERGE_FANIN).collect();
            if batch.is_empty() {
                break;
            }
            if batch.len() == 1 {
                if let Some(single) = batch.pop() {
                    next_level.push(single);
                }
                break;
            }
            let merged = merge_batch(&mut batch)?;
            next_level.push(merged);
        }
        runs = next_level;
    }
    Ok(runs)
}

#[cfg(test)]
pub(super) fn merge_batch_for_test(batch: &mut [File]) -> anyhow::Result<File> {
    merge_batch(batch)
}

fn merge_batch(batch: &mut [File]) -> anyhow::Result<File> {
    let mut readers = Vec::with_capacity(batch.len());
    let mut heap = BinaryHeap::with_capacity(batch.len());
    for (idx, file) in batch.iter_mut().enumerate() {
        file.seek(SeekFrom::Start(0))?;
        let mut reader = BufReader::with_capacity(64 * 1024, file);
        if let Some(rec) = StagedRecord::read_from(&mut reader)? {
            heap.push(HeapEntry { record: rec, run: idx });
        }
        readers.push(reader);
    }
    let mut out = BufWriter::with_capacity(128 * 1024, tempfile::tempfile()?);
    while let Some(mut top) = heap.peek_mut() {
        top.record.write_to(&mut out)?;
        let run = top.run;
        let has_more = match readers.get_mut(run) {
            Some(reader) => top.record.read_into(reader)?,
            None => false,
        };
        if !has_more {
            PeekMut::pop(top);
        }
    }
    out.flush()?;
    let mut file = out.into_inner().map_err(|err| err.into_error())?;
    file.seek(SeekFrom::Start(0))?;
    Ok(file)
}

fn read_exact_or_eof(input: &mut impl Read, buf: &mut [u8]) -> io::Result<bool> {
    let mut read_total = 0usize;
    while read_total < buf.len() {
        let Some(rest) = buf.get_mut(read_total..) else {
            return Err(io::Error::other("short read slice"));
        };
        match input.read(rest) {
            Ok(0) if read_total == 0 => return Ok(false),
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated staged record",
                ));
            }
            Ok(n) => read_total = read_total.saturating_add(n),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(true)
}

const DIRECT_DEPTH_LIMIT: usize = 96;

/// Depth-indexed temporary files storing records in exact BFS order within each depth.
pub(super) struct DepthBuckets {
    files: Vec<File>,
    counts: Vec<u64>,
    overflow: Option<File>,
    overflow_counts: Vec<u64>,
}

pub(super) struct DepthBucketsWriter {
    direct: Vec<BufWriter<File>>,
    counts: Vec<u64>,
    overflow: Option<BufWriter<File>>,
    overflow_counts: Vec<u64>,
}

impl DepthBucketsWriter {
    pub(super) fn new() -> io::Result<Self> {
        Ok(Self {
            direct: Vec::new(),
            counts: Vec::new(),
            overflow: None,
            overflow_counts: Vec::new(),
        })
    }

    pub(super) fn push(&mut self, depth: usize, rec: &StagedRecord) -> io::Result<()> {
        if depth < DIRECT_DEPTH_LIMIT {
            while self.direct.len() <= depth {
                self.direct.push(BufWriter::with_capacity(32 * 1024, tempfile::tempfile()?));
                self.counts.push(0);
            }
            if let Some(writer) = self.direct.get_mut(depth) {
                rec.write_to(writer)?;
            }
            if let Some(count) = self.counts.get_mut(depth) {
                *count = count.saturating_add(1);
            }
            return Ok(());
        }
        let ov_idx = depth.saturating_sub(DIRECT_DEPTH_LIMIT);
        while self.overflow_counts.len() <= ov_idx {
            self.overflow_counts.push(0);
        }
        if let Some(count) = self.overflow_counts.get_mut(ov_idx) {
            *count = count.saturating_add(1);
        }
        let out = match self.overflow.as_mut() {
            Some(writer) => writer,
            None => {
                self.overflow.insert(BufWriter::with_capacity(64 * 1024, tempfile::tempfile()?))
            }
        };
        let depth_u32 = u32::try_from(depth)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "depth overflow"))?;
        out.write_all(&depth_u32.to_le_bytes())?;
        rec.write_to(out)?;
        Ok(())
    }

    pub(super) fn finish(mut self) -> io::Result<DepthBuckets> {
        let mut files = Vec::with_capacity(self.direct.len());
        for mut writer in self.direct {
            writer.flush()?;
            let mut file = writer.into_inner().map_err(|err| err.into_error())?;
            file.seek(SeekFrom::Start(0))?;
            files.push(file);
        }
        let overflow = match self.overflow.take() {
            Some(mut writer) => {
                writer.flush()?;
                let mut file = writer.into_inner().map_err(|err| err.into_error())?;
                file.seek(SeekFrom::Start(0))?;
                Some(file)
            }
            None => None,
        };
        Ok(DepthBuckets {
            files,
            counts: self.counts,
            overflow,
            overflow_counts: self.overflow_counts,
        })
    }
}

impl DepthBuckets {
    pub(super) fn max_depth(&self) -> usize {
        if !self.overflow_counts.is_empty() {
            DIRECT_DEPTH_LIMIT.saturating_add(self.overflow_counts.len()).saturating_sub(1)
        } else {
            self.counts.len().saturating_sub(1)
        }
    }

    pub(super) fn count_at(&self, depth: usize) -> u64 {
        if depth < DIRECT_DEPTH_LIMIT {
            self.counts.get(depth).copied().unwrap_or(0)
        } else {
            self.overflow_counts.get(depth.saturating_sub(DIRECT_DEPTH_LIMIT)).copied().unwrap_or(0)
        }
    }

    pub(super) fn total_entries(&self) -> u64 {
        let direct_sum: u64 = self.counts.iter().copied().sum();
        let overflow_sum: u64 = self.overflow_counts.iter().copied().sum();
        direct_sum.saturating_add(overflow_sum)
    }

    pub(super) fn take_depth_file(&mut self, depth: usize) -> io::Result<Option<File>> {
        if depth < DIRECT_DEPTH_LIMIT {
            let Some(slot) = self.files.get_mut(depth) else {
                return Ok(None);
            };
            let mut empty = tempfile::tempfile()?;
            std::mem::swap(slot, &mut empty);
            empty.seek(SeekFrom::Start(0))?;
            return Ok(Some(empty));
        }
        let Some(overflow) = self.overflow.as_mut() else {
            return Ok(None);
        };
        overflow.seek(SeekFrom::Start(0))?;
        let mut reader = BufReader::with_capacity(64 * 1024, overflow);
        let mut out = BufWriter::with_capacity(32 * 1024, tempfile::tempfile()?);
        let target = u32::try_from(depth).unwrap_or(u32::MAX);
        let mut depth_buf = [0u8; 4];
        let mut header = [0u8; 64];
        let mut body_buf = Vec::new();
        loop {
            if !read_exact_or_eof(&mut reader, &mut depth_buf)? {
                break;
            }
            let d = u32::from_le_bytes(depth_buf);
            if !read_exact_or_eof(&mut reader, &mut header)? {
                break;
            }
            let body_len = header_body_len(&header);
            if d == target {
                out.write_all(&header)?;
                if body_len > 0 {
                    read_vec_exact(&mut reader, &mut body_buf, body_len)?;
                    out.write_all(&body_buf)?;
                }
            } else if body_len > 0 {
                let mut left = body_len;
                while left > 0 {
                    let avail = reader.fill_buf()?.len();
                    if avail == 0 {
                        return Err(io::Error::new(
                            io::ErrorKind::UnexpectedEof,
                            "truncated staged record",
                        ));
                    }
                    let take = avail.min(left);
                    reader.consume(take);
                    left = left.saturating_sub(take);
                }
            }
        }
        out.flush()?;
        let mut file = out.into_inner().map_err(|err| err.into_error())?;
        file.seek(SeekFrom::Start(0))?;
        Ok(Some(file))
    }
}
