//! The daemon lock: one daemon per home holds `daemon.lock` while it runs.

use anyhow::Result;
#[cfg(unix)]
use anyhow::anyhow;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// The daemon lock, held while the daemon runs. Dropping it unlocks
/// explicitly: a child forked but not yet exec'd shares the open file
/// description, so closing this descriptor alone would leave the lock held
/// after the daemon exits, and the next daemon would find it taken.
pub(super) struct DaemonLock(std::fs::File);

/// The identity recorded for the daemon that held the lock before a stop.
/// A pid alone can name a later process after the kernel reuses it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct LockOwner {
    pid: u32,
    start_time: Option<u64>,
    boot_id: Option<String>,
}

impl LockOwner {
    pub(crate) fn pid(&self) -> u32 {
        self.pid
    }

    #[cfg(unix)]
    fn liveness(&self) -> cmux_supervise_core::Liveness {
        let (Some(start_time), Some(boot_id)) = (self.start_time, self.boot_id.as_deref()) else {
            return if pid_alive(self.pid) {
                cmux_supervise_core::Liveness::Alive
            } else {
                cmux_supervise_core::Liveness::Dead
            };
        };
        cmux_supervise_core::identity::check(&cmux_supervise_core::identity::Identity {
            pid: self.pid,
            start_time,
            pgid: 0,
            boot_id: boot_id.to_owned(),
        })
    }
}

#[cfg(unix)]
impl Drop for DaemonLock {
    fn drop(&mut self) {
        use std::os::unix::io::AsRawFd;
        // SAFETY: flock on the descriptor this guard owns.
        unsafe { libc::flock(self.0.as_raw_fd(), libc::LOCK_UN) };
    }
}

#[cfg(unix)]
impl DaemonLock {
    /// The descriptor that holds the lock, for a restart that execs in place: the next image
    /// takes the open, locked description over by its number (`daemon/handoff.rs`).
    pub(super) fn raw_fd(&self) -> std::os::fd::RawFd {
        std::os::fd::AsRawFd::as_raw_fd(&self.0)
    }
}

/// The lock a restart's exec handed this image (`daemon/handoff.rs`), which checked `file` as
/// this home's lock file: locked now (the description holds the lock already, so this takes it
/// from nobody; a description that lost it takes it, or fails while another daemon holds it), and
/// its pid recorded as [`acquire_lock`] records it.
#[cfg(unix)]
pub(super) fn adopt(file: std::fs::File) -> std::io::Result<DaemonLock> {
    match file.try_lock() {
        Ok(()) => {}
        Err(std::fs::TryLockError::WouldBlock) => {
            return Err(std::io::ErrorKind::WouldBlock.into());
        }
        Err(std::fs::TryLockError::Error(e)) => return Err(e),
    }
    record_pid(&file);
    Ok(DaemonLock(file))
}

/// Another daemon holds the lock: one that runs, or is stopping or starting. Any other failure
/// to take the lock (permissions, a symlink, an I/O error) is a plain error. It names the
/// holder's pid when the lock file records a live one, and the command that shows that daemon;
/// the lock and the socket are the holder's, so it never suggests clearing either.
#[derive(Debug)]
pub(super) struct LockHeld {
    path: PathBuf,
    pid: Option<u32>,
}

impl LockHeld {
    #[cfg(unix)]
    fn new(path: &Path, file: &std::fs::File) -> Self {
        Self { path: path.to_owned(), pid: holder_pid(file) }
    }

    /// `acpmux daemon status` as it reaches the daemon of this lock's home: with the home (and
    /// this process's socket) when they are not the defaults.
    fn status_command(&self) -> String {
        let mut env = Vec::new();
        if let Some(socket) = crate::config::env_path("ACPMUX_SOCKET").filter(|v| !v.is_empty()) {
            env.push(format!("ACPMUX_SOCKET={}", shell_word(&socket.to_string_lossy())));
        }
        let home = self.path.parent().unwrap_or(Path::new("."));
        if home != crate::config::default_home() {
            env.push(format!("ACPMUX_HOME={}", shell_word(&home.to_string_lossy())));
        }
        env.push("acpmux daemon status".into());
        env.join(" ")
    }
}

impl std::fmt::Display for LockHeld {
    // "another acpmux daemon holds PATH" stays the message's start: a start that waits out a
    // handover, and its tests, match it.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let holder = self.pid.map(|pid| format!(" (pid {pid})")).unwrap_or_default();
        write!(
            f,
            "another acpmux daemon holds {}{holder}. See it with `{}`; the lock and its socket are that daemon's, so leave them in place (stop it with `acpmux daemon shutdown` to run another here).",
            self.path.display(),
            self.status_command()
        )
    }
}

impl std::error::Error for LockHeld {}

/// `word` as one shell word: as is when it holds only safe characters, else single-quoted.
fn shell_word(word: &str) -> String {
    let safe = |c: char| c.is_ascii_alphanumeric() || "/._-+:@%=,".contains(c);
    if !word.is_empty() && word.chars().all(safe) {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', r"'\''"))
    }
}

/// The holder identity written into the lock ([`record_pid`]), when its process still runs.
#[cfg(unix)]
fn holder_owner(file: &std::fs::File) -> Option<LockOwner> {
    use std::os::unix::fs::FileExt;
    let mut buf = [0u8; 512];
    let n = file.read_at(&mut buf, 0).ok()?;
    let text = std::str::from_utf8(buf.get(..n)?).ok()?;
    let mut lines = text.lines();
    let pid: libc::pid_t = lines.next()?.trim().parse().ok()?;
    if pid <= 0 {
        return None;
    }
    let _socket = lines.next().unwrap_or_default();
    let _cgroup = lines.next().unwrap_or_default();
    Some(LockOwner {
        pid: pid as u32,
        start_time: lines.next().and_then(|value| value.trim().parse().ok()),
        boot_id: lines.next().map(str::trim).filter(|value| !value.is_empty()).map(str::to_owned),
    })
}

#[cfg(unix)]
fn holder_pid(file: &std::fs::File) -> Option<u32> {
    let owner = holder_owner(file)?;
    (owner.liveness() == cmux_supervise_core::Liveness::Alive).then_some(owner.pid)
}

#[cfg(unix)]
fn lock_is_held(file: &std::fs::File) -> bool {
    use std::os::unix::io::AsRawFd;
    // SAFETY: flock only probes this descriptor and the shared lock is released
    // before returning.
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) };
    if rc == 0 {
        unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
        false
    } else {
        std::io::Error::last_os_error().raw_os_error() == Some(libc::EWOULDBLOCK)
    }
}

/// Whether a live daemon holds the lock at `path`, read from the pid it wrote there, without
/// taking the lock or creating the file: a listing asks this to tell a daemon in a restart's
/// handover (wait for it) from none at all (start none, `running.rs`).
#[cfg(unix)]
pub(super) fn lock_has_live_holder(path: &Path) -> bool {
    std::fs::File::open(path).is_ok_and(|file| lock_is_held(&file))
}

/// The live holder's pid of the lock at `path`, read from the pid it wrote there, without taking
/// the lock or creating the file.
#[cfg(unix)]
pub(crate) fn live_holder_pid(path: &Path) -> Option<u32> {
    live_holder_owner(path).map(|owner| owner.pid)
}

/// The live holder's identity at `path`, read without taking the lock.
#[cfg(unix)]
pub(crate) fn live_holder_owner(path: &Path) -> Option<LockOwner> {
    let file = std::fs::File::open(path).ok()?;
    let owner = holder_owner(&file)?;
    (lock_is_held(&file) && owner.liveness() == cmux_supervise_core::Liveness::Alive)
        .then_some(owner)
}

/// Whether two paths name the same file: equal, or equal once canonical (a missing file through
/// its canonical folder).
pub(super) fn same_path(left: &Path, right: &Path) -> bool {
    fn canonical(path: &Path) -> Option<PathBuf> {
        std::fs::canonicalize(path).ok().or_else(|| {
            let parent = path.parent()?;
            let parent = if parent.as_os_str().is_empty() { Path::new(".") } else { parent };
            Some(std::fs::canonicalize(parent).ok()?.join(path.file_name()?))
        })
    }
    left == right || canonical(left).zip(canonical(right)).is_some_and(|(l, r)| l == r)
}

/// Reads a lock file's contents directly from an already-open descriptor starting at byte 0,
/// without reopening by path (avoiding path TOCTOU between the `flock` probe and metadata read).
/// Decodes lossily so trailing non-UTF-8 bytes (or a multi-byte sequence split at the cap) never
/// fail open.
#[cfg(unix)]
fn read_lock_fd(file: &std::fs::File) -> std::io::Result<String> {
    use std::os::unix::fs::FileExt;
    const MAX_LOCK_BYTES: usize = 8192;
    let mut buf = Vec::new();
    let mut chunk = [0u8; 512];
    let mut offset = 0u64;
    while buf.len() < MAX_LOCK_BYTES {
        let want = chunk.len().min(MAX_LOCK_BYTES - buf.len());
        let Some(slot) = chunk.get_mut(..want) else {
            break;
        };
        let n = match file.read_at(slot, offset) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        let Some(bytes) = chunk.get(..n) else {
            break;
        };
        buf.extend_from_slice(bytes);
        offset += n as u64;
    }
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

/// Checks one already-opened `daemon.lock` descriptor: returns `Some(pid)` when another process
/// holds an exclusive `flock` on this inode and recorded `socket` (or a symlink alias of `socket`).
#[cfg(unix)]
fn socket_held_by_other_in_file(file: &std::fs::File, socket: &Path) -> Option<u32> {
    if !lock_is_held(file) {
        return None;
    }
    let text = read_lock_fd(file).ok()?;
    let mut lines = text.lines();
    let pid: libc::pid_t = lines.next()?.trim().parse().ok()?;
    if pid <= 0 {
        return None;
    }
    let pid = pid as u32;
    let served = lines.next().map(str::trim).filter(|s| !s.is_empty()).map(Path::new)?;
    if pid == std::process::id() || !same_path(served, socket) {
        return None;
    }
    Some(pid)
}

/// The pid of another process that holds a daemon lock serving `socket`: this home's lock, or the
/// one in the socket's folder (an `ACPMUX_SOCKET` that names another home's socket). Only a lock's
/// holder may remove the socket it serves (`server::bind_unix`): a daemon of another home, or a
/// command, that found it slow to answer took it from under a live daemon. The flock itself says
/// whether the lock is held (a probe never keeps it); the file says by whom and for which socket.
#[cfg(unix)]
pub(crate) fn socket_held_by_other(socket: &Path) -> Option<u32> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut locks = vec![crate::config::home().join("daemon.lock")];
    let mut push_folder_lock = |folder: &Path| {
        let lock = folder.join("daemon.lock");
        if !locks.iter().any(|existing| same_path(existing, &lock)) {
            locks.push(lock);
        }
    };
    if let Some(folder) = socket.parent() {
        push_folder_lock(folder);
    }
    if let Ok(canonical) = std::fs::canonicalize(socket)
        && let Some(folder) = canonical.parent()
    {
        push_folder_lock(folder);
    }
    locks.into_iter().find_map(|lock| {
        let file = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&lock)
            .ok()?;
        socket_held_by_other_in_file(&file, socket)
    })
}

/// Windows: the lock covers the file, so its holder's pid cannot be read; ask the lock itself. A
/// shared try fails while a daemon holds it exclusively; when none does, it is taken and dropped
/// at once. A daemon that tries the lock in that instant reports `lockHeld`, and both starters
/// try again (`start_and_connect`, `start_keyed`), so the probe can delay a start, never fail it.
#[cfg(windows)]
pub(super) fn lock_has_live_holder(path: &Path) -> bool {
    let Ok(file) = std::fs::File::open(path) else {
        return false;
    };
    matches!(file.try_lock_shared(), Err(std::fs::TryLockError::WouldBlock))
}

/// Write this daemon's pid, process identity and the socket it serves into the lock it now holds.
/// The pid is for the refusal a second daemon prints, and the identity prevents a later process
/// reusing that pid from being mistaken for this daemon. Best effort: the lock itself is the flock,
/// never the file's contents.
#[cfg(unix)]
fn record_pid(file: &std::fs::File) {
    use std::os::unix::fs::FileExt;
    // Third line: the daemon's cgroup (Linux), which a one-shot CLI call joins
    // (`daemon_priority::cli_join_daemon`); empty elsewhere.
    let identity = cmux_supervise_core::identity::current();
    let pid = format!(
        "{}\n{}\n{}\n{}\n{}\n",
        std::process::id(),
        crate::config::socket_path().display(),
        crate::daemon_priority::own_cgroup().unwrap_or_default(),
        identity.as_ref().map_or(String::new(), |value| value.start_time.to_string()),
        identity.as_ref().map_or(String::new(), |value| value.boot_id.clone()),
    );
    if file.set_len(0).is_ok() {
        let _ = file.write_at(pid.as_bytes(), 0);
    }
}

/// The socket the holder of the lock at `path` recorded ([`record_pid`]); a claim to check
/// (a stale file still says it), never proof.
#[cfg(unix)]
pub(super) fn holder_socket(path: &Path) -> Option<PathBuf> {
    let text = std::fs::read_to_string(path).ok()?;
    text.lines().nth(1).map(str::trim).filter(|s| !s.is_empty()).map(PathBuf::from)
}

/// The cgroup the holder of the lock at `path` recorded ([`record_pid`]); like the socket, a
/// claim: read it only while [`live_holder_pid`] says the holder runs.
#[cfg(unix)]
pub(crate) fn holder_cgroup(path: &Path) -> Option<String> {
    let text = std::fs::read_to_string(path).ok()?;
    text.lines().nth(2).map(str::trim).filter(|s| s.starts_with('/')).map(str::to_owned)
}

#[cfg(unix)]
pub(super) fn acquire_lock(path: &Path) -> Result<DaemonLock> {
    use std::os::unix::io::AsRawFd;
    let file = crate::config::private_state_rw(path)?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        let e = std::io::Error::last_os_error();
        if e.kind() == std::io::ErrorKind::WouldBlock {
            return Err(LockHeld::new(path, &file).into());
        }
        return Err(anyhow!("lock {}: {e}", path.display()));
    }
    record_pid(&file);
    Ok(DaemonLock(file))
}
/// Windows: an exclusive `LockFileEx` lock (std's `File::try_lock`), held
/// while the file stays open; the system releases it when the daemon exits
/// (a child gets no copy: the daemon starts children with a handle list).
#[cfg(windows)]
pub(super) fn acquire_lock(path: &Path) -> Result<DaemonLock> {
    use anyhow::Context;
    let file = crate::config::private_state_rw(path)?;
    match file.try_lock() {
        Ok(()) => Ok(DaemonLock(file)),
        // The lock covers the file, so its holder's pid cannot be read here.
        Err(std::fs::TryLockError::WouldBlock) => {
            Err(LockHeld { path: path.to_owned(), pid: None }.into())
        }
        Err(std::fs::TryLockError::Error(e)) => {
            Err(anyhow::Error::new(e).context(format!("lock {}", path.display())))
        }
    }
}

/// Polls a non-blocking `flock`, so the deadline always ends the wait: a
/// blocking `flock` on a worker thread would outlive the timeout and hold
/// up runtime teardown.
#[cfg(unix)]
pub(super) async fn wait_for_lock_release(lock: PathBuf) -> bool {
    wait_for_lock_release_with_budget(lock, None).await
}

/// Wait for a lock with an optional cleanup budget. A caller waiting for a live
/// daemon's handover uses [`wait_for_lock_release`], while shutdown cleanup may
/// still choose a finite bound.
#[cfg(unix)]
pub(super) async fn wait_for_lock_release_with_budget(
    lock: PathBuf,
    budget: Option<Duration>,
) -> bool {
    let Ok(file) = crate::config::private_state_rw(&lock) else {
        return true;
    };
    let deadline = budget.map(|budget| tokio::time::Instant::now() + budget);
    loop {
        match lock_released(&file) {
            Ok(true) => return true,
            Ok(false) => {}
            Err(_) => return false,
        }
        if deadline.is_some_and(|deadline| tokio::time::Instant::now() >= deadline) {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}
/// How a stop's wait for the daemon it stopped ended ([`wait_for_exit_of`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Exited {
    /// The lock is free: no daemon runs on this home.
    Released,
    /// The stopped daemon's process is gone, but the lock is held again: another client (the
    /// app, a second CLI) started the next daemon in the instant it was free. Its pid, once it
    /// has written it.
    Succeeded(Option<u32>),
    /// The stopped daemon still holds the lock at the end of the budget.
    StillHeld,
}

/// Whether the process `pid` runs (EPERM: it does, as another user's). A zombie does not: the
/// stopped daemon that exited and that its supervisor has not reaped yet is gone, so the restart
/// starts its successor at once instead of waiting out the whole start budget.
#[cfg(unix)]
fn pid_alive(pid: u32) -> bool {
    cmux_process::pid::alive(pid)
}

/// Wait, at most `budget`, for the daemon `old` (the lock's holder before the stop) to exit. A
/// free lock is not the only sign: a client waiting to start a daemon takes the lock the moment
/// it drops, faster than this 20 ms poll sees it free (the app does, on its daemon's drop), so
/// the old process being gone with the lock held again is an exit too, to a successor. Without
/// `old` (no pid recorded) only a free lock counts, as [`wait_for_lock_release_with_budget`].
#[cfg(unix)]
pub(super) async fn wait_for_exit_of(
    lock: PathBuf,
    old: Option<LockOwner>,
    budget: Duration,
) -> Exited {
    let Ok(file) = crate::config::private_state_rw(&lock) else {
        return Exited::Released;
    };
    // timeout: a daemon whose stop hangs must not hold the CLI forever; the caller names it.
    let deadline = tokio::time::Instant::now() + budget;
    loop {
        match lock_released(&file) {
            Ok(true) => return Exited::Released,
            Ok(false) => {}
            Err(_) => return Exited::StillHeld,
        }
        if let Some(old) = old.as_ref()
            && old.liveness() == cmux_supervise_core::Liveness::Dead
        {
            return Exited::Succeeded(holder_pid(&file).filter(|&p| p != old.pid));
        }
        if tokio::time::Instant::now() >= deadline {
            return Exited::StillHeld;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Windows: no pid to follow; only a free lock counts.
#[cfg(windows)]
pub(super) async fn wait_for_exit_of(
    lock: PathBuf,
    _old: Option<LockOwner>,
    budget: Duration,
) -> Exited {
    if wait_for_lock_release_with_budget(lock, Some(budget)).await {
        Exited::Released
    } else {
        Exited::StillHeld
    }
}

/// One look at the daemon lock through `file`: whether no daemon holds it now (an interrupted
/// look reads held, to look again). The look leaves no lock behind: it unlocks before it returns
/// ([`cmux_file_lock::FileLock::held_elsewhere`]), so a child that another thread forks meanwhile
/// keeps no daemon lock through its copy of the descriptor, and the next daemon starts.
fn lock_released(file: &std::fs::File) -> std::io::Result<bool> {
    match cmux_file_lock::FileLock::held_elsewhere(file, cmux_file_lock::Kind::Exclusive) {
        Ok(held) => Ok(!held),
        Err(error) if error.kind() == std::io::ErrorKind::Interrupted => Ok(false),
        Err(error) => Err(error),
    }
}

/// Windows: polls a non-blocking `LockFileEx` (std's `File::try_lock`), as
/// the Unix arm polls `flock`.
#[cfg(windows)]
pub(super) async fn wait_for_lock_release(lock: PathBuf) -> bool {
    wait_for_lock_release_with_budget(lock, None).await
}

#[cfg(windows)]
pub(super) async fn wait_for_lock_release_with_budget(
    lock: PathBuf,
    budget: Option<Duration>,
) -> bool {
    let Ok(file) = crate::config::private_state_rw(&lock) else {
        return true;
    };
    let deadline = budget.map(|budget| tokio::time::Instant::now() + budget);
    loop {
        match lock_released(&file) {
            Ok(true) => return true,
            Ok(false) => {}
            Err(_) => return false,
        }
        if deadline.is_some_and(|deadline| tokio::time::Instant::now() >= deadline) {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Debug builds only: `ACPMUX_TEST_FORK_HOLD_MS` forks a child that sleeps
/// and exits without exec, as a spawn (a model probe, an agent host) that
/// is forked but has not reached its exec yet. Until it execs, the child
/// shares the daemon's descriptors, the lock among them. Bounded.
#[cfg(all(unix, debug_assertions))]
pub(super) fn fork_a_child_for_tests() {
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_FORK_HOLD_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        let ms = ms.min(5_000);
        let nap = libc::timespec {
            tv_sec: (ms / 1_000) as libc::time_t,
            tv_nsec: ((ms % 1_000) * 1_000_000) as libc::c_long,
        };
        // SAFETY: the child only calls nanosleep and _exit, both
        // async-signal-safe, and touches no Rust state.
        if unsafe { libc::fork() } == 0 {
            unsafe {
                libc::nanosleep(&nap, std::ptr::null_mut());
                libc::_exit(0);
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod tests {
    use super::*;

    #[test]
    fn daemon_lock_refuses_a_symlink() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-link-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let target = dir.join("outside");
        let lock = dir.join("daemon.lock");
        std::fs::write(&target, "outside").unwrap();
        std::os::unix::fs::symlink(&target, &lock).unwrap();

        assert!(acquire_lock(&lock).is_err(), "the daemon locked through a symlink");
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "outside");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A second daemon on a home names the one that holds its lock, by pid,
    /// and the command that shows it on that home; it never suggests
    /// removing the lock or the socket (ergo-walk, 2026-10-25).
    #[test]
    fn a_held_lock_names_its_daemon_and_how_to_see_it() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-held-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let lock = dir.join("daemon.lock");
        let held = acquire_lock(&lock).unwrap();
        let why = acquire_lock(&lock).err().expect("the lock is held").to_string();
        // The start every handover matches on stays.
        assert!(why.starts_with(&format!("another acpmux daemon holds {}", lock.display())));
        assert!(why.contains(&format!("pid {}", std::process::id())), "{why}");
        assert!(
            why.contains(&format!("ACPMUX_HOME={} acpmux daemon status", dir.display())),
            "{why}"
        );
        for removal in ["rm ", "delete", "remove"] {
            assert!(!why.contains(removal), "{why}");
        }
        assert!(
            !lock_released(&crate::config::private_state_rw(&lock).unwrap()).unwrap(),
            "a held daemon lock read released"
        );
        // A pid the file still records from a daemon that is gone is not named.
        std::fs::write(&lock, format!("{}\n", i32::MAX)).unwrap();
        let why = acquire_lock(&lock).err().expect("the lock is held").to_string();
        assert!(!why.contains("pid "), "{why}");
        assert!(why.contains("acpmux daemon status"), "{why}");
        drop(held);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A look that finds the daemon lock free leaves no lock behind, also while the description it
    /// looked through stays open: a child that another thread forked during the look keeps a copy
    /// until it execs, and a lock the look took and only closed stays held through that copy. The
    /// next daemon start (an update's handover waits here first) is then refused "another acpmux
    /// daemon holds" with no daemon running (LOCK-AUDIT daemon/lock.rs:254).
    #[test]
    fn a_release_look_leaves_no_lock_while_its_description_stays_open() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-look-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let lock = dir.join("daemon.lock");
        // The look's description stays open, as a forked child's copy of it does.
        let looked = crate::config::private_state_rw(&lock).unwrap();
        let released = lock_released(&looked).unwrap();
        let next = acquire_lock(&lock).map(drop).map_err(|e| e.to_string());
        drop(looked);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(released, "a free daemon lock read held");
        next.expect("a look at a free daemon lock left it held");
    }

    /// A process that exits after `secs` and that this test never has to reap: `sh` starts it in
    /// the background and exits, so init adopts it and reaps it once it ends (a zombie of ours
    /// would still read alive to signal 0).
    fn orphan_sleep(secs: &str) -> u32 {
        let out = cmux_process::Command::new("sh")
            .args(["-c", &format!("sleep {secs} >/dev/null 2>&1 & echo $!")])
            .stdin(cmux_process::Stdio::null())
            .output()
            .unwrap();
        String::from_utf8_lossy(&out.stdout).trim().parse().unwrap()
    }

    /// A client that starts the next daemon takes the lock the instant the stopped one drops it
    /// (the app on its daemon's drop, reconnect-production cold-open, hq runs 46253089014,
    /// 46260199834, 46263646038): the lock never reads free, yet the stopped daemon exited. The
    /// stop's wait reads that as an exit to a successor, not "did not exit" after the budget.
    #[tokio::test]
    async fn a_successor_taking_the_lock_at_once_is_an_exit_not_a_hang() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-successor-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let lock = dir.join("daemon.lock");
        // The stopped daemon: a process that exits; the successor holds the lock throughout.
        let old_pid = orphan_sleep("0.3");
        let successor = acquire_lock(&lock).unwrap();
        let started = std::time::Instant::now();
        let exited = wait_for_exit_of(
            lock.clone(),
            Some(LockOwner { pid: old_pid, start_time: None, boot_id: None }),
            Duration::from_secs(10),
        )
        .await;
        let took = started.elapsed();
        // Still held by the successor; a stop that only waits for a free lock waits out its budget.
        let still = wait_for_exit_of(lock.clone(), None, Duration::from_millis(200)).await;
        drop(successor);
        let freed = wait_for_exit_of(
            lock.clone(),
            Some(LockOwner { pid: old_pid, start_time: None, boot_id: None }),
            Duration::from_secs(1),
        )
        .await;
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(exited, Exited::Succeeded(Some(std::process::id())), "{took:?}");
        assert!(took < Duration::from_secs(5), "the wait ran out its budget: {took:?}");
        assert_eq!(still, Exited::StillHeld);
        assert_eq!(freed, Exited::Released);
    }

    /// A daemon still running at the end of the budget is still named as one that did not exit.
    #[tokio::test]
    async fn a_daemon_that_keeps_running_and_holding_is_still_held() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-hang-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let lock = dir.join("daemon.lock");
        let old = orphan_sleep("30");
        let held = acquire_lock(&lock).unwrap();
        let exited = wait_for_exit_of(
            lock.clone(),
            Some(LockOwner { pid: old, start_time: None, boot_id: None }),
            Duration::from_millis(300),
        )
        .await;
        // SAFETY: ends the sleep this test started, by the pid `sh` printed for it.
        unsafe { libc::kill(old as libc::pid_t, libc::SIGKILL) };
        drop(held);
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(exited, Exited::StillHeld);
    }

    /// A reused pid must be considered the old daemon's exit when its start identity changed.
    /// Repeating the check keeps this regression fast and catches code that falls back to pid-only
    /// liveness on any iteration.
    #[tokio::test]
    async fn a_reused_pid_does_not_hold_restart_wait() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-reused-pid-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let lock = dir.join("daemon.lock");
        let held = acquire_lock(&lock).unwrap();
        let current = cmux_supervise_core::identity::current().expect("test process identity");
        let old = LockOwner {
            pid: current.pid,
            start_time: Some(current.start_time.saturating_add(1)),
            boot_id: Some(current.boot_id),
        };
        for _ in 0..256 {
            let exited =
                wait_for_exit_of(lock.clone(), Some(old.clone()), Duration::from_millis(50)).await;
            assert_eq!(exited, Exited::Succeeded(None));
        }
        drop(held);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A symlink alias to a live daemon's socket (for example `/tmp/...` vs `/private/tmp/...` on
    /// macOS) must still be recognized as held by that daemon's lock so another process cannot
    /// unlink it from under the holder.
    #[test]
    fn socket_held_by_other_recognizes_symlinked_socket_alias() {
        let root = std::env::temp_dir().join(format!(
            "acpmux-lock-alias-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        let real_dir = root.join("real");
        let alias_dir = root.join("alias");
        let other_dir = root.join("other");
        std::fs::create_dir_all(&real_dir).unwrap();
        std::fs::create_dir_all(&other_dir).unwrap();
        std::os::unix::fs::symlink(&real_dir, &alias_dir).unwrap();

        let canonical_real_dir = std::fs::canonicalize(&real_dir).unwrap();
        let real_socket = canonical_real_dir.join("acpmux.sock");
        let alias_socket = alias_dir.join("acpmux.sock");
        let cross_dir_alias = other_dir.join("alias.sock");
        std::fs::write(&real_socket, b"").unwrap();
        std::os::unix::fs::symlink(&real_socket, &cross_dir_alias).unwrap();

        let lock = real_dir.join("daemon.lock");
        let holder = acquire_lock(&lock).unwrap();
        let other_pid = std::process::id().wrapping_add(1).max(1);
        std::fs::write(&lock, format!("{other_pid}\n{}\n", real_socket.display())).unwrap();

        let via_alias_dir = socket_held_by_other(&alias_socket);
        let via_cross_dir = socket_held_by_other(&cross_dir_alias);
        drop(holder);
        let after_unlock = socket_held_by_other(&alias_socket);
        let _ = std::fs::remove_dir_all(&root);

        assert_eq!(via_alias_dir, Some(other_pid));
        assert_eq!(via_cross_dir, Some(other_pid));
        assert_eq!(after_unlock, None);
    }

    /// `socket_held_by_other_in_file` must read metadata from the already-opened locked descriptor
    /// rather than reopening the lock path, so unlinking or replacing the path after `open` cannot
    /// cause a TOCTOU mismatch between the `flock` probe and the pid/socket metadata.
    #[test]
    fn socket_held_by_other_reads_locked_fd_without_path_toctou() {
        use std::io::{Seek, SeekFrom};

        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-toctou-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let socket = dir.join("acpmux.sock");
        let lock = dir.join("daemon.lock");

        let holder = acquire_lock(&lock).unwrap();
        let other_pid = std::process::id().wrapping_add(1).max(1);
        std::fs::write(&lock, format!("{other_pid}\n{}\n", socket.display())).unwrap();

        let mut probe = std::fs::File::open(&lock).unwrap();
        // Move the seek cursor to EOF to also verify `read_at(0)` ignores cursor position.
        probe.seek(SeekFrom::End(0)).unwrap();

        // Replace `lock` at the path with a different, unlocked inode naming a different socket.
        std::fs::remove_file(&lock).unwrap();
        std::fs::write(&lock, format!("{}\n/nonexistent/other.sock\n", std::process::id()))
            .unwrap();

        let while_locked = socket_held_by_other_in_file(&probe, &socket);
        drop(holder);
        let after_unlock = socket_held_by_other_in_file(&probe, &socket);
        drop(probe);
        let _ = std::fs::remove_dir_all(&dir);

        assert_eq!(while_locked, Some(other_pid));
        assert_eq!(after_unlock, None);
    }

    #[test]
    fn socket_held_by_other_rejects_non_positive_pid_and_tolerates_trailing_non_utf8() {
        let dir = std::env::temp_dir().join(format!(
            "acpmux-lock-edge-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let socket = dir.join("acpmux.sock");
        let lock = dir.join("daemon.lock");
        let holder = acquire_lock(&lock).unwrap();

        // pid == 0 is rejected.
        std::fs::write(&lock, format!("0\n{}\n", socket.display())).unwrap();
        assert_eq!(socket_held_by_other(&socket), None);

        // Trailing non-UTF-8 bytes after the pid and socket lines do not fail open.
        let other_pid = std::process::id().wrapping_add(1).max(1);
        let mut bytes = format!("{other_pid}\n{}\n", socket.display()).into_bytes();
        bytes.extend_from_slice(&[0xff, 0xfe, b'\n']);
        std::fs::write(&lock, &bytes).unwrap();
        assert_eq!(socket_held_by_other(&socket), Some(other_pid));

        // Relative missing file path with empty parent matches `./name`.
        assert!(same_path(Path::new("acpmux-missing.sock"), Path::new("./acpmux-missing.sock")));

        drop(holder);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
