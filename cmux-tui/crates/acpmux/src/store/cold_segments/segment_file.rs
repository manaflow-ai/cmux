//! Reading a segment by path, local or cold: [`open_segment`] and [`ColdFile`], which decodes a
//! cold archive's chunks as reads reach them (split out of `cold_segments.rs`, which writes and
//! commits the archives).

use super::*;
use std::io::{Seek, SeekFrom};

/// A segment's file, local or cold.
pub(crate) enum SegmentFile {
    Local(File),
    Cold(Box<ColdFile>),
}

impl SegmentFile {
    /// The local file, for the readers that key a copy on its inode (`Stamp::of`).
    pub(crate) fn local(&self) -> Option<&File> {
        match self {
            Self::Local(file) => Some(file),
            Self::Cold(_) => None,
        }
    }

    /// The segment's length in raw bytes.
    pub(crate) fn len(&self) -> std::io::Result<u64> {
        match self {
            Self::Local(file) => Ok(file.metadata()?.len()),
            Self::Cold(cold) => Ok(cold.index.raw_len),
        }
    }

    /// The file's metadata: the archive's for a cold segment (its identity, never its length).
    pub(crate) fn metadata(&self) -> std::io::Result<std::fs::Metadata> {
        match self {
            Self::Local(file) => file.metadata(),
            Self::Cold(cold) => cold.file.metadata(),
        }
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
pub(crate) fn open_segment(path: &Path) -> Result<SegmentFile> {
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
pub(crate) struct ColdFile {
    file: File,
    path: PathBuf,
    index: Index,
    pos: u64,
    /// The last two chunks decoded, `(chunk, bytes)`: a backwards block read that spans two
    /// chunks decodes each once.
    held: [Option<(usize, Vec<u8>)>; 2],
    next: usize,
}

impl ColdFile {
    fn open(path: &Path) -> Result<Self> {
        let (session, index) = session_and_index(path)
            .ok_or_else(|| anyhow::anyhow!("{} is not a cold segment", path.display()))?;
        let index = read_index(session, index)?;
        let file = crate::config::private_state_file(path)
            .with_context(|| format!("open cold segment {}", path.display()))?;
        Ok(Self { file, path: path.to_owned(), index, pos: 0, held: [None, None], next: 0 })
    }

    /// `log_line::offset_of_seq` from the index: the chunks' first seqs name the one chunk the
    /// offset is in, and only that one is decoded.
    pub(crate) fn offset_of_seq(&mut self, before: u64) -> Result<u64> {
        let chunks = self.index.chunks.clone();
        if chunks.iter().any(|c| c[4] == 0) {
            return log_line::offset_of_seq(self, before);
        }
        // The first chunk that starts at or past `before`: the offset is in the one before it.
        let next = chunks.partition_point(|c| c[4] < before);
        let Some(i) = next.checked_sub(1) else { return Ok(0) };
        let Some(&[start, ..]) = chunks.get(i) else { return Ok(0) };
        let fallback = chunks.get(next).map_or(self.index.raw_len, |c| c[0]);
        let bytes = self.chunk(i)?;
        let mut off = 0usize;
        for line in bytes.split_inclusive(|b| *b == b'\n') {
            if record_seq(line).is_some_and(|seq| seq >= before) {
                return Ok(start + off as u64);
            }
            off += line.len();
        }
        Ok(fallback)
    }

    /// Its index: what names its bytes (`kind_index::Stamp::cold`).
    pub(crate) fn index(&self) -> &Index {
        &self.index
    }

    /// The segment's first seq, from its index: nothing decoded.
    pub(crate) fn first_seq(&self) -> Option<u64> {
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
                let raw = decode_chunk(&mut self.file, &chunk).map_err(|e| damaged(&e))?;
                let slot = self.next;
                self.next = (self.next + 1) % 2;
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
/// Prompts with images inline run to megabytes: 3.7 MB the longest of a coordinator chat's
/// 8.6M records (2026-12-09), 1 in 8 of its segments holding a line past 1.4 MB.
pub(super) const LINE_MAX: u64 = 64 << 20;

/// The most bytes one chunk's frame may name: a chunk holds about [`CHUNK_RAW`] raw bytes cut at a
/// line end, or one line of at most [`LINE_MAX`], and zstd never grows data by more than a small
/// fraction. It was `4 * CHUNK_RAW + 1 MiB` (1.5 MiB): a segment with one longer line wrote an
/// archive that failed its own read-back, so the segment never went cold, and the budget pass,
/// which moves a chat's oldest segments first, stopped at it on every pass: a 10.6 GB chat against
/// a 256 MiB budget with 28 of its 1,176 segments compressed.
pub(super) const CHUNK_MAX: u64 = 4 * CHUNK_RAW as u64 + LINE_MAX + (1 << 20);

/// One chunk's raw bytes, its frame's checksum and length checked. A length the index names past
/// [`CHUNK_MAX`] or past the archive's end is damage, never an allocation (#43562 review F4).
pub(super) fn decode_chunk(file: &mut File, chunk: &[u64; 5]) -> std::io::Result<Vec<u8>> {
    let [_, raw_len, comp_off, comp_len, _] = *chunk;
    let file_len = file.metadata()?.len();
    if comp_len > CHUNK_MAX
        || raw_len > CHUNK_MAX
        || comp_off.checked_add(comp_len).is_none_or(|end| end > file_len)
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!(
                "the index names {comp_len} bytes at {comp_off} ({raw_len} raw) in a {file_len}-byte archive"
            ),
        ));
    }
    #[cfg(test)]
    DECODED.with(|n| n.set(n.get() + raw_len));
    let mut comp = vec![0u8; comp_len as usize];
    file.seek(SeekFrom::Start(comp_off))?;
    file.read_exact(&mut comp)?;
    // Decoded no further than the index's length and one byte, so a frame that expands past it
    // is an error, never a buffer of its size (#43562 review F5).
    let mut raw = Vec::with_capacity(raw_len as usize);
    zstd::stream::Decoder::new(comp.as_slice())?.take(raw_len + 1).read_to_end(&mut raw)?;
    if raw.len() as u64 != raw_len {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("{} bytes where the index says {raw_len}", raw.len()),
        ));
    }
    Ok(raw)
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
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for ColdFile {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        let to = match pos {
            SeekFrom::Start(n) => i128::from(n),
            SeekFrom::End(d) => i128::from(self.index.raw_len) + i128::from(d),
            SeekFrom::Current(d) => i128::from(self.pos) + i128::from(d),
        };
        if to < 0 {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "seek before 0"));
        }
        self.pos = u64::try_from(to).unwrap_or(u64::MAX);
        Ok(self.pos)
    }
}
