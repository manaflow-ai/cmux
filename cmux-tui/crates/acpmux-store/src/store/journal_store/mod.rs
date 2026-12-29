//! The event log through one append-only journal (R-DURABILITY S2;
//! `handoff/rewrites/R-DURABILITY/DESIGN.md` 3.3b and 3.3c).
//!
//! Without it, no event-log append is synced: a line a client was told about reaches the disk at
//! the next `flush` (shutdown), so an OS crash or a power loss takes back every line since. With
//! it, each line goes to the chat's `events/*.ndjson` as before, and then one record with the same
//! line goes to `<home>/journal/` (`cmux-journal`: group commit, one sync per batch, a power loss
//! takes back at most the last second, always a suffix). Readers, segments and every file format
//! stay as they are: the logs are the journal's projection, read as before.
//!
//! - Order: the chat's lock (one of a fixed set of stripes, `Inner::chat`) holds from the
//!   journal's reservation to its append, with the log write between, so for each chat the log's
//!   lines are in LSN order. Different chats' appends go on side by side (#47421: under one
//!   store-wide lock, 20 coordinators streaming at once put an update 11 s behind at p95). The
//!   journal's refusals (closed, behind) come before the log write (the reservation holds the
//!   record's room in its queue) and a log's refusal comes before the record, so every record's
//!   line went to the log. A log line may lack its record: a crash between the two, or a record
//!   still in memory at a kill. What must see no append half done (the checkpoint's start, the
//!   seal) waits them out (`Inner::quiet`).
//! - Checkpoint (`<home>/journal-projected.json`, the journal's compaction point): every 30 s while
//!   the journal grew, past 64 MiB of it, at `flush` (shutdown) and before a retention rewrite. It
//!   syncs every log written since the last one and the sessions folder, then writes, durably, an
//!   LSN at or before the journal's durable end that every record up to has its log effect, then
//!   retires the journal segments before it. A failed log sync (in it, at a log's close, or in
//!   `flush_session`) freezes it: a later sync may report success for pages the kernel dropped,
//!   so the journal keeps every line and the store asks the daemon to stop
//!   ([`StoreOps::stop_reason`]). The freeze is a `frozen` record in the journal (a control record
//!   that a full queue never refuses; the journal closes only after the shutdown's last
//!   checkpoint): the open that replays it writes every replayed chat's lines again. A record the
//!   journal still refuses (its writer stopped) leaves a durable marker, `<home>/journal-frozen`,
//!   that the open reads the same way. Ten failed checkpoints in a row ask the daemon to stop
//!   too.
//! - Recovery (open) repairs each log and never deletes a whole line or a folder: see
//!   [`Inner::repair`]. It writes every replayed chat's lines again from the point the journal
//!   takes over, so the first checkpoint after it syncs bytes this process wrote (a killed
//!   daemon's writes may be in the page cache only, and a failed sync's dropped pages still read
//!   back). A chat whose folder is gone is not written again. A log that moved on
//!   without the journal (an older build, after a crash) is left as
//!   it is, and the journal's lines for it go to `<home>/journal-unapplied/`. A chat whose log
//!   cannot be read or written now keeps its lines there in a repair file
//!   (`<id>.<lsn>.repair.ndjson`), which the next open journals again and repairs the chat with;
//!   the checkpoint of every other chat goes on (review of #35562: a hold of the global checkpoint
//!   kept every chat's records). A crash in the middle is repaired by the next open the same way.
//! - Delete: a `forget` record (the replay then drops the chat's earlier journaled lines, so a
//!   chat made again under the same id gets only its own), then the folder's removal, off the
//!   appends' lock and without waiting for the record, then the chat's repair file.
//! - Without a daemon (the build adoption moves a home's chat folders), [`catch_up`] runs this
//!   recovery once, so every acknowledged line is in the logs before they move.
//!
//! - Durability (S2c): [`StoreOps::durability`] gives the last acknowledged LSN and the journal's
//!   durable LSN, for which each connection's outbound gate waits (`server/durable_gate.rs`). A
//!   writer that ends while the store is neither sealed nor dropped (a panic on its thread)
//!   closes that watch and asks the daemon to stop (DESIGN.md decision 9.8).
//! - Seal (a shutdown, [`Store::seal`]): the last checkpoint, then the journal fully synced and
//!   handed over (its writer ends, its lock goes), so the next daemon opens the home at once
//!   while this process still exits; the sealed store writes nothing there after.
//!
//! - Chat metadata (S3a, [`meta`]): a change is a `meta` record with the chat's whole metadata
//!   image, not a `session.json` write: reads see the newest image in an overlay, the checkpoint
//!   writes `session.json` once the record is durable, and the replay writes the newest image of
//!   each chat unless its `session.json` moved on without the journal. The replay never makes a
//!   folder that is gone again: a new chat's first record is acknowledged only once its folder's
//!   entry is synced too ([`new_folders`]), so a folder that is gone was removed, not lost.

use super::*;
use cmux_journal::{AppendError, Class, Damage, Journal, Lsn, OpenError};
use std::sync::atomic::{AtomicBool, AtomicU64};
use std::sync::{Arc, Condvar};
use std::time::{Duration, Instant};

mod checkpoint;
mod fenced;
mod log_lsns;
mod meta;
mod new_folders;
mod space;
#[cfg(any(test, feature = "test-support"))]
pub use space::{RESERVE as DISK_RESERVE, set_test_free};
pub mod repair;
#[cfg(all(test, unix))]
mod seal_tests;

use checkpoint::{frozen_marker, read_checkpoint, remove_checkpoint_temporaries};
pub use fenced::FencedStorage;
#[cfg(any(test, feature = "test-support"))]
#[cfg(test)]
pub(super) use meta::on_settle_hold;
use repair::Replay;
#[cfg(any(test, feature = "test-support"))]
#[cfg(test)]
pub(super) use repair::{FAIL_NEXT_WRITE_BACK, HELD_CAP, STOP_AFTER_CUT};

/// The journal record kinds. (Kind 3, a `cancel` of a line the log refused, was used before the
/// review of #34901 and never shipped: a refused line is never journaled now. Kind 4 is `meta`,
/// `journal_store/meta.rs`; kind 5 was planned for S3 and never used; kind 7 is a `meta` change,
/// `meta::KIND_META_PATCH`.)
const KIND_LOG: u16 = 1;
const KIND_FORGET: u16 = 2;
/// A freeze (a failed sync of the store's files; its reason as text): the open that replays it
/// writes every replayed chat's lines again (`Inner::freeze`).
const KIND_FROZEN: u16 = 6;

const JOURNAL_DIR: &str = "journal";
const CHECKPOINT_NAME: &str = "journal-projected.json";
/// The checkpoint file's schema.
const CHECKPOINT_SCHEMA: &str = "acpmux.journal-projected.v1";
/// A durable marker of a freeze whose `frozen` record may not have reached the journal (refused,
/// or not durable when the journal closed): the next open writes every replayed chat's lines
/// again, as for the record (fail closed; delta review of #35866, D1;
/// `journal_store/checkpoint.rs`).
const FROZEN_NAME: &str = "journal-frozen";
/// Where the journaled lines of a log that recovery leaves as it is go.
const UNAPPLIED_DIR: &str = "journal-unapplied";
const CHECKPOINT_EVERY: Duration = Duration::from_secs(30);
/// Journal bytes past the last checkpoint that wake the checkpointer at once.
pub const CHECKPOINT_BYTES: u64 = 64 * 1024 * 1024;
/// The end of a repair file's name in `journal-unapplied/` ([`Inner::keep_for_repair`]).
const REPAIR_SUFFIX: &str = ".repair.ndjson";
/// In the name of a kept file's temporary copy, before its rename (`Inner::write_kept`).
const KEPT_TEMPORARY: &str = ".ndjson.tmp-";
/// A repair file's first line: `{"schema": REPAIR_SCHEMA, "chat": <id>, "folder": <its identity>}`.
const REPAIR_SCHEMA: &str = "acpmux.journal-repair.v1";
/// Checkpoints in a row that fail before the store asks the daemon to stop: the journal past the
/// last one (what the next open holds in memory) must not grow without end.
const CHECKPOINT_FAILURES_TO_STOP: u32 = 10;
/// The longest a seal waits for the journal's last full sync.
const SEAL_WAIT: Duration = Duration::from_secs(5);
/// The longest an open waits for the journal's lock: a restart overlaps the old daemon's exit.
const LOCK_WAIT: Duration = Duration::from_secs(5);
/// The longest a repair waits for the lines it journals before it cuts a log.
const REPAIR_WAIT: Duration = Duration::from_secs(60);
/// At most this many threads repair the replayed chats' logs at an open (`Inner::repair_all`).
const REPAIR_THREADS: usize = 8;

/// Tests: the seams of one store's checkpointer (`journal_store/checkpoint.rs`), by the store's
/// home: under `cargo test` the tests are threads of one process, and each sees only its own.
#[cfg(any(test, feature = "test-support"))]
#[derive(Default)]
pub struct CheckpointerSeams {
    /// The checkpoint period in milliseconds when not 0 (`Inner::checkpoint_every`).
    pub every_ms: u64,
    /// How many times the checkpointer's loop woke to checkpoint.
    pub wakes: u64,
    /// Stops the checkpointer once, right after it marked itself idle (before its second look).
    pub idle_hold: Option<Hold>,
    /// Stops `Inner::touched` once, right after it took the idle flag (before the timer lock).
    pub touch_hold: Option<Hold>,
}

/// Tests: a stop on one thread: it says so on the first channel, then waits on the second.
#[cfg(any(test, feature = "test-support"))]
pub type Hold = (std::sync::mpsc::Sender<()>, std::sync::mpsc::Receiver<()>);

/// Tests: the test's end of a [`Hold`]: it lets the held thread go when it drops, so every path
/// out of the test releases, a panic included. Bind it after the store: locals drop in reverse
/// order, so an unwind releases before the store's drop waits on the held thread (a held
/// checkpointer keeps the timer lock `JournalStore::drop` takes; #41627 F1).
#[cfg(test)]
pub struct Release(Option<std::sync::mpsc::Sender<()>>);

#[cfg(test)]
impl Release {
    pub fn new(release: std::sync::mpsc::Sender<()>) -> Self {
        Self(Some(release))
    }

    /// Lets the held thread go now.
    pub fn now(self) {}
}

#[cfg(test)]
impl Drop for Release {
    fn drop(&mut self) {
        if let Some(release) = self.0.take() {
            let _ = release.send(());
        }
    }
}

#[cfg(any(test, feature = "test-support"))]
static CHECKPOINTER_SEAMS: Mutex<BTreeMap<PathBuf, CheckpointerSeams>> =
    Mutex::new(BTreeMap::new());

/// Tests: runs `with` on the checkpointer seams of the store at `home`.
#[cfg(any(test, feature = "test-support"))]
pub fn checkpointer_seams<T>(home: &Path, with: impl FnOnce(&mut CheckpointerSeams) -> T) -> T {
    let mut seams = CHECKPOINTER_SEAMS.lock_or_recover();
    with(seams.entry(home.to_path_buf()).or_default())
}

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Tests: the next removal of a chat's folder in `Store::delete` on this thread fails.
    pub static FAIL_NEXT_FOLDER_REMOVAL: std::cell::Cell<bool> =
        const { std::cell::Cell::new(false) };
    /// Tests: a failed sync on this thread stops right before it freezes the store.
    pub static HOLD_BEFORE_FREEZE: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: the next sync of the store's files on this thread (`Inner::counted_sync`) stops
    /// once it is under way, before it syncs.
    pub static HOLD_IN_SYNC: log_sync::HoldSlot = const { std::cell::RefCell::new(None) };
    /// Tests: a checkpoint on this thread stops right after its start, where it read `frozen`,
    /// the LSN and the chats to sync.
    pub static HOLD_AFTER_START: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: the next log write on this thread stops right after the write
    /// ([`pause_next_log_write_on_this_thread`]).
    static PAUSE_AFTER_LOG_WRITE: log_sync::HoldSlot = const { std::cell::RefCell::new(None) };
    /// Tests: a read on this thread says so, once, when it has read and waits for an append
    /// under way (`Inner::fenced`).
    pub static NOTE_AT_READ_FENCE: log_sync::Note = const { std::cell::RefCell::new(None) };
    /// Tests: a read on this thread stops once at the read fence, before it waits for its
    /// chat's append under way (`Inner::fenced`).
    pub static HOLD_AT_READ_FENCE: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: the next `frozen` record a freeze on this thread appends is refused, as when the
    /// journal's writer stopped (`AppendError::Closed`).
    pub static FAIL_FROZEN_RECORD: std::cell::Cell<bool> =
        const { std::cell::Cell::new(false) };
    /// Tests: a freeze on this thread stops right before it writes its fallback marker (off any
    /// sync's count).
    pub static HOLD_BEFORE_FROZEN_MARKER: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
}

/// Tests: the stop of [`HOLD_BEFORE_FROZEN_MARKER`].
#[cfg(any(test, feature = "test-support"))]
fn hold_before_frozen_marker() {
    log_sync::hold(&HOLD_BEFORE_FROZEN_MARKER);
}

/// Tests: the stop of [`HOLD_AFTER_START`].
#[cfg(any(test, feature = "test-support"))]
fn hold_after_start() {
    log_sync::hold(&HOLD_AFTER_START);
}

/// Tests: the stop of [`HOLD_BEFORE_FREEZE`].
#[cfg(any(test, feature = "test-support"))]
fn hold_before_freeze() {
    log_sync::hold(&HOLD_BEFORE_FREEZE);
}

/// Tests: the stop of [`HOLD_IN_SYNC`].
#[cfg(any(test, feature = "test-support"))]
fn hold_in_sync() {
    log_sync::hold(&HOLD_IN_SYNC);
}

/// Tests: the next log write made on this thread stops right after the write (the appends' lock
/// held, as at that point in a real append), says so on `arrived` and waits for `release`. Only
/// this thread's write: under `cargo test` a binary's tests are threads of one process, and a
/// process-wide pause let one test's append take another test's (#36142).
#[cfg(any(test, feature = "test-support"))]
pub fn pause_next_log_write_on_this_thread(
    arrived: std::sync::mpsc::Sender<()>,
    release: std::sync::mpsc::Receiver<()>,
) {
    PAUSE_AFTER_LOG_WRITE.with(|slot| *slot.borrow_mut() = Some((arrived, release)));
}

/// Tests: the next read on this thread stops once at the read fence (after its read, before it
/// waits for its chat's append under way), says so on `arrived` and waits for `release`.
#[cfg(any(test, feature = "test-support"))]
pub fn hold_next_read_fence_on_this_thread(
    arrived: std::sync::mpsc::Sender<()>,
    release: std::sync::mpsc::Receiver<()>,
) {
    HOLD_AT_READ_FENCE.with(|slot| *slot.borrow_mut() = Some((arrived, release)));
}

impl Inner {
    /// Runs `read` of chat `id`, then waits for an append of that chat under way to end (its
    /// stripe's lock taken and let go, [`Inner::chat`]): every line `read` saw has its record
    /// appended by the time this returns. Another chat's append is not waited for (#47421: with
    /// 20 coordinators streaming, every page read waited behind every chat's append), unless
    /// the two chats share a stripe, and then only for that one append.
    fn fenced<T>(&self, id: &str, read: impl FnOnce() -> T) -> T {
        let out = read();
        #[cfg(any(test, feature = "test-support"))]
        log_sync::note(&NOTE_AT_READ_FENCE, "waits at the read fence");
        #[cfg(any(test, feature = "test-support"))]
        log_sync::hold(&HOLD_AT_READ_FENCE);
        drop(self.chat(id).lock_or_recover());
        out
    }

    /// The lock of chat `id`'s stripe: held by its append from the journal's reservation to the
    /// record, so the chat's log lines are in LSN order. A fixed set of locks, not one per chat:
    /// it never grows with the chats, and an append takes no store-wide lock to find it.
    fn chat(&self, id: &str) -> &Mutex<()> {
        use std::hash::{Hash, Hasher};
        // `DefaultHasher::new` has fixed keys: a chat keeps its stripe for the process's life.
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        id.hash(&mut hasher);
        let stripes = u64::try_from(APPEND_STRIPES).unwrap_or(1);
        let stripe =
            usize::try_from(hasher.finish().checked_rem(stripes).unwrap_or(0)).unwrap_or(0);
        self.chats.get(stripe).unwrap_or(&self.chats_fallback)
    }

    /// Waits for every log append under way to end and holds new ones off its log write (they
    /// wait before their journal reservation): for what must see no append half done, between
    /// its line and its record, or between its record and `order` (the checkpoint's read of
    /// `applied` and `dirty`, the seal).
    fn quiet(&self) -> std::sync::RwLockWriteGuard<'_, ()> {
        self.appending.write().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

/// The chats' append locks ([`Inner::chat`]): enough that the chats streaming at once rarely
/// share one (20 chats over 1,024 stripes: about one pair in five runs).
const APPEND_STRIPES: usize = 1024;

/// Tests: the stop of [`PAUSE_AFTER_LOG_WRITE`].
#[cfg(any(test, feature = "test-support"))]
fn pause_after_log_write() {
    log_sync::hold(&PAUSE_AFTER_LOG_WRITE);
}

pub struct JournalStore {
    inner: Arc<Inner>,
    checkpointer: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// `acpmux-journal-folders` ([`new_folders`]).
    folder_syncer: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// What the journal's open reported (the tests read it).
    #[cfg(test)]
    opened: cmux_journal::OpenReport,
}

struct Inner {
    local: LocalStore,
    journal: Journal,
    home: PathBuf,
    /// The store's bookkeeping. A log append takes it only after its line and record, for a
    /// moment: the appends of different chats go on side by side ([`Inner::chat`],
    /// [`Inner::quiet`]).
    order: Mutex<Order>,
    /// Each stripe of chats' append lock ([`Inner::chat`]).
    chats: Box<[Mutex<()>]>,
    /// Never taken: `chats` has every stripe [`Inner::chat`] computes.
    chats_fallback: Mutex<()>,
    /// Read-held by every log append from its journal reservation to its note in `order`
    /// ([`Inner::quiet`]).
    appending: std::sync::RwLock<()>,
    /// One checkpoint at a time.
    checkpointing: Mutex<()>,
    /// The seal began (`Store::seal`): a checkpoint writes no `session.json` from here on, and one
    /// under way stops before its next one ([`checkpoint`] module, `Inner::last_checkpoint`).
    sealing: AtomicBool,
    timer: Mutex<Timer>,
    wake: Condvar,
    /// Why the daemon must stop (`StoreOps::stop_reason`).
    stop: tokio::sync::watch::Sender<Option<String>>,
    /// The LSN of the last `Ack` record appended (`StoreOps::durability`).
    acked: Arc<AtomicU64>,
    /// The LSN of the last record of a kept change appended (`ShowAfter::Written`,
    /// `StoreOps::durability`).
    kept: Arc<AtomicU64>,
    /// The journal's written LSN, fed by its writer; closed when the writer ends.
    written: tokio::sync::watch::Receiver<u64>,
    /// The durable LSN the outbound gate waits for: the journal's, fed by its writer, held below
    /// a new chat's record until its folder is synced ([`new_folders`]); closed when the writer
    /// ends.
    durable: tokio::sync::watch::Receiver<u64>,
    /// New chats' folders not synced yet, and the syncer's state ([`new_folders`]).
    new_folders: Arc<new_folders::NewFolders>,
    /// The store ends (sealed, or being dropped): its writer's end is not a failure.
    ending: Arc<AtomicBool>,
    /// Syncs of the store's files under way that freeze it when they fail
    /// (`Inner::counted_sync`): a checkpoint waits for those under way before it writes its LSN.
    syncs: checkpoint::SyncsUnderWay,
    /// The checkpointer sleeps until a change (`Inner::touched`), with nothing to checkpoint.
    idle: AtomicBool,
    /// Held while a chat's folder is removed or its `session.json` written from the overlay
    /// (`journal_store/meta.rs`).
    folders: Mutex<()>,
    /// The full disk's state: while full, every change is refused at once ([`space`]).
    space: Arc<space::Space>,
}

/// Owned by the journal's durable listener, which the writer drops when it ends: a writer that
/// ended while the store was not being dropped (a panic on its thread) asks the daemon to stop
/// (DESIGN.md decision 9.8), and the durable watch it fed closes.
struct WriterEnded {
    stop: tokio::sync::watch::Sender<Option<String>>,
    ending: Arc<AtomicBool>,
}

impl Drop for WriterEnded {
    fn drop(&mut self) {
        if self.ending.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        tracing::error!("the event journal's writer ended: no change can be acknowledged");
        self.stop.send_if_modified(|reason| {
            let unset = reason.is_none();
            if unset {
                *reason = Some("the event journal's writer ended".into());
            }
            unset
        });
    }
}

#[derive(Default)]
struct Order {
    /// Every journal record up to this LSN has its log effect done (a line written, a chat
    /// deleted).
    applied: Lsn,
    /// The LSN of the last checkpoint.
    checkpointed: Lsn,
    /// Chats whose log was written since the last checkpoint.
    dirty: BTreeSet<String>,
    /// Journal payload bytes since the last checkpoint.
    bytes: u64,
    /// A log sync failed: the checkpoint stays until a restart writes the logs again.
    frozen: bool,
    /// Checkpoints in a row that failed.
    failures: u32,
    /// The open reported damage: cleared (`Journal::clear_damage`) after the next checkpoint.
    damage: bool,
    /// The repair files of the chats whose repair failed at the open (`journal-unapplied/`): a
    /// delete removes its chat's.
    repairs: BTreeMap<String, PathBuf>,
    /// Each chat's newest metadata image that its `session.json` does not hold yet (S3a,
    /// `journal_store/meta.rs`): reads see it first, the checkpoint writes it.
    metas: BTreeMap<String, meta::Pending>,
    /// What this process last journaled of each chat's metadata: the base of its next change's
    /// record, which holds only the fields that changed (`journal_store/meta.rs`).
    images: HashMap<String, meta::LastImage>,
    /// The log segments whose verified bytes the open's repair wrote back over themselves: the
    /// next checkpoint syncs them before it retires their records. A killed daemon's writes may
    /// be in the page cache only, and a previous run's failed sync may have dropped pages that
    /// still read back; the write marked the range dirty again, so the sync puts the bytes on the
    /// disk whatever happened before (delta review 2 of #35866, D2). The checkpoint only syncs:
    /// a file put at the path since is never written (delta review 3, D3). A delete drops its
    /// chat's.
    read_segments: BTreeMap<PathBuf, repair::WrittenBack>,
    /// How many more written-back segments the open may keep open (`repair::held_cap`).
    held_left: usize,
    /// The open replayed a `frozen` record (a previous run's failed sync) or found the freeze
    /// marker: its repair writes every replayed chat's lines again.
    rewrite_all: bool,
    /// The open found the freeze marker (`FROZEN_NAME`): the first checkpoint that succeeds
    /// removes it.
    marker: bool,
    /// Chats whose lines the open took from a repair file (`journal_store/repair.rs`): written
    /// again too, as their earlier repair could not write them.
    rewrite: BTreeSet<String>,
    /// An upper bound of the LSN of each chat's newest log record in this process (an append, or
    /// the open's replay and repair). A chat without one has no log record past the checkpoint
    /// the open started from: a retention rewrite of a chat at or below the checkpoint needs no
    /// checkpoint of its own (`StoreOps::commit_compaction`).
    log_lsn: HashMap<String, Lsn>,
    /// Each chat's log records not yet known durable, by seq: what `Store::sync_log_through`
    /// waits for ([`log_lsns`]).
    log_lsns: HashMap<String, log_lsns::LogLsns>,
    /// The shutdown's last checkpoint ran (`Inner::last_checkpoint`): the home is the next
    /// daemon's, so no checkpoint, metadata image or retirement is written from here on.
    sealed: bool,
    /// The shutdown's last checkpoint left the chats' new lines and metadata images to the next
    /// daemon's replay of the journal (`checkpoint::Inner::checkpoint_once`): no LSN written, and
    /// no work undone.
    left_to_replay: bool,
}

impl Order {
    /// Whether a checkpoint has anything to do.
    fn has_work(&self) -> bool {
        self.applied > self.checkpointed
            || !self.dirty.is_empty()
            || !self.metas.is_empty()
            || !self.read_segments.is_empty()
            || self.marker
    }
}

#[derive(Default)]
struct Timer {
    stop: bool,
    /// A checkpoint is wanted now (the journal grew past `CHECKPOINT_BYTES`).
    wanted: bool,
}

impl JournalStore {
    pub fn open(
        config: &StoreConfig,
        home: &Path,
        storage: Arc<dyn cmux_journal::Storage>,
        journal_config: cmux_journal::Config,
    ) -> Result<Self> {
        remove_checkpoint_temporaries(home);
        let local = LocalStore::new(home.join("sessions"), config.segment_bytes)?;
        if let Some(min_bytes) = config.blob_offload_min_bytes {
            local.set_blob_offload_min_bytes(min_bytes);
        }
        let from = read_checkpoint(home)?;
        let marker = frozen_marker(home);
        let (journal, report, mut replay) =
            open_journal(storage, &home.join(JOURNAL_DIR), journal_config, from)?;
        // Where a big home's store open goes, in `daemon status` (`gauges.rs`): the journal's
        // read and replay, then its apply to the chats' logs below.
        crate::gauges::global().mark("journal replayed");
        for damage in &report.damage {
            match damage {
                // The checkpoint is never past the journal's durable end, so only a journal that
                // lost synced records or a checkpoint file put back from elsewhere says this.
                Damage::Ahead { .. } => {
                    tracing::warn!(?damage, "the event journal ends before its checkpoint");
                }
                _ => tracing::error!(?damage, "the event journal could not read some records"),
            }
        }
        let (stop, _) = tokio::sync::watch::channel(None);
        let ending = Arc::new(AtomicBool::new(false));
        let (durable_tx, durable) = tokio::sync::watch::channel(journal.durable_lsn());
        // The listener owns the only strong handle: the watch closes when the writer ends.
        let durable_tx = Arc::new(durable_tx);
        let new_folders = Arc::new(new_folders::NewFolders::new(
            Arc::downgrade(&durable_tx),
            journal.durable_lsn(),
        ));
        let ended = WriterEnded { stop: stop.clone(), ending: Arc::clone(&ending) };
        let reported = Arc::clone(&new_folders);
        journal.on_durable(move |lsn| {
            let _owned = &ended;
            reported.journal_durable(lsn, &durable_tx);
        });
        // Owned by the listener too: the watch closes when the writer ends.
        let (written_tx, written) = tokio::sync::watch::channel(journal.stats().written_lsn);
        journal.on_written(move |lsn| {
            written_tx.send_if_modified(|was| {
                let moved = lsn > *was;
                if moved {
                    *was = lsn;
                }
                moved
            });
        });
        let space = space::Space::open(home, Arc::clone(&ending));
        let full = Arc::clone(&space);
        journal.on_out_of_space(move || {
            full.enter("the event journal's writer got no space");
        });
        let inner = Arc::new(Inner {
            local,
            journal,
            home: home.to_path_buf(),
            order: Mutex::new(Order {
                checkpointed: from,
                damage: !report.damage.is_empty(),
                rewrite_all: replay.frozen || marker,
                marker,
                held_left: repair::held_cap(),
                ..Order::default()
            }),
            chats: (0..APPEND_STRIPES).map(|_| Mutex::new(())).collect(),
            chats_fallback: Mutex::new(()),
            appending: std::sync::RwLock::new(()),
            checkpointing: Mutex::new(()),
            sealing: AtomicBool::new(false),
            timer: Mutex::new(Timer::default()),
            wake: Condvar::new(),
            stop,
            acked: Arc::new(AtomicU64::new(0)),
            kept: Arc::new(AtomicU64::new(0)),
            written,
            durable,
            new_folders,
            ending,
            syncs: checkpoint::SyncsUnderWay::default(),
            folders: Mutex::new(()),
            idle: AtomicBool::new(false),
            space,
        });
        // The lines of chats whose repair failed at an earlier open, journaled again first.
        inner.take_repairs(&mut replay);
        inner.apply(replay)?;
        crate::gauges::global().mark("journal applied");
        // The checkpoint after replay runs on the checkpointer's thread at once, not here: its
        // syncs must not hold up store open and request handling (6.1 s for 300 chats on a loaded
        // Mac, fleet 59175d6b). The daemon already bound its socket before opening this store.
        if inner.order.lock_or_recover().has_work() {
            inner.timer.lock_or_recover().wanted = true;
        }
        let store = Self {
            inner,
            checkpointer: Mutex::new(None),
            folder_syncer: Mutex::new(None),
            #[cfg(test)]
            opened: report,
        };
        // A thread that does not start drops `store`, which stops and joins the other.
        let worker = Arc::clone(&store.inner);
        let folder_syncer = std::thread::Builder::new()
            .name("acpmux-journal-folders".into())
            // At the daemon's disk tier, as the journal writer: a new chat's reply waits for it.
            .spawn(move || worker.run_folder_syncer())
            .context("start the event journal's folder syncer")?;
        *store.folder_syncer.lock_or_recover() = Some(folder_syncer);
        let worker = Arc::clone(&store.inner);
        let checkpointer = std::thread::Builder::new()
            .name("acpmux-journal-checkpoint".into())
            .spawn(move || {
                // Its syncs and retirements are background work: they yield the disk to the
                // person's apps (`qos::background_thread`), while replies wait only on the
                // journal writer, which keeps the daemon's tier.
                crate::qos::background_thread();
                worker.run_checkpointer()
            })
            .context("start the event journal's checkpointer")?;
        *store.checkpointer.lock_or_recover() = Some(checkpointer);
        Ok(store)
    }
}

mod open_helpers;
pub use open_helpers::catch_up;
use open_helpers::open_journal;
#[cfg(any(test, feature = "test-support"))]
pub use open_helpers::open_with_journal;

mod record_codec;
#[cfg(any(test, feature = "test-support"))]
#[cfg(test)]
pub(super) use record_codec::decode_log_for_test;
use record_codec::{decode_log, encode_log, line_seq};

// ---------------------------------------------------------------- the store

mod ops_impl;
mod store_impl;
