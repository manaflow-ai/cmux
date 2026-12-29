//! Per-segment turn-to-byte-offset index for the NDJSON event log (`events/NNNNNN.ndjson`).
//!
//! Each segment gets a compact fixed-width binary sidecar `<session>/turn-index/NNNNNN.tidx`
//! recording `(seq, byte_offset)` for every turn-opening prompt (`dir == "mux"`,
//! `kind == "user_message"`, not `steer: true`).
//!
//! Why: jumping to an older turn (a rail click, a bounded turn window read, or a forward/backward
//! seek inside an 8 MiB segment) previously scanned lines or binary-searched the whole segment
//! with 7x 16-64 KiB probes. At 24 bytes per turn, a 10,000-turn chat's index is ~240 KiB total:
//! finding any turn's exact byte offset in its segment is O(1) over the index, and seeking into
//! the segment reads only that turn's bytes.
//!
//! Safety: the header seals the segment file's `(dev, ino, born_ns)` and covered byte length,
//! matching `store/kind_index.rs` (`Stamp`). A segment replaced by compaction or truncated by
//! repair mismatches its stamp and is indexed again; a torn or corrupt `.tidx` fails its seal or
//! per-entry check and falls back to scanning the segment. Writes use `write_atomic` and never
//! recreate a deleted chat's folder.

use super::kind_index::{Stamp, fnv};
use super::log_line::{Needle, parse_line_head, parse_record, record_seq};
use std::borrow::Cow;
use std::sync::LazyLock;

static USER_MESSAGE_NEEDLE: LazyLock<Needle> = LazyLock::new(|| Needle::new(b"\"user_message\""));
use super::*;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};

/// The folder of a chat's turn-offset indexes, beside its `events`.
pub const DIR: &str = "turn-index";

const MAGIC: [u8; 8] = *b"CMUXTIX1";
const HEADER_LEN: usize = 64;
const ENTRY_LEN: usize = 24;

/// A read that scanned at least this many bytes of a segment past its saved `.tidx` persists the
/// updated index; a filled segment persists immediately on rotation (`segment_writer.rs`).
const PERSIST_AFTER: u64 = 64 * 1024;

/// Maximum segments kept in the in-memory cache across all chats.
const MAX_CACHED_SEGMENTS: usize = 4096;

/// One turn-opening prompt's location in the old NDJSON event log (`events/NNNNNN.ndjson`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnOffset {
    /// The `seq` of the non-steer `user_message` record that opened the turn.
    pub seq: u64,
    /// The segment number (`events/{segment:06}.ndjson`).
    pub segment: u32,
    /// Exact byte offset of that record's line start in the segment file.
    pub offset: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct TurnEntry {
    pub(super) seq: u64,
    pub(super) offset: u64,
}

#[derive(Debug, Clone)]
struct CachedSegment {
    stamp: Stamp,
    covered: u64,
    persisted: bool,
    entries: Vec<TurnEntry>,
}

/// Bounded in-memory cache of per-segment turn offsets, keyed by `(session_id, segment_index)`.
#[derive(Default)]
pub struct TurnIndexCache {
    map: Mutex<HashMap<(String, u32), CachedSegment>>,
    #[cfg(any(test, feature = "test-support"))]
    pub segment_scans: std::sync::atomic::AtomicU64,
    #[cfg(any(test, feature = "test-support"))]
    pub disk_hits: std::sync::atomic::AtomicU64,
    #[cfg(any(test, feature = "test-support"))]
    pub mem_hits: std::sync::atomic::AtomicU64,
}

impl TurnIndexCache {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<(String, u32), CachedSegment>> {
        self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Drops all cached turn-offset indexes for chat `id` (called on delete).
    pub fn forget(&self, id: &str) {
        self.lock().retain(|(chat, _), _| chat != id);
    }

    fn get(&self, id: &str, segment: u32) -> Option<CachedSegment> {
        self.lock().get(&(id.to_owned(), segment)).cloned()
    }

    fn put(&self, id: &str, segment: u32, entry: CachedSegment) {
        let mut map = self.lock();
        let key = (id.to_owned(), segment);
        if map.len() >= MAX_CACHED_SEGMENTS && !map.contains_key(&key) {
            map.clear();
        }
        map.insert(key, entry);
    }
}

/// Byte range `[lo, hi]` inside a segment narrowed by its turn index for a seq seek.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SeekHint {
    /// Exact byte offset of a turn boundary matching the target seq (0 probes needed).
    Exact(u64),
    /// Narrowed `[lo, hi]` byte range containing the target seq (`lo <= hi`).
    Range(u64, u64),
}

fn header_seal(id: (u64, u64, u64), covered: u64, count: u64) -> u64 {
    let mut bytes = [0u8; 56];
    if let Some(dst) = bytes.get_mut(0..8) {
        dst.copy_from_slice(&MAGIC);
    }
    if let Some(dst) = bytes.get_mut(8..16) {
        dst.copy_from_slice(&id.0.to_le_bytes());
    }
    if let Some(dst) = bytes.get_mut(16..24) {
        dst.copy_from_slice(&id.1.to_le_bytes());
    }
    if let Some(dst) = bytes.get_mut(24..32) {
        dst.copy_from_slice(&id.2.to_le_bytes());
    }
    if let Some(dst) = bytes.get_mut(32..40) {
        dst.copy_from_slice(&covered.to_le_bytes());
    }
    if let Some(dst) = bytes.get_mut(40..48) {
        dst.copy_from_slice(&count.to_le_bytes());
    }
    fnv(bytes.into_iter())
}

fn entry_check(seq: u64, offset: u64) -> u64 {
    let mut bytes = [0u8; 16];
    if let Some(dst) = bytes.get_mut(0..8) {
        dst.copy_from_slice(&seq.to_le_bytes());
    }
    if let Some(dst) = bytes.get_mut(8..16) {
        dst.copy_from_slice(&offset.to_le_bytes());
    }
    fnv(bytes.into_iter())
}

fn read_u64_le(bytes: &[u8], at: usize) -> Option<u64> {
    let slice = bytes.get(at..at.saturating_add(8))?;
    let arr: [u8; 8] = slice.try_into().ok()?;
    Some(u64::from_le_bytes(arr))
}

fn encode_index(stamp: &Stamp, covered: u64, entries: &[TurnEntry]) -> Vec<u8> {
    let count = u64::try_from(entries.len()).unwrap_or(u64::MAX);
    let mut out =
        Vec::with_capacity(HEADER_LEN.saturating_add(entries.len().saturating_mul(ENTRY_LEN)));
    out.extend_from_slice(&MAGIC);
    out.extend_from_slice(&stamp.id.0.to_le_bytes());
    out.extend_from_slice(&stamp.id.1.to_le_bytes());
    out.extend_from_slice(&stamp.id.2.to_le_bytes());
    out.extend_from_slice(&covered.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&0u64.to_le_bytes());
    out.extend_from_slice(&header_seal(stamp.id, covered, count).to_le_bytes());
    for entry in entries {
        out.extend_from_slice(&entry.seq.to_le_bytes());
        out.extend_from_slice(&entry.offset.to_le_bytes());
        out.extend_from_slice(&entry_check(entry.seq, entry.offset).to_le_bytes());
    }
    out
}

fn decode_index(bytes: &[u8], stamp: &Stamp) -> Option<(u64, Vec<TurnEntry>)> {
    if bytes.len() < HEADER_LEN || bytes.get(0..8) != Some(&MAGIC[..]) {
        return None;
    }
    let dev = read_u64_le(bytes, 8)?;
    let ino = read_u64_le(bytes, 16)?;
    let born_ns = read_u64_le(bytes, 24)?;
    let covered = read_u64_le(bytes, 32)?;
    let count = read_u64_le(bytes, 40)?;
    let reserved = read_u64_le(bytes, 48)?;
    let seal = read_u64_le(bytes, 56)?;
    if reserved != 0 || seal != header_seal((dev, ino, born_ns), covered, count) {
        return None;
    }
    if stamp.id.2 == 0
        || born_ns == 0
        || !stamp.matches_file_id((dev, ino, born_ns))
        || covered > stamp.len
    {
        return None;
    }
    let count_usize = usize::try_from(count).ok()?;
    let need = HEADER_LEN.checked_add(count_usize.checked_mul(ENTRY_LEN)?)?;
    if bytes.len() != need {
        return None;
    }
    let mut entries = Vec::with_capacity(count_usize);
    let mut prev: Option<TurnEntry> = None;
    let body = bytes.get(HEADER_LEN..)?;
    for chunk in body.chunks_exact(ENTRY_LEN) {
        let seq = read_u64_le(chunk, 0)?;
        let offset = read_u64_le(chunk, 8)?;
        let check = read_u64_le(chunk, 16)?;
        if check != entry_check(seq, offset) || offset >= covered {
            return None;
        }
        if let Some(p) = prev
            && (seq <= p.seq || offset <= p.offset)
        {
            return None;
        }
        let entry = TurnEntry { seq, offset };
        prev = Some(entry);
        entries.push(entry);
    }
    Some((covered, entries))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TurnPromptLine<'a> {
    seq: u64,
    #[serde(rename = "at")]
    _at: u64,
    #[serde(borrow)]
    dir: Cow<'a, str>,
    #[serde(borrow)]
    kind: Cow<'a, str>,
    msg: TurnPromptMsg,
    #[serde(default, rename = "hostSeq")]
    _host_seq: Option<u64>,
}

/// Map-only `msg` extractor so array-shaped `msg` (e.g. `msg: [true]`) falls back to
/// `EventRecord` instead of matching positional struct fields.
struct TurnPromptMsg {
    steer: Option<bool>,
}

impl<'de> serde::Deserialize<'de> for TurnPromptMsg {
    fn deserialize<D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> std::result::Result<Self, D::Error> {
        struct PromptMsgVisitor;
        impl<'de> serde::de::Visitor<'de> for PromptMsgVisitor {
            type Value = TurnPromptMsg;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a user_message msg object")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> std::result::Result<Self::Value, A::Error> {
                let mut steer = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "steer" {
                        steer = map.next_value::<Option<bool>>()?;
                    } else {
                        let _ = map.next_value::<serde::de::IgnoredAny>()?;
                    }
                }
                Ok(TurnPromptMsg { steer })
            }
        }
        deserializer.deserialize_map(PromptMsgVisitor)
    }
}

/// Returns `Some(seq)` when raw NDJSON `line` is a turn-opening prompt (`dir == "mux"`,
/// `kind == "user_message"`, and `msg.steer != true`), skipping >99% of non-prompt lines without
/// JSON parsing.
pub(super) fn turn_opener_seq(line: &[u8]) -> Option<u64> {
    let trimmed = line.strip_suffix(b"\n").unwrap_or(line);
    let trimmed = trimmed.strip_suffix(b"\r").unwrap_or(trimmed);
    if trimmed.is_empty() {
        return None;
    }
    match parse_line_head(trimmed) {
        Some((_, dir, kind)) => {
            if dir != b"mux" || kind != b"user_message" {
                return None;
            }
        }
        // Non-standard field ordering: only parse if it could plausibly be a user_message.
        None => {
            if !USER_MESSAGE_NEEDLE.in_line(trimmed) {
                return None;
            }
        }
    }
    if let Ok(parsed) = serde_json::from_slice::<TurnPromptLine<'_>>(trimmed) {
        if parsed.dir != "mux" || parsed.kind != "user_message" {
            return None;
        }
        if parsed.msg.steer == Some(true) {
            return None;
        }
        return Some(parsed.seq);
    }
    let rec = parse_record(trimmed).ok()?;
    if rec.dir != "mux" || rec.kind != "user_message" {
        return None;
    }
    if rec.msg.get("steer") == Some(&Value::Bool(true)) {
        return None;
    }
    Some(rec.seq)
}

/// Scans `file` sequentially from byte offset `from` up to `limit`, appending every turn-opening
/// `(seq, byte_offset)` into `entries`. Returns the new covered byte offset (always on a line
/// boundary, ignoring any torn trailing line without `\n`).
fn scan_turn_entries<F: Read + Seek + ?Sized>(
    file: &mut F,
    from: u64,
    limit: u64,
    entries: &mut Vec<TurnEntry>,
) -> Result<u64> {
    if from >= limit {
        return Ok(from);
    }
    file.seek(SeekFrom::Start(from))?;
    let mut reader = BufReader::with_capacity(256 * 1024, file.take(limit.saturating_sub(from)));
    let mut line = Vec::new();
    let mut pos = from;
    loop {
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            break;
        }
        let mut consumed = 0usize;
        if line.is_empty() {
            while let Some(rest) = buf.get(consumed..).filter(|r| !r.is_empty()) {
                let Some(nl) = memchr::memchr(b'\n', rest) else {
                    line.extend_from_slice(rest);
                    consumed = buf.len();
                    break;
                };
                let line_len = nl.saturating_add(1);
                let slice = rest.get(..line_len).unwrap_or_default();
                if let Some(seq) = turn_opener_seq(slice) {
                    let push = entries.last().is_none_or(|p| seq > p.seq && pos > p.offset);
                    if push {
                        entries.push(TurnEntry { seq, offset: pos });
                    }
                }
                pos = pos.saturating_add(u64::try_from(line_len).unwrap_or(u64::MAX));
                consumed = consumed.saturating_add(line_len);
            }
            reader.consume(consumed);
            continue;
        }
        if let Some(nl) = memchr::memchr(b'\n', buf) {
            let take = nl.saturating_add(1);
            line.extend_from_slice(buf.get(..take).unwrap_or_default());
            reader.consume(take);
            if let Some(seq) = turn_opener_seq(&line) {
                let push = entries.last().is_none_or(|p| seq > p.seq && pos > p.offset);
                if push {
                    entries.push(TurnEntry { seq, offset: pos });
                }
            }
            pos = pos.saturating_add(u64::try_from(line.len()).unwrap_or(u64::MAX));
            line.clear();
        } else {
            line.extend_from_slice(buf);
            let n = buf.len();
            reader.consume(n);
        }
    }
    Ok(pos)
}

/// Computes a [`SeekHint`] for forward seeking (`seq >= from`) or backward seeking
/// (`seq < before`) from sorted `entries` covering bytes `0..covered`.
fn hint_for_seq(entries: &[TurnEntry], target: u64) -> Option<SeekHint> {
    if entries.is_empty() {
        return None;
    }
    let idx = entries.partition_point(|e| e.seq < target);
    if let Some(exact) = entries.get(idx)
        && exact.seq == target
    {
        return Some(SeekHint::Exact(exact.offset));
    }
    let lo = idx.checked_sub(1).and_then(|i| entries.get(i)).map_or(0, |e| e.offset);
    let hi = entries.get(idx).map_or(u64::MAX, |e| e.offset);
    (hi >= lo).then_some(SeekHint::Range(lo, hi))
}

impl LocalStore {
    fn turn_index_path(&self, id: &str, segment: u32) -> PathBuf {
        self.dir(id).join(DIR).join(format!("{segment:06}.tidx"))
    }

    fn read_turn_index_disk(
        &self,
        id: &str,
        segment: u32,
        stamp: &Stamp,
    ) -> Option<(u64, Vec<TurnEntry>)> {
        let path = self.turn_index_path(id, segment);
        let mut bytes = Vec::new();
        crate::home_fs::private_state_file(&path).ok()?.read_to_end(&mut bytes).ok()?;
        decode_index(&bytes, stamp)
    }

    fn write_turn_index_disk(
        &self,
        id: &str,
        segment: u32,
        stamp: &Stamp,
        covered: u64,
        entries: &[TurnEntry],
    ) -> Result<()> {
        // Without a birth time, inode reuse cannot be detected across deletes/compactions.
        if stamp.id.2 == 0 {
            return Ok(());
        }
        // Never recreate a deleted chat's folder.
        let dir = self.dir(id).join(DIR);
        if let Err(e) = crate::home_fs::create_dir(&dir, 0o700)
            && e.kind() != std::io::ErrorKind::AlreadyExists
        {
            return Err(e.into());
        }
        crate::config::private_state_dir(&dir)?;
        let encoded = encode_index(stamp, covered, entries);
        crate::config::write_atomic_unsynced(&self.turn_index_path(id, segment), &encoded)
    }

    /// Loads segment `segment`'s turn index, incrementally scanning any bytes past `covered` and
    /// persisting to disk when `force_persist` is set or at least [`PERSIST_AFTER`] new bytes
    /// were scanned.
    pub(super) fn segment_turn_entries(
        &self,
        id: &str,
        segment: u32,
        path: &Path,
        force_persist: bool,
    ) -> Result<Vec<TurnEntry>> {
        let mut file = super::cold_segments::open_segment(path)?;
        let stamp = Stamp::of_segment(&file)?;
        let has_birth = stamp.id.2 != 0;
        let cached = has_birth.then(|| self.turn_index.get(id, segment)).flatten();
        if let Some(cached) = &cached
            && cached.stamp == stamp
            && (!force_persist || cached.persisted)
        {
            #[cfg(any(test, feature = "test-support"))]
            self.turn_index.mem_hits.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            return Ok(cached.entries.clone());
        }

        // Start from the furthest valid cached or on-disk prefix for this same file identity.
        let (mut covered, mut entries, had_disk) = match cached {
            Some(cached) if cached.stamp.id == stamp.id && cached.covered <= stamp.len => {
                (cached.covered, cached.entries, cached.persisted)
            }
            _ => match self.read_turn_index_disk(id, segment, &stamp) {
                Some((cov, ents)) => {
                    #[cfg(any(test, feature = "test-support"))]
                    self.turn_index.disk_hits.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    (cov, ents, true)
                }
                None => (0, Vec::new(), false),
            },
        };

        let scanned = if covered < stamp.len {
            #[cfg(any(test, feature = "test-support"))]
            self.turn_index.segment_scans.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let before = covered;
            covered = scan_turn_entries(&mut file, covered, stamp.len, &mut entries)?;
            covered.saturating_sub(before)
        } else {
            0
        };

        let should_persist = has_birth
            && ((covered > 0 && (force_persist || !had_disk)) || scanned >= PERSIST_AFTER);
        let persisted = if should_persist {
            match self.write_turn_index_disk(id, segment, &stamp, covered, &entries) {
                Ok(()) => true,
                Err(e) => {
                    tracing::debug!(session = %id, segment, "write turn index failed: {e}");
                    had_disk
                }
            }
        } else {
            had_disk && scanned == 0
        };
        if has_birth {
            // Store `len: covered` (not full `stamp.len`) so any torn trailing line past `covered`
            // is rescanned once completed or rewritten.
            self.turn_index.put(
                id,
                segment,
                CachedSegment {
                    stamp: Stamp { id: stamp.id, len: covered },
                    covered,
                    persisted,
                    entries: entries.clone(),
                },
            );
        }
        Ok(entries)
    }

    /// Builds and persists the turn index for a segment that just filled and rotated
    /// (`segment_writer.rs`), while its bytes are still warm in the page cache.
    pub(super) fn index_filled_segment_turns(&self, id: &str, segment: u32) {
        let path = self.dir(id).join("events").join(format!("{segment:06}.ndjson"));
        if let Err(e) = self.segment_turn_entries(id, segment, &path, true) {
            tracing::debug!(session = %id, segment, "indexing filled segment turns failed: {e}");
        }
    }

    /// Seals the turn index of segment `segment`, which just filled and rotated, from `turns`: the
    /// openers its appends noted (`segment_writer.rs`) over its bytes `from..written`. Nothing of
    /// the segment is read. One opened part-written (`from > 0`, a daemon restart mid-segment) is
    /// sealed only when a kept index already covers its first `from` bytes; otherwise it is left
    /// to the first read that asks (`segment_turn_entries`), as a segment written before indexes
    /// existed is. Indexing it here read the whole 8 MiB segment inside the stream: 617 bytes
    /// read per delta of the 256 MB god chat where its parent read 151 (`stress/god_chat.rs`).
    /// One changed since it filled is scanned as before.
    pub(super) fn seal_filled_segment_turns(
        &self,
        id: &str,
        segment: u32,
        from: u64,
        written: u64,
        turns: Vec<TurnEntry>,
    ) {
        let path = self.dir(id).join("events").join(format!("{segment:06}.ndjson"));
        let Ok(stamp) = super::cold_segments::open_segment(&path)
            .and_then(|file| Ok(Stamp::of_segment(&file)?))
        else {
            return;
        };
        if stamp.len != written {
            return self.index_filled_segment_turns(id, segment);
        }
        // Without a birth time nothing is kept (`segment_turn_entries`): no index to seal.
        if stamp.id.2 == 0 {
            return;
        }
        let entries = if from == 0 {
            turns
        } else {
            match self.existing_segment_turns(id, segment, &stamp) {
                Some((covered, mut kept)) if covered >= from => {
                    kept.extend(turns.into_iter().filter(|t| t.offset >= covered));
                    kept
                }
                _ => return,
            }
        };
        let persisted = match self.write_turn_index_disk(id, segment, &stamp, written, &entries) {
            Ok(()) => true,
            Err(e) => {
                tracing::debug!(session = %id, segment, "write turn index failed: {e}");
                false
            }
        };
        let stamp = Stamp { id: stamp.id, len: written };
        let sealed = CachedSegment { stamp, covered: written, persisted, entries };
        self.turn_index.put(id, segment, sealed);
    }

    /// Returns a seek hint for segment `segment` without scanning the segment itself: uses the
    /// in-memory cache or an already-written `.tidx` on disk.
    fn existing_segment_turns(
        &self,
        id: &str,
        segment: u32,
        stamp: &Stamp,
    ) -> Option<(u64, Vec<TurnEntry>)> {
        // Without birth time, inode reuse across compaction/delete cannot be detected safely.
        if stamp.id.2 == 0 {
            return None;
        }
        if let Some(cached) = self.turn_index.get(id, segment)
            && cached.stamp.id == stamp.id
            && cached.covered <= stamp.len
        {
            return Some((cached.covered, cached.entries));
        }
        let (covered, entries) = self.read_turn_index_disk(id, segment, stamp)?;
        self.turn_index.put(
            id,
            segment,
            CachedSegment {
                stamp: Stamp { id: stamp.id, len: covered },
                covered,
                persisted: true,
                entries: entries.clone(),
            },
        );
        Some((covered, entries))
    }

    pub(super) fn forward_seek_hint(
        &self,
        id: &str,
        segment: u32,
        stamp: &Stamp,
        from: u64,
    ) -> Option<SeekHint> {
        let (_, entries) = self.existing_segment_turns(id, segment, stamp)?;
        hint_for_seq(&entries, from)
    }

    pub(super) fn backward_seek_hint(
        &self,
        id: &str,
        segment: u32,
        stamp: &Stamp,
        before: u64,
    ) -> Option<SeekHint> {
        let (_, entries) = self.existing_segment_turns(id, segment, stamp)?;
        hint_for_seq(&entries, before)
    }

    /// Forward seek offset in `file` for `after + 1`, narrowed by the turn index when warm/present.
    pub(super) fn forward_seek_offset(
        &self,
        id: &str,
        segment: u32,
        file: &mut super::cold_segments::SegmentFile,
        after: u64,
    ) -> Result<u64> {
        let target = after.saturating_add(1);
        let hint = Stamp::of_segment(file)
            .ok()
            .and_then(|stamp| self.forward_seek_hint(id, segment, &stamp, target));
        match hint {
            Some(SeekHint::Exact(off)) => Ok(off),
            Some(SeekHint::Range(lo, hi)) => {
                log_line::start_of_seq_between_at(file, target, lo, hi)
            }
            None => log_line::start_of_seq_at(file, target),
        }
    }

    /// Backward seek end offset in `file` for `before`, narrowed by the turn index when warm/present.
    pub(super) fn seek_back<F: log_line::LogReadAt + ?Sized>(
        &self,
        id: &str,
        segment: u32,
        stamp: Option<Stamp>,
        file: &mut F,
        before: u64,
    ) -> Result<u64> {
        let hint = (before != u64::MAX)
            .then(|| stamp.and_then(|s| self.backward_seek_hint(id, segment, &s, before)))
            .flatten();
        match hint {
            Some(SeekHint::Exact(off)) => Ok(off),
            Some(SeekHint::Range(lo, hi)) => {
                log_line::offset_of_seq_between_at(file, before, lo, hi)
            }
            None => log_line::offset_of_seq_at(file, before),
        }
    }

    /// [`Store::turn_offsets_before`]: up to `max_turns` newest turn-opening prompts with
    /// `seq < before`, oldest first. Walks segments newest-first using `segment_starts` and each
    /// segment's `.tidx`, stopping as soon as `max_turns` are found.
    pub(super) fn turn_offsets_before_in(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Vec<TurnOffset>> {
        if max_turns == 0 {
            return Ok(Vec::new());
        }
        let segments = self.segments(id)?;
        let end = self.segment_starts.end(id, &segments, before)?;
        let mut out = Vec::with_capacity(max_turns.min(256));
        for (segment, path) in segments.get(..end).unwrap_or(&segments).iter().rev() {
            let segment = *segment;
            if self
                .segment_starts
                .first_seq(id, segment, path)?
                .is_some_and(|first| first >= before)
            {
                continue;
            }
            let entries = self.segment_turn_entries(id, segment, path, false)?;
            let cut = entries.partition_point(|e| e.seq < before);
            for entry in entries.get(..cut).unwrap_or_default().iter().rev() {
                out.push(TurnOffset { seq: entry.seq, segment, offset: entry.offset });
                if out.len() >= max_turns {
                    out.reverse();
                    return Ok(out);
                }
            }
        }
        out.reverse();
        Ok(out)
    }

    /// [`Store::warm_turn_offsets_before`]: [`Self::turn_offsets_before_in`] when every segment
    /// it walks has a cached or saved index within [`PERSIST_AFTER`] bytes of its end (that last
    /// stretch is scanned as before); `None` as soon as one does not, before any segment is
    /// scanned whole. After a restart the newest segment has no `.tidx` (only a segment that
    /// filled wrote one), and indexing it whole read up to its 8 MiB on a chat's first open for a
    /// prompt one turn back (degenerate lab god chat "open bytes read", 161 KB -> 2.2 MB small,
    /// 194 KB -> 5.2 MB god, 2026-12-04 -> 2026-12-10).
    pub(super) fn warm_turn_offsets_before_in(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Option<Vec<TurnOffset>>> {
        if max_turns == 0 {
            return Ok(Some(Vec::new()));
        }
        let segments = self.segments(id)?;
        let end = self.segment_starts.end(id, &segments, before)?;
        let mut out = Vec::with_capacity(max_turns.min(256));
        for (segment, path) in segments.get(..end).unwrap_or(&segments).iter().rev() {
            let segment = *segment;
            if self
                .segment_starts
                .first_seq(id, segment, path)?
                .is_some_and(|first| first >= before)
            {
                continue;
            }
            let file = super::cold_segments::open_segment(path)?;
            let stamp = Stamp::of_segment(&file)?;
            drop(file);
            let warm = self
                .existing_segment_turns(id, segment, &stamp)
                .is_some_and(|(covered, _)| stamp.len.saturating_sub(covered) < PERSIST_AFTER);
            if !warm {
                return Ok(None);
            }
            let entries = self.segment_turn_entries(id, segment, path, false)?;
            let cut = entries.partition_point(|e| e.seq < before);
            for entry in entries.get(..cut).unwrap_or_default().iter().rev() {
                out.push(TurnOffset { seq: entry.seq, segment, offset: entry.offset });
                if out.len() >= max_turns {
                    out.reverse();
                    return Ok(Some(out));
                }
            }
        }
        out.reverse();
        Ok(Some(out))
    }

    /// [`Store::scan_from_offset`]: seeks directly to `offset` in `segment` and reads records
    /// with `after < seq < before`, falling back transparently to `scan_lines` if the segment was
    /// compacted/replaced and `offset` no longer points at a valid line at or before `after + 1`.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn scan_from_offset_in(
        &self,
        id: &str,
        segment: u32,
        offset: u64,
        after: u64,
        before: u64,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let segments = self.segments(id)?;
        let Some(pos) = segments.iter().position(|(idx, _)| *idx == segment) else {
            return self.scan_lines(id, after, false, may_match, &mut |rec| {
                rec.seq < before && visit(rec)
            });
        };
        let Some((_, first_path)) = segments.get(pos) else {
            return Ok(());
        };
        let mut first_file = super::cold_segments::open_segment(first_path)?;
        let len = first_file.seek(SeekFrom::End(0))?;
        if offset > len {
            return self.scan_lines(id, after, false, may_match, &mut |rec| {
                rec.seq < before && visit(rec)
            });
        }
        if offset > 0 {
            // Confirm `offset` sits on a true line boundary (preceded by `\n`), not mid-line.
            first_file.seek(SeekFrom::Start(offset.saturating_sub(1)))?;
            let mut prev_byte = [0u8; 1];
            if first_file.read_exact(&mut prev_byte).is_err() || prev_byte[0] != b'\n' {
                return self.scan_lines(id, after, false, may_match, &mut |rec| {
                    rec.seq < before && visit(rec)
                });
            }
        } else {
            first_file.seek(SeekFrom::Start(0))?;
        }
        let mut line = Vec::new();
        let mut reader = BufReader::with_capacity(256 * 1024, first_file);
        // Validate the line at `offset` before trusting the hint: if the segment was rewritten
        // (compaction/repair), fall back cleanly to `scan_lines` so no record is ever skipped —
        // including offset 0 of a non-first segment (`pos > 0`), whose first seq could have moved
        // past `after + 1`.
        if offset > 0 || pos > 0 {
            line.clear();
            let n = reader.read_until(b'\n', &mut line)?;
            if n == 0 {
                return self.scan_lines(id, after, false, may_match, &mut |rec| {
                    rec.seq < before && visit(rec)
                });
            }
            let text = line.strip_suffix(b"\n").unwrap_or(&line);
            let Some(first_seq) = record_seq(text) else {
                return self.scan_lines(id, after, false, may_match, &mut |rec| {
                    rec.seq < before && visit(rec)
                });
            };
            // The sought offset must land at or before `after + 1` (never past wanted records).
            if first_seq > after.saturating_add(1) {
                return self.scan_lines(id, after, false, may_match, &mut |rec| {
                    rec.seq < before && visit(rec)
                });
            }
            #[cfg(any(test, feature = "test-support"))]
            FORWARD_READ_BYTES.with(|c| c.set(c.get() + n as u64));
            if first_seq >= before {
                return Ok(());
            }
            let session_dir = self.dir(id);
            if first_seq > after && may_match.is_none_or(|f| f(text)) {
                let rec = match blob_offload::parse_record_hydrated(&session_dir, text, None) {
                    blob_offload::ParsedLine::Ok(rec) => rec,
                    blob_offload::ParsedLine::MalformedJson(_) => {
                        return self.scan_lines(id, after, false, may_match, &mut |rec| {
                            rec.seq < before && visit(rec)
                        });
                    }
                    blob_offload::ParsedLine::HydrateErr(e) => return Err(e),
                };
                if rec.seq > after && (rec.seq >= before || !visit(rec)) {
                    return Ok(());
                }
            }
        }
        let session_dir = self.dir(id);
        let mut cache = blob_offload::BlobReadCache::default();
        let mut drain_reader =
            |r: &mut BufReader<super::cold_segments::SegmentFile>| -> Result<bool> {
                loop {
                    line.clear();
                    let n = r.read_until(b'\n', &mut line)?;
                    if n == 0 {
                        return Ok(true);
                    }
                    #[cfg(any(test, feature = "test-support"))]
                    FORWARD_READ_BYTES.with(|c| c.set(c.get() + n as u64));
                    if line.iter().all(u8::is_ascii_whitespace) {
                        continue;
                    }
                    if let Some(seq) = record_seq(&line) {
                        if seq >= before {
                            return Ok(false);
                        }
                        if seq <= after {
                            continue;
                        }
                    }
                    let text = line.strip_suffix(b"\n").unwrap_or(&line);
                    if may_match.is_some_and(|f| !f(text)) {
                        continue;
                    }
                    let rec = match blob_offload::parse_record_hydrated(
                        &session_dir,
                        text,
                        Some(&mut cache),
                    ) {
                        blob_offload::ParsedLine::Ok(rec) => rec,
                        blob_offload::ParsedLine::MalformedJson(_) => continue,
                        blob_offload::ParsedLine::HydrateErr(e) => return Err(e),
                    };
                    if rec.seq >= before {
                        return Ok(false);
                    }
                    if rec.seq <= after {
                        continue;
                    }
                    if !visit(rec) {
                        return Ok(false);
                    }
                }
            };
        if !drain_reader(&mut reader)? {
            return Ok(());
        }
        for (_, path) in segments.get(pos.saturating_add(1)..).unwrap_or_default() {
            let file = super::cold_segments::open_segment(path)?;
            let mut next_reader = BufReader::with_capacity(256 * 1024, file);
            if !drain_reader(&mut next_reader)? {
                return Ok(());
            }
        }
        Ok(())
    }
}

/// Default [`Store::turn_offsets_before`] fallback for stores without a byte-offset log.
pub(super) fn default_turn_offsets_before<S: Store + ?Sized>(
    store: &S,
    id: &str,
    before: u64,
    max_turns: usize,
) -> Result<Vec<TurnOffset>> {
    if max_turns == 0 {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    let skip = |dir: &[u8], kind: &[u8]| dir != b"mux" || kind != b"user_message";
    store.scan_back_indexed(id, 0, before, &skip, &mut |rec| {
        if rec.seq >= before || rec.dir != "mux" || rec.kind != "user_message" {
            return true;
        }
        if rec.msg.get("steer") == Some(&Value::Bool(true)) {
            return true;
        }
        out.push(TurnOffset { seq: rec.seq, segment: 0, offset: 0 });
        out.len() < max_turns
    })?;
    out.reverse();
    Ok(out)
}

/// Default [`Store::scan_from_offset`] fallback for stores without direct segment seeking.
#[allow(clippy::too_many_arguments)]
pub(super) fn default_scan_from_offset<S: Store + ?Sized>(
    store: &S,
    id: &str,
    after: u64,
    before: u64,
    may_match: Option<&dyn Fn(&[u8]) -> bool>,
    visit: &mut dyn FnMut(EventRecord) -> bool,
) -> Result<()> {
    match may_match {
        Some(f) => store.scan_matching(id, after, f, &mut |rec| rec.seq < before && visit(rec)),
        None => store.scan(id, after, &mut |rec| rec.seq < before && visit(rec)),
    }
}

#[cfg(test)]
#[path = "turn_index_tests.rs"]
mod tests;
