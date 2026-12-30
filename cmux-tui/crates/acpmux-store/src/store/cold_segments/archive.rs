//! Cold-segment archive writing and warming (child of `store/cold_segments.rs`).

use super::*;

/// Writes segment `src`'s archive under a temporary name in `dir`, decodes it back from the disk
/// and checks it, and syncs it. On an error nothing is left (unless a test crashed it).
pub(super) fn write_archive(
    src: &Path,
    dst: &Path,
    level: i32,
    tag: &str,
) -> Result<(PathBuf, Index, u64, (u64, u64))> {
    let started = std::time::Instant::now();
    let source = crate::config::private_state_file(src)?;
    let meta = source.metadata()?;
    let (len, file) = (meta.len(), file_of(&meta));
    let tmp = tmp_of(dst, tag);
    // Tests only: an injected crash keeps the temporary archive.
    #[cfg_attr(not(test), allow(unused_mut))]
    let mut crashed = false;
    let written = (|| -> Result<Index> {
        let mut reader = BufReader::with_capacity(256 * 1024, (&source).take(len));
        let mut out = Out {
            file: open_private_append(&tmp)?,
            #[cfg(any(test, feature = "test-support"))]
            left: DISK_FULL_AFTER.with(std::cell::Cell::get),
        };
        let mut hash = Sha256::new();
        let (mut chunks, mut raw_off, mut comp_off) = (Vec::new(), 0u64, 0u64);
        let mut encoder = ChunkEncoder::new(level)?;
        let mut chunk = Vec::with_capacity(CHUNK_RAW + 64 * 1024);
        let mut line = Vec::new();
        let mut first: Option<u64> = None;
        let mut flush =
            |chunk: &mut Vec<u8>, first: &mut Option<u64>, out: &mut Out| -> Result<()> {
                if chunk.is_empty() {
                    return Ok(());
                }
                let comp = encoder.encode(chunk)?;
                out.write_all(comp)?;
                chunks.push([
                    raw_off,
                    chunk.len() as u64,
                    comp_off,
                    comp.len() as u64,
                    first.unwrap_or(0),
                ]);
                raw_off = raw_off.saturating_add(u64::try_from(chunk.len()).unwrap_or(u64::MAX));
                comp_off = comp_off.saturating_add(u64::try_from(comp.len()).unwrap_or(u64::MAX));
                chunk.clear();
                *first = None;
                Ok(())
            };
        loop {
            line.clear();
            if reader.read_until(b'\n', &mut line)? == 0 {
                break;
            }
            hash.update(&line);
            anyhow::ensure!(
                line.len() as u64 <= segment_file::LINE_MAX,
                "{} holds a {}-byte line, past the {} a cold segment takes",
                src.display(),
                line.len(),
                segment_file::LINE_MAX
            );
            // A line that would carry the chunk past `CHUNK_RAW` starts the next one, so a long
            // line is a chunk on its own and every chunk's first seq is a line's.
            if !chunk.is_empty() && chunk.len().saturating_add(line.len()) > CHUNK_RAW {
                flush(&mut chunk, &mut first, &mut out)?;
            }
            if first.is_none() {
                first = record_seq(&line);
            }
            // A line longer than a chunk may hold goes in pieces of at most [`CHUNK_PIECE`]. Whole,
            // its chunk passed `CHUNK_MAX`, never read back, and its segment, the oldest still hot,
            // stopped every later one going cold (2026-12-09: a 1.6 MB line in segment 30 of
            // a coordinator chat; 28 of its 1,151 segments cold). A chunk that
            // starts inside a line names no first seq (0), so `offset_of_seq` scans its segment.
            let mut rest = line.as_slice();
            while chunk.len().saturating_add(rest.len()) > CHUNK_PIECE {
                let (head, tail) = rest.split_at(CHUNK_PIECE.saturating_sub(chunk.len()));
                chunk.extend_from_slice(head);
                rest = tail;
                flush(&mut chunk, &mut first, &mut out)?;
                first = Some(0);
            }
            chunk.extend_from_slice(rest);
            if chunk.len() >= CHUNK_RAW {
                flush(&mut chunk, &mut first, &mut out)?;
            }
        }
        flush(&mut chunk, &mut first, &mut out)?;
        anyhow::ensure!(raw_off == len, "{} got shorter while it was read", src.display());
        let doc = Index {
            schema: SCHEMA.into(),
            raw_len: raw_off,
            comp_len: comp_off,
            sha256: hex(&hash.finalize()),
            level,
            compress_ms: u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
            chunks,
        };
        out.flush()?;
        drop(out);
        #[cfg(any(test, feature = "test-support"))]
        if crash_after(Step::Written) {
            crashed = true;
            return Err(Crash.into());
        }
        #[cfg(any(test, feature = "test-support"))]
        if FLIP_BEFORE_CHECK.with(std::cell::Cell::get) {
            let mut bytes = std::fs::read(&tmp)?;
            let at = bytes.len() / 2;
            if let Some(byte) = bytes.get_mut(at) {
                *byte ^= 0x5a;
            }
            crate::home_fs::write(&tmp, &bytes)?;
        }
        // Every chunk decoded back from the disk and checked before anything is in place.
        archive_holds(&tmp, &doc)
            .context(ReadBack)
            .with_context(|| format!("the archive of {} does not read back", src.display()))?;
        let synced = crate::config::private_state_file(&tmp)?;
        synced.sync_all().map_err(SyncFailed)?;
        drop_cache_of(&synced);
        Ok(doc)
    })();
    drop_cache_of(&source);
    match written {
        Ok(doc) => Ok((tmp, doc, len, file)),
        Err(e) => {
            if !crashed {
                let _ = crate::home_fs::remove_file(&tmp);
            }
            Err(e)
        }
    }
}

pub(super) fn drop_cache_of(file: &File) {
    compact::drop_cache(file);
}

/// Decodes cold segment `index` of `session` into a temporary file beside its index, checks it
/// against the index's length and SHA-256, and syncs it. On an error nothing is left (unless a
/// test crashed it). The temporary name holds `.cold.idx` and `.tmp-`, so a settle removes it.
pub(super) fn write_warm(session: &Path, index: u32, tag: &str) -> Result<(PathBuf, Index)> {
    let doc = read_index(session, index)?;
    let zst = zst_path(session, index);
    let tmp = tmp_of(&session.join("events").join(format!("{index:06}{IDX_SUFFIX}.warm")), tag);
    #[cfg_attr(not(test), allow(unused_mut))]
    let mut crashed = false;
    let written = (|| -> Result<()> {
        let mut archive = crate::config::private_state_file(&zst)
            .with_context(|| format!("open cold segment {}", zst.display()))?;
        let mut out = Out {
            file: open_private_append(&tmp)?,
            #[cfg(any(test, feature = "test-support"))]
            left: DISK_FULL_AFTER.with(std::cell::Cell::get),
        };
        let (mut decoder, mut bytes) =
            (ChunkDecoder::new(&archive)?, Vec::with_capacity(CHUNK_RAW));
        let mut hash = Sha256::new();
        let mut raw = 0u64;
        for (i, chunk) in doc.chunks.iter().enumerate() {
            anyhow::ensure!(
                chunk[0] == raw,
                "chunk {i} starts at {} where {raw} was due",
                chunk[0]
            );
            decoder.decode_into(&mut archive, chunk, &mut bytes).with_context(|| {
                format!("cold segment {} is damaged at chunk {i}", zst.display())
            })?;
            hash.update(&bytes);
            raw = raw.saturating_add(u64::try_from(bytes.len()).unwrap_or(u64::MAX));
            out.write_all(&bytes)?;
        }
        out.flush()?;
        drop(out);
        drop_cache_of(&archive);
        #[cfg(any(test, feature = "test-support"))]
        if crash_after(Step::WarmWritten) {
            crashed = true;
            return Err(Crash.into());
        }
        anyhow::ensure!(
            raw == doc.raw_len && hex(&hash.finalize()) == doc.sha256,
            "cold segment {} does not decode to its segment's bytes",
            zst.display()
        );
        let synced = crate::config::private_state_file(&tmp)?;
        anyhow::ensure!(synced.metadata()?.len() == raw, "{} was cut short", tmp.display());
        synced.sync_all().map_err(SyncFailed)?;
        drop_cache_of(&synced);
        Ok(())
    })();
    match written {
        Ok(()) => Ok((tmp, doc)),
        Err(e) => {
            if !crashed {
                let _ = crate::home_fs::remove_file(&tmp);
            }
            Err(e)
        }
    }
}
