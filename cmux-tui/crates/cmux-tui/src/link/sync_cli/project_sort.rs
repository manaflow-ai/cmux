//! Bounded-memory external run sorter for projection discovery records.
//!
//! Records are ordered by `(nul_key, priority)` where `nul_key` replaces `'/'` with `0x00`.
//! Because valid path components never contain `0x00`, every directory's subtree is contiguous and
//! every fixed-depth subsequence is already in exact breadth-first manifest order.

use std::cmp::Ordering;
use std::collections::BinaryHeap;
use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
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
        let mut header = [0u8; 64];
        write_u32(&mut header, 0, key_len);
        if let Some(slot) = header.get_mut(4) {
            *slot = self.priority;
        }
        if let Some(slot) = header.get_mut(5) {
            *slot = self.rec_kind;
        }
        if let Some(slot) = header.get_mut(6) {
            *slot = self.origin_kind;
        }
        if let Some(slot) = header.get_mut(7) {
            *slot = u8::from(self.has_id);
        }
        write_u32(&mut header, 8, self.mode);
        write_u32(&mut header, 12, text_a_len);
        write_u64(&mut header, 16, self.size);
        write_i64(&mut header, 24, self.mtime_ns);
        write_u64(&mut header, 32, self.dev);
        write_u64(&mut header, 40, self.ino);
        write_u64(&mut header, 48, self.aux_a);
        write_u32(&mut header, 56, u32::try_from(self.aux_b).unwrap_or(u32::MAX));
        write_u32(&mut header, 60, text_b_len);
        out.write_all(&header)?;
        out.write_all(&self.nul_key)?;
        out.write_all(&self.text_a)?;
        out.write_all(&self.text_b)?;
        Ok(())
    }

    pub(super) fn read_from(input: &mut impl Read) -> io::Result<Option<Self>> {
        let mut header = [0u8; 64];
        if !read_exact_or_eof(input, &mut header)? {
            return Ok(None);
        }
        let key_len = read_u32(&header, 0)? as usize;
        let priority = *header.get(4).ok_or_else(|| io::Error::other("short header"))?;
        let rec_kind = *header.get(5).ok_or_else(|| io::Error::other("short header"))?;
        let origin_kind = *header.get(6).ok_or_else(|| io::Error::other("short header"))?;
        let has_id = *header.get(7).ok_or_else(|| io::Error::other("short header"))? != 0;
        let mode = read_u32(&header, 8)?;
        let text_a_len = read_u32(&header, 12)? as usize;
        let size = read_u64(&header, 16)?;
        let mtime_ns = read_i64(&header, 24)?;
        let dev = read_u64(&header, 32)?;
        let ino = read_u64(&header, 40)?;
        let aux_a = read_u64(&header, 48)?;
        let aux_b = u64::from(read_u32(&header, 56)?);
        let text_b_len = read_u32(&header, 60)? as usize;

        let mut nul_key = vec![0u8; key_len];
        if key_len > 0 {
            input.read_exact(&mut nul_key)?;
        }
        let mut text_a = if text_a_len > 0 { vec![0u8; text_a_len] } else { Vec::new() };
        if text_a_len > 0 {
            input.read_exact(&mut text_a)?;
        }
        let mut text_b = if text_b_len > 0 { vec![0u8; text_b_len] } else { Vec::new() };
        if text_b_len > 0 {
            input.read_exact(&mut text_b)?;
        }
        Ok(Some(Self {
            nul_key,
            priority,
            rec_kind,
            origin_kind,
            has_id,
            mode,
            size,
            mtime_ns,
            dev,
            ino,
            aux_a,
            aux_b,
            text_a,
            text_b,
        }))
    }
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

    fn spill(&mut self) -> anyhow::Result<()> {
        if self.chunk.is_empty() {
            return Ok(());
        }
        self.chunk.sort_unstable_by(StagedRecord::cmp_order);
        let mut writer = BufWriter::with_capacity(128 * 1024, tempfile::tempfile()?);
        for rec in self.chunk.drain(..) {
            rec.write_to(&mut writer)?;
        }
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
                let Some(top) = heap.pop() else {
                    return Ok(None);
                };
                if let Some(reader) = readers.get_mut(top.run)
                    && let Some(next) = StagedRecord::read_from(reader)?
                {
                    heap.push(HeapEntry { record: next, run: top.run });
                }
                Ok(Some(top.record))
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
    while let Some(top) = heap.pop() {
        top.record.write_to(&mut out)?;
        if let Some(reader) = readers.get_mut(top.run)
            && let Some(next) = StagedRecord::read_from(reader)?
        {
            heap.push(HeapEntry { record: next, run: top.run });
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

fn write_u32(buf: &mut [u8], off: usize, value: u32) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(4)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn write_u64(buf: &mut [u8], off: usize, value: u64) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(8)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn write_i64(buf: &mut [u8], off: usize, value: i64) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(8)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn read_u32(buf: &[u8], off: usize) -> io::Result<u32> {
    buf.get(off..off.saturating_add(4))
        .and_then(|s| s.try_into().ok())
        .map(u32::from_le_bytes)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "short u32"))
}

fn read_u64(buf: &[u8], off: usize) -> io::Result<u64> {
    buf.get(off..off.saturating_add(8))
        .and_then(|s| s.try_into().ok())
        .map(u64::from_le_bytes)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "short u64"))
}

fn read_i64(buf: &[u8], off: usize) -> io::Result<i64> {
    buf.get(off..off.saturating_add(8))
        .and_then(|s| s.try_into().ok())
        .map(i64::from_le_bytes)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "short i64"))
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
        loop {
            if !read_exact_or_eof(&mut reader, &mut depth_buf)? {
                break;
            }
            let d = u32::from_le_bytes(depth_buf);
            let Some(rec) = StagedRecord::read_from(&mut reader)? else {
                break;
            };
            if d == target {
                rec.write_to(&mut out)?;
            }
        }
        out.flush()?;
        let mut file = out.into_inner().map_err(|err| err.into_error())?;
        file.seek(SeekFrom::Start(0))?;
        Ok(Some(file))
    }
}
