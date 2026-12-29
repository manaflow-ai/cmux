//! Test-only: a forked child that keeps a copy of every descriptor of this process, the way a
//! child that another thread forks keeps them until it execs. A file lock that is let go only by
//! a close stays held through such a copy.
//!
//! Test-only (`cfg(all(test, unix))`), so it carries a test file's name: the daemon never runs
//! this fork, and check-no-raw-spawn leaves test files out.

/// The child; dropping this kills and reaps it.
///
/// Fork safety: a test binary runs many threads, so the child of `fork` may make only
/// async-signal-safe calls. It calls `pause` in a loop and nothing else: it never returns from
/// [`Keeper::fork`], allocates, takes a lock, unwinds or calls `_exit` or `exit` itself. The
/// parent's drop ends it with SIGKILL (from outside the child) and reaps it with `waitpid`.
static FORK_LOCK: std::sync::RwLock<()> = std::sync::RwLock::new(());

/// Hold while a test owns an exclusive `flock` that is released only on close, so a
/// concurrent `Keeper::fork()` in another test thread cannot duplicate the open file
/// description into its paused child and keep the lock alive after drop.
pub fn no_fork_guard() -> std::sync::RwLockReadGuard<'static, ()> {
    FORK_LOCK.read().unwrap_or_else(|e| e.into_inner())
}

pub struct Keeper {
    pid: libc::pid_t,
    _guard: std::sync::RwLockWriteGuard<'static, ()>,
}

impl Keeper {
    pub fn fork() -> Keeper {
        let guard = FORK_LOCK.write().unwrap_or_else(|e| e.into_inner());
        // SAFETY: the child calls only pause, which is async-signal-safe, until SIGKILL ends it.
        let child = unsafe { libc::fork() };
        assert!(child >= 0, "fork failed");
        if child == 0 {
            loop {
                // SAFETY: as above.
                unsafe { libc::pause() };
            }
        }
        Keeper { pid: child, _guard: guard }
    }
}

impl Drop for Keeper {
    fn drop(&mut self) {
        let mut status = 0;
        // SAFETY: `self.pid` is this test's own child and `status` outlives the call.
        // Drop::drop runs before `_guard` is dropped, so the child is reaped before
        // other flock tests resume.
        unsafe {
            libc::kill(self.pid, libc::SIGKILL);
            libc::waitpid(self.pid, &mut status, 0);
        }
    }
}

/// Whether an exclusive flock on a new description of `path` is taken now; one taken is
/// unlocked before the close, so a child another test forks meanwhile keeps nothing.
pub fn free(path: &std::path::Path) -> bool {
    use std::os::fd::AsRawFd as _;
    let file = std::fs::OpenOptions::new().read(true).open(path).unwrap();
    // SAFETY: flock on a descriptor `file` keeps open through both calls.
    unsafe {
        let taken = libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) == 0;
        if taken {
            libc::flock(file.as_raw_fd(), libc::LOCK_UN);
        }
        taken
    }
}

/// A new empty folder of this test's own; dropping it removes the folder.
pub struct Scratch(pub std::path::PathBuf);

impl Scratch {
    pub fn new(name: &str) -> Scratch {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "cmux-fork-lock-{name}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Scratch(dir)
    }

    pub fn path(&self) -> &std::path::Path {
        &self.0
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
