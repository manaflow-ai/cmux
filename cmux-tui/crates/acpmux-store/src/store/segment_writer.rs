//! A chat's open log segment and the write of one record to it (`LocalStore::append_line`).
//!
//! The writers' lock (`Writers`) is held only to find, open, rotate or evict a chat's segment,
//! and an append to a chat's open segment with room only reads it; the write itself runs under
//! that segment's own lock. So appends of different chats go on side
//! by side, and no chat's write waits on another's disk (#47421: with 20 coordinators streaming,
//! every append and every page read queued behind one store-wide lock, 11 s at p95).
//!
//! A close (eviction, rotation, compaction, a cold archive, `close_log`) runs under the writers'
//! lock and takes the segment's lock, so it waits for a write in flight and every write after
//! finds the segment closed and asks the writers' map again, which by then names the next one.
//! An append's own closes (the eviction of the least recently written log, the rotation of a full
//! segment) mark the segment closed under the lock but sync it after the lock goes ([`Closing`]):
//! on a slow disk one such sync of a full segment can take seconds, and under the store-wide lock
//! every chat's append, the deliveries' included, would queue behind it. The checkpoint still finds
//! every closed log synced:
//! `sync_log` and `close_sync_failed` wait for the closes under way ([`ClosesUnderWay`]).
//! A holder of the writers' lock that reads or replaces a chat's files closes its writer first
//! ([`LocalStore::close_writer_locked`]): no line lands meanwhile. Lock order: writers, then a
//! segment; a write never takes the writers' lock while it holds its segment's.
//!
//! A segment that fills is closed for good, and its kind copy (`store/kind_index.rs`) is made
//! then, once, after the write and outside both locks, while its bytes are still in the page
//! cache. Without it a chat that was written but never scanned (a new or seeded chat, one moved
//! in or written before copies existed) had no copy of any segment, so its first log load read
//! the whole history raw: a seeded 1 GB chat read 1.18 GB in 3.7 s at its first start. #82927
//! made the copy lazy to save writes, and the nightly degenerate lab's god chat first start went
//! from 10.7 MB read back to 1.10 GB (run 49682333968, chat x1): the copy is the indexed lines
//! of one segment, written once, and the start it saves reads the whole segment.

use super::turn_index::{TurnEntry, turn_opener_seq};
use super::{LocalStore, Writers, cut_back, log_sync, open_private_append};
use crate::no_panic::LockExt;
use anyhow::Result;
use std::collections::HashMap;
use std::fs::File;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError};

/// How many bytes of a chat's log [`super::StoreOps::on_log_grown`]'s hook is called after: each time a
/// segment's length passes a multiple of it. The session pack's segment (`cmux_session_pack::Params`'s
/// 4 MiB), so a pack's open segment never holds much more than one: a log segment is 8 MiB, a
/// multiple of it.
pub const GROWN_EVERY: u64 = 4 << 20;

/// A chat's open segment in the writers' map.
pub(super) struct SegmentWriter {
    seg: Arc<OpenSegment>,
    /// The writers' clock at its last append: the least recently written one is evicted. Set
    /// under the map's read lock, read under its write lock.
    pub(super) used: AtomicU64,
}

pub(super) struct OpenSegment {
    index: u32,
    file: File,
    /// Its length: every whole record written to it. Changed only under `closed`'s lock.
    written: AtomicU64,
    /// Held across each write; true once closed, and a write that finds it so goes back to the
    /// writers' map for the segment open now.
    closed: Mutex<bool>,
    /// The turn-opening prompts written to it and where (`store/turn_index.rs`), noted as they
    /// are appended so a filled segment's index needs no second read of it. They cover its bytes
    /// from `turns_from` (its length when it was opened, 0 for a new one) on.
    turns: Mutex<Vec<TurnEntry>>,
    /// Where `turns` start: a segment opened part-written (a daemon restart mid-segment) knows
    /// only what was appended since.
    turns_from: u64,
}

impl OpenSegment {
    /// Notes `line`, written at byte `at`, if it opens a turn. Called under `closed`'s lock, so
    /// the notes are in file order. A line that is not a prompt costs two field peeks.
    fn note_turn(&self, line: &[u8], at: u64) {
        let Some(seq) = turn_opener_seq(line) else {
            return;
        };
        let mut turns = self.turns.lock_or_recover();
        if turns.last().is_none_or(|p| seq > p.seq && at > p.offset) {
            turns.push(TurnEntry { seq, offset: at });
        }
    }
}

impl SegmentWriter {
    pub(super) fn new(index: u32, file: File, written: u64, used: u64) -> Self {
        let seg = OpenSegment {
            index,
            file,
            written: AtomicU64::new(written),
            closed: Mutex::new(false),
            turns: Mutex::new(Vec::new()),
            turns_from: written,
        };
        Self { seg: Arc::new(seg), used: AtomicU64::new(used) }
    }

    pub(super) fn file(&self) -> &File {
        &self.seg.file
    }

    /// Closes the log, durable first as `flush` would have made it. Called under the
    /// writers' lock, so the cache never holds more than `open_logs` and a session's
    /// records stay in order; it waits for a write in flight to this segment. A failed sync is
    /// logged and noted in `failed`: its records were written (an append is never synced on its
    /// own), so only a machine crash before the kernel writes them back loses them, as it would
    /// any append since the last `flush`.
    pub(super) fn close(self, id: &str, failed: &AtomicBool) {
        let mut closed = self.seg.closed.lock_or_recover();
        *closed = true;
        if let Err(e) = log_sync::sync_segment(&self.seg.file, false) {
            #[cfg(any(test, feature = "test-support"))]
            log_sync::hold(&log_sync::HOLD_BEFORE_CLOSE_NOTE);
            failed.store(true, Ordering::SeqCst);
            tracing::warn!(session = %id, "sync event log on close: {e}");
        }
    }

    /// Closes it unsynced, for a chat whose files are deleted: a write in flight finishes first,
    /// and the next one opens the log again, as an append after a delete always did.
    pub(super) fn retire(self) {
        *self.seg.closed.lock_or_recover() = true;
    }
}

/// The closes whose sync runs after the writers' lock goes ([`Closing`]), by chat: counted
/// under the writers' lock, in the same hold that took the writer out of the map, so a reader that
/// finds no open writer under that lock and then waits here sees the log synced.
#[derive(Default)]
pub(super) struct ClosesUnderWay {
    under_way: Mutex<HashMap<String, usize>>,
    done: Condvar,
}

impl ClosesUnderWay {
    fn start(&self, id: &str) {
        let mut map = self.under_way.lock_or_recover();
        let entry = map.entry(id.to_owned()).or_default();
        *entry = entry.saturating_add(1);
    }

    fn end(&self, id: &str) {
        let mut under_way = self.under_way.lock_or_recover();
        if let Some(n) = under_way.get_mut(id) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                under_way.remove(id);
            }
        }
        drop(under_way);
        self.done.notify_all();
    }

    /// Waits until no close of chat `id` (None: of any chat) is under way.
    pub(super) fn wait_for(&self, id: Option<&str>) {
        let mut under_way = self.under_way.lock_or_recover();
        while id.map_or(!under_way.is_empty(), |id| under_way.contains_key(id)) {
            under_way = self.done.wait(under_way).unwrap_or_else(PoisonError::into_inner);
        }
    }
}

/// An append's closes: each segment is closed (marked, after a write in flight to it) while the
/// writers' lock is held, and synced when this drops, which is after that lock: a holder declares
/// it before it takes the lock. So no other chat's append waits on this sync.
pub(super) struct Closing<'a> {
    store: &'a LocalStore,
    segs: Vec<(String, Arc<OpenSegment>)>,
}

impl<'a> Closing<'a> {
    pub(super) fn new(store: &'a LocalStore) -> Self {
        Self { store, segs: Vec::new() }
    }

    /// Closes `writer` (chat `id`'s, already out of the writers' map). Call under the writers'
    /// lock: it waits for a write in flight, and every write after finds the segment closed.
    pub(super) fn add(&mut self, id: &str, writer: SegmentWriter) {
        *writer.seg.closed.lock_or_recover() = true;
        self.store.closes.start(id);
        self.segs.push((id.to_owned(), writer.seg));
    }
}

impl Drop for Closing<'_> {
    fn drop(&mut self) {
        for (id, seg) in self.segs.drain(..) {
            #[cfg(any(test, feature = "test-support"))]
            log_sync::hold(&log_sync::HOLD_BEFORE_DEFERRED_CLOSE_SYNC);
            if let Err(e) = log_sync::sync_segment(&seg.file, false) {
                self.store.sync_failed.store(true, Ordering::SeqCst);
                tracing::warn!(session = %id, "sync event log on close: {e}");
            }
            self.store.closes.end(&id);
        }
    }
}

impl LocalStore {
    /// Closes chat `id`'s open segment, if any, under the writers' lock: a write in flight to it
    /// finishes first and none lands after until the lock is let go.
    pub(super) fn close_writer_locked(&self, id: &str, writers: &mut Writers) {
        if let Some(w) = writers.open.remove(id) {
            w.close(id, &self.sync_failed);
        }
    }

    /// One whole serialized record (`line` ends with its newline) at the end of `id`'s log: the
    /// body of [`super::Store::append`], and the journal store's write of a journaled line
    /// (`store/journal_store.rs`). Refused once the store is sealed.
    pub(super) fn append_line(&self, id: &str, line: &[u8]) -> Result<()> {
        let _open = self.writable()?;
        let (mut filled, mut grown) = (None, false);
        let wrote = self.append_to_open(id, line, &mut filled, &mut grown);
        if let Some(old) = filled {
            let index = old.index;
            self.copy_filled_segment(id, index);
            // Its turn index comes from the openers its appends noted: reading the 8 MiB back
            // cost every append about a byte read per byte written.
            let turns = std::mem::take(&mut *old.turns.lock_or_recover());
            let written = old.written.load(Ordering::Acquire);
            self.seal_filled_segment_turns(id, index, old.turns_from, written, turns);
            drop(old);
            // Segment `index` is sealed: a worker may move it cold (`store/cold_segments.rs`).
            self.note_sealed(id);
        }
        // The log passed another `GROWN_EVERY` bytes: a worker seals its pack segment
        // (`hub/pack_as_it_grows.rs`). Two divisions here, and a hook call once per 4 MiB.
        if grown && let Some(hook) = self.grow_hook.get() {
            hook(id);
        }
        wrote
    }

    /// [`Self::append_line`]'s write. `filled` names the segment a rotation closed on the way;
    /// `grown` is set when the write took the segment past a multiple of [`GROWN_EVERY`].
    fn append_to_open(
        &self,
        id: &str,
        line: &[u8],
        filled: &mut Option<Arc<OpenSegment>>,
        grown: &mut bool,
    ) -> Result<()> {
        loop {
            let (seg, rotated) = self.segment_for(id)?;
            if rotated.is_some() {
                *filled = rotated;
            }
            let mut closed = seg.closed.lock_or_recover();
            if *closed {
                // Closed after the map gave it out: the map names the next one now (or will
                // once the close that set it lets the writers' lock go).
                drop(closed);
                std::thread::yield_now();
                continue;
            }
            let wrote = write(&seg.file, line);
            if let Err(e) = wrote {
                // A full disk (or a signal) can write part of the line before the error. Cut it
                // back to the last whole record, or the next append is glued onto the torn bytes:
                // the merged line reads as no record, so that record is lost and a strict read
                // fails. If the cut fails too, the writer is closed, not dropped: its earlier
                // appends are synced as at any close (a checkpoint's `sync_log` takes a log with
                // no open writer as synced), and the next open cuts the tail.
                let path = self.dir(id).join("events").join(format!("{:06}.ndjson", seg.index));
                if cut_back(&path, seg.written.load(Ordering::Acquire)).is_err() {
                    *closed = true;
                    drop(closed);
                    let mut writers = self.lock_writers();
                    if writers.open.get(id).is_some_and(|w| Arc::ptr_eq(&w.seg, &seg))
                        && let Some(w) = writers.open.remove(id)
                    {
                        w.close(id, &self.sync_failed);
                    }
                }
                return Err(e);
            }
            let before = seg.written.fetch_add(line.len() as u64, Ordering::AcqRel);
            seg.note_turn(line, before);
            // Counted over the whole log, not this segment: the segments before this one each
            // hold about `segment_bytes`, so a store whose segments are smaller than a mark, or
            // no multiple of one, still passes every mark.
            let before =
                u64::from(seg.index).saturating_mul(self.segment_bytes).saturating_add(before);
            let after = before.saturating_add(u64::try_from(line.len()).unwrap_or(u64::MAX));
            *grown = before / GROWN_EVERY != after / GROWN_EVERY;
            return Ok(());
        }
    }

    /// Chat `id`'s open segment, under one hold of the writers' lock from the eviction to the
    /// open: the least recently written log is closed before this one opens, so no more than
    /// `open_logs` are ever open. Its sync, and a full segment's, runs after the lock
    /// ([`Closing`]): only this append waits on it.
    /// Also the index of the full segment a rotation closed, if one did.
    ///
    /// The common append, to a chat's open segment with room, only reads the map: under one
    /// lock, 20 chats streaming into one store waited 21 µs an append for it against 3 µs in
    /// stores of their own (`stress::ingest`), more than the write itself.
    fn segment_for(&self, id: &str) -> Result<(Arc<OpenSegment>, Option<Arc<OpenSegment>>)> {
        {
            let writers = self.writers.read().unwrap_or_else(PoisonError::into_inner);
            if let Some(w) = writers.open.get(id)
                && w.seg.written.load(Ordering::Acquire) < self.segment_bytes
            {
                let clock = writers.clock.fetch_add(1, Ordering::Relaxed).saturating_add(1);
                w.used.store(clock, Ordering::Relaxed);
                return Ok((Arc::clone(&w.seg), None));
            }
        }
        // Declared before the lock, so it drops (and syncs) after it.
        let mut closing = Closing::new(self);
        let mut writers = self.lock_writers();
        if !writers.open.contains_key(id)
            && writers.open.len() >= self.open_logs
            && let Some(oldest) = writers
                .open
                .iter()
                .min_by_key(|(_, w)| w.used.load(Ordering::Relaxed))
                .map(|(k, _)| k.clone())
            && let Some(w) = writers.open.remove(&oldest)
        {
            closing.add(&oldest, w);
        }
        if !writers.open.contains_key(id) {
            // A cut left halfway is finished before anything is appended past it.
            self.finish_cut_locked(id, &mut writers)?;
            let writer = self.open_writer(id)?;
            writers.open.insert(id.to_owned(), writer);
        }
        let clock = writers.clock.fetch_add(1, Ordering::Relaxed).saturating_add(1);
        let full = writers
            .open
            .get(id)
            .is_some_and(|w| w.seg.written.load(Ordering::Acquire) >= self.segment_bytes);
        let mut rotated = None;
        if full && let Some(old) = writers.open.remove(id) {
            // The full segment closes before the next one opens (rare: once per segment).
            rotated = Some(Arc::clone(&old.seg));
            let index = old.seg.index.saturating_add(1);
            closing.add(id, old);
            let path = self.dir(id).join("events").join(format!("{index:06}.ndjson"));
            let file = open_private_append(&path)?;
            writers.open.insert(id.to_owned(), SegmentWriter::new(index, file, 0, clock));
        }
        let Some(w) = writers.open.get_mut(id) else {
            anyhow::bail!("no segment writer for session {id}");
        };
        w.used.store(clock, Ordering::Relaxed);
        Ok((Arc::clone(&w.seg), rotated))
    }

    /// Makes the kind copy of segment `index`, which filled and closed and is never appended to
    /// again, so a first log load reads its copy, not the segment. Each line is parsed, so the
    /// copy says whether all of them read and a strict scan (the transfer authority's) takes it.
    /// One read of each [`LocalStore::segment_bytes`] of log, from the page cache. A failure only
    /// leaves the copy to the first scan.
    fn copy_filled_segment(&self, id: &str, index: u32) {
        let path = self.dir(id).join("events").join(format!("{index:06}.ndjson"));
        let scan = super::kind_index::Scan {
            kinds: &[],
            copied: true,
            strict: false,
            heads: false,
            whole: false,
            calls: false,
        };
        if let Err(e) = self.scan_segment(id, index, &path, &scan, &mut |_| true) {
            tracing::debug!(session = %id, segment = index, "copying a filled segment failed: {e}");
        }
    }
}

/// Writes `line` whole to `file`, through the tests' fault seams.
fn write(file: &File, line: &[u8]) -> Result<()> {
    #[cfg(debug_assertions)] // dev-nightly: debug-only test seam
    super::disk_fault::write()?;
    let mut file = file;
    #[cfg(any(test, feature = "test-support"))]
    if let Some(kept) = super::test_write_fault::take() {
        file.write_all(line.get(..kept.min(line.len())).unwrap_or(line))?;
        return Err(
            std::io::Error::new(std::io::ErrorKind::StorageFull, "no space left (a test)").into()
        );
    }
    file.write_all(line)?;
    Ok(())
}
