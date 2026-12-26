//! The public handle ([`Journal`]): append, durable LSNs, waits, listeners, seal.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use crate::format::{self, MAX_PAYLOAD_LEN};
use crate::recovery::{self, LiveSegment, OpenReport};
use crate::storage::{Storage, StorageLock};
use crate::writer::Writer;
use crate::{Class, Config, Lsn, Record};

/// Called with the new durable LSN each time it moves, on the writer thread. It must return
/// quickly and never wait (it wakes the replies that wait for the change).
pub(crate) type Listener = Arc<dyn Fn(Lsn) + Send + Sync>;

/// Counters since open (`Journal::stats`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct JournalStats {
    /// The next LSN an append takes, and the last LSN written, synced, and fully synced.
    pub next_lsn: Lsn,
    pub written_lsn: Lsn,
    pub durable_lsn: Lsn,
    pub full_durable_lsn: Lsn,
    /// Batches written, records in them, and their encoded bytes.
    pub batches: u64,
    pub records: u64,
    pub bytes: u64,
    /// The most records one batch held.
    pub max_batch_records: u64,
    pub barrier_syncs: u64,
    pub full_syncs: u64,
    /// Segments the writer made since open (rotation, or after a failed sync); a segment that
    /// recovery made is not counted.
    pub segments_created: u64,
    /// Segments `Journal::retire_through` deleted since open.
    pub segments_retired: u64,
    /// Failed writes, syncs and segment creations. After each, the writer tries again after a
    /// backoff: a failed write in the same segment, anything else in a new segment.
    pub failures: u64,
    /// The last failure, while the writer has not recovered from it, or why the writer stopped.
    pub failing: Option<String>,
    /// The last failure was a full disk or quota (`ENOSPC`, `EDQUOT`), and the writer has not
    /// synced since: [`Journal::on_out_of_space`] heard it.
    pub out_of_space: bool,
}

/// Hears the writer's first failure for a full disk ([`Journal::on_out_of_space`]).
pub(crate) type SpaceListener = Arc<dyn Fn() + Send + Sync>;

/// Leading bytes kept at the start of `pending_buf`, `taken_buf`, and `retained` so the writer
/// can stamp a pending sync marker in place before `active.file.append` with no allocation or
/// batch copy.
pub(crate) const MARKER_SLOT: usize = format::RECORD_HEADER_LEN;

/// Preserves exact LSN order when a batch mixes inline small records in `pending_buf` with
/// off-lock large records (`> INLINE_ENCODE_MAX_PAYLOAD`).
pub(crate) enum PendingChunk {
    Inline { start: usize, end: usize },
    Large(Vec<u8>),
}

/// Ensures `buf` is reset to exactly `MARKER_SLOT` zero prefix bytes while retaining capacity.
pub(crate) fn reset_slot_buf(buf: &mut Vec<u8>) {
    if buf.len() >= MARKER_SLOT {
        buf.truncate(MARKER_SLOT);
    } else {
        buf.resize(MARKER_SLOT, 0);
    }
}

pub(crate) struct State {
    /// Contiguous encoded small records (`<= INLINE_ENCODE_MAX_PAYLOAD`), placed after a
    /// `MARKER_SLOT`-byte prefix reserved for in-place marker stamping on the writer thread.
    pub(crate) pending_buf: Vec<u8>,
    /// Empty for pure small-record batches; populated only when a large off-lock record joins the
    /// batch so exact LSN order is preserved.
    pub(crate) pending_chunks: Vec<PendingChunk>,
    /// Offset in `pending_buf` already recorded in `pending_chunks` (`>= MARKER_SLOT`).
    pub(crate) pending_inline_flushed: usize,
    /// The encoded bytes of pending records (excluding `MARKER_SLOT`).
    pub(crate) pending_bytes: usize,
    pub(crate) pending_last: Lsn,
    pub(crate) pending_records: u64,
    pub(crate) pending_ack: bool,
    /// The pending records hold a kept one ([`Journal::append_kept`]).
    pub(crate) pending_kept: bool,
    /// A waiter asked for the records written so far to be synced now ([`Journal::wait_durable`]):
    /// a `Stream` record it waits for then does not wait out [`Config::stream_sync_delay`].
    pub(crate) sync_asked: bool,
    /// No appends any more (a seal, a drop, or the writer stopped).
    pub(crate) closed: bool,
    /// The writer stops after one last attempt (drop).
    pub(crate) stop: bool,
    /// The writer thread has ended.
    pub(crate) ended: bool,
    pub(crate) stats: JournalStats,
}

pub(crate) struct Shared {
    pub(crate) config: Config,
    pub(crate) state: Mutex<State>,
    /// Wakes the writer: records came, a seal or a stop.
    pub(crate) wake: Condvar,
    /// Wakes waiters: the durable LSN moved, or the writer ended.
    pub(crate) durable: Condvar,
    pub(crate) listeners: Mutex<Vec<Listener>>,
    /// Monotonic epoch bumped whenever `listeners` changes, so the writer caches its snapshot
    /// without locking or cloning `Vec<Arc<_>>` on every sync.
    pub(crate) listeners_epoch: AtomicU64,
    /// Called with the new written LSN after each batch's write, before its sync
    /// ([`Journal::on_written`]).
    pub(crate) written_listeners: Mutex<Vec<Listener>>,
    /// Monotonic epoch bumped whenever `written_listeners` changes.
    pub(crate) written_listeners_epoch: AtomicU64,
    /// Called when a failure for a full disk follows a sync or another kind of failure
    /// ([`Journal::on_out_of_space`]).
    pub(crate) space_listeners: Mutex<Vec<SpaceListener>>,
    /// The live segments, oldest first: recovery's, then each one the writer makes.
    pub(crate) segments: Mutex<Vec<LiveSegment>>,
    /// `stats.durable_lsn`, stored by the writer under `state`'s lock beside it: read without
    /// that lock ([`Journal::durable_lsn`]), so an append's caller that asks for it after each
    /// record does not queue behind every other appender (acpmux's store, #47421's stress test).
    pub(crate) durable_lsn: AtomicU64,
    /// The queue's bytes (headers included): `pending`'s, and the room of every reservation
    /// ([`Journal::reserve`]) not appended yet, which counts toward
    /// [`Config::max_pending_bytes`] as if it were in `pending`. Admitted by one compare and swap
    /// ([`Shared::take_room`]), off `state`'s lock: a reservation took that lock too, so every
    /// append of acpmux's store (reserve, write the line, append) queued on it twice, and 20
    /// chats streaming into one store waited 18 to 27 us at the reservation alone against 0.2 us
    /// in stores of their own (`acpmux` `stress::ingest`).
    pub(crate) queued: AtomicUsize,
    /// `state.closed`, stored beside it under the lock: read by [`Journal::reserve`] without it.
    pub(crate) closed: AtomicBool,
}

impl Shared {
    pub(crate) fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Closes the queue to appends; the caller holds `state`'s lock.
    pub(crate) fn close(&self, state: &mut State) {
        state.closed = true;
        self.closed.store(true, Ordering::Release);
    }

    /// Takes `size` bytes of the queue's room: refused ([`AppendError::Backlog`]) when `limited`
    /// and they would take it past [`Config::max_pending_bytes`]. An empty queue (nothing
    /// pending, nothing reserved) admits a record of any size, so one larger than the bound is
    /// still taken.
    pub(crate) fn take_room(&self, size: usize, limited: bool) -> Result<(), AppendError> {
        let max = self.config.max_pending_bytes;
        let mut queued = self.queued.load(Ordering::Acquire);
        loop {
            let after = queued.saturating_add(size);
            if limited && queued != 0 && after > max {
                return Err(AppendError::Backlog);
            }
            match self.queued.compare_exchange_weak(
                queued,
                after,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return Ok(()),
                Err(now) => queued = now,
            }
        }
    }

    /// Gives `size` bytes of the queue's room back: a reservation that dropped, or bytes the
    /// writer took out of `pending`.
    pub(crate) fn give_room(&self, size: usize) {
        let _ = self.queued.fetch_update(Ordering::AcqRel, Ordering::Acquire, |queued| {
            Some(queued.saturating_sub(size))
        });
    }

    /// [`Shared::take_room`]'s refusal, without taking the room.
    fn would_take(&self, size: usize, limited: bool) -> Result<(), AppendError> {
        let queued = self.queued.load(Ordering::Acquire);
        if limited && queued != 0 && queued.saturating_add(size) > self.config.max_pending_bytes {
            return Err(AppendError::Backlog);
        }
        Ok(())
    }
}

/// How an append joins the queue.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Admit {
    /// [`Journal::append`]: refused past [`Config::max_pending_bytes`].
    Limited,
    /// [`Journal::append_kept`]: limited, and synced in idle time.
    Kept,
    /// [`Journal::append_control`]: never refused for the queue's size.
    Control,
    /// [`Reserved::append`]: admitted at its [`Journal::reserve`], whose room it takes.
    Reserved { size: usize, kept: bool },
}

/// Why an append was refused. None of them waits for the disk.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppendError {
    /// The journal is sealed or being dropped, or its writer stopped (a panic on its thread).
    Closed,
    /// The payload is larger than [`MAX_PAYLOAD_LEN`].
    TooLarge,
    /// [`Config::max_pending_bytes`] wait for the writer already (a slow or failing disk).
    Backlog,
}

impl std::fmt::Display for AppendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Closed => "the journal is closed",
            Self::TooLarge => "the journal record is too large",
            Self::Backlog => "the journal writer is behind (a slow or failing disk)",
        })
    }
}

impl std::error::Error for AppendError {}

/// Why a wait for durability ended without it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WaitError {
    Timeout,
    /// The LSN was never appended.
    NotAppended,
    /// The writer ended: the journal is being dropped, or a panic on its thread stopped it.
    WriterEnded,
}

impl std::fmt::Display for WaitError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Timeout => "the journal record is not durable yet",
            Self::NotAppended => "no journal record has that LSN",
            Self::WriterEnded => "the journal writer ended",
        })
    }
}

impl std::error::Error for WaitError {}

/// Why a seal did not finish: the last LSN, what was durable, and the writer's failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SealError {
    pub last_lsn: Lsn,
    pub full_durable_lsn: Lsn,
    pub failing: Option<String>,
}

impl std::fmt::Display for SealError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "journal seal: {} of {} records fully durable",
            self.full_durable_lsn, self.last_lsn
        )?;
        if let Some(failing) = &self.failing {
            write!(f, " ({failing})")?;
        }
        Ok(())
    }
}

impl std::error::Error for SealError {}

/// Why open failed.
#[derive(Debug)]
pub enum OpenError {
    /// Another writer holds the journal's lock.
    Locked,
    Io {
        what: String,
        error: std::io::Error,
    },
    /// The caller's replay refused a record.
    Replay {
        lsn: Lsn,
        error: String,
    },
}

impl std::fmt::Display for OpenError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Locked => f.write_str("another process holds the journal"),
            Self::Io { what, error } => write!(f, "journal {what}: {error}"),
            Self::Replay { lsn, error } => write!(f, "journal replay of record {lsn}: {error}"),
        }
    }
}

impl std::error::Error for OpenError {}

/// One append-only journal (crate docs). `Send` and `Sync`: every daemon thread appends through
/// one shared handle.
pub struct Journal {
    shared: Arc<Shared>,
    storage: Arc<dyn Storage>,
    dir: PathBuf,
    /// This journal's id, in every segment's header: kept across opens and retirements while one
    /// segment is left, new for a journal made from nothing ([`Journal::journal_id`]).
    journal_id: u64,
    writer: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// Held as long as the writer may write; released after the writer is joined, by a seal
    /// that kept everything ([`Journal::seal`]) or by the drop.
    lock: Mutex<Option<Box<dyn StorageLock>>>,
}

impl Journal {
    /// Recovers the journal in `dir` (made when missing) and starts its writer. `replay` gets
    /// every record after `from` (the caller's compaction point), in LSN order, before this
    /// returns; a replay error aborts the open. When this returns `Ok`, every record handed to
    /// `replay` is fully durable (fully synced, or written again into a fully synced segment), so
    /// it is as durable as an acknowledged one. When it returns an error, the caller drops what
    /// the replay built: some of those records may not be on the disk.
    pub fn open(
        storage: Arc<dyn Storage>,
        dir: &Path,
        config: Config,
        from: Lsn,
        replay: &mut dyn FnMut(Record<'_>) -> Result<(), String>,
    ) -> Result<(Self, OpenReport), OpenError> {
        let recovered = recovery::recover(storage.as_ref(), dir, from, replay)?;
        let start = recovered.next_lsn.saturating_sub(1);
        let pending_buf = vec![0u8; MARKER_SLOT];
        let shared = Arc::new(Shared {
            config,
            state: Mutex::new(State {
                pending_buf,
                pending_chunks: Vec::new(),
                pending_inline_flushed: MARKER_SLOT,
                pending_bytes: 0,
                pending_last: 0,
                pending_records: 0,
                pending_ack: false,
                pending_kept: false,
                sync_asked: false,
                closed: false,
                stop: false,
                ended: false,
                stats: JournalStats {
                    next_lsn: recovered.next_lsn,
                    written_lsn: start,
                    durable_lsn: start,
                    full_durable_lsn: start,
                    ..JournalStats::default()
                },
            }),
            wake: Condvar::new(),
            durable: Condvar::new(),
            listeners: Mutex::new(Vec::new()),
            listeners_epoch: AtomicU64::new(0),
            written_listeners: Mutex::new(Vec::new()),
            written_listeners_epoch: AtomicU64::new(0),
            space_listeners: Mutex::new(Vec::new()),
            segments: Mutex::new(recovered.live),
            durable_lsn: AtomicU64::new(start),
            queued: AtomicUsize::new(0),
            closed: AtomicBool::new(false),
        });
        let report = recovered.report;
        let lock = recovered.lock;
        let journal_id = recovered.writer.journal_id;
        let writer =
            Writer::new(shared.clone(), Arc::clone(&storage), dir.to_path_buf(), recovered.writer);
        let handle = std::thread::Builder::new()
            .name("cmux-journal-writer".into())
            .spawn(move || writer.run())
            .map_err(|error| OpenError::Io { what: "writer thread".into(), error })?;
        let journal = Self {
            shared,
            storage,
            dir: dir.to_path_buf(),
            journal_id,
            writer: Mutex::new(Some(handle)),
            lock: Mutex::new(Some(lock)),
        };
        Ok((journal, report))
    }

    /// Appends one record and returns its LSN. A memory copy: no I/O, no wait. The record is
    /// durable once [`Journal::durable_lsn`] reaches the LSN.
    pub fn append(&self, kind: u16, class: Class, payload: &[u8]) -> Result<Lsn, AppendError> {
        self.append_admitted(kind, class, payload, Admit::Limited)
    }

    /// Appends one kept record: a [`Class::Stream`] record (so recovery reads it back as one)
    /// whose change a reply shows once it is written ([`Journal::on_written`]), as
    /// [`Journal::append`] does otherwise. The writer syncs it in idle time
    /// ([`Config::kept_sync_quiet`]) rather than with the next acked batch, which then syncs
    /// only its own records ([crate docs](crate)).
    pub fn append_kept(&self, kind: u16, payload: &[u8]) -> Result<Lsn, AppendError> {
        self.append_admitted(kind, Class::Stream, payload, Admit::Kept)
    }

    /// Appends one control record as [`Journal::append`] does, except that a full queue never
    /// refuses it ([`AppendError::Backlog`]): for a record its caller must not lose to a slow or
    /// failing disk, and appends a bounded number of times (acpmux's `frozen` record, once per
    /// store). Still refused when the journal is closed or the payload is too large.
    pub fn append_control(
        &self,
        kind: u16,
        class: Class,
        payload: &[u8],
    ) -> Result<Lsn, AppendError> {
        self.append_admitted(kind, class, payload, Admit::Control)
    }

    fn append_admitted(
        &self,
        kind: u16,
        class: Class,
        payload: &[u8],
        admit: Admit,
    ) -> Result<Lsn, AppendError> {
        let limited = matches!(admit, Admit::Limited | Admit::Kept);
        if payload.len() > MAX_PAYLOAD_LEN {
            return Err(AppendError::TooLarge);
        }
        // Large payloads (> INLINE_ENCODE_MAX_PAYLOAD) are copied and pre-hashed off the lock so
        // many threads streaming large records do not serialize payload copies under `state`.
        // Small payloads encode directly into the contiguous `pending_buf` in a single SIMD CRC
        // pass, avoiding per-record heap allocation, `Hasher::combine`, and a second writer copy.
        let large = if payload.len() > format::INLINE_ENCODE_MAX_PAYLOAD {
            Some((format::payload_crc(payload), format::unsealed_record(kind, class, payload)))
        } else {
            None
        };
        let mut state = self.shared.lock();
        let size = format::record_len(payload.len());
        if state.closed {
            if let Admit::Reserved { size: room, .. } = admit {
                // The room goes back whether the append is taken or refused.
                self.shared.give_room(room);
            }
            return Err(AppendError::Closed);
        }
        match admit {
            // The reserved room holds the record (never larger: `Reserved::take`).
            Admit::Reserved { size: room, .. } => {
                if room > size {
                    self.shared.give_room(room - size);
                }
            }
            _ => self.shared.take_room(size, limited)?,
        }
        let lsn = state.stats.next_lsn;
        state.stats.next_lsn = lsn.saturating_add(1);
        let was_empty = state.pending_records == 0;
        if let Some((crc, mut record)) = large {
            format::seal_record(&mut record, lsn, &crc);
            let cur = state.pending_buf.len();
            let flushed = state.pending_inline_flushed;
            if cur > flushed {
                state.pending_chunks.push(PendingChunk::Inline { start: flushed, end: cur });
                state.pending_inline_flushed = cur;
            }
            state.pending_chunks.push(PendingChunk::Large(record));
        } else {
            format::encode_record_into(&mut state.pending_buf, lsn, kind, class, payload);
        }
        state.pending_bytes = state.pending_bytes.saturating_add(size);
        state.pending_last = lsn;
        state.pending_records = state.pending_records.saturating_add(1);
        state.pending_ack |= class == Class::Ack;
        state.pending_kept |= matches!(admit, Admit::Kept | Admit::Reserved { kept: true, .. });
        drop(state);
        if was_empty {
            self.shared.wake.notify_one();
        }
        Ok(lsn)
    }

    /// Room in the queue for one record of a `payload_len`-byte payload, refused as
    /// [`Journal::append`] would refuse it now. The room counts toward
    /// [`Config::max_pending_bytes`] until [`Reserved::append`] takes it (or the reservation
    /// drops), so a reserved append is never refused for the queue's size: a caller can reserve,
    /// do its own work (acpmux writes the record's line to a chat's log), then append, with no
    /// lock of its own held across all of its appends. Only [`AppendError::Closed`] refuses it
    /// after the reservation (the writer stopped in between).
    pub fn reserve(&self, payload_len: usize) -> Result<Reserved<'_>, AppendError> {
        if payload_len > MAX_PAYLOAD_LEN {
            return Err(AppendError::TooLarge);
        }
        let size = format::record_len(payload_len);
        // No lock: an append under way, or the writer taking a batch, never holds it up. A
        // close that lands after this check refuses the append instead (`AppendError::Closed`).
        if self.shared.closed.load(Ordering::Acquire) {
            return Err(AppendError::Closed);
        }
        self.shared.take_room(size, true)?;
        Ok(Reserved { journal: self, size, payload_len })
    }

    /// Whether [`Journal::append`] of a `payload_len`-byte payload would be refused now, and why.
    /// A caller that runs this check and its append under one lock of its own, with every append
    /// under that lock, is sure of the append unless the writer stops in between
    /// ([`AppendError::Closed`]): only appends fill the queue, and only the writer empties it.
    pub fn check_append(&self, payload_len: usize) -> Result<(), AppendError> {
        if payload_len > MAX_PAYLOAD_LEN {
            return Err(AppendError::TooLarge);
        }
        if self.shared.lock().closed {
            return Err(AppendError::Closed);
        }
        self.shared.would_take(format::record_len(payload_len), true)
    }

    /// This journal's id (never 0). LSNs are unique only within one id: a journal made again from
    /// nothing (its folder removed) starts another id and may give out LSNs an older one gave. A
    /// caller that keeps an LSN outside the journal keeps the id beside it.
    pub fn journal_id(&self) -> u64 {
        self.journal_id
    }

    /// Every record up to this LSN is synced (survives a crash of any process and a kernel
    /// panic).
    pub fn durable_lsn(&self) -> Lsn {
        self.shared.durable_lsn.load(Ordering::Acquire)
    }

    /// Every record up to this LSN is fully synced (survives a power loss).
    pub fn full_durable_lsn(&self) -> Lsn {
        self.shared.lock().stats.full_durable_lsn
    }

    /// The LSN of the last record appended (0 for none).
    pub fn last_lsn(&self) -> Lsn {
        self.shared.lock().stats.next_lsn.saturating_sub(1)
    }

    pub fn stats(&self) -> JournalStats {
        self.shared.lock().stats.clone()
    }

    /// Calls `listener` with the new durable LSN each time it moves, on the writer thread. It
    /// must return quickly and never wait: it only releases the replies that wait for the LSN.
    /// When the writer stops, the listeners are dropped, so a channel a listener sends on closes.
    pub fn on_durable(&self, listener: impl Fn(Lsn) + Send + Sync + 'static) {
        let mut guard = self.shared.listeners.lock().unwrap_or_else(PoisonError::into_inner);
        guard.push(Arc::new(listener));
        self.shared.listeners_epoch.fetch_add(1, Ordering::Release);
    }

    /// Calls `listener` with the new written LSN each time a batch is written, on the writer
    /// thread, before the batch's sync: every record up to it is in the operating system's
    /// cache, so a kill of any or all processes keeps it (an OS crash or a power loss may not,
    /// until [`Journal::durable_lsn`] reaches it). For a reply that promises only that (a
    /// `Stream` record's change, shown before it is durable). The rules of [`Journal::on_durable`]
    /// hold: return quickly, never wait; dropped when the writer stops.
    pub fn on_written(&self, listener: impl Fn(Lsn) + Send + Sync + 'static) {
        let mut guard =
            self.shared.written_listeners.lock().unwrap_or_else(PoisonError::into_inner);
        guard.push(Arc::new(listener));
        self.shared.written_listeners_epoch.fetch_add(1, Ordering::Release);
    }

    /// Calls `listener` on the writer's thread when a write, sync or segment creation fails for
    /// a full disk or quota, unless the last failure was one already and nothing synced since
    /// ([`JournalStats::out_of_space`]). The writer retries after its backoff as for any failure:
    /// space the listener frees (a reserve file) lets the retry write. The rules of
    /// [`Journal::on_durable`] hold.
    pub fn on_out_of_space(&self, listener: impl Fn() + Send + Sync + 'static) {
        self.shared
            .space_listeners
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(Arc::new(listener));
    }

    /// Ends the reports of the damage that earlier opens found: every open reports it again
    /// ([`OpenReport::damage`]) until the daemon has told the person and calls this. The record
    /// moves into `quarantine/` (kept, never deleted). It renames and syncs folders on the
    /// caller's thread: call it off any request path.
    pub fn clear_damage(&self) -> std::io::Result<()> {
        let _held = self.held()?;
        recovery::clear_damage(self.storage.as_ref(), &self.dir)
    }

    /// The folder's lock, while this handle still holds it: a retirement or a damage clear runs
    /// under the guard, so a seal's handover waits for one under way, and none starts after it
    /// ([`Journal::seal`]).
    fn held(&self) -> std::io::Result<MutexGuard<'_, Option<Box<dyn StorageLock>>>> {
        let held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        if held.is_none() {
            return Err(std::io::Error::other(
                "the journal was sealed: the next open owns its folder",
            ));
        }
        Ok(held)
    }

    /// Deletes the segments that hold no record after `compacted`, the caller's compaction point:
    /// every record at or before it is in the caller's own durable output (its projection,
    /// synced, and the checkpoint that names `compacted`, synced too). A segment is deleted when
    /// the next segment's "previous last LSN" is at or before `compacted` (recovery reads nothing
    /// past that from it), so the newest segment is never deleted. `compacted` is capped at the
    /// durable LSN. Returns how many segments it deleted.
    ///
    /// The only delete in this crate. The caller must open the journal later with a compaction
    /// point at or after `compacted`: recovery skips a segment the point covers, so a crash in
    /// the middle of a retirement, or a delete that a crash takes back, is harmless; an older
    /// compaction point is reported as `Damage::Missing`. It deletes and syncs the folder on the
    /// caller's thread: call it from a background thread, never on a request path. A segment
    /// whose delete fails stays live, and a later call deletes it.
    pub fn retire_through(&self, compacted: Lsn) -> std::io::Result<usize> {
        let _held = self.held()?;
        self.retire_held(compacted)
    }

    /// [`Journal::retire_through`], with the lock's guard held by the caller.
    fn retire_held(&self, compacted: Lsn) -> std::io::Result<usize> {
        let compacted = compacted.min(self.durable_lsn());
        let retiring: Vec<LiveSegment> = {
            let mut live = self.shared.segments.lock().unwrap_or_else(PoisonError::into_inner);
            let count = live
                .windows(2)
                .take_while(|pair| pair.get(1).is_some_and(|next| next.prev_last <= compacted))
                .count();
            live.drain(..count).collect()
        };
        if retiring.is_empty() {
            return Ok(0);
        }
        for (index, segment) in retiring.iter().enumerate() {
            let path = self.dir.join(format::segment_name(segment.seq));
            match self.storage.remove_file(&path) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => {
                    // This one and the rest stay live, ahead of the segments made since.
                    let mut live =
                        self.shared.segments.lock().unwrap_or_else(PoisonError::into_inner);
                    let mut restored = retiring.get(index..).unwrap_or_default().to_vec();
                    restored.append(&mut live);
                    *live = restored;
                    drop(live);
                    self.count_retired(index);
                    return Err(error);
                }
            }
        }
        self.count_retired(retiring.len());
        self.storage.sync_dir(&self.dir)?;
        Ok(retiring.len())
    }

    fn count_retired(&self, count: usize) {
        let mut state = self.shared.lock();
        let retired = u64::try_from(count).unwrap_or(u64::MAX);
        state.stats.segments_retired = state.stats.segments_retired.saturating_add(retired);
    }

    /// Asks the writer to sync record `lsn` at once, and returns: a daemon's reply or event held
    /// for a client until `lsn` is durable asks this, so an acked batch does not wait out the rest
    /// of [`Config::ack_group_window`] while someone waits to see it (the window then groups only
    /// the records nobody waits for). The listeners say when it is durable.
    pub fn ask_durable(&self, lsn: Lsn) {
        let mut state = self.shared.lock();
        self.ask_locked(&mut state, lsn);
    }

    fn ask_locked(&self, state: &mut State, lsn: Lsn) {
        if state.stats.durable_lsn < lsn && lsn < state.stats.next_lsn && !state.sync_asked {
            state.sync_asked = true;
            self.shared.wake.notify_one();
        }
    }

    /// Blocks until record `lsn` is durable. For tests, tools and background threads (a
    /// checkpoint): a daemon's request path never blocks on the disk; it holds its reply until a
    /// listener says the LSN is durable. A wait asks the writer to sync what it wrote at once, so
    /// a `Stream` record it waits for does not wait out [`Config::stream_sync_delay`].
    pub fn wait_durable(&self, lsn: Lsn, timeout: Duration) -> Result<(), WaitError> {
        let deadline = Instant::now().checked_add(timeout);
        let mut state = self.shared.lock();
        self.ask_locked(&mut state, lsn);
        loop {
            if state.stats.durable_lsn >= lsn {
                return Ok(());
            }
            if lsn >= state.stats.next_lsn {
                return Err(WaitError::NotAppended);
            }
            if state.ended {
                return Err(WaitError::WriterEnded);
            }
            let now = Instant::now();
            let left =
                deadline.map_or(Duration::MAX, |deadline| deadline.saturating_duration_since(now));
            if left.is_zero() {
                return Err(WaitError::Timeout);
            }
            state = self
                .shared
                .durable
                .wait_timeout(state, left)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }

    /// Stops appends and waits until every record is fully synced (a clean shutdown and a
    /// handoff: the next process reads all of it). Returns the last LSN. Once everything is
    /// fully synced it hands the folder over: the writer ends and the lock goes, so the next
    /// open takes the journal at once though this handle lives on (a daemon's store outlives its
    /// seal until its process exits). From then on this handle changes no file of the folder:
    /// appends are refused, and retirements and damage clears fail. A seal that fails keeps the
    /// lock: the drop's last attempt may still write what is pending.
    pub fn seal(&self, timeout: Duration) -> Result<Lsn, SealError> {
        self.seal_compacted(timeout, 0)
    }

    /// [`Journal::seal`] for a caller whose compaction point is `compacted` at the seal (its last
    /// checkpoint). When that covers every record, the folder is handed over holding no record:
    /// an empty segment after the last LSN, made fully synced once the writer ended, and every
    /// segment before it retired ([`Journal::retire_through`]). So the next open reads one header,
    /// not the newest segment's records (up to `segment_bytes`, 64 MiB, read at every start: a
    /// clean restart's read grew with the history written since the last rotation). A failure
    /// in this step keeps the segments as they are (the next open reads them, as without it).
    pub fn seal_compacted(&self, timeout: Duration, compacted: Lsn) -> Result<Lsn, SealError> {
        let deadline = Instant::now().checked_add(timeout);
        let mut state = self.shared.lock();
        self.shared.close(&mut state);
        self.shared.wake.notify_one();
        loop {
            let last = state.stats.next_lsn.saturating_sub(1);
            if state.stats.full_durable_lsn >= last {
                drop(state);
                self.end_writer();
                if compacted >= last {
                    // Its failure is not the seal's: every record is fully synced in the
                    // segments it kept, which the next open reads.
                    let _ = self.hand_over_empty(last);
                }
                self.release_lock();
                return Ok(last);
            }
            let now = Instant::now();
            let left =
                deadline.map_or(Duration::MAX, |deadline| deadline.saturating_duration_since(now));
            if left.is_zero() || state.ended {
                return Err(SealError {
                    last_lsn: last,
                    full_durable_lsn: state.stats.full_durable_lsn,
                    failing: state.stats.failing.clone(),
                });
            }
            state = self
                .shared
                .durable
                .wait_timeout(state, left)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }
}

impl Journal {
    /// Ends the writer (one last attempt at what is pending, which a seal that kept everything
    /// leaves empty), then lets go of the lock: the order the lock's docs give. A retirement or a
    /// damage clear under way on another thread ends first: it holds the lock's guard.
    fn hand_over(&self) {
        self.end_writer();
        self.release_lock();
    }

    /// The seal's empty hand-over ([`Journal::seal_compacted`]): the writer ended, every record
    /// through `last` fully synced and in the caller's compaction point. A crash between the new
    /// segment and the deletes leaves segments that recovery skips (the compaction point covers
    /// them) or reads as before.
    fn hand_over_empty(&self, last: Lsn) -> std::io::Result<()> {
        let held = self.held()?;
        let newest =
            self.shared.segments.lock().unwrap_or_else(PoisonError::into_inner).last().copied();
        let Some(newest) = newest else { return Ok(()) };
        // The newest segment holds a record when the last LSN is past the one before it.
        if last > newest.prev_last {
            let header = format::SegmentHeader {
                journal_id: self.journal_id,
                seq: newest.seq.saturating_add(1),
                first_lsn: last.saturating_add(1),
                prev_last: last,
            };
            drop(recovery::make_segment(self.storage.as_ref(), &self.dir, &header)?);
            self.shared
                .segments
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push(LiveSegment { seq: header.seq, prev_last: header.prev_last });
            let mut state = self.shared.lock();
            state.stats.segments_created = state.stats.segments_created.saturating_add(1);
        }
        self.retire_held(last)?;
        drop(held);
        Ok(())
    }

    /// Ends the writer (one last attempt at what is pending, which a seal that kept everything
    /// leaves empty). The lock stays.
    fn end_writer(&self) {
        {
            let mut state = self.shared.lock();
            self.shared.close(&mut state);
            state.stop = true;
        }
        self.shared.wake.notify_one();
        let writer = self.writer.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(handle) = writer {
            let _ = handle.join();
        }
    }

    /// Lets go of the lock, after the writer ended: the next open takes the folder.
    fn release_lock(&self) {
        drop(self.lock.lock().unwrap_or_else(PoisonError::into_inner).take());
    }
}

impl Drop for Journal {
    /// Closes the journal: the writer makes one last attempt to write and fully sync what is
    /// pending, then ends. Call [`Journal::seal`] first for a shutdown that must keep everything.
    fn drop(&mut self) {
        self.hand_over();
    }
}

/// Room for one record in a [`Journal`]'s queue ([`Journal::reserve`]): taken by its append,
/// given back when it drops unused.
#[must_use = "the room is given back when the reservation drops"]
pub struct Reserved<'a> {
    journal: &'a Journal,
    /// The record's size, header included.
    size: usize,
    /// The payload length the room was reserved for: a longer payload is admitted as a plain
    /// append would be.
    payload_len: usize,
}

impl Reserved<'_> {
    /// [`Journal::append`] in the reserved room.
    pub fn append(self, kind: u16, class: Class, payload: &[u8]) -> Result<Lsn, AppendError> {
        self.take(kind, class, payload, false)
    }

    /// [`Journal::append_kept`] in the reserved room.
    pub fn append_kept(self, kind: u16, payload: &[u8]) -> Result<Lsn, AppendError> {
        self.take(kind, Class::Stream, payload, true)
    }

    fn take(self, kind: u16, class: Class, payload: &[u8], kept: bool) -> Result<Lsn, AppendError> {
        let this = std::mem::ManuallyDrop::new(self);
        let admit = if payload.len() <= this.payload_len {
            Admit::Reserved { size: this.size, kept }
        } else {
            // Not what was reserved: the room goes back and the append is checked as usual.
            this.journal.shared.give_room(this.size);
            if kept { Admit::Kept } else { Admit::Limited }
        };
        this.journal.append_admitted(kind, class, payload, admit)
    }
}

impl Drop for Reserved<'_> {
    fn drop(&mut self) {
        self.journal.shared.give_room(self.size);
    }
}
