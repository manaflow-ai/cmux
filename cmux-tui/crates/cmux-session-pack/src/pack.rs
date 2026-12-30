//! Packing a log into a store, from scratch or from where the last pack sealed.

use crate::Result;
use crate::codec::{BlobIndex, Events, encode_segment};
use crate::manifest::{Manifest, Params, SCHEMA, Segment, TURN_RULE, check_name};
use crate::read::par_map;
use crate::store::{
    Id, KIND_BLOBS, KIND_EVENTS, KIND_TABLE, Store, chunk_id, encode_chunk, hex, unhex,
};
use std::fs::File;
use std::io::{Read as _, Seek as _, SeekFrom};

/// Maximum number of input log files kept open simultaneously for `pread` segment verification.
/// Beyond this count, files are opened on demand to stay well under tight `RLIMIT_NOFILE` caps.
const MAX_PINNED_FILES: usize = 32;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

/// What one [`pack`] did.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct PackStats {
    /// The log's size.
    pub raw_bytes: u64,
    /// The size of the session's chunk files.
    pub stored_bytes: u64,
    /// The manifest's size.
    pub manifest_bytes: u64,
    /// Bytes of the log this pack encoded (the rest were only hashed).
    pub encoded_bytes: u64,
    /// Chunk files this pack wrote, and their size.
    pub new_chunks: u64,
    pub new_bytes: u64,
    /// Segments kept from the last pack.
    pub kept_segments: u64,
    /// Blob tables of kept segments this pack read from the store to number its blobs: every
    /// one on a session's first pack in a process, then only the ones sealed since the index
    /// was kept ([`kept_index`]).
    pub tables_read: u64,
}

thread_local! {
    /// The most threads this thread's packs encode on ([`with_encode_workers`]); `None`: every core.
    static ENCODE_WORKERS: std::cell::Cell<Option<usize>> = const { std::cell::Cell::new(None) };
}

/// Runs `f` with every pack it makes on this thread encoding on at most `workers` threads (at
/// least one). With one, the chunks are encoded on this thread itself, so a priority its caller
/// set on it holds for all of them: a thread a pack spawns starts at the process's priority, not
/// its spawner's (macOS `PRIO_DARWIN_THREAD`, Linux per-thread nice).
///
/// acpmux's seals as a chat's log grows run in the background on a lowered thread; each spawned
/// one zstd level-19 worker a core at normal priority, so an idle daemon sat at 100-180% CPU
/// (cmux#85724). A move's export, which a person waits for, keeps every core.
pub fn with_encode_workers<R>(workers: usize, f: impl FnOnce() -> R) -> R {
    struct Restore(Option<usize>);
    impl Drop for Restore {
        fn drop(&mut self) {
            ENCODE_WORKERS.with(|c| c.set(self.0));
        }
    }
    let _restore = Restore(ENCODE_WORKERS.with(|c| c.replace(Some(workers.max(1)))));
    f()
}

/// How many threads a pack on this thread encodes `tasks` chunks on: every core, or the cap
/// [`with_encode_workers`] set, and never more than there are chunks.
pub fn encode_workers(tasks: usize) -> usize {
    let cap = ENCODE_WORKERS
        .with(std::cell::Cell::get)
        .unwrap_or_else(|| std::thread::available_parallelism().map_or(1, usize::from));
    cap.min(tasks).max(1)
}

/// A written chunk: its id, its file's size, and whether this pack wrote it.
type Written = Result<(String, u64, bool)>;

#[cfg(unix)]
fn read_exact_at(
    f: &File,
    path: &std::path::Path,
    mut offset: u64,
    mut dst: &mut [u8],
) -> Result<()> {
    use std::os::unix::fs::FileExt;
    while !dst.is_empty() {
        match f.read_at(dst, offset) {
            Ok(0) => {
                return Err(format!("{}: shorter than when it was measured", path.display()).into());
            }
            Ok(n) => {
                offset = offset.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
                dst = dst.get_mut(n..).unwrap_or_default();
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("{}: {e}", path.display()).into()),
        }
    }
    Ok(())
}

/// Streams `[start, end)` from already-opened `files` directly into a BLAKE3 hasher using a
/// stack buffer (zero multi-MiB heap allocation and zero per-segment `open`/`seek`/`close` on Unix).
fn hash_span(
    paths: &[PathBuf],
    opened: &[File],
    lens: &[u64],
    start: u64,
    end: u64,
) -> Result<[u8; 32]> {
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0u8; 64 << 10];
    let mut base = 0u64;
    for (idx, (path, &len)) in paths.iter().zip(lens).enumerate() {
        let file_end = base.saturating_add(len);
        let (lo, hi) = (start.max(base), end.min(file_end));
        if lo < hi {
            let mut rem = hi.saturating_sub(lo);
            let mut off = lo.saturating_sub(base);
            #[cfg(unix)]
            let pinned = opened.get(idx);
            #[cfg(not(unix))]
            let pinned: Option<&File> = {
                let _ = (idx, opened);
                None
            };
            if let Some(f) = pinned {
                #[cfg(unix)]
                while rem > 0 {
                    let want = usize::try_from(rem).unwrap_or(usize::MAX).min(buf.len());
                    let Some(chunk) = buf.get_mut(..want) else { break };
                    read_exact_at(f, path, off, chunk)?;
                    hasher.update(chunk);
                    let got = u64::try_from(want).unwrap_or(u64::MAX);
                    off = off.saturating_add(got);
                    rem = rem.saturating_sub(got);
                }
                #[cfg(not(unix))]
                let _ = f;
            } else {
                let mut f2 = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
                f2.seek(SeekFrom::Start(off))?;
                while rem > 0 {
                    let want = usize::try_from(rem).unwrap_or(usize::MAX).min(buf.len());
                    let Some(chunk) = buf.get_mut(..want) else { break };
                    f2.read_exact(chunk).map_err(|e| {
                        if e.kind() == std::io::ErrorKind::UnexpectedEof {
                            format!("{}: shorter than when it was measured", path.display())
                        } else {
                            format!("{}: {e}", path.display())
                        }
                    })?;
                    hasher.update(chunk);
                    rem = rem.saturating_sub(u64::try_from(want).unwrap_or(u64::MAX));
                }
            }
        }
        base = file_end;
    }
    Ok(*hasher.finalize().as_bytes())
}

fn read_span(
    paths: &[PathBuf],
    opened: &[File],
    lens: &[u64],
    start: u64,
    end: u64,
) -> Result<Vec<u8>> {
    let span_len = usize::try_from(end.saturating_sub(start))
        .map_err(|_| "segment span exceeds addressable memory")?;
    let mut out = vec![0u8; span_len];
    let mut written = 0usize;
    let mut base = 0u64;
    for (idx, (path, &len)) in paths.iter().zip(lens).enumerate() {
        let file_end = base.saturating_add(len);
        let (lo, hi) = (start.max(base), end.min(file_end));
        if lo < hi {
            let need = usize::try_from(hi.saturating_sub(lo))
                .map_err(|_| "segment slice exceeds addressable memory")?;
            let dst_end = written.saturating_add(need);
            let dst = out.get_mut(written..dst_end).ok_or("segment slice out of bounds")?;
            let off = lo.saturating_sub(base);
            #[cfg(unix)]
            let pinned = opened.get(idx);
            #[cfg(not(unix))]
            let pinned: Option<&File> = {
                let _ = (idx, opened);
                None
            };
            if let Some(f) = pinned {
                #[cfg(unix)]
                read_exact_at(f, path, off, dst)?;
                #[cfg(not(unix))]
                let _ = f;
            } else {
                let mut f2 = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
                f2.seek(SeekFrom::Start(off))?;
                f2.read_exact(dst).map_err(|e| {
                    if e.kind() == std::io::ErrorKind::UnexpectedEof {
                        format!("{}: shorter than when it was measured", path.display())
                    } else {
                        format!("{}: {e}", path.display())
                    }
                })?;
            }
            written = dst_end;
        }
        base = file_end;
    }
    Ok(out)
}

/// Packs the log that is `files` back to back into `store` as session `name`.
///
/// When the store holds a pack of the session with the same `params`, its sealed segments are
/// kept up to the first one the log no longer holds byte for byte, and only the log after them
/// is encoded. `full` packs the whole log again whatever the store holds.
pub fn pack(
    store: &Store,
    name: &str,
    files: &[PathBuf],
    params: &Params,
    full: bool,
) -> Result<(Manifest, PackStats)> {
    check_name(name)?;
    let pin_handles = cfg!(unix) && files.len() <= MAX_PINNED_FILES;
    let mut opened = Vec::with_capacity(if pin_handles { files.len() } else { 0 });
    let mut lens = Vec::with_capacity(files.len());
    for path in files {
        if pin_handles {
            let f = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
            let len = f.metadata().map_err(|e| format!("{}: {e}", path.display()))?.len();
            opened.push(f);
            lens.push(len);
        } else {
            let len =
                std::fs::metadata(path).map_err(|e| format!("{}: {e}", path.display()))?.len();
            lens.push(len);
        }
    }
    let total: u64 = lens.iter().copied().fold(0u64, u64::saturating_add);

    let mut kept: Vec<Segment> = Vec::new();
    if !full
        && let Some(old) = Manifest::load(store, name)?
        && old.params == *params
    {
        // A log is not always only appended to (a retention pass rewrites a closed chat's
        // segments in place), so every kept segment is checked against the log, not just the
        // last. Hashing one is about 4 ms and encoding one about a second; the checks run on
        // every core, so a gigabyte's worth is checked in the time of a few.
        let old_rule = old.turn_rule;
        let mut spans = Vec::new();
        let mut offset = 0u64;
        for s in old.segments.into_iter().take_while(|s| s.sealed) {
            let Some(end) = offset.checked_add(s.raw) else { break };
            if end > total {
                break;
            }
            spans.push((offset, end, s));
            offset = end;
        }
        let same = par_map(&spans, |(start, end, s)| {
            let Ok(want) = unhex(&s.raw_hash) else {
                return Ok(false);
            };
            Ok(hash_span(files, &opened, &lens, *start, *end)? == want)
        })?;
        let n = same.iter().take_while(|ok| **ok).count();
        spans.truncate(n);
        if old_rule < TURN_RULE {
            // Its marks were found by an older rule, which knew only acpmux's records: a
            // segment holding any other line (a Claude Code transcript's) is encoded again to
            // find its turns. Encoding is deterministic, so that writes the same chunks.
            let plain = par_map(&spans, |(_, _, s)| {
                let events = store.get(&unhex(&s.events)?).and_then(Events::decode);
                Ok(s.seq.is_some() && events.is_ok_and(|e| e.seqs.iter().all(Option::is_some)))
            })?;
            spans.truncate(plain.iter().take_while(|ok| **ok).count());
        }
        kept.extend(spans.into_iter().map(|(_, _, s)| s));
    }
    let offset: u64 = kept.iter().map(|s| s.raw).fold(0u64, u64::saturating_add);
    let data = read_span(files, &opened, &lens, offset, total)?;
    encode_after(store, name, kept, &data, params)
}

/// Packs session `name`'s log from line `after` on into `store`, when the store's pack of it
/// (with the same `params`) has sealed segments that end at line `after`: `files` back to back
/// are the log's lines from `after` on, and the sealed segments are kept as they are, unchecked.
/// What a writer that appends calls as its log grows, once a [`pack`] of the same log has
/// checked them: it reads only the new lines, never the log before them. `Ok(None)` when the
/// pack's sealed segments do not end at `after` (none there, other params, or a pack that
/// sealed less or more since): the caller packs with [`pack`].
pub fn pack_after(
    store: &Store,
    name: &str,
    after: u64,
    files: &[PathBuf],
    params: &Params,
) -> Result<Option<(Manifest, PackStats)>> {
    check_name(name)?;
    let Some(old) = Manifest::load(store, name)? else { return Ok(None) };
    // Segments marked by an older turn rule are packed again whole (`pack` does it).
    if old.params != *params || old.turn_rule < TURN_RULE {
        return Ok(None);
    }
    let kept: Vec<Segment> = old.segments.into_iter().take_while(|s| s.sealed).collect();
    if kept.last().map_or(0, |s| s.line.saturating_add(s.lines)) != after || kept.is_empty() {
        return Ok(None);
    }
    let data = read_files_concat(files)?;
    encode_after(store, name, kept, &data, params).map(Some)
}

/// Packs session `name`'s log after its pack's first `keep` sealed segments into `store`: `files`
/// back to back are the log's lines after them, and those segments are kept as they are,
/// unchecked (the caller checked them against the log, or trusts that nothing rewrote it since a
/// pack that did). Unlike [`pack_after`] the pack may hold more sealed segments than `keep`: the
/// ones after are packed again from `files`, so a pack through an earlier line than the pack
/// reaches cuts it back there, as [`pack`] does. A writer that holds the log as records, not as a
/// file, calls it so that a pack costs the lines after the kept segments, not the whole log.
/// `Ok(None)` when the pack has fewer than `keep` sealed segments, none at all, other params or
/// marks of an older turn rule: the caller packs with [`pack`].
pub fn pack_kept(
    store: &Store,
    name: &str,
    keep: usize,
    files: &[PathBuf],
    params: &Params,
) -> Result<Option<(Manifest, PackStats)>> {
    check_name(name)?;
    let Some(old) = Manifest::load(store, name)? else { return Ok(None) };
    if old.params != *params || old.turn_rule < TURN_RULE || keep == 0 {
        return Ok(None);
    }
    let kept: Vec<Segment> = old.segments.into_iter().take_while(|s| s.sealed).take(keep).collect();
    if kept.len() != keep {
        return Ok(None);
    }
    let data = read_files_concat(files)?;
    encode_after(store, name, kept, &data, params).map(Some)
}

fn read_files_concat(files: &[PathBuf]) -> Result<Vec<u8>> {
    if files.len() <= MAX_PINNED_FILES {
        let mut opened = Vec::with_capacity(files.len());
        let mut total = 0usize;
        for path in files {
            let f = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
            if let Ok(meta) = f.metadata()
                && meta.is_file()
                && let Ok(len) = usize::try_from(meta.len())
            {
                total = total.saturating_add(len);
            }
            opened.push(f);
        }
        let mut data = Vec::with_capacity(total);
        for mut f in opened {
            f.read_to_end(&mut data)?;
        }
        return Ok(data);
    }
    let mut data = Vec::new();
    for path in files {
        let mut f = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
        f.read_to_end(&mut data)?;
    }
    Ok(data)
}

/// Encodes `data`, the log after the segments `kept`, into `store` and saves the manifest.
fn encode_after(
    store: &Store,
    name: &str,
    kept: Vec<Segment>,
    data: &[u8],
    params: &Params,
) -> Result<(Manifest, PackStats)> {
    let offset: u64 = kept.iter().map(|s| s.raw).fold(0u64, u64::saturating_add);
    let data_len_u64 = u64::try_from(data.len()).unwrap_or(u64::MAX);
    let total = offset.saturating_add(data_len_u64);
    let with_blobs: Vec<&Segment> = kept.iter().filter(|s| s.blob_chunks.is_some()).collect();
    // The index a pack of this session left, when the kept segments start with the ones it was
    // made from: only the tables sealed since are read (`kept_index`).
    let (mut index, have) = kept_index::take(store.root(), name, &with_blobs);
    let unread = with_blobs.get(have..).unwrap_or_default();
    let tables = par_map(unread, |s| match &s.blob_chunks {
        Some((_, table)) => store.get(&unhex(table)?),
        None => Ok(Vec::new()),
    })?;
    index.reserve(
        unread
            .iter()
            .map(|s| usize::try_from(s.blobs).unwrap_or(0))
            .fold(0usize, usize::saturating_add),
    );
    for (s, table) in unread.iter().zip(&tables) {
        index.add_table(s.blob, table)?;
    }
    let tables_read = u64::try_from(tables.len()).unwrap_or(u64::MAX);
    drop(tables);

    // Cut into segments and encode, in order (a blob's number depends on what came before).
    let mut line_no = kept.last().map_or(0, |s| s.line.saturating_add(s.lines));
    let mut segments = kept.clone();
    let mut tasks: Vec<(u8, Vec<u8>)> = Vec::new();
    let mut owners: Vec<(usize, u8)> = Vec::new();
    let mut lines: Vec<&[u8]> = Vec::new();
    let mut at = 0usize;
    while at < data.len() {
        lines.clear();
        let (start, mut sealed) = (at, false);
        while at < data.len() {
            let Some(tail) = data.get(at..) else { break };
            match memchr::memchr(b'\n', tail).and_then(|p| tail.get(..p)) {
                Some(line) => {
                    lines.push(line);
                    at = at.saturating_add(line.len()).saturating_add(1);
                    if u64::try_from(at.saturating_sub(start)).unwrap_or(u64::MAX)
                        >= params.segment_bytes
                    {
                        sealed = true;
                        break;
                    }
                }
                None => {
                    lines.push(tail);
                    at = data.len();
                }
            }
        }
        let blob = index.next;
        let enc = encode_segment(&lines, line_no, params, &mut index);
        let has_blobs = index.next > blob;
        let seg = segments.len();
        let seg_lines = u64::try_from(lines.len()).unwrap_or(u64::MAX);
        let seg_raw = u64::try_from(at.saturating_sub(start)).unwrap_or(u64::MAX);
        segments.push(Segment {
            line: line_no,
            lines: seg_lines,
            raw: seg_raw,
            raw_hash: blake3::hash(data.get(start..at).ok_or("a segment past the log's end")?)
                .to_hex()
                .to_string(),
            seq: enc.seq,
            blob,
            blobs: index.next.saturating_sub(blob),
            events: String::new(),
            blob_chunks: has_blobs.then(|| (String::new(), String::new())),
            sealed,
            stored: 0,
            marks: enc.marks,
        });
        line_no = line_no.saturating_add(seg_lines);
        tasks.push((KIND_EVENTS, enc.events));
        owners.push((seg, KIND_EVENTS));
        if has_blobs {
            tasks.push((KIND_BLOBS, enc.blobs));
            owners.push((seg, KIND_BLOBS));
            tasks.push((KIND_TABLE, enc.table));
            owners.push((seg, KIND_TABLE));
        }
    }

    // Compress and write the chunks, on every core, or on as many as `with_encode_workers` lets.
    let next = AtomicUsize::new(0);
    let done: Mutex<Vec<Option<Written>>> = Mutex::new((0..tasks.len()).map(|_| None).collect());
    let workers = encode_workers(tasks.len());
    let work = || {
        loop {
            let i = next.fetch_add(1, Ordering::Relaxed);
            let Some((kind, payload)) = tasks.get(i) else { break };
            let one = || -> Written {
                let id = chunk_id(*kind, payload);
                if let Some(existing_len) = store.stored_len_if_present(&id)? {
                    return Ok((hex(&id), existing_len, false));
                }
                let file = encode_chunk(*kind, payload, params.level)?;
                store.put_stored_new(&id, &file)?;
                Ok((hex(&id), u64::try_from(file.len()).unwrap_or(u64::MAX), true))
            };
            let r = one();
            if let Ok(mut d) = done.lock()
                && let Some(slot) = d.get_mut(i)
            {
                *slot = Some(r);
            }
        }
    };
    if workers == 1 {
        // On this thread: a priority its caller set holds for every chunk.
        work();
    } else {
        std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(work);
            }
        });
    }
    let mut stats = PackStats {
        raw_bytes: total,
        encoded_bytes: data_len_u64,
        kept_segments: u64::try_from(kept.len()).unwrap_or(u64::MAX),
        tables_read,
        ..Default::default()
    };
    let done = done.into_inner().map_err(|_| "a pack worker panicked")?;
    for (r, (seg, kind)) in done.into_iter().zip(owners) {
        let (id, len, new) = r.ok_or("a pack worker stopped early")??;
        if new {
            stats.new_chunks = stats.new_chunks.saturating_add(1);
            stats.new_bytes = stats.new_bytes.saturating_add(len);
        }
        let s = segments.get_mut(seg).ok_or("a chunk for no segment")?;
        s.stored = s.stored.saturating_add(len);
        match (kind, &mut s.blob_chunks) {
            (KIND_EVENTS, _) => s.events = id,
            (KIND_BLOBS, Some(b)) => b.0 = id,
            (_, Some(b)) => b.1 = id,
            _ => {}
        }
    }

    let manifest = Manifest {
        schema: SCHEMA.into(),
        name: name.into(),
        lines: line_no,
        raw_bytes: total,
        final_newline: data.last().is_none_or(|b| *b == b'\n'),
        params: params.clone(),
        turn_rule: TURN_RULE,
        segments,
    };
    let manifest_bytes = manifest.save(store)?;
    // Kept as the sealed segments made it: the open tail's blobs are numbered again by the next
    // pack, which encodes the tail again.
    let sealed: Vec<&Segment> = manifest
        .segments
        .iter()
        .take_while(|s| s.sealed)
        .filter(|s| s.blob_chunks.is_some())
        .collect();
    let sealed = kept_index::tables(&sealed);
    index.cut_at(sealed.last().map_or(0, |t| t.first.saturating_add(t.count)));
    kept_index::put(store.root(), name, sealed, index);
    stats.stored_bytes = manifest.stored_bytes();
    stats.manifest_bytes = manifest_bytes;
    Ok((manifest, stats))
}

/// The blob index of each session packed lately in this process, kept from one pack to the next.
///
/// Leo, 2026-12-06: "i have too much cpu too many threads right now we're starved again let's
/// downsize". A pack numbers a segment's blobs from the index of every blob the kept segments
/// hold, and it built that index again on every pack: each kept segment's blob table read from
/// the store, decompressed and put in a map. A daemon packs a growing chat each time its log
/// passes another 4 MiB, so the chat's 4 MiB seal read the whole history's tables: on a heavy
/// daemon host a 9.6 GB chat's 2,230 tables and 518,699 blobs, the `acpmux-pack-grow` thread
/// busy for the whole of a 30 s sample in `HashMap::insert`. Its cost was the chat's length; with
/// the index kept it is the 4 MiB that filled.
///
/// An entry is the index as the session's sealed segments made it, with the tables it was made
/// from (each one's first blob, count and chunk id: a table's id is its content's hash, so the
/// same ids are the same blobs). A pack takes it when its kept segments' tables start with those
/// and reads only the rest; when the kept ones are fewer (a pack cut back to an earlier line) it
/// drops the blobs numbered after them; anything else (other ids: a log rewritten, a pack made by
/// another process) reads every table, as before. The pack that took it puts it back, so two
/// packs of one session never share one. At most [`MAX_BLOBS`] blobs are kept (about 40 bytes a
/// blob, 80 MB) over at most [`MAX_SESSIONS`] sessions, the least recently packed going first.
///
/// Leo, 2026-12-10: his computer is too slow. The cap was 8 sessions. A daemon that sealed 14
/// growing chats in an hour (1.7M blobs, under [`MAX_BLOBS`]), packed in turn, found each one's
/// index evicted by the 8 packed since and read every table again: `acpmux-pack-grow` busy for
/// the whole of a 5 s sample in `HashMap::insert` under `encode_after`, a core each round. The
/// bound that matters is the memory, [`MAX_BLOBS`]; the session cap only bounds the list's scan,
/// so it is far above the chats a daemon packs at once.
pub(crate) mod kept_index {
    use super::{BlobIndex, Segment};
    use std::path::{Path, PathBuf};
    use std::sync::Mutex;

    const MAX_SESSIONS: usize = 256;
    const MAX_BLOBS: usize = 2_000_000;

    /// One kept segment's blob table.
    #[derive(Clone, Debug, PartialEq, Eq)]
    pub struct Table {
        pub first: u64,
        pub count: u64,
        id: String,
    }

    /// The blob tables of `segments` (those that have one), in order.
    pub fn tables(segments: &[&Segment]) -> Vec<Table> {
        segments
            .iter()
            .filter_map(|s| {
                let (_, id) = s.blob_chunks.as_ref()?;
                Some(Table { first: s.blob, count: s.blobs, id: id.clone() })
            })
            .collect()
    }

    struct Entry {
        root: PathBuf,
        name: String,
        tables: Vec<Table>,
        index: BlobIndex,
    }

    static KEPT: Mutex<std::collections::VecDeque<Entry>> =
        Mutex::new(std::collections::VecDeque::new());

    fn table_matches_seg(t: &Table, s: &Segment) -> bool {
        t.first == s.blob
            && t.count == s.blobs
            && s.blob_chunks.as_ref().is_some_and(|(_, id)| *id == t.id)
    }

    /// The kept index of session `name` in the store at `root` and how many of `segments` (the
    /// kept segments with blobs, in order) it holds; an empty index and 0 when none fits.
    pub fn take(root: &Path, name: &str, segments: &[&Segment]) -> (BlobIndex, usize) {
        let entry = {
            let mut kept = KEPT.lock().unwrap_or_else(|e| e.into_inner());
            match kept
                .iter()
                .position(|e| e.name == name && e.root == root)
                .and_then(|at| kept.remove(at))
            {
                Some(entry) => entry,
                None => return (BlobIndex::default(), 0),
            }
        };
        let Entry { tables: made_from, mut index, .. } = entry;
        if segments.len() >= made_from.len()
            && made_from.iter().zip(segments).all(|(t, s)| table_matches_seg(t, s))
        {
            return (index, made_from.len());
        }
        if made_from.len() >= segments.len()
            && segments.iter().zip(&made_from).all(|(s, t)| table_matches_seg(t, s))
        {
            index.cut_at(segments.last().map_or(0, |s| s.blob.saturating_add(s.blobs)));
            return (index, segments.len());
        }
        (BlobIndex::default(), 0)
    }

    /// Keeps `index`, made from `tables`, for the next pack of session `name` at `root`.
    pub fn put(root: &Path, name: &str, tables: Vec<Table>, index: BlobIndex) {
        if index.is_empty() || index.len() > MAX_BLOBS {
            return;
        }
        let mut kept = KEPT.lock().unwrap_or_else(|e| e.into_inner());
        kept.retain(|e| !(e.name == name && e.root == root));
        kept.push_back(Entry { root: root.to_path_buf(), name: name.to_owned(), tables, index });
        while kept.len() > MAX_SESSIONS
            || kept.iter().map(|e| e.index.len()).sum::<usize>() > MAX_BLOBS
        {
            kept.pop_front();
        }
    }
}

/// Checks a pack's sealed segments against the log's lines as they are made: each segment's
/// BLAKE3 of its `raw` bytes against its `raw_hash`, in order, nothing written anywhere. The
/// first that differs stops the lines ([`std::io::Write`] fails, `diverged` set).
pub struct SegmentCheck {
    want: Vec<(u64, Option<Id>)>,
    at: usize,
    filled: u64,
    hasher: blake3::Hasher,
    diverged: bool,
}

impl SegmentCheck {
    /// A check of `segments`, the first of a pack and in order, against lines from the log's start.
    pub fn new(segments: &[&Segment]) -> Self {
        Self {
            want: segments.iter().map(|s| (s.raw, unhex(&s.raw_hash).ok())).collect(),
            at: 0,
            filled: 0,
            hasher: blake3::Hasher::new(),
            diverged: false,
        }
    }

    /// How many segments, from the first, the lines held byte for byte.
    pub fn matched(&self) -> usize {
        self.at
    }

    /// Whether a segment differed (the write that failed was this check, not the lines).
    pub fn diverged(&self) -> bool {
        self.diverged
    }

    fn diverge(&mut self) -> std::io::Error {
        self.diverged = true;
        std::io::Error::other("the log no longer holds the pack's segment")
    }
}

impl std::io::Write for SegmentCheck {
    fn write(&mut self, mut buf: &[u8]) -> std::io::Result<usize> {
        if self.diverged {
            return Err(std::io::Error::other("the log no longer holds the pack's segment"));
        }
        let len = buf.len();
        while !buf.is_empty() {
            let Some(&(raw, _)) = self.want.get(self.at) else { return Err(self.diverge()) };
            let room = usize::try_from(raw.saturating_sub(self.filled)).unwrap_or(usize::MAX);
            let (now, rest) = buf.split_at(room.min(buf.len()));
            self.hasher.update(now);
            self.filled = self.filled.saturating_add(u64::try_from(now.len()).unwrap_or(u64::MAX));
            buf = rest;
            if self.filled >= raw {
                let hash = self.hasher.finalize();
                if self.want.get(self.at).is_none_or(|(_, want)| *want != Some(*hash.as_bytes())) {
                    return Err(self.diverge());
                }
                self.at = self.at.saturating_add(1);
                self.filled = 0;
                self.hasher.reset();
            }
        }
        Ok(len)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
