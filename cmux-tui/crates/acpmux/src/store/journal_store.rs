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
//!   ([`Store::stop_reason`]). The freeze is a `frozen` record in the journal (a control record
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
//! - Durability (S2c): [`Store::durability`] gives the last acknowledged LSN and the journal's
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
#[cfg(test)]
pub(crate) use space::{RESERVE as DISK_RESERVE, set_test_free};
pub(super) mod repair;
#[cfg(all(test, acpmux_tests_rest, unix))]
mod seal_tests;

use checkpoint::{frozen_marker, read_checkpoint, remove_checkpoint_temporaries};
pub(super) use fenced::FencedStorage;
#[cfg(test)]
pub(super) use meta::on_settle_hold;
use repair::Replay;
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
const CHECKPOINT_BYTES: u64 = 64 * 1024 * 1024;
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
#[cfg(test)]
#[derive(Default)]
pub(crate) struct CheckpointerSeams {
    /// The checkpoint period in milliseconds when not 0 (`Inner::checkpoint_every`).
    pub(crate) every_ms: u64,
    /// How many times the checkpointer's loop woke to checkpoint.
    pub(crate) wakes: u64,
    /// Stops the checkpointer once, right after it marked itself idle (before its second look).
    pub(crate) idle_hold: Option<Hold>,
    /// Stops `Inner::touched` once, right after it took the idle flag (before the timer lock).
    pub(crate) touch_hold: Option<Hold>,
}

/// Tests: a stop on one thread: it says so on the first channel, then waits on the second.
#[cfg(test)]
pub(crate) type Hold = (std::sync::mpsc::Sender<()>, std::sync::mpsc::Receiver<()>);

/// Tests: the test's end of a [`Hold`]: it lets the held thread go when it drops, so every path
/// out of the test releases, a panic included. Bind it after the store: locals drop in reverse
/// order, so an unwind releases before the store's drop waits on the held thread (a held
/// checkpointer keeps the timer lock `JournalStore::drop` takes; #41627 F1).
#[cfg(test)]
pub(crate) struct Release(Option<std::sync::mpsc::Sender<()>>);

#[cfg(test)]
impl Release {
    pub(crate) fn new(release: std::sync::mpsc::Sender<()>) -> Self {
        Self(Some(release))
    }

    /// Lets the held thread go now.
    pub(crate) fn now(self) {}
}

#[cfg(test)]
impl Drop for Release {
    fn drop(&mut self) {
        if let Some(release) = self.0.take() {
            let _ = release.send(());
        }
    }
}

#[cfg(test)]
static CHECKPOINTER_SEAMS: Mutex<BTreeMap<PathBuf, CheckpointerSeams>> =
    Mutex::new(BTreeMap::new());

/// Tests: runs `with` on the checkpointer seams of the store at `home`.
#[cfg(test)]
pub(crate) fn checkpointer_seams<T>(
    home: &Path,
    with: impl FnOnce(&mut CheckpointerSeams) -> T,
) -> T {
    let mut seams = CHECKPOINTER_SEAMS.lock_or_recover();
    with(seams.entry(home.to_path_buf()).or_default())
}

#[cfg(test)]
thread_local! {
    /// Tests: the next removal of a chat's folder in `Store::delete` on this thread fails.
    pub(crate) static FAIL_NEXT_FOLDER_REMOVAL: std::cell::Cell<bool> =
        const { std::cell::Cell::new(false) };
    /// Tests: a failed sync on this thread stops right before it freezes the store.
    pub(crate) static HOLD_BEFORE_FREEZE: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: the next sync of the store's files on this thread (`Inner::counted_sync`) stops
    /// once it is under way, before it syncs.
    pub(crate) static HOLD_IN_SYNC: log_sync::HoldSlot = const { std::cell::RefCell::new(None) };
    /// Tests: a checkpoint on this thread stops right after its start, where it read `frozen`,
    /// the LSN and the chats to sync.
    pub(crate) static HOLD_AFTER_START: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: the next log write on this thread stops right after the write
    /// ([`pause_next_log_write_on_this_thread`]).
    static PAUSE_AFTER_LOG_WRITE: log_sync::HoldSlot = const { std::cell::RefCell::new(None) };
    /// Tests: a read on this thread says so, once, when it has read and waits for an append
    /// under way (`Inner::fenced`).
    pub(crate) static NOTE_AT_READ_FENCE: log_sync::Note = const { std::cell::RefCell::new(None) };
    /// Tests: a read on this thread stops once at the read fence, before it waits for its
    /// chat's append under way (`Inner::fenced`).
    pub(crate) static HOLD_AT_READ_FENCE: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: the next `frozen` record a freeze on this thread appends is refused, as when the
    /// journal's writer stopped (`AppendError::Closed`).
    pub(crate) static FAIL_FROZEN_RECORD: std::cell::Cell<bool> =
        const { std::cell::Cell::new(false) };
    /// Tests: a freeze on this thread stops right before it writes its fallback marker (off any
    /// sync's count).
    pub(crate) static HOLD_BEFORE_FROZEN_MARKER: log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
}

/// Tests: the stop of [`HOLD_BEFORE_FROZEN_MARKER`].
#[cfg(test)]
fn hold_before_frozen_marker() {
    log_sync::hold(&HOLD_BEFORE_FROZEN_MARKER);
}

/// Tests: the stop of [`HOLD_AFTER_START`].
#[cfg(test)]
fn hold_after_start() {
    log_sync::hold(&HOLD_AFTER_START);
}

/// Tests: the stop of [`HOLD_BEFORE_FREEZE`].
#[cfg(test)]
fn hold_before_freeze() {
    log_sync::hold(&HOLD_BEFORE_FREEZE);
}

/// Tests: the stop of [`HOLD_IN_SYNC`].
#[cfg(test)]
fn hold_in_sync() {
    log_sync::hold(&HOLD_IN_SYNC);
}

/// Tests: the next log write made on this thread stops right after the write (the appends' lock
/// held, as at that point in a real append), says so on `arrived` and waits for `release`. Only
/// this thread's write: under `cargo test` a binary's tests are threads of one process, and a
/// process-wide pause let one test's append take another test's (#36142).
#[cfg(test)]
pub(crate) fn pause_next_log_write_on_this_thread(
    arrived: std::sync::mpsc::Sender<()>,
    release: std::sync::mpsc::Receiver<()>,
) {
    PAUSE_AFTER_LOG_WRITE.with(|slot| *slot.borrow_mut() = Some((arrived, release)));
}

/// Tests: the next read on this thread stops once at the read fence (after its read, before it
/// waits for its chat's append under way), says so on `arrived` and waits for `release`.
#[cfg(test)]
pub(crate) fn hold_next_read_fence_on_this_thread(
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
        #[cfg(test)]
        log_sync::note(&NOTE_AT_READ_FENCE, "waits at the read fence");
        #[cfg(test)]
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
        let stripe = usize::try_from(hasher.finish() % stripes).unwrap_or(0);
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
#[cfg(test)]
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
    /// Why the daemon must stop (`Store::stop_reason`).
    stop: tokio::sync::watch::Sender<Option<String>>,
    /// The LSN of the last `Ack` record appended (`Store::durability`).
    acked: Arc<AtomicU64>,
    /// The LSN of the last record of a kept change appended (`ShowAfter::Written`,
    /// `Store::durability`).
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
    /// checkpoint of its own (`Store::commit_compaction`).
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
    pub(super) fn open(
        config: &StoreConfig,
        home: &Path,
        storage: Arc<dyn cmux_journal::Storage>,
        journal_config: cmux_journal::Config,
    ) -> Result<Self> {
        remove_checkpoint_temporaries(home);
        let local = LocalStore::new(home.join("sessions"), config.segment_bytes)?;
        let from = read_checkpoint(home)?;
        let marker = frozen_marker(home);
        let (journal, report, mut replay) =
            open_journal(storage, &home.join(JOURNAL_DIR), journal_config, from)?;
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

    /// What the journal's open reported.
    #[cfg(test)]
    pub(super) fn opened(&self) -> &cmux_journal::OpenReport {
        &self.opened
    }

    /// Tests: the written-back segments listed for the next checkpoint (`Order::read_segments`):
    /// how many the open keeps open, and how many it closed.
    #[cfg(test)]
    pub(super) fn written_back(&self) -> (usize, usize) {
        let order = self.inner.order.lock_or_recover();
        let held = order
            .read_segments
            .values()
            .filter(|written| matches!(written, repair::WrittenBack::Held(_)))
            .count();
        (held, order.read_segments.len().saturating_sub(held))
    }
}

/// [`super::open`] with the journal on `storage` (a simulated file system in the crash tests) and
/// its own limits.
#[cfg(test)]
pub(crate) fn open_with_journal(
    config: &StoreConfig,
    root: &Path,
    storage: Arc<dyn cmux_journal::Storage>,
    journal: cmux_journal::Config,
) -> Result<Box<dyn Store>> {
    Ok(Box::new(JournalStore::open(config, root, storage, journal)?))
}

/// Opens the journal, replaying the records after `from`; waits up to [`LOCK_WAIT`] while another
/// process holds it (the daemon before a restart, still exiting).
fn open_journal(
    storage: Arc<dyn cmux_journal::Storage>,
    dir: &Path,
    config: cmux_journal::Config,
    from: Lsn,
) -> Result<(Journal, cmux_journal::OpenReport, Replay)> {
    let deadline = Instant::now().checked_add(LOCK_WAIT);
    loop {
        let mut replay = Replay::default();
        let opened =
            Journal::open(Arc::clone(&storage), dir, config.clone(), from, &mut |record| {
                replay.take(record)
            });
        match opened {
            Ok((journal, report)) => return Ok((journal, report, replay)),
            Err(OpenError::Locked)
                if deadline.is_some_and(|deadline| Instant::now() < deadline) =>
            {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(error) => anyhow::bail!("open the event journal: {error}"),
        }
    }
}

/// A journal a run left behind is replayed into the logs, checkpointed and retired, so the home's
/// `sessions/` hold every acknowledged change on their own (`store::catch_up_journal`; DESIGN.md
/// 3.3c, the catch-up of 3.6). Nothing to do when there is no journal.
pub(super) fn catch_up(config: &StoreConfig, home: &Path) -> Result<()> {
    if crate::home_fs::symlink_metadata(home.join(JOURNAL_DIR)).is_err() {
        return Ok(());
    }
    let store = JournalStore::open(
        config,
        home,
        Arc::new(FencedStorage::daemon()),
        cmux_journal::Config::default(),
    )?;
    store.inner.checkpoint()?;
    Store::seal(&store);
    Ok(())
}

// ---------------------------------------------------------------- records

fn encode_log(id: &str, line: &[u8]) -> Vec<u8> {
    let len = u32::try_from(id.len()).unwrap_or(u32::MAX);
    let mut payload =
        Vec::with_capacity(4usize.saturating_add(id.len()).saturating_add(line.len()));
    payload.extend_from_slice(&len.to_le_bytes());
    payload.extend_from_slice(id.as_bytes());
    payload.extend_from_slice(line);
    payload
}

/// [`decode_log`], for the tests that read the journal itself.
#[cfg(test)]
pub(super) fn decode_log_for_test(payload: &[u8]) -> Option<(String, &[u8])> {
    decode_log(payload)
}

fn decode_log(payload: &[u8]) -> Option<(String, &[u8])> {
    let len = usize::try_from(u32::from_le_bytes(payload.get(..4)?.try_into().ok()?)).ok()?;
    let end = 4usize.checked_add(len)?;
    let id = std::str::from_utf8(payload.get(4..end)?).ok()?;
    Some((id.to_owned(), payload.get(end..)?))
}

/// The `seq` of a whole log line, or `None` when it does not read.
fn line_seq(line: &[u8]) -> Option<u64> {
    record_seq(line).or_else(|| parse_record(line).ok().map(|record| record.seq))
}

// ---------------------------------------------------------------- the store

impl JournalStore {
    fn journal_error(error: AppendError) -> anyhow::Error {
        if error == AppendError::Closed {
            tracing::error!("the event journal is closed: no event is stored");
        }
        anyhow::anyhow!("the event journal: {error}")
    }
}

impl Store for JournalStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.inner.list_metas()
    }
    fn unlisted(&self) -> Vec<String> {
        Store::unlisted(&self.inner.local)
    }
    /// The overlay's image first ([`meta`]), then `session.json`: a checkpoint drops an image
    /// only after its file holds it.
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        match self.inner.pending_meta(id) {
            Some(meta) => Ok(Some(meta)),
            None => Store::load(&self.inner.local, id),
        }
    }
    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        match self.inner.pending_meta(id) {
            Some(meta) => Ok(Some(meta)),
            None => Store::load_startup(&self.inner.local, id),
        }
    }
    /// A `meta` record and the overlay; the checkpoint writes `session.json` ([`meta`]).
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save_meta(meta, ShowAfter::Durable).map(drop)
    }
    /// A `Stream` `meta` record: written in the journal's next batch, synced after
    /// ([`super::durability`]).
    fn save_kept(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save_meta(meta, ShowAfter::Written).map(drop)
    }
    /// The digest of the image's fields, from the hashes the save makes for its patch anyway.
    fn save_digest(&self, meta: &SessionMeta, keep: ShowAfter) -> Result<Option<MetaDigest>> {
        self.inner.save_meta(meta, keep).map(Some)
    }
    fn digest(&self, meta: &SessionMeta) -> Option<MetaDigest> {
        self.inner.meta_digest(meta).ok()
    }
    /// The line to the log first, then its record ([module docs](self)). Under the chat's
    /// stripe lock, not a store-wide one: the journal's room is reserved first (so the record
    /// is taken once its line is written), and `order` is taken only for the bookkeeping after.
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        let mut line = serde_json::to_string(record)?;
        line.push('\n');
        super::note_write_budget(record, line.len());
        let kind = record_class(record);
        let class = if kind == RecordClass::Acked { Class::Ack } else { Class::Stream };
        let payload = encode_log(id, line.as_bytes());
        let inner = &self.inner;
        let _chat = inner.chat(id).lock_or_recover();
        let _appending = inner.appending.read().unwrap_or_else(std::sync::PoisonError::into_inner);
        // A full disk: refused before anything is written ([`space`]).
        inner.space.refuse()?;
        // The record's room in the journal's queue, held until its append: refused here, before
        // the log write, never after it unless the writer stops in between.
        let room = inner.journal.reserve(payload.len()).map_err(JournalStore::journal_error)?;
        // Refused once the store is sealed (the seal waits out this append: `Inner::quiet`).
        inner.local.append_line(id, line.as_bytes())?;
        #[cfg(test)]
        pause_after_log_write();
        // Refused only if the writer stopped since the reservation: the line is in the log
        // without its record, as after a crash between the two.
        // A kept change's line is synced in the journal's idle time (`cmux_journal` crate docs).
        let lsn = if kind == RecordClass::Kept {
            room.append_kept(KIND_LOG, &payload)
        } else {
            room.append(KIND_LOG, class, &payload)
        }
        .map_err(JournalStore::journal_error)?;
        // Raised, never lowered: another chat's append may have taken a later LSN and noted it
        // first.
        match kind {
            RecordClass::Acked => {
                inner.acked.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
            }
            RecordClass::Kept => {
                inner.kept.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
            }
            RecordClass::Stream => {}
        }
        let mut order = inner.order.lock_or_recover();
        if !order.dirty.contains(id) {
            order.dirty.insert(id.to_owned());
        }
        order.applied = order.applied.max(lsn);
        // A chat's first line in this process allocates its entry; every later one reuses it.
        match order.log_lsn.get_mut(id) {
            Some(newest) => *newest = lsn,
            None => {
                order.log_lsn.insert(id.to_owned(), lsn);
            }
        }
        let durable = inner.journal.durable_lsn();
        match order.log_lsns.get_mut(id) {
            Some(held) => held.note(record.seq, lsn, durable),
            None => order.log_lsns.entry(id.to_owned()).or_default().note(record.seq, lsn, durable),
        }
        order.bytes = order.bytes.saturating_add(u64::try_from(payload.len()).unwrap_or(u64::MAX));
        let full = order.bytes > CHECKPOINT_BYTES && !order.frozen;
        drop(order);
        if full {
            inner.want_checkpoint();
        }
        inner.touched();
        Ok(())
    }
    /// The chat's log and metadata durable on disk: its overlay image written to `session.json`
    /// first ([`meta`]), then the log, its folders and the sessions folder synced. A failed file
    /// sync freezes the checkpoint, as one in a checkpoint or at a log's close does: a later sync
    /// may report success for the pages it dropped.
    fn flush_session(&self, id: &str) -> Result<()> {
        let inner = &self.inner;
        inner.settle_meta(id)?;
        inner.counted_sync("an event log failed to sync", || Store::flush_session(&inner.local, id))
    }
    // Every read of the logs ends with a fence on the appends' lock (`Inner::fenced`): a line
    // the read saw has its record appended, and its acknowledged LSN set, when the read returns,
    // so a reply built from the read raises its connection's gate past that record (review of
    // #35400, F1). A read that sends as it reads stops at the chat's `last_seq` instead
    // (`Hub::scan_events`).
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.inner.fenced(id, || Store::events(&self.inner.local, id, after, limit))
    }
    fn read_log(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        self.inner
            .fenced(id, || Store::read_log(&self.inner.local, id, from, filter, stamp, marks, out))
    }
    fn read_log_part(
        &self,
        id: &str,
        seq: u64,
        offset: u64,
        max: usize,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogPart> {
        self.inner.fenced(id, || {
            Store::read_log_part(&self.inner.local, id, seq, offset, max, stamp, marks, out)
        })
    }
    fn log_stamp(&self, id: &str) -> Result<u64> {
        Store::log_stamp(&self.inner.local, id)
    }
    fn bump_log_stamp(&self, id: &str, by: u64) -> Result<()> {
        Store::bump_log_stamp(&self.inner.local, id, by)
    }
    /// A line is durable once its journal record is: a power loss's replay writes it into the
    /// log again. So a sync through a seq waits for the journal, never syncs the log itself.
    /// Waits for the record that holds `id`'s line `seq`, not for the lines appended after it
    /// ([`log_lsns`]).
    fn sync_log_through(&self, id: &str, seq: u64) -> Result<()> {
        let durable = self.inner.journal.durable_lsn();
        let lsn = {
            let mut order = self.inner.order.lock_or_recover();
            let Some(held) = order.log_lsns.get_mut(id) else { return Ok(()) };
            let lsn = held.through(seq, durable);
            if held.done(durable) {
                order.log_lsns.remove(id);
            }
            lsn
        };
        let Some(lsn) = lsn else { return Ok(()) };
        // In slices of [`FULL_WAIT`]: while the disk is full, a record the writer did not write
        // within one may never be, and the caller gets the store's `disk.full` refusal at once
        // instead of waiting out the 30 s (the gate's lines are answered the same way).
        let limit = Duration::from_secs(30);
        let started = Instant::now();
        loop {
            let left = limit.saturating_sub(started.elapsed());
            match self.inner.journal.wait_durable(lsn, left.min(FULL_WAIT)) {
                Ok(()) => return Ok(()),
                Err(cmux_journal::WaitError::Timeout) => {
                    self.inner.space.refuse()?;
                    if started.elapsed() >= limit {
                        anyhow::bail!("the event journal did not sync within 30 s");
                    }
                }
                Err(error) => return Err(anyhow::anyhow!("the event journal: {error}")),
            }
        }
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        self.inner.fenced(id, || Store::scan(&self.inner.local, id, after, visit))
    }
    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner
            .fenced(id, || Store::scan_matching(&self.inner.local, id, after, may_match, visit))
    }
    fn scan_raw(&self, id: &str, after: u64, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
        self.inner.fenced(id, || Store::scan_raw(&self.inner.local, id, after, visit))
    }
    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_strict(&self.inner.local, id, after, visit))
    }
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner
            .fenced(id, || Store::scan_back(&self.inner.local, id, after, before, skip, visit))
    }
    fn scan_back_matching(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: &dyn Fn(&[u8], &[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_back_matching(&self.inner.local, id, after, before, skip, may_match, visit)
        })
    }
    fn turn_offsets_before(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Vec<TurnOffset>> {
        self.inner
            .fenced(id, || Store::turn_offsets_before(&self.inner.local, id, before, max_turns))
    }
    fn turn_offset_at_or_before(&self, id: &str, seq: u64) -> Result<Option<TurnOffset>> {
        self.inner.fenced(id, || Store::turn_offset_at_or_before(&self.inner.local, id, seq))
    }
    fn scan_from_offset(
        &self,
        id: &str,
        segment: u32,
        offset: u64,
        after: u64,
        before: u64,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_from_offset(
                &self.inner.local,
                id,
                segment,
                offset,
                after,
                before,
                may_match,
                visit,
            )
        })
    }
    fn scan_back_indexed(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_back_indexed(&self.inner.local, id, after, before, skip, visit)
        })
    }
    fn scan_back_checked(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_back_checked(&self.inner.local, id, after, before, skip, visit)
        })
    }
    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        self.inner.fenced(id, || Store::tail_after(&self.inner.local, id, after))
    }
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        self.inner.fenced(id, || Store::newest_window(&self.inner.local, id, before, n))
    }
    fn restore_point(&self, id: &str) -> Option<Vec<u8>> {
        Store::restore_point(&self.inner.local, id)
    }
    fn save_restore_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        Store::save_restore_point(&self.inner.local, id, bytes)
    }
    fn inbox_point(&self, id: &str) -> Option<Vec<u8>> {
        Store::inbox_point(&self.inner.local, id)
    }
    fn save_inbox_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        Store::save_inbox_point(&self.inner.local, id, bytes)
    }
    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_kinds(&self.inner.local, id, kinds, visit))
    }
    fn scan_kinds_strict(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_kinds_strict(&self.inner.local, id, kinds, visit))
    }
    // The local store reads these from its kind and text copies; the trait's defaults would
    // scan the log (`journal_store_forwards_every_local_store_override`).
    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        self.inner.fenced(id, || self.inner.local.search_records(id, visit))
    }

    fn text_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        self.inner.fenced(id, || Store::text_entries(&self.inner.local, id, visit))
    }
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner
            .fenced(id, || Store::scan_kinds_after(&self.inner.local, id, after, kinds, visit))
    }
    fn scan_kinds_after_strict(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_kinds_after_strict(&self.inner.local, id, after, kinds, visit)
        })
    }
    fn scan_kinds_keyed(
        &self,
        id: &str,
        kinds: &[&str],
        keep: &mut dyn FnMut(&super::KindHead<'_>) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_kinds_keyed(&self.inner.local, id, kinds, keep, visit))
    }
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        self.inner.fenced(id, || Store::scan_heads(&self.inner.local, id, visit))
    }
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_heads_from(&self.inner.local, id, from, hint, visit))
    }
    fn scan_adoption_heads(
        &self,
        id: &str,
        raw_from: u64,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_adoption_heads(&self.inner.local, id, raw_from, visit))
    }
    fn adoption_checkpoint(&self, id: &str) -> Option<Vec<u8>> {
        Store::adoption_checkpoint(&self.inner.local, id)
    }
    fn save_adoption_checkpoint(&self, id: &str, bytes: Vec<u8>) -> Result<()> {
        Store::save_adoption_checkpoint(&self.inner.local, id, bytes)
    }
    /// A checkpoint: every log written so far is synced and the journal before it retired.
    fn flush(&self) -> Result<()> {
        self.inner.checkpoint()
    }
    fn wait_durable(&self, timeout: Duration) -> Result<bool> {
        let lsn = self.inner.journal.last_lsn();
        if lsn == 0 {
            return Ok(true);
        }
        match self.inner.journal.wait_durable(lsn, timeout) {
            Ok(()) => Ok(true),
            Err(cmux_journal::WaitError::Timeout) => Ok(false),
            Err(error) => Err(anyhow::anyhow!("the event journal: {error}")),
        }
    }
    fn stop_reason(&self) -> Option<tokio::sync::watch::Receiver<Option<String>>> {
        Some(self.inner.stop.subscribe())
    }
    fn appended_lsn(&self) -> Option<u64> {
        Some(self.inner.journal.last_lsn())
    }
    fn durability(&self) -> Option<Durability> {
        let inner = Arc::downgrade(&self.inner);
        let asker = Arc::downgrade(&self.inner);
        let full = Arc::downgrade(&self.inner);
        Some(Durability {
            acked: Arc::clone(&self.inner.acked),
            durable: self.inner.durable.clone(),
            kept: Arc::clone(&self.inner.kept),
            written: self.inner.written.clone(),
            ask: Arc::new(move |lsn| {
                if let Some(inner) = asker.upgrade() {
                    inner.journal.ask_durable(lsn);
                }
            }),
            stalled: Arc::new(move |waited: Duration| {
                let Some(inner) = inner.upgrade() else { return false };
                let stats = inner.journal.stats();
                // A full disk: no restart (it would find the disk as full); the reply waits
                // for the writer's retry, which the freed reserve lets write ([`space`]), at
                // most [`FULL_WAIT`] (`full` below answers it then).
                if stats.out_of_space || inner.space.is_full() {
                    return false;
                }
                match stats.failing {
                    Some(failing) => {
                        inner.ask_to_stop(format!(
                            "a reply waited {waited:.0?} for the event journal, whose writer is failing ({failing})"
                        ));
                        true
                    }
                    None => {
                        tracing::warn!(
                            waited = ?waited,
                            durable_lsn = stats.durable_lsn,
                            "a reply waits for the event journal on a slow disk; it keeps waiting (no restart)"
                        );
                        false
                    }
                }
            }),
            full: Arc::new(move || {
                let inner = full.upgrade()?;
                inner.space.refuse().err().map(|refusal| refusal.to_string())
            }),
        })
    }
    /// No write lands after this returns; then the shutdown's last checkpoint, while the journal is
    /// still open, and the store sealed (`Inner::last_checkpoint`): every later checkpoint, image
    /// write or retirement does nothing; then the journal closes, every record fully synced, and
    /// hands the home over: its writer ends and its lock goes. So the next daemon opens the store
    /// at once while this process still exits: its hub, which owns this store, lives until then
    /// (a restart in one process, as the tests run, too). The last checkpoint runs here and not
    /// after (delta review of #35866, D1): a log sync that fails in it, or in a sync under way that
    /// it waits for, freezes the store, and its `frozen` record must reach the journal. A sync that
    /// fails after the handover (a request's `flush_session`) still leaves its fallback marker:
    /// fail closed, a later open writes the logs again.
    fn seal(&self) {
        {
            // With no append under way (`quiet`) and no delete or meta save (`order`, which they
            // hold across their record): a write lands in the log and the journal, or in neither.
            let _quiet = self.inner.quiet();
            let _order = self.inner.order.lock_or_recover();
            Store::seal(&self.inner.local);
        }
        self.inner.sealing.store(true, std::sync::atomic::Ordering::SeqCst);
        self.inner.last_checkpoint();
        // Its threads end on their own (the drop joins them): the checkpointer and the folder
        // syncer have nothing left to do once the last checkpoint synced the logs and folders.
        self.inner.timer.lock_or_recover().stop = true;
        self.inner.wake.notify_all();
        self.inner.new_folders.stop();
        // The writer's end at the handover is the seal's, not a failure (`WriterEnded`).
        self.inner.ending.store(true, std::sync::atomic::Ordering::SeqCst);
        let order = self.inner.order.lock_or_recover();
        // The last checkpoint covered everything (nothing frozen, no work left): the journal is
        // handed over holding no record, so the next start reads none of it again (a clean
        // restart read the newest segment whole, up to 64 MiB: cmux-next-degenerate-lab's god
        // chat, 22.7 MB at store open for a 20.9 MB log).
        let compacted = if order.frozen || order.has_work() { 0 } else { order.checkpointed };
        if let Err(error) = self.inner.journal.seal_compacted(SEAL_WAIT, compacted) {
            tracing::error!("seal the event journal: {error}");
            // Fail closed: a frozen store's record may not be durable.
            let frozen = order.frozen;
            drop(order);
            if frozen {
                self.inner.keep_frozen_marker(
                    "the event journal did not close with its frozen record durable",
                );
            }
        }
    }
    fn close_log(&self, id: &str) {
        Store::close_log(&self.inner.local, id);
    }
    fn compacted_seq(&self, id: &str) -> Option<u64> {
        Store::compacted_seq(&self.inner.local, id)
    }
    fn log_written_at(&self, id: &str) -> Option<u64> {
        Store::log_written_at(&self.inner.local, id)
    }
    fn stage_compaction(&self, id: &str, mode: CompactMode) -> Result<Option<Staged>> {
        Store::stage_compaction(&self.inner.local, id, mode)
    }
    /// Beside the log, not in the journal: what it keeps takes no seq (`hub/restore_writer.rs`).
    /// Not while a delete or a checkpoint works on the chat's folder.
    fn keep_parked(&self, id: &str, kept: Option<&[u8]>) -> Result<()> {
        let _folder = self.inner.folders.lock_or_recover();
        Store::keep_parked(&self.inner.local, id, kept)
    }
    fn kept_parked(&self, id: &str) -> Result<Option<Vec<u8>>> {
        Store::kept_parked(&self.inner.local, id)
    }
    /// Beside the log, not in the journal, as `keep_parked`: a held body takes no seq, and the
    /// journal is what the deferral keeps it out of (`store/deferred.rs`). Without the folders'
    /// lock, which a checkpoint holds across the sync of another chat's `session.json`: this is
    /// on a chat's append. It needs none: the hub writes no body once its chat is purged (under
    /// the chat's append lock, which the purge waits out before the delete), the local store
    /// never makes a chat's folder for one, and a sealed store refuses it.
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> Result<()> {
        Store::keep_held(&self.inner.local, id, slot, held)
    }
    fn kept_held(&self, id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        Store::kept_held(&self.inner.local, id)
    }
    /// No journal record of the chat may be past the checkpoint: a replay must never write the
    /// lines a retention rewrite cut back into its log. A chat whose newest log record is at or
    /// below it (`Order::log_lsn`; retention takes chats untouched for days) needs no checkpoint;
    /// any other runs one first, and a frozen or failed checkpoint stops the rewrite. The caller
    /// holds the chat's append lock (no record of it lands meanwhile), so a checkpoint in flight
    /// (the one after a restart's replay takes seconds with many chats) never holds that lock for
    /// an old chat. The commit (its record before and after the renames, the renames, the
    /// folder's sync after them) runs in `counted_sync`, so a failed sync in it freezes the store,
    /// as a failed log sync does (#35905): a later sync of the folder may report success for the
    /// renames a failed one dropped, so no checkpoint may go past it. The rewritten copies are
    /// synced earlier, in `stage_compaction`, before any rename: a failure there only fails the
    /// pass and changes no log.
    fn commit_compaction(&self, id: &str, staged: Staged) -> Result<bool> {
        let inner = &self.inner;
        let covered = {
            let order = inner.order.lock_or_recover();
            !order.frozen
                && order.log_lsn.get(id).is_none_or(|newest| *newest <= order.checkpointed)
        };
        if !covered {
            inner.checkpoint()?;
        }
        inner.counted_sync("a rewritten event log failed to sync", || {
            Store::commit_compaction(&inner.local, id, staged)
        })
    }
    fn stage_cold(&self, id: &str) -> Result<Option<StagedCold>> {
        self.inner.fenced(id, || Store::stage_cold(&self.inner.local, id))
    }
    /// As `commit_compaction`: no journal record of the chat may be past the checkpoint, or a
    /// replay would write its lines into an `events/` beside the archive. The caller holds the
    /// chat's append lock. The renames and folder syncs run in `counted_sync`.
    fn commit_cold(&self, id: &str, staged: StagedCold) -> Result<bool> {
        let inner = &self.inner;
        let covered = {
            let order = inner.order.lock_or_recover();
            !order.frozen
                && order.log_lsn.get(id).is_none_or(|newest| *newest <= order.checkpointed)
        };
        if !covered {
            inner.checkpoint()?;
        }
        inner.counted_sync("a cold-archived event log failed to sync", || {
            Store::commit_cold(&inner.local, id, staged)
        })
    }
    fn rehydrate(&self, id: &str) -> Result<bool> {
        self.inner.fenced(id, || Store::rehydrate(&self.inner.local, id))
    }
    fn is_cold(&self, id: &str) -> bool {
        Store::is_cold(&self.inner.local, id)
    }
    fn offload_cold(&self, id: &str) -> Result<Option<u64>> {
        self.inner.fenced(id, || Store::offload_cold(&self.inner.local, id))
    }
    fn register_cloud_root(&self) -> Result<Option<usize>> {
        Store::register_cloud_root(&self.inner.local)
    }
    fn cloud_configured(&self) -> bool {
        Store::cloud_configured(&self.inner.local)
    }
    fn offloaded(&self, id: &str) -> bool {
        Store::offloaded(&self.inner.local, id)
    }
    fn on_rehydrate(&self, hook: RehydrateHook) {
        Store::on_rehydrate(&self.inner.local, hook)
    }
    /// The chat's newest journal record, read after the segments were listed, goes with the
    /// archives: every line of a segment sealed before the listing was journaled at or before
    /// it. A segment goes cold only once the checkpoint covers it (`prepare_cold_segments`), so
    /// a replay (`journal_store/repair.rs`, `hub/journal_restore.rs`) rewrites only the tail past
    /// it, never a cold segment.
    fn stage_cold_segments(
        &self,
        id: &str,
        max: usize,
        level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        let staged = self
            .inner
            .fenced(id, || Store::stage_cold_segments(&self.inner.local, id, max, level))?;
        let lsn = self.inner.order.lock_or_recover().log_lsn.get(id).copied();
        Ok(staged.map(|mut staged| {
            staged.lsn = lsn;
            staged
        }))
    }
    /// A checkpoint through the staged pass's newest record, with no lock of the chat held.
    /// False while frozen, or when the checkpoint stopped short of it.
    fn prepare_cold_segments(&self, _id: &str, staged: &StagedColdSegments) -> Result<bool> {
        let covered = |inner: &Inner| {
            let order = inner.order.lock_or_recover();
            !order.frozen && staged.lsn.is_none_or(|lsn| lsn <= order.checkpointed)
        };
        if covered(&self.inner) {
            return Ok(true);
        }
        self.inner.checkpoint()?;
        Ok(covered(&self.inner))
    }
    /// Only once the checkpoint covers the pass (it runs one when the caller did not). The
    /// renames, the removals and the folder syncs run in `counted_sync`: a failed sync freezes
    /// the store, as a failed log sync does.
    fn commit_cold_segments(&self, id: &str, staged: StagedColdSegments) -> Result<ColdMoved> {
        if !self.prepare_cold_segments(id, &staged)? {
            return Ok(ColdMoved::default());
        }
        let inner = &self.inner;
        inner.counted_sync("a cold log segment failed to sync", || {
            Store::commit_cold_segments(&inner.local, id, staged)
        })
    }
    fn settle_cold_segments(&self, id: &str) -> Result<()> {
        Store::settle_cold_segments(&self.inner.local, id)
    }
    /// The renames, removals and folder syncs run in `counted_sync`, as a move's do. The bytes
    /// are the archive's, which the checkpoint already covered when it went cold.
    fn warm_cold_segments(&self, id: &str) -> Result<ColdWarmed> {
        let inner = &self.inner;
        inner.counted_sync("a warmed log segment failed to sync", || {
            Store::warm_cold_segments(&inner.local, id)
        })
    }
    fn on_segment_sealed(&self, hook: SealHook) {
        Store::on_segment_sealed(&self.inner.local, hook)
    }
    fn on_log_grown(&self, hook: SealHook) {
        Store::on_log_grown(&self.inner.local, hook)
    }
    /// The `forget` record under the appends' lock, then the folder's removal off it, without a
    /// wait for the record: the replay never makes a folder that is gone again. Then the chat's
    /// repair file, if its repair failed at the open (after the folder: a crash between the two
    /// leaves the file of a folder that is gone, which no open applies; the other order could
    /// lose the lines of a chat whose delete a crash took back). The file is the store's to
    /// remove until that removal succeeds, so a delete that fails and is tried again still
    /// removes it (review of #35562, D3).
    fn delete(&self, id: &str) -> Result<()> {
        let inner = &self.inner;
        let repair = {
            // After the chat's append under way, and before its next one.
            let _chat = inner.chat(id).lock_or_recover();
            let mut order = inner.order.lock_or_recover();
            drop(inner.local.writable()?);
            inner.space.refuse()?;
            let lsn = inner
                .journal
                .append(KIND_FORGET, Class::Ack, id.as_bytes())
                .map_err(JournalStore::journal_error)?;
            inner.acked.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
            order.applied = order.applied.max(lsn);
            order.metas.remove(id);
            order.images.remove(id);
            order.repairs.get(id).cloned()
        };
        inner.touched();
        {
            // Not while a checkpoint writes this chat's `session.json` (`journal_store/meta.rs`).
            let _folder = inner.folders.lock_or_recover();
            #[cfg(test)]
            if FAIL_NEXT_FOLDER_REMOVAL.with(|fail| fail.replace(false)) {
                anyhow::bail!("a failed folder removal (a test)");
            }
            Store::delete(&inner.local, id)?;
        }
        // Its folder is gone: the segments the open wrote back need no sync. A handle the open
        // kept for one is closed here, off the appends' lock (a close can start disk work).
        let dir = inner.local.dir(id);
        let gone: Vec<repair::WrittenBack> = {
            let mut order = inner.order.lock_or_recover();
            let paths: Vec<PathBuf> =
                order.read_segments.keys().filter(|path| path.starts_with(&dir)).cloned().collect();
            paths.iter().filter_map(|path| order.read_segments.remove(path)).collect()
        };
        drop(gone);
        if let Some(path) = repair {
            inner.remove_repair(&path)?;
            inner.order.lock_or_recover().repairs.remove(id);
        }
        Ok(())
    }
    /// The chat's folder, for code that reads or moves its files directly: its overlay image is
    /// written to `session.json` first ([`meta`]).
    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        if let Err(error) = self.inner.settle_meta(id) {
            tracing::warn!(session = %id, "write the chat's metadata before handing out its folder: {error:#}");
        }
        Store::session_dir(&self.inner.local, id)
    }
    /// The folder's path only: no lock, no wait, no write (review of #35483, P3 1).
    fn session_path(&self, id: &str) -> Option<PathBuf> {
        Store::session_dir(&self.inner.local, id)
    }
    /// The log's own segment `000000` (`LocalStore::history_writer`): synced and renamed in whole
    /// at its commit, so it needs no record of its own. Its lines are all below the fork's first
    /// own `seq`, where a replay's repair of the fork's log starts (`journal_store/repair.rs`
    /// `read_from`). Without it every fork on this store, the only disk store since #37118,
    /// copied its history again (review of #37020, F2).
    fn writes_history(&self) -> bool {
        Store::writes_history(&self.inner.local)
    }
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        Store::history_writer(&self.inner.local, id)
    }
    fn handoff_dir(&self) -> Option<PathBuf> {
        Store::handoff_dir(&self.inner.local)
    }
    fn peer_cache_dir(&self) -> Option<PathBuf> {
        Store::peer_cache_dir(&self.inner.local)
    }
    fn briefs_path(&self) -> Option<PathBuf> {
        Store::briefs_path(&self.inner.local)
    }
    fn audit_dir(&self) -> Option<PathBuf> {
        Store::audit_dir(&self.inner.local)
    }
    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        Store::usage_tracker_dir(&self.inner.local)
    }
}

impl Drop for JournalStore {
    /// Stops the checkpointer and the folder syncer. No checkpoint here: a drop is not a shutdown
    /// (`flush` is).
    fn drop(&mut self) {
        self.inner.ending.store(true, std::sync::atomic::Ordering::SeqCst);
        self.inner.timer.lock_or_recover().stop = true;
        self.inner.wake.notify_all();
        self.inner.new_folders.stop();
        if let Some(handle) = self.checkpointer.lock_or_recover().take() {
            let _ = handle.join();
        }
        if let Some(handle) = self.folder_syncer.lock_or_recover().take() {
            let _ = handle.join();
        }
    }
}
