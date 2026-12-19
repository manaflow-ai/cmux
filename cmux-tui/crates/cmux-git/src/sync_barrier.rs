//! A persistent barrier shared by Cloud repository seeding and agent writes.
//!
//! The sidecar lives beside the checkout, so clone can still require an empty
//! destination. Never unlink it: replacing its inode would split the lock. A
//! failed or interrupted sync leaves a non-ready byte, including after restart.
//! This is coordination between cooperating processes, not a security sandbox.
//!
//!
//! Beside the marker, `<marker>.head` says the head is in place: a producer holds
//! it exclusively from before it takes the marker until [`Sync::head_ready`], so
//! a reader that finds the marker locked and the head lock free sees
//! [`Probe::HeadReady`]. A lock, not a byte: a producer that died after its head
//! leaves nothing a later sync's reader could take for its own head. A producer
//! that marks heads also holds `<marker>.owner` for its whole sync; a producer from
//! an older build holds only the marker, so with the owner lock free a reader never
//! takes a free head lock (left by an earlier sync) for that producer's. Only a
//! harness start whose every tool call is gated on [`wait_ready`] may go ahead at
//! the head: its first prompt then waits on the repository's root and instruction
//! files, not on the whole checkout, while its tools still wait for all of it.
//!
//! Past its head a producer may also say which parts of the checkout are in place
//! ([`Sync::filled`]), in `<marker>.filled`, so a tool that only reads may go ahead
//! where everything it reads has landed ([`wait_filled`]): the chat plays while the
//! rest downloads. A reader that wants a part not in place yet says so in
//! `<marker>.want` ([`Sync::wants`]), and the producer fills it next. Both files are
//! emptied by [`Sync::begin`], and the ledger is read only while its producer holds
//! the owner lock past its head, so no earlier sync's ledger is ever believed.
//!
//! A producer that projects a folder of the person's Mac (cmux-tui `projection.rs`, a head mount
//! the Mac's whole listing extends) says so ([`Sync::projected`]) in `<marker>.projected`, which
//! [`Sync::begin`] empties too. Such a folder left short of ready by its producer's end (the
//! daemon restarted at a Cloud machine's resume, before the extend) is no failed copy: the Mac
//! mounts it again whole when it reconnects, which marks it ready (`reopen_ended`). A reader
//! tells the two apart with [`ended_projection`].

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_file_lock::{FileLock, Kind, LockError};
use sha2::{Digest, Sha256};

/// A producer must hold this before its first change, and mark ready only after
/// every checkout, submodule and LFS operation has completed successfully.
pub struct Sync {
    marker: FileLock,
    /// The head lock, held until [`Sync::head_ready`].
    head: Option<FileLock>,
    /// The owner lock: this sync marks heads. Released first on drop (below).
    owner: Option<FileLock>,
    /// `<marker>.filled` and `<marker>.want`, emptied when this sync began.
    filled: PathBuf,
    want: PathBuf,
    /// `<marker>.partial` ([`partial`]): written by [`Sync::complete_partial`], removed by
    /// [`Sync::complete`].
    partial: PathBuf,
    /// `<marker>.projected`, emptied when this sync began ([`Sync::projected`]).
    projected: PathBuf,
}

/// Shared locks stay held through the caller's write, preventing a new seed
/// from starting between the readiness check and the actual filesystem write.
pub struct Ready(Vec<FileLock>);

pub enum Probe {
    Ready(Ready),
    /// Still syncing, and its producer said the head is in place ([`Sync::head_ready`]).
    HeadReady,
    Syncing,
    Incomplete,
}

/// Snapshot of a path's synchronization barrier returned by [`observe`], without
/// creating or retaining creation-lease files in `/tmp`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BarrierState {
    Ready,
    HeadReady,
    Syncing,
    Incomplete,
}

/// Wait until repository synchronization is complete, or until `timeout`.
///
/// Hook callers use this as a synchronous pre-tool gate. Because no read lease
/// is retained after returning, this observes existing creation leases without
/// creating new `/tmp/cmux-repo-sync-*.lock` files for unsynced folders; a
/// caller that must serialize a write itself should retain [`Ready`] from
/// [`probe`] through its mutation instead.
pub fn wait_ready(path: &Path, timeout: Duration) -> io::Result<()> {
    let deadline = Instant::now() + timeout;
    loop {
        match probe_with(path, deadline, false, |_, _| Ok(false))? {
            Probe::Ready(ready) => {
                drop(ready);
                return Ok(());
            }
            Probe::Incomplete => {
                return Err(io::Error::other("repository synchronization failed; retry the sync"));
            }
            Probe::HeadReady | Probe::Syncing => {
                if Instant::now() >= deadline {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "repository synchronization did not finish",
                    ));
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        }
    }
}

fn head_marker(folder: &Path) -> io::Result<PathBuf> {
    sidecar(folder, ".head")
}

fn owner_marker(folder: &Path) -> io::Result<PathBuf> {
    sidecar(folder, ".owner")
}

fn filled_ledger(folder: &Path) -> io::Result<PathBuf> {
    sidecar(folder, ".filled")
}

fn want_ledger(folder: &Path) -> io::Result<PathBuf> {
    sidecar(folder, ".want")
}

fn partial_note(folder: &Path) -> io::Result<PathBuf> {
    sidecar(folder, ".partial")
}

fn projected_note(folder: &Path) -> io::Result<PathBuf> {
    sidecar(folder, ".projected")
}

/// Whether `path` is short of ready because of a projection of the person's Mac whose producer
/// ended before its whole listing ([`Sync::projected`]; module docs): its nearest folder that
/// has a marker which no producer holds and which does not say ready. False for a live sync, a
/// ready folder, one with no sync, and a git seed that failed. Only reads.
pub fn ended_projection(path: &Path) -> bool {
    let Ok(path) = resolved(path) else { return false };
    for folder in path.ancestors().filter(|folder| folder.parent().is_some()) {
        let Ok(marker_path) = marker(folder) else { return false };
        let file = match open(&marker_path, false) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(_) => return false,
        };
        // A producer still holds it: live, not ended.
        let Ok(Ok(mut held)) = try_take(file, Kind::Shared) else { continue };
        let mut byte = [0];
        if held.file_mut().read(&mut byte).is_ok_and(|n| n == 1) && byte[0] == b'1' {
            continue;
        }
        return projected_note(folder)
            .ok()
            .and_then(|note| std::fs::read(note).ok())
            .is_some_and(|text| text.first() == Some(&b'1'));
    }
    false
}

/// Why `folder` is ready with only part of its files ([`Sync::complete_partial`]): its copy's
/// source went away mid-fill, and the machine kept what landed so the chat plays on, as a game
/// plays the part it downloaded. None for a whole folder, a folder with no sync, or a note
/// that cannot be read. A later sync that completes the folder takes the note away.
pub fn partial(folder: &Path) -> Option<String> {
    let note = partial_note(&resolved(folder).ok()?).ok()?;
    std::fs::read_to_string(note).ok().filter(|reason| !reason.trim().is_empty())
}

/// The partial folder ([`partial`]) that holds `path`, the folder itself or one of its
/// ancestors, with its note: the innermost one, as the tool reads it. None when every synced
/// folder holding `path` is whole, or none is synced.
pub fn partial_within(path: &Path) -> Option<(PathBuf, String)> {
    let path = resolved(path).ok()?;
    path.ancestors().filter(|folder| folder.parent().is_some()).find_map(|folder| {
        let note = std::fs::read_to_string(partial_note(folder).ok()?).ok()?;
        (!note.trim().is_empty()).then(|| (folder.to_path_buf(), note.trim().to_owned()))
    })
}

/// Whether `ledger` (the lines of a `<marker>.filled`) holds `relative`, a path below the
/// synced folder (`/`-separated, empty for the folder itself). A line is a file (`a/b.rs`),
/// `/` (the folder's own files), `a/b/` (that folder's own files, not its subfolders) or
/// `a/b/**` (everything below `a/b`, and `**` everything). A folder (`is_dir`) is held only whole, since a
/// search of it reads all of it; a file is held by its own folder's line, so one that is
/// absent there is absent from the checkout too.
pub fn ledger_holds(ledger: &str, relative: &str, is_dir: bool) -> bool {
    let relative = relative.trim_matches('/');
    let parent = match relative.rsplit_once('/') {
        Some((parent, _)) => format!("{parent}/"),
        None => String::from("/"),
    };
    ledger.lines().any(|entry| match entry.strip_suffix("**") {
        Some("") => true,
        Some(base) => {
            let base = base.trim_end_matches('/');
            relative == base
                || relative.strip_prefix(base).is_some_and(|rest| rest.starts_with('/'))
        }
        None if entry.ends_with('/') => !is_dir && !relative.is_empty() && entry == parent,
        None => !is_dir && entry == relative,
    })
}

/// Whether `ledger` holds a shallow (depth-1, non-recursive) listing of directory `relative`
/// (`""` for the synced folder itself): true when the whole folder is held ([`ledger_holds`]),
/// or when the ledger explicitly lists `relative`'s own directory line (`/` for root, `a/b/` for
/// `a/b`). Recursive tools still use [`ledger_holds`].
pub fn ledger_holds_shallow(ledger: &str, relative: &str) -> bool {
    if ledger_holds(ledger, relative, true) {
        return true;
    }
    let relative = relative.trim_matches('/');
    let dir_line = if relative.is_empty() { String::from("/") } else { format!("{relative}/") };
    ledger.lines().any(|entry| entry == dir_line)
}

fn sidecar(folder: &Path, suffix: &str) -> io::Result<PathBuf> {
    let mut path = marker(folder)?.into_os_string();
    path.push(suffix);
    Ok(PathBuf::from(path))
}

fn marker(folder: &Path) -> io::Result<PathBuf> {
    let parent = folder.parent().ok_or_else(|| io::Error::other("sync root has no parent"))?;
    let name = folder.file_name().ok_or_else(|| io::Error::other("sync root has no name"))?;
    use std::os::unix::ffi::OsStrExt;
    let hash = format!("{:x}", Sha256::digest(name.as_bytes()));
    Ok(parent.join(format!(".cmux-sync-{hash}")))
}

fn open(path: &Path, create: bool) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(create)
        .create(create)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(path)?;
    let meta = file.metadata()?;
    // SAFETY: geteuid has no preconditions.
    if !meta.is_file() || meta.nlink() != 1 || meta.uid() != unsafe { libc::geteuid() } {
        return Err(io::Error::other("invalid repository sync marker"));
    }
    Ok(file)
}

/// [`open`] of an existing file for appending, with the same checks.
fn open_append(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .append(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(path)?;
    let meta = file.metadata()?;
    // SAFETY: geteuid has no preconditions.
    if !meta.is_file() || meta.nlink() != 1 || meta.uid() != unsafe { libc::geteuid() } {
        return Err(io::Error::other("invalid repository sync marker"));
    }
    Ok(file)
}

/// `kind` on `file` now: the lock, or the file back when another holder has it. Every lock here
/// is a [`FileLock`], which unlocks before it closes: a child that another thread of this process
/// forked meanwhile (a git run) keeps no lock through its copy of the descriptor.
fn try_take(file: File, kind: Kind) -> io::Result<Result<FileLock, File>> {
    match FileLock::try_take(file, kind) {
        Ok(lock) => Ok(Ok(lock)),
        Err(LockError::Busy(file)) => Ok(Err(file)),
        Err(LockError::Io(error)) => Err(error),
    }
}

/// Serializes one folder's first marker with readers that saw no marker yet.
/// Leases are keyed by canonical folder, so independent repositories do not
/// wait for each other's writes or startup. They live outside the repository
/// and share a location even when daemon processes have different TMPDIRs.
/// Never unlink these inodes, for the same reason as the repository markers.
///
/// One empty file per folder ever probed (every ancestor folder of every tool path, and a path
/// that is not there yet; never a file, [`leases_itself`]), so /tmp keeps some on a busy machine. They stay: no process can tell a file
/// nobody will open again from one a reader is about to lock, so a sweep could split a lease. A
/// reboot clears /tmp.
fn creation_lock(folder: &Path) -> io::Result<File> {
    open(&creation_lock_path(folder), true)
}

/// Whether a reader leases `path` itself: not when it is an existing regular file (or other
/// non-folder). A producer begins only on a folder (a clone, a hold's checkout, a mount), and a
/// probe still leases every folder above the file, the checkout's own included, so a sync that
/// could begin there still waits for the reader. Every pre-tool probe names the files a tool
/// reads or writes; leasing each one left one lease file per file ever touched in /tmp
/// (about 40% of them on one busy machine).
fn leases_itself(path: &Path) -> bool {
    std::fs::symlink_metadata(path).map_or(true, |meta| meta.is_dir())
}

/// Where [`creation_lock`] keeps `folder`'s lease.
pub fn creation_lock_path(folder: &Path) -> PathBuf {
    use std::os::unix::ffi::OsStrExt;
    // SAFETY: geteuid has no preconditions.
    let uid = unsafe { libc::geteuid() };
    let hash = format!("{:x}", Sha256::digest(folder.as_os_str().as_bytes()));
    PathBuf::from(format!("/tmp/cmux-repo-sync-{uid}-{hash}.lock"))
}

/// How long one lock wait may take when the caller names no deadline ([`probe`], [`Sync::begin`]).
const LOCK_WAIT: Duration = Duration::from_secs(30);

/// A lock wait ran out of its budget while another holder kept the lock: the wait decided
/// nothing about the repository's sync, unlike a marker that says syncing or failed.
#[derive(Debug)]
pub struct LockWaitElapsed;

impl std::fmt::Display for LockWaitElapsed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("repository is in use")
    }
}

impl std::error::Error for LockWaitElapsed {}

/// Whether `error` is a [`LockWaitElapsed`]: a wait that ran out, not a marker's verdict.
pub fn lock_wait_elapsed(error: &io::Error) -> bool {
    error.get_ref().is_some_and(|inner| inner.is::<LockWaitElapsed>())
}

fn wait_take(file: File, kind: Kind, budget: Duration) -> io::Result<FileLock> {
    FileLock::take_within(file, kind, budget, Duration::from_millis(10)).map_err(
        |error| match error {
            LockError::Busy(_) => io::Error::new(io::ErrorKind::TimedOut, LockWaitElapsed),
            LockError::Io(error) => error,
        },
    )
}

impl Sync {
    /// `folder` must have its parent canonicalized by the producer's sandbox.
    pub fn begin(folder: &Path) -> io::Result<Self> {
        let Ok(mut marker) = try_take(open(&marker(folder)?, true)?, Kind::Exclusive)? else {
            return Err(io::Error::new(io::ErrorKind::WouldBlock, "repository is in use"));
        };
        // Then the head lock, then the owner lock: a reader takes the head as in place only
        // while the owner lock is held and the head lock free, so until both are taken this
        // sync reads as short of its head. Only the marker's holder takes them, and a reader
        // holds either only for one probe, so these waits are short.
        let head = wait_take(open(&head_marker(folder)?, true)?, Kind::Exclusive, LOCK_WAIT)?;
        let owner = wait_take(open(&owner_marker(folder)?, true)?, Kind::Exclusive, LOCK_WAIT)?;
        // Take the repository lock first: a reader of an existing marker
        // refuses this sync immediately. A reader that preceded the first
        // marker instead holds the creation lease until its write completes.
        let _creating = wait_take(creation_lock(folder)?, Kind::Exclusive, LOCK_WAIT)?;
        let file = marker.file_mut();
        file.write_all(b"0")?;
        file.set_len(1)?;
        file.sync_data()?;
        // No reader believes the ledger before the head (the head lock is held), so an
        // earlier sync's lines go before anyone could read them as this one's.
        let (filled, want) = (filled_ledger(folder)?, want_ledger(folder)?);
        open(&filled, true)?.set_len(0)?;
        open(&want, true)?.set_len(0)?;
        let partial = partial_note(folder)?;
        let projected = projected_note(folder)?;
        open(&projected, true)?.set_len(0)?;
        Ok(Self { marker, head: Some(head), owner: Some(owner), filled, want, partial, projected })
    }

    /// These parts of the checkout are in place ([`ledger_holds`] says what a line holds).
    /// Say it only once every file the lines cover is written: a reader may read them at
    /// once. A failed write only leaves readers waiting for the whole checkout.
    pub fn filled<S: AsRef<str>>(&mut self, lines: &[S]) -> io::Result<()> {
        let mut text = String::new();
        for line in lines {
            text.push_str(line.as_ref());
            text.push('\n');
        }
        let mut file = open(&self.filled, true)?;
        file.seek(SeekFrom::End(0))?;
        file.write_all(text.as_bytes())
    }

    /// What readers have asked for since the last call (paths below the folder), emptied.
    /// A want written between the read and the emptying is lost; its reader asks again.
    pub fn wants(&mut self) -> Vec<String> {
        let Ok(mut file) = open(&self.want, true) else { return Vec::new() };
        let mut text = String::new();
        if file.read_to_string(&mut text).is_err() {
            return Vec::new();
        }
        let _ = file.set_len(0);
        let mut wants: Vec<String> =
            text.lines().map(|line| line.trim_matches('/').to_owned()).collect();
        wants.sort();
        wants.dedup();
        wants
    }

    /// The head is in place and the rest of the checkout still arrives: a reader
    /// that may start before the whole checkout sees [`Probe::HeadReady`]. The
    /// marker stays locked, so every [`wait_ready`] still waits, and a producer that
    /// dies after this leaves the barrier incomplete, as before it. Mark it only
    /// when the head holds no harness setting that runs a command as the harness
    /// starts (a `.claude/settings*.json` with hooks): that start would run it on a
    /// partial checkout.
    pub fn head_ready(&mut self) {
        // The drop unlocks it.
        self.head = None;
    }

    /// This sync projects a folder of the person's Mac ([`ended_projection`]): one that ends short
    /// of ready is the Mac's to mount again, not a failed copy.
    pub fn projected(&mut self) -> io::Result<()> {
        let mut note = open(&self.projected, true)?;
        note.set_len(0)?;
        note.write_all(b"1")?;
        // Durable before the head is in place: a machine that stops uncleanly must not keep the
        // marker short of ready and lose this note, which is the permanent refusal again.
        note.sync_data()
    }

    /// A failed durability step leaves the barrier incomplete.
    pub fn complete(self) -> io::Result<()> {
        // Whole now: an earlier partial sync's note goes first, so the folder never reads
        // ready and whole while it still says what it lacks, nor partial once whole.
        match std::fs::remove_file(&self.partial) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        self.mark_ready()
    }

    /// Ready with only what landed: the source of the copy went away (`reason` says how), and
    /// the folder's head is in place ([`Sync::head_ready`] was called), so the chat that opened
    /// there plays on with what it has instead of every tool failing for good. The note
    /// ([`partial`]) is written before the ready byte, so no reader sees the folder ready and
    /// whole when it is not. A sync that completes the folder later removes it.
    pub fn complete_partial(self, reason: &str) -> io::Result<()> {
        if self.head.is_some() {
            return Err(io::Error::other("a partial sync must have marked its head"));
        }
        let mut note = open(&self.partial, true)?;
        note.set_len(0)?;
        note.write_all(reason.as_bytes())?;
        note.sync_data()?;
        self.mark_ready()
    }

    fn mark_ready(mut self) -> io::Result<()> {
        let file = self.marker.file_mut();
        file.seek(SeekFrom::Start(0))?;
        file.write_all(b"1")?;
        if let Err(error) = file.sync_data() {
            let _ = file.seek(SeekFrom::Start(0));
            let _ = file.write_all(b"0");
            let _ = file.sync_data();
            return Err(error);
        }
        Ok(())
    }
}

/// What [`reopen_ended`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reopen {
    /// The marker an ended producer left short of ready says ready now.
    Marked,
    /// Nothing to do: no marker (no sync ever ran here) or one already ready.
    Nothing,
    /// A producer holds the marker (still running, or an old daemon not yet gone in an
    /// overlapping handover): its sync decides while it lives. Ask again once it ended.
    Held,
}

/// Marks `folder` ready when a producer that has ended left its marker short of ready, and the
/// caller now holds the whole folder in place by other means (a projection mounted again with
/// the whole manifest after the daemon that held a head sync restarted). Without this a head
/// sync whose process died before its extend left the folder [`Probe::Incomplete`] for good:
/// every turn refused. A live producer is never overridden ([`Reopen::Held`]).
pub fn reopen_ended(folder: &Path) -> io::Result<Reopen> {
    let file = match open(&marker(folder)?, false) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Reopen::Nothing),
        Err(error) => return Err(error),
    };
    let Ok(mut held) = try_take(file, Kind::Shared)? else { return Ok(Reopen::Held) };
    let mut byte = [0];
    if held.file_mut().read(&mut byte)? == 1 && byte[0] == b'1' {
        return Ok(Reopen::Nothing);
    }
    drop(held);
    // A reader's probe holds the marker shared for a moment, which fails an exclusive take as
    // a producer's would. Only while a shared take still succeeds (readers alone) is it worth
    // another try; a producer that began meanwhile holds it exclusively, and its sync decides.
    let until = Instant::now() + Duration::from_secs(2);
    loop {
        match Sync::begin(folder) {
            Ok(sync) => return sync.complete().map(|()| Reopen::Marked),
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                let readers_only = try_take(open(&marker(folder)?, false)?, Kind::Shared)?.is_ok();
                if !readers_only || Instant::now() >= until {
                    return Ok(Reopen::Held);
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(error) => return Err(error),
        }
    }
}

/// Resolve even an as-yet missing target through its deepest existing ancestor.
/// This also makes symlink aliases of a repository observe its barrier.
fn resolved(path: &Path) -> io::Result<PathBuf> {
    let mut parent = path;
    let mut missing = Vec::new();
    loop {
        match parent.canonicalize() {
            Ok(mut found) => {
                for name in missing.into_iter().rev() {
                    found.push(name);
                }
                return Ok(found);
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                missing.push(parent.file_name().ok_or(error)?);
                parent = parent.parent().ok_or_else(|| io::Error::other("invalid sync path"))?;
            }
            Err(error) => return Err(error),
        }
    }
}

/// One bounded observation; consumers wait cancellably between observations.
/// The creation lease only covers marker publication. A busy repository lock
/// returns immediately, so a running sync never blocks a reader thread.
/// No marker means an ordinary local repository, which needs no sync wait.
pub fn probe(path: &Path) -> io::Result<Probe> {
    probe_within(path, Instant::now() + LOCK_WAIT)
}

/// [`probe`], whose creation-lease waits all end by `deadline`: one shared budget for every
/// ancestor, not a full wait each, so a caller with its own deadline (a hook answered within its
/// registered timeout) is never held past it. A wait that runs out is a [`LockWaitElapsed`].
pub fn probe_within(path: &Path, deadline: Instant) -> io::Result<Probe> {
    probe_with(path, deadline, true, |_, _| Ok(false))
}

/// Non-leasing barrier observation for callers that only check whether a sync is
/// active (and do not retain a [`Ready`] guard across a subsequent write).
/// Existing creation locks are still respected up to [`LOCK_WAIT`], and active
/// [`Sync::begin`] markers are always caught because `Sync::begin` creates and
/// locks the repository marker before taking the creation lock.
pub fn observe(path: &Path) -> io::Result<BarrierState> {
    match probe_with(path, Instant::now() + LOCK_WAIT, false, |_, _| Ok(false))? {
        Probe::Ready(_) => Ok(BarrierState::Ready),
        Probe::HeadReady => Ok(BarrierState::HeadReady),
        Probe::Syncing => Ok(BarrierState::Syncing),
        Probe::Incomplete => Ok(BarrierState::Incomplete),
    }
}

/// [`probe`], where a folder still syncing past its head counts as ready when `held` says
/// so, given that folder and the resolved `path` (the folder's ledger holds it).
/// When `create_lease` is false (non-retaining waiters/observers), existing creation
/// locks are still acquired shared, but missing ones are not created in `/tmp`.
fn probe_with(
    path: &Path,
    deadline: Instant,
    create_lease: bool,
    mut held_there: impl FnMut(&Path, &Path) -> io::Result<bool>,
) -> io::Result<Probe> {
    let path = resolved(path)?;
    let mut held = Vec::new();
    let mut head_only = false;
    for folder in path.ancestors().filter(|folder| folder.parent().is_some()) {
        if folder != path.as_path() || leases_itself(folder) {
            let budget = deadline.saturating_duration_since(Instant::now());
            let lock_file = if create_lease {
                Some(creation_lock(folder)?)
            } else {
                match open(&creation_lock_path(folder), false) {
                    Ok(file) => Some(file),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => None,
                    Err(error) => return Err(error),
                }
            };
            if let Some(lock_file) = lock_file {
                held.push(wait_take(lock_file, Kind::Shared, budget)?);
            }
        }
        let file = match open(&marker(folder)?, false) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        let mut marker = match try_take(file, Kind::Shared)? {
            Ok(marker) => marker,
            // Syncing; past its head when its producer let go of the head lock. An
            // outer folder still syncing short of its head wins below.
            Err(file) => match syncing_state(folder, file)? {
                Syncing::PastHead => {
                    if !held_there(folder, &path)? {
                        head_only = true;
                    }
                    continue;
                }
                Syncing::ShortOfHead => return Ok(Probe::Syncing),
                // The producer ended between the two reads: its byte says how.
                Syncing::Ended(marker) => marker,
            },
        };
        let mut ready = [0];
        if marker.file_mut().read(&mut ready)? != 1 || ready[0] != b'1' {
            return Ok(Probe::Incomplete);
        }
        held.push(marker);
    }
    if head_only {
        return Ok(Probe::HeadReady);
    }
    Ok(Probe::Ready(Ready(held)))
}

/// [`wait_ready`] for a tool that only reads `path`: it goes ahead as soon as every folder
/// still syncing says it holds `path` ([`Sync::filled`]), or once the whole checkout is in.
/// While it waits it asks the producer for `path` ([`Sync::wants`]), about every 500 ms.
pub fn wait_filled(path: &Path, timeout: Duration) -> io::Result<()> {
    wait_filled_mode(path, timeout, false)
}

/// [`wait_filled`] for a shallow (depth-1, non-recursive) directory listing such as `LS` or a
/// single-directory `Glob` like `*`: goes ahead as soon as the directory's own immediate entries
/// are marked filled (`/` for root, `a/b/` for `a/b`), without waiting for deep subtrees.
pub fn wait_filled_shallow(path: &Path, timeout: Duration) -> io::Result<()> {
    wait_filled_mode(path, timeout, true)
}

fn wait_filled_mode(path: &Path, timeout: Duration, shallow: bool) -> io::Result<()> {
    let deadline = Instant::now() + timeout;
    let mut asked: Option<Instant> = None;
    loop {
        let ask = asked.is_none_or(|at| at.elapsed() >= Duration::from_millis(500));
        let state = probe_with(path, deadline, false, |folder, path| {
            let relative = path.strip_prefix(folder).unwrap_or(Path::new(""));
            let relative = relative.to_string_lossy();
            // A path not there yet may be a folder still to come (`a/b` while only `a/`'s
            // own files are in): only a whole folder's line (`a/**`) holds it.
            let is_dir = std::fs::symlink_metadata(path).map_or(true, |meta| meta.is_dir());
            let mut ledger = String::new();
            if let Ok(mut file) = open(&filled_ledger(folder)?, false) {
                file.read_to_string(&mut ledger)?;
            }
            let held = if shallow && is_dir {
                ledger_holds_shallow(&ledger, &relative)
            } else {
                ledger_holds(&ledger, &relative, is_dir)
            };
            if !held
                && ask
                && let Ok(mut want) = open_append(&want_ledger(folder)?)
            {
                let _ = want.write_all(format!("{relative}\n").as_bytes());
            }
            Ok(held)
        })?;
        if ask {
            asked = Some(Instant::now());
        }
        match state {
            Probe::Ready(ready) => {
                drop(ready);
                return Ok(());
            }
            Probe::Incomplete => {
                return Err(io::Error::other("repository synchronization failed; retry the sync"));
            }
            Probe::HeadReady | Probe::Syncing => {
                if Instant::now() >= deadline {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "repository synchronization did not finish",
                    ));
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        }
    }
}

enum Syncing {
    PastHead,
    ShortOfHead,
    /// The marker's lock came free: no producer holds it now, and the caller holds it shared.
    Ended(FileLock),
}

/// A folder whose marker was locked: whether its producer is past its head. The head lock is
/// taken shared first and kept for this call, so no new producer can begin meanwhile
/// ([`Sync::begin`] takes it first); then the marker is tried again. Free: its producer ended
/// (a failed one drops every lock), and only the marker's byte may say ready. Still locked:
/// past its head only if the owner lock is held too. Only the marker's holder takes it, after
/// its head lock, which it has let go of, and it lets go of the owner lock before the marker;
/// a producer from before owner locks never takes it.
fn syncing_state(folder: &Path, marker: File) -> io::Result<Syncing> {
    let head = match open(&head_marker(folder)?, false) {
        Ok(head) => head,
        // A producer from before head locks: it never marks a head.
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Syncing::ShortOfHead),
        Err(error) => return Err(error),
    };
    // Held until this call returns.
    let Ok(_head) = try_take(head, Kind::Shared)? else {
        return Ok(Syncing::ShortOfHead);
    };
    if let Ok(marker) = try_take(marker, Kind::Shared)? {
        return Ok(Syncing::Ended(marker));
    }
    let owner = match open(&owner_marker(folder)?, false) {
        Ok(owner) => owner,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Syncing::ShortOfHead),
        Err(error) => return Err(error),
    };
    if try_take(owner, Kind::Shared)?.is_ok() {
        Ok(Syncing::ShortOfHead)
    } else {
        Ok(Syncing::PastHead)
    }
}

impl Drop for Sync {
    fn drop(&mut self) {
        // The owner first: while it is held with the head lock free, a reader takes the
        // head as in place, so it must not outlive the head lock or the marker.
        self.owner = None;
        self.head = None;
    }
}

impl Drop for Ready {
    fn drop(&mut self) {
        // Each lock's drop unlocks it. This explicit clear documents that the
        // otherwise opaque field is the lifetime of the write's read lease.
        self.0.clear();
    }
}

#[cfg(test)]
#[path = "sync_barrier_tests.rs"]
mod tests;
