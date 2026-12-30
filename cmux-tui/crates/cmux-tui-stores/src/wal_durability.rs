//! SQLite durability off the request path: one syncer thread per database
//! runs its WAL checkpoints and flushes it at close (PL-daemon).
//!
//! The daemon's databases (the workspace registry, the conversation store,
//! the chief registry) run in WAL mode with `synchronous=NORMAL`: a commit's
//! frames are in the WAL file, in the kernel's page cache, when `COMMIT`
//! returns. That survives a crash, kill or restart of the daemon. Only a
//! power loss or kernel panic can take an acknowledged commit back, and such
//! a loss also ends every terminal, host and shell the commit described.
//!
//! So no request waits for the disk. SQLite's WAL hook runs on the
//! committing thread right after a commit's frames are written and counts
//! it. Once a request's reply is out (the server's reply funnel), or a
//! background journal batch committed, the caller hands the commits to this
//! syncer. During the run the WAL reaches the disk the way SQLite's
//! `synchronous=NORMAL` defines it: at its checkpoint (SQLite syncs the WAL
//! before copying it), which the syncer runs once the WAL is large, and
//! through the kernel's own write-back; at close the syncer issues one
//! F_FULLFSYNC. No per-request sync: measured on one fleet mini (40 rounds,
//! 50 background workspaces), an F_FULLFSYNC after each reply made the next
//! request wait for it (new browser tab 4.2 -> 22-25 ms p50), and even an
//! F_BARRIERFSYNC after each reply cost the next request 5-7 ms.
//!
//! Installing the WAL hook also turns off SQLite's automatic checkpoint,
//! which ran on whichever request crossed 1000 WAL pages: it copied the WAL
//! into the database and synced it inside the committing request. The
//! syncer runs that checkpoint instead, on its own connection, by the rule
//! of [`CheckpointPolicy`]: once commits wrote [`CHECKPOINT_BYTES`] of frames
//! that no checkpoint copied yet (frames, not the size of the file: the file
//! keeps its size when the WAL restarts), or once the database was quiet for
//! [`IDLE_CHECKPOINT_AFTER`] with [`IDLE_CHECKPOINT_BYTES`] of them. A
//! PASSIVE checkpoint never blocks a writer.
//!
//! Why a large WAL under load: a checkpoint writes each page the WAL holds
//! one time, however many frames of the WAL are versions of that page. A
//! short WAL holds few versions of a page, so its checkpoint writes almost
//! one page for each frame, and each such page is a whole page-cache page of
//! the host (16 KiB on Apple silicon for a 4 KiB database page that stands
//! alone). One daemon under a steady load (2026-12-06, 1,449 workspaces,
//! 2.5 MB/s of frames) restarted its WAL every 2 s at the old 4 MiB rule and
//! copied 0.58 to 0.79 pages for each frame; the same frames in one WAL of
//! 16 MiB are 0.38 pages a frame, of 32 MiB 0.28. The quiet rule keeps what
//! the short WAL gave: a daemon that stops writing leaves at most
//! [`IDLE_CHECKPOINT_BYTES`] of frames for its next start to read, and those
//! frames are synced with that checkpoint.
//!
//! A PASSIVE checkpoint never shrinks the WAL file, and while a reader holds
//! an old snapshot it cannot catch up, so the file grows with every commit
//! and stays at that size (one registry's WAL reached 15.7 GB). So every
//! connection runs `journal_size_limit` ([`WAL_SIZE_LIMIT_BYTES`]): once a
//! PASSIVE checkpoint copied the whole WAL and no reader still needs it, the
//! next commit restarts the WAL from its first frame and SQLite cuts the file
//! back to the limit. No TRUNCATE or RESTART checkpoint: either holds the
//! writer lock while it waits for readers, and a request's transaction that
//! read first then fails its write with SQLITE_BUSY at once (the busy
//! timeout does not cover that upgrade).
//!
//! Before, each registry commit ran `synchronous=FULL` with `fullfsync`
//! while it held the registry connection lock: about 4.5 ms per commit on a
//! fleet M4 Pro, one to three of them on every create and close reply, and
//! every other request that needed the lock waited behind them.
//!
//! A PASSIVE checkpoint alone can also lose the race to the writer: the WAL
//! restarts only when a write transaction begins on a WAL the checkpoint
//! copied entirely, and while commits keep landing (a run of tab opens and
//! closes writes about 1.7 MB of frames each, many commits a second) every
//! checkpoint ends a few commits behind. The file then grew past the limit
//! with no reader pinning it (one bench day of tab cycles: 541 MB). So once
//! the WAL holds more than [`GATED_CHECKPOINT_BYTES`] of frames, the syncer
//! holds the registry's writer gate (its connection lock, at most
//! [`WRITER_GATE_WAIT`] to get it) for the checkpoint: no commit lands while
//! it copies, so it copies the whole WAL and the next commit restarts it. A
//! held gate never makes a request's write fail: the request waits for the
//! connection lock, as it waits behind another request, and SQLite's writer
//! lock stays free.
//!
//! The thread sleeps on a condition variable while nothing is owed. It has
//! no periodic timer: only while the WAL holds [`IDLE_CHECKPOINT_BYTES`] of
//! frames that no checkpoint copied does it wait with a deadline, one wake
//! for each quiet period, and after that checkpoint it sleeps until the next
//! commit is announced.

use std::cell::RefCell;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use rusqlite::Connection;

use crate::panic_free::RecoverPoison;

/// Frames no checkpoint copied yet past which the syncer checkpoints while
/// commits go on (module docs; SQLite's own default is 1000 pages). Half of
/// [`WAL_SIZE_LIMIT_BYTES`]: the commits that land while the checkpoint
/// copies still fit under the size the file is cut back to.
const CHECKPOINT_BYTES: u64 = 32 * 1024 * 1024;

/// Frames no checkpoint copied yet that a quiet database checkpoints: the
/// size the syncer checkpointed at before, so a quiet daemon's WAL holds no
/// more than it did.
const IDLE_CHECKPOINT_BYTES: u64 = 4 * 1024 * 1024;

/// How long no commit must land before the quiet rule checkpoints. Longer
/// than the pauses inside one burst of work (a session build, a restore, an
/// agent turn: commits tens of milliseconds apart), so a burst is one WAL.
const IDLE_CHECKPOINT_AFTER: Duration = Duration::from_secs(5);

/// When the syncer checkpoints (module docs).
#[derive(Clone, Copy, Debug)]
pub struct CheckpointPolicy {
    /// Bytes of frames no checkpoint copied yet past which the syncer
    /// checkpoints after an announced commit.
    pub size_bytes: u64,
    /// Bytes of such frames a quiet database checkpoints.
    pub idle_bytes: u64,
    /// No commit for this long is quiet.
    pub idle_after: Duration,
}

impl CheckpointPolicy {
    /// The rule every store runs.
    pub const DEFAULT: Self = Self {
        size_bytes: CHECKPOINT_BYTES,
        idle_bytes: IDLE_CHECKPOINT_BYTES,
        idle_after: IDLE_CHECKPOINT_AFTER,
    };

    /// The rule before 2026-12: 4 MiB of frames, and no quiet rule. Tests
    /// measure the default against it.
    #[cfg(any(test, feature = "test-support"))]
    pub const BEFORE: Self =
        Self { size_bytes: 4 * 1024 * 1024, idle_bytes: u64::MAX, idle_after: Duration::MAX };
}

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// The policy of the stores a test opens on this thread.
    static POLICY_FOR_TEST: std::cell::Cell<CheckpointPolicy> =
        const { std::cell::Cell::new(CheckpointPolicy::DEFAULT) };
}

/// Stores this thread opens from now on checkpoint by `policy`.
#[cfg(any(test, feature = "test-support"))]
pub fn set_checkpoint_policy_for_test(policy: CheckpointPolicy) {
    POLICY_FOR_TEST.with(|cell| cell.set(policy));
}

fn attach_policy() -> CheckpointPolicy {
    #[cfg(any(test, feature = "test-support"))]
    {
        POLICY_FOR_TEST.with(std::cell::Cell::get)
    }
    #[cfg(not(any(test, feature = "test-support")))]
    {
        CheckpointPolicy::DEFAULT
    }
}

/// Each WAL frame is a 24-byte frame header and one page.
const WAL_FRAME_HEADER_BYTES: u64 = 24;

/// The WAL file size SQLite cuts the file back to when the WAL restarts
/// (`journal_size_limit`).
pub const WAL_SIZE_LIMIT_BYTES: u64 = 64 * 1024 * 1024;

/// WAL frames past which the syncer's checkpoint holds the writer gate (see
/// the module docs): four ungated checkpoints in a row did not let the WAL
/// restart. A gated checkpoint copies at most about this much.
pub const GATED_CHECKPOINT_BYTES: u64 = 16 * 1024 * 1024;

/// The longest the syncer waits for the writer gate; a busy gate leaves the
/// checkpoint ungated this time and the next one tries again.
const WRITER_GATE_WAIT: Duration = Duration::from_millis(50);

/// Holds the database's writers off for as long as its result lives (`None`:
/// not within the wait). The registry's is its connection lock.
type WriterGate = Box<dyn Fn(Duration) -> Option<Box<dyn std::any::Any>> + Send + Sync>;

/// Commit counters shared with the syncer thread.
#[derive(Default)]
struct SyncState {
    /// Commits written to the WAL.
    committed: u64,
    /// Commits known to be on disk.
    synced: u64,
    /// Commits a caller announced ([`WalDurability::request_flush`]).
    requested: u64,
    /// Announced commits the syncer has looked at (checkpointed or not).
    handled: u64,
    /// Commits a caller must see on disk ([`WalDurability::wait_durable`]).
    forced: u64,
    /// The database closed: the thread flushes what is owed and ends.
    stopping: bool,
    /// Frames in the WAL after the last commit (the WAL hook's page count).
    wal_frames: u64,
    /// Frames of this WAL that a checkpoint copied into the database: the
    /// frames after them are what the next checkpoint has to copy.
    copied_frames: u64,
    /// The commit count at the quiet rule's last try, so a try that a
    /// reader held back is not made again until a commit lands.
    idle_tried: Option<u64>,
    /// Bytes of the WAL frames the commits appended (`server-stats` `write_path.registry_wal_frame_bytes`).
    wal_frame_bytes: u64,
    /// The largest WAL file size seen since the database opened (`server-stats`
    /// `write_path.registry_wal_file_high_water_bytes`).
    wal_file_high_water: u64,
    /// Checkpoints the syncer ran (by size or by the quiet rule).
    #[cfg(any(test, feature = "test-support"))]
    checkpoints: u64,
    /// Checkpoints that held the writer gate.
    #[cfg(any(test, feature = "test-support"))]
    gated_checkpoints: u64,
    /// Checkpoints the quiet rule ran.
    #[cfg(any(test, feature = "test-support"))]
    idle_checkpoints: u64,
    /// What the checkpoints copied into the database.
    #[cfg(any(test, feature = "test-support"))]
    copied: CopiedBytes,
    /// Waits with a deadline the quiet rule made.
    #[cfg(any(test, feature = "test-support"))]
    timed_waits: u64,
    /// Announced commits the syncer has finished with (checkpointed or left in the WAL).
    #[cfg(any(test, feature = "test-support"))]
    finished: u64,
}

struct Shared {
    database_path: PathBuf,
    wal_path: PathBuf,
    state: Mutex<SyncState>,
    changed: Condvar,
    /// `CMUX_TUI_DEBUG_SLOW_DURABLE_COMMIT_MS`: each flush takes this much
    /// longer, as on a busy disk.
    slow_flush: Option<Duration>,
    /// Flush after every commit (a store with no request funnel), instead
    /// of only when asked.
    flush_each_commit: bool,
    /// `CMUX_TUI_TEST_REGISTRY_COMMIT_DELAY_MS`: each commit takes this much
    /// longer inside `COMMIT`, holding the write lock, as on a slow disk.
    commit_delay: Option<Duration>,
    /// Bytes of one WAL frame: its header and one page.
    frame_bytes: u64,
    /// The writers' gate for a checkpoint of a WAL the writer outruns
    /// ([`WalDurability::set_writer_gate`]); unset: every checkpoint is ungated.
    writer_gate: std::sync::OnceLock<WriterGate>,
    /// When the syncer checkpoints.
    policy: CheckpointPolicy,
}

impl Shared {
    /// Bytes of the frames in the WAL that no checkpoint copied yet.
    fn pending_bytes(&self, state: &SyncState) -> u64 {
        state.wal_frames.saturating_sub(state.copied_frames).saturating_mul(self.frame_bytes)
    }

    /// The size rule: the frames no checkpoint copied yet reached the
    /// policy's size. And the rest of a WAL that a checkpoint of that size
    /// did not end: a commit that landed while the checkpoint copied left
    /// frames after it, and the WAL restarts only once those are copied
    /// too, so each announced commit tries again until one try copies to
    /// the WAL's end. Such a try copies the few frames since the last one;
    /// while a reader's snapshot holds the checkpoint back it copies nothing
    /// and syncs nothing.
    fn size_due(&self, state: &SyncState) -> bool {
        let pending = self.pending_bytes(state);
        let unfinished = pending > 0
            && state.copied_frames > 0
            && state.wal_frames.saturating_mul(self.frame_bytes) >= self.policy.size_bytes;
        pending >= self.policy.size_bytes || unfinished
    }
}

thread_local! {
    /// The syncer of the commit in progress on this thread: the commit hook
    /// sets it before SQLite writes the frames, the WAL hook takes it after.
    static COMMITTING: RefCell<Option<Arc<Shared>>> = const { RefCell::new(None) };
}

/// A view of one database's syncer (see the module docs): its commit
/// counts. The syncer itself lives as long as the connection: the commit
/// hook owns it, so closing the connection flushes what is owed and ends the
/// thread, with no field for the store to keep.
pub struct WalDurability {
    shared: Arc<Shared>,
}

/// Owned by the connection's commit hook; dropped when the connection
/// closes (daemon shutdown).
struct SyncerOwner(Arc<Shared>);

impl Drop for SyncerOwner {
    /// Flush what is owed on this thread, so a clean exit never leaves a
    /// commit only in the page cache, and end the syncer thread.
    fn drop(&mut self) {
        let owed = {
            let mut state = self.0.state.lock().recover_poison();
            state.stopping = true;
            state.synced < state.committed
        };
        self.0.changed.notify_all();
        if owed {
            sync_wal(&self.0, true);
        }
    }
}

/// [`WalDurability::attach`] for a store at `database_path`, with the
/// `CMUX_TUI_DEBUG_SLOW_DURABLE_COMMIT_MS` seam. A later
/// `PRAGMA wal_autocheckpoint` on the connection would replace its WAL hook.
pub fn attach_store(connection: &Connection, database_path: &Path) -> WalDurability {
    let delay = slow_durable_commit_delay();
    WalDurability::attach(connection, database_path, delay, true)
}

impl WalDurability {
    /// Install the hooks on `connection` (the database at `database_path`,
    /// in WAL mode) and start its syncer thread. The commit hook also keeps
    /// the debug span mark (`debug_spans::traced`), which it replaces.
    /// `flush_each_commit`: flush after every commit; else only when a
    /// caller asks ([`Self::request_flush`]), so a request's several commits
    /// share one flush and none of them waits behind a flush of an earlier
    /// one (an F_FULLFSYNC holds the file, so a WAL write that lands during
    /// it waits for it).
    pub fn attach(
        connection: &Connection,
        database_path: &Path,
        slow_flush: Option<Duration>,
        flush_each_commit: bool,
    ) -> Self {
        Self::attach_with_commit_delay(
            connection,
            database_path,
            slow_flush,
            flush_each_commit,
            None,
        )
    }

    /// [`Self::attach`] whose commits each wait `commit_delay` inside
    /// `COMMIT` (the registry's `CMUX_TUI_TEST_REGISTRY_COMMIT_DELAY_MS` seam).
    pub fn attach_with_commit_delay(
        connection: &Connection,
        database_path: &Path,
        slow_flush: Option<Duration>,
        flush_each_commit: bool,
        commit_delay: Option<Duration>,
    ) -> Self {
        let mut wal_path = database_path.as_os_str().to_owned();
        wal_path.push("-wal");
        // A WAL database keeps its page size (SQLite changes it only when the journal is not WAL).
        let page_size = connection
            .query_row("PRAGMA page_size", [], |row| row.get::<_, i64>(0))
            .ok()
            .and_then(|size| u64::try_from(size).ok())
            .unwrap_or(4096);
        // The writer cuts the WAL file back to this size whenever the WAL
        // restarts from its first frame (module docs).
        if let Err(error) = connection.execute_batch(&journal_size_limit_pragma()) {
            eprintln!("cmux-tui: SQLite journal_size_limit failed: {error}");
        }
        let shared = Arc::new(Shared {
            database_path: database_path.to_path_buf(),
            wal_path: PathBuf::from(wal_path),
            state: Mutex::new(SyncState::default()),
            changed: Condvar::new(),
            slow_flush,
            flush_each_commit,
            commit_delay,
            frame_bytes: page_size.saturating_add(WAL_FRAME_HEADER_BYTES),
            writer_gate: std::sync::OnceLock::new(),
            policy: attach_policy(),
        });
        let owner = SyncerOwner(shared.clone());
        let _ = connection.commit_hook(Some(move || {
            crate::debug_spans::mark("sqlite.commit");
            if let Some(delay) = owner.0.commit_delay {
                std::thread::sleep(delay);
            }
            COMMITTING.with(|committing| *committing.borrow_mut() = Some(owner.0.clone()));
            false
        }));
        connection.wal_hook(Some(|_, frames| {
            if let Some(shared) = COMMITTING.with(|committing| committing.borrow_mut().take()) {
                note_commit(&shared, frames);
            }
            Ok(())
        }));
        let thread_shared = shared.clone();
        let spawned = std::thread::Builder::new()
            .name("sqlite-wal-sync".into())
            .spawn(move || run(&thread_shared));
        if let Err(error) = spawned {
            // Without the thread, commits stay crash safe (WAL+NORMAL) but
            // are flushed only at close; say so once.
            eprintln!("cmux-tui: SQLite WAL syncer did not start: {error}");
            shared.state.lock().recover_poison().stopping = true;
        }
        Self { shared }
    }

    /// The gate that holds this database's writers off (the registry's
    /// connection lock), for a checkpoint of a WAL the commits outrun (module
    /// docs). `gate(wait)` returns a hold, or `None` when the wait passed. Set
    /// once; a second call is ignored.
    pub fn set_writer_gate(
        &self,
        gate: impl Fn(Duration) -> Option<Box<dyn std::any::Any>> + Send + Sync + 'static,
    ) {
        let _ = self.shared.writer_gate.set(Box::new(gate));
    }

    /// Checkpoints that held the writer gate since the database opened.
    #[cfg(any(test, feature = "test-support"))]
    pub fn gated_checkpoints(&self) -> u64 {
        self.shared.state.lock().recover_poison().gated_checkpoints
    }

    /// Wait until every commit made before this call is on disk.
    #[cfg(any(test, feature = "test-support"))]
    pub fn wait_durable(&self) {
        let mut state = self.shared.state.lock().recover_poison();
        let target = state.committed;
        state.forced = state.forced.max(target);
        self.shared.changed.notify_all();
        while state.synced < target && !state.stopping {
            state = self.shared.changed.wait(state).recover_poison();
        }
    }

    /// Announce every commit made so far, as an answered request does, wait
    /// until the syncer has finished with them, and return the checkpoints
    /// it ran for announced commits since the database opened.
    #[cfg(any(test, feature = "test-support"))]
    pub fn checkpoints_after_flush(&self) -> u64 {
        request_flush(&self.shared);
        let mut state = self.shared.state.lock().recover_poison();
        while state.finished < state.requested && !state.stopping {
            state = self.shared.changed.wait(state).recover_poison();
        }
        state.checkpoints
    }

    /// What the syncer's checkpoints did since the database opened.
    #[cfg(any(test, feature = "test-support"))]
    pub fn checkpoint_counts(&self) -> CheckpointCounts {
        let state = self.shared.state.lock().recover_poison();
        CheckpointCounts {
            checkpoints: state.checkpoints,
            idle_checkpoints: state.idle_checkpoints,
            timed_waits: state.timed_waits,
            copied: state.copied,
            pending: copied_bytes(&self.shared, state.copied_frames, state.wal_frames),
        }
    }

    /// Commits made and no caller has asked to flush yet: an idle daemon
    /// leaves them in the WAL until a request flushes it.
    #[cfg(any(test, feature = "test-support"))]
    pub fn unrequested_commits(&self) -> u64 {
        let state = self.shared.state.lock().recover_poison();
        state.committed.saturating_sub(state.requested)
    }

    /// Flush every commit made so far, soon, on the syncer thread. Callers
    /// ask once their request is answered (the server's reply funnel) or
    /// once a background batch committed (the journal writer).
    pub fn request_flush(&self) {
        request_flush(&self.shared);
    }

    /// (committed, synced) commit counts, for `server-stats` `write_path`.
    pub fn counts(&self) -> (u64, u64) {
        let state = self.shared.state.lock().recover_poison();
        (state.committed, state.synced)
    }

    /// Bytes of the WAL frames the commits appended since the database opened, for `server-stats`
    /// `write_path.registry_wal_frame_bytes`: the bytes a write puts on the disk (the checkpoint later copies
    /// each page once more into the database). The first commit also counts the frames a previous run left in
    /// the WAL, so a reader takes the difference of two reads.
    pub fn wal_frame_bytes(&self) -> u64 {
        self.shared.state.lock().recover_poison().wal_frame_bytes
    }

    /// (size now, largest size seen since the database opened) of the WAL
    /// file, for `server-stats` `write_path.registry_wal_file_bytes` and
    /// `registry_wal_file_high_water_bytes`. A missing WAL is 0 bytes.
    pub fn wal_file_bytes(&self) -> (u64, u64) {
        let size = wal_file_len(&self.shared);
        (size, self.shared.state.lock().recover_poison().wal_file_high_water)
    }
}

/// The WAL file's size, noted in its high-water mark.
fn wal_file_len(shared: &Shared) -> u64 {
    let size = std::fs::metadata(&shared.wal_path).map_or(0, |meta| meta.len());
    let mut state = shared.state.lock().recover_poison();
    state.wal_file_high_water = state.wal_file_high_water.max(size);
    size
}

/// Debug seam (`CMUX_TUI_DEBUG_COMMIT_THREADS=1`, off by default): log each registry commit's thread.
pub fn log_commit_threads() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var_os("CMUX_TUI_DEBUG_COMMIT_THREADS").is_some_and(|value| value == "1")
    })
}

fn journal_size_limit_pragma() -> String {
    format!("PRAGMA journal_size_limit={WAL_SIZE_LIMIT_BYTES};")
}

/// One commit; `frames` is the WAL's frame count after it (the WAL hook's argument).
fn note_commit(shared: &Shared, frames: std::ffi::c_int) {
    if log_commit_threads() {
        // Which thread wrote: the idle daemon's syncer wakes once per commit batch, so this names the writer
        // behind an idle wakeup (scripts/measure/infinite-items.py counts these lines per idle window).
        let current = std::thread::current();
        eprintln!(
            "cmux-tui: registry-commit thread={} frames={frames}",
            current.name().unwrap_or("unnamed")
        );
    }
    let mut state = shared.state.lock().recover_poison();
    state.committed = state.committed.saturating_add(1);
    let frames = u64::try_from(frames).unwrap_or(0);
    // A smaller count: the WAL restarted from its first frame (a checkpoint had copied all of it), so every
    // frame is new. A restart whose first commit writes more frames than the WAL held before counts only the
    // difference; the syncer checkpoints at megabytes of frames, far above one commit.
    let appended = match frames.checked_sub(state.wal_frames) {
        Some(appended) => appended,
        None => {
            state.copied_frames = 0;
            frames
        }
    };
    state.wal_frames = frames;
    state.wal_frame_bytes =
        state.wal_frame_bytes.saturating_add(appended.saturating_mul(shared.frame_bytes));
    if shared.flush_each_commit {
        state.requested = state.committed;
        drop(state);
        shared.changed.notify_all();
    }
}

fn request_flush(shared: &Shared) {
    let mut state = shared.state.lock().recover_poison();
    if state.requested < state.committed {
        state.requested = state.committed;
        drop(state);
        shared.changed.notify_all();
    }
}

fn run(shared: &Shared) {
    let mut checkpointer: Option<Connection> = None;
    let mut state = shared.state.lock().recover_poison();
    loop {
        let mut quiet = false;
        while state.requested <= state.handled && state.forced <= state.synced && !state.stopping {
            // The quiet rule: with frames to copy, wait with a deadline, and checkpoint when no commit
            // landed before it. Otherwise sleep until a commit is announced.
            let idle_due = shared.pending_bytes(&state) >= shared.policy.idle_bytes
                && state.idle_tried != Some(state.committed);
            if idle_due {
                let seen = state.committed;
                #[cfg(any(test, feature = "test-support"))]
                {
                    state.timed_waits += 1;
                }
                let (next, wait) =
                    shared.changed.wait_timeout(state, shared.policy.idle_after).recover_poison();
                state = next;
                if wait.timed_out() && state.committed == seen {
                    quiet = state.requested <= state.handled
                        && state.forced <= state.synced
                        && !state.stopping;
                    if quiet {
                        break;
                    }
                }
            } else {
                state = shared.changed.wait(state).recover_poison();
            }
            if log_commit_threads() {
                // Debug seam: each wake of the syncer, with what it found owed (scripts/measure/infinite-items.py).
                eprintln!(
                    "cmux-tui: idle-wake sqlite-wal-sync db={} owed={}",
                    shared
                        .database_path
                        .file_name()
                        .map_or_else(String::new, |n| n.to_string_lossy().into_owned()),
                    state.requested > state.handled || state.forced > state.synced
                );
            }
        }
        if state.stopping && state.committed <= state.synced {
            return;
        }
        let force = state.stopping || state.forced > state.synced;
        let target = if force || quiet { state.committed } else { state.requested };
        state.handled = state.handled.max(state.requested);
        if quiet {
            state.idle_tried = Some(state.committed);
        }
        let due = quiet || shared.size_due(&state);
        drop(state);
        // A forced flush syncs the WAL; otherwise the WAL reaches the disk
        // with its checkpoint (SQLite syncs it first), or at close.
        let synced = if force {
            flush(shared);
            true
        } else {
            wal_file_len(shared);
            due && checkpoint(shared, &mut checkpointer)
        };
        state = shared.state.lock().recover_poison();
        #[cfg(any(test, feature = "test-support"))]
        {
            if !quiet {
                state.finished = state.finished.max(target);
            }
            state.checkpoints += u64::from(synced && !force);
            state.idle_checkpoints += u64::from(synced && quiet);
            shared.changed.notify_all();
        }
        if synced {
            state.synced = state.synced.max(target);
            shared.changed.notify_all();
        }
    }
}

/// A PASSIVE checkpoint on the syncer's own connection: it copies what it
/// can without waiting for a writer or reader. True when it copied frames
/// (it synced the WAL before copying them).
///
/// The caller decides by the frames no checkpoint copied yet, not by the
/// size of the WAL file: SQLite keeps the file's size when the WAL restarts
/// from its first frame (up to `journal_size_limit`), so a file that grew
/// once stays large while it holds a few frames. A reader's snapshot holds
/// a checkpoint back at the reader's frame; the tries until the reader ends
/// find nothing to copy and write nothing, and the first one after it
/// copies the rest, so the next commit restarts the WAL and cuts its file
/// back.
fn checkpoint(shared: &Shared, checkpointer: &mut Option<Connection>) -> bool {
    if checkpointer.is_none() {
        *checkpointer = crate::sqlite_open::open_registry_database_with_flags(
            &shared.database_path,
            rusqlite::OpenFlags::default(),
        )
        .and_then(|connection| {
            connection.execute_batch(CHECKPOINTER_PRAGMAS)?;
            connection.execute_batch(&journal_size_limit_pragma())?;
            Ok(connection)
        })
        .map_err(|error| eprintln!("cmux-tui: open the WAL checkpointer failed: {error:#}"))
        .ok();
    }
    let Some(connection) = checkpointer.as_ref() else { return false };
    // The writers outran the ungated checkpoints: hold them off for this one,
    // so it copies the whole WAL and the next commit restarts it.
    let pending = shared.pending_bytes(&shared.state.lock().recover_poison());
    let gate = (pending > GATED_CHECKPOINT_BYTES)
        .then(|| shared.writer_gate.get().and_then(|gate| gate(WRITER_GATE_WAIT)))
        .flatten();
    // (frames in the WAL, frames copied into the database), -1 each when the database is not in WAL mode.
    let result = connection.query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |row| {
        Ok((row.get::<_, i64>(1)?, row.get::<_, i64>(2)?))
    });
    #[cfg(any(test, feature = "test-support"))]
    if gate.is_some() {
        shared.state.lock().recover_poison().gated_checkpoints += 1;
    }
    drop(gate);
    match result {
        Ok((_, copied)) => {
            let copied = u64::try_from(copied).unwrap_or(0);
            let mut state = shared.state.lock().recover_poison();
            let before = state.copied_frames;
            // A commit that restarted the WAL while this checkpoint ran counts its own frames.
            if copied <= state.wal_frames {
                state.copied_frames = copied;
            }
            drop(state);
            #[cfg(any(test, feature = "test-support"))]
            if copied > before {
                let bytes = copied_bytes(shared, before, copied);
                let mut state = shared.state.lock().recover_poison();
                state.copied.page_bytes += bytes.page_bytes;
                state.copied.host_page_bytes += bytes.host_page_bytes;
            }
            copied > before
        }
        Err(error) => {
            eprintln!("cmux-tui: WAL checkpoint failed: {error}");
            false
        }
    }
}

/// What a checkpoint writes to the database file.
#[cfg(any(test, feature = "test-support"))]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CopiedBytes {
    /// One database page for each page number among the copied frames.
    pub page_bytes: u64,
    /// The same pages as whole 16 KiB pages of the host's page cache (Apple
    /// silicon): a 4 KiB database page that stands alone costs one of them.
    pub host_page_bytes: u64,
}

/// What the syncer's checkpoints did ([`WalDurability::checkpoint_counts`]).
#[cfg(any(test, feature = "test-support"))]
#[derive(Clone, Copy, Debug, Default)]
pub struct CheckpointCounts {
    /// Checkpoints that copied frames.
    pub checkpoints: u64,
    /// Of them, checkpoints of the quiet rule.
    pub idle_checkpoints: u64,
    /// Waits with a deadline the quiet rule made.
    pub timed_waits: u64,
    /// What they wrote to the database file.
    pub copied: CopiedBytes,
    /// What a checkpoint of the frames still in the WAL would write.
    pub pending: CopiedBytes,
}

/// What a checkpoint of the WAL's frames `after + 1 ..= through` writes to
/// the database (the page number is the first four bytes of a frame's header).
#[cfg(any(test, feature = "test-support"))]
fn copied_bytes(shared: &Shared, after: u64, through: u64) -> CopiedBytes {
    use std::io::{Read, Seek, SeekFrom};
    const WAL_HEADER_BYTES: u64 = 32;
    const HOST_PAGE_BYTES: u64 = 16 * 1024;
    let Ok(mut wal) = File::open(&shared.wal_path) else { return CopiedBytes::default() };
    let page_bytes = shared.frame_bytes - WAL_FRAME_HEADER_BYTES;
    let mut pages = std::collections::BTreeSet::new();
    let mut host_pages = std::collections::BTreeSet::new();
    for frame in after..through {
        let mut number = [0u8; 4];
        let offset = WAL_HEADER_BYTES + frame * shared.frame_bytes;
        if wal.seek(SeekFrom::Start(offset)).is_err() || wal.read_exact(&mut number).is_err() {
            break;
        }
        let page = u64::from(u32::from_be_bytes(number));
        pages.insert(page);
        let start = page.saturating_sub(1) * page_bytes;
        host_pages.extend(start / HOST_PAGE_BYTES..=(start + page_bytes - 1) / HOST_PAGE_BYTES);
    }
    CopiedBytes {
        page_bytes: pages.len() as u64 * page_bytes,
        host_page_bytes: host_pages.len() as u64 * HOST_PAGE_BYTES,
    }
}

/// The checkpoint orders its writes with plain fsyncs, as the WAL flush does
/// (no drive-cache flush while the daemon runs, see [`flush`]).
#[cfg(not(any(test, feature = "test-support")))]
const CHECKPOINTER_PRAGMAS: &str = "PRAGMA fullfsync=OFF; PRAGMA checkpoint_fullfsync=OFF;";
#[cfg(any(test, feature = "test-support"))]
const CHECKPOINTER_PRAGMAS: &str = "PRAGMA fullfsync=OFF;";

/// Sync the WAL now (a caller waits for it: [`WalDurability::wait_durable`]).
/// A missing WAL was checkpointed into the database and removed, which
/// SQLite syncs itself.
fn flush(shared: &Shared) {
    if let Some(delay) = shared.slow_flush {
        std::thread::sleep(delay);
    }
    sync_wal(shared, false);
}

fn sync_wal(shared: &Shared, full: bool) {
    let wal = match File::options().read(true).write(true).open(&shared.wal_path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
        Err(error) => {
            eprintln!("cmux-tui: open the WAL for its flush failed: {error}");
            return;
        }
    };
    if let Err(error) = drive_sync(&wal, full) {
        eprintln!("cmux-tui: WAL flush failed: {error}");
    }
}

/// F_BARRIERFSYNC, or F_FULLFSYNC when `full`, on macOS (each falls back to
/// fsync where the file system refuses it); fdatasync elsewhere. Unit tests
/// use a plain fsync, as their registries do (`REGISTRY_FULLFSYNC_PRAGMA`).
fn drive_sync(file: &File, full: bool) -> std::io::Result<()> {
    #[cfg(all(target_os = "macos", not(any(test, feature = "test-support"))))]
    {
        use std::os::fd::AsRawFd;
        let command = if full { libc::F_FULLFSYNC } else { libc::F_BARRIERFSYNC };
        // SAFETY: fcntl on an fd this function borrows for the call.
        if unsafe { libc::fcntl(file.as_raw_fd(), command) } != -1 {
            return Ok(());
        }
        file.sync_data()
    }
    #[cfg(not(all(target_os = "macos", not(any(test, feature = "test-support")))))]
    {
        let _ = full;
        file.sync_data()
    }
}

#[cfg(test)]
#[path = "wal_durability_tests.rs"]
mod tests;

/// Debug seam (`CMUX_TUI_DEBUG_SLOW_DURABLE_COMMIT_MS=N`): sleep `N` ms
/// before fsyncing the WAL, so a test can see that no reply waits for disk.
pub fn slow_durable_commit_delay() -> Option<Duration> {
    static DELAY: std::sync::OnceLock<Option<Duration>> = std::sync::OnceLock::new();
    *DELAY.get_or_init(|| {
        std::env::var("CMUX_TUI_DEBUG_SLOW_DURABLE_COMMIT_MS")
            .ok()
            .and_then(|value| value.parse::<u64>().ok())
            .filter(|ms| *ms > 0)
            .map(Duration::from_millis)
    })
}

/// Resets the WAL of `connection`'s database to zero bytes after a delete.
pub fn truncate_wal_after_delete(
    connection: &Connection,
    restore: Duration,
) -> anyhow::Result<bool> {
    connection.busy_timeout(Duration::ZERO)?;
    let result =
        connection.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| row.get::<_, i64>(0));
    connection.busy_timeout(restore)?;
    match result {
        Ok(busy) => Ok(busy == 0),
        Err(rusqlite::Error::SqliteFailure(error, _))
            if error.code == rusqlite::ErrorCode::DatabaseBusy =>
        {
            Ok(false)
        }
        Err(error) => Err(error.into()),
    }
}
