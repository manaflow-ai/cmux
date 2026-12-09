//! The watch a host keeps on the directories that hold its record
//! (`host.rs` `watch_record`): a callback runs whenever an entry of one of
//! them changes or one of them goes away.
//!
//! macOS: a kqueue vnode watch on each directory. The kernel delivers it when
//! the directory's own entries change (a record removed, renamed or written
//! by rename) or the directory is deleted. FSEvents (notify's macOS backend)
//! goes through fseventsd, which falls behind a burst of writes anywhere on
//! the volume (a build) and delivered the deletion of a host's home only after
//! many seconds or not at all: hosts outlived their deleted homes on every
//! fleet Mac (cx-ckdxf, host_lifetime.rs). One thread waits in `kevent` with
//! no timeout; dropping [`DirWatch`] triggers a user event that ends it.
//!
//! Linux: an inotify watch on each directory with a mask of entry changes
//! only (created, deleted, renamed in or out) and the directory's own
//! deletion or move. notify's inotify backend always asks for open, close and
//! modify events too: the callback's own read of the record then queued an
//! open and a close in the watched directory, which ran the callback again,
//! so every pooled host spun at 100% CPU reading its record. With this mask a
//! read never queues an event. One thread waits in `poll` with no timeout;
//! dropping [`DirWatch`] writes an eventfd that ends it.
//!
//! Elsewhere: notify's recommended watcher; access events are ignored there
//! for the same reason.

use std::path::PathBuf;

/// Live while held. `on_change` returns true when it needs no more events.
pub(crate) struct DirWatch {
    #[cfg(target_os = "macos")]
    watch_id: u64,
    #[cfg(target_os = "linux")]
    stop: std::sync::Arc<std::os::fd::OwnedFd>,
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    _watcher: notify::RecommendedWatcher,
}

/// Whether `path` itself (not a symlink's target) is a Unix socket.
#[cfg(target_os = "macos")]
fn is_socket(path: &std::path::Path) -> bool {
    use std::os::unix::fs::FileTypeExt;
    std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_socket())
}

#[cfg(target_os = "macos")]
fn kevent_change(
    kq: std::os::fd::RawFd,
    ident: usize,
    filter: i16,
    flags: u16,
    fflags: u32,
    udata: *mut libc::c_void,
) -> std::io::Result<()> {
    let change = libc::kevent { ident, filter, flags, fflags, data: 0, udata };
    loop {
        // SAFETY: one valid change, no event list, no timeout.
        let rc = unsafe { libc::kevent(kq, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
        if rc >= 0 {
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        if err.kind() != std::io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
}

/// Single shared macOS kqueue + single `acpmux-kqueue-watch` thread multiplexing all `DirWatch`
/// registrations (replaces 12–15 permanent `acpmux-record-watch` threads with 1).
#[cfg(target_os = "macos")]
struct SharedKqueueWatcher {
    kq: std::os::fd::OwnedFd,
    next_id: std::sync::atomic::AtomicU64,
    watches: std::sync::Mutex<std::collections::HashMap<u64, WatchSlot>>,
}

#[cfg(target_os = "macos")]
struct WatchSlot {
    files: Vec<std::fs::File>,
    callback: std::sync::Arc<std::sync::Mutex<Option<Box<dyn FnMut() -> bool + Send>>>>,
}

#[cfg(target_os = "macos")]
impl SharedKqueueWatcher {
    fn global() -> Option<&'static Self> {
        // test-hook-allow: process-wide OS kqueue multiplexer holding no test hook; each watch is
        // keyed by a monotonic id and removed synchronously on `DirWatch::drop`.
        static SHARED: std::sync::OnceLock<Option<SharedKqueueWatcher>> =
            std::sync::OnceLock::new();
        SHARED.get_or_init(Self::start).as_ref()
    }

    fn start() -> Option<Self> {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        // SAFETY: kqueue has no preconditions.
        let raw = unsafe { libc::kqueue() };
        if raw < 0 {
            tracing::warn!(
                "shared kqueue watcher cannot start: kqueue: {}",
                std::io::Error::last_os_error()
            );
            return None;
        }
        // SAFETY: kqueue returned a new descriptor owned here.
        let kq = unsafe { OwnedFd::from_raw_fd(raw) };
        let watcher = Self {
            kq,
            next_id: std::sync::atomic::AtomicU64::new(1),
            watches: std::sync::Mutex::new(std::collections::HashMap::new()),
        };
        let kq_raw = watcher.kq.as_raw_fd();
        let spawned = std::thread::Builder::new()
            .name("acpmux-kqueue-watch".into())
            .spawn(move || wait_shared_events(kq_raw));
        if let Err(e) = spawned {
            tracing::warn!("shared kqueue watcher thread cannot start: {e}");
            return None;
        }
        Some(watcher)
    }

    fn register(
        &self,
        entries: Vec<(PathBuf, std::fs::File, u32)>,
        on_change: Box<dyn FnMut() -> bool + Send>,
    ) -> (Option<u64>, std::collections::HashMap<PathBuf, (u64, u64)>) {
        use std::os::fd::AsRawFd;
        use std::os::unix::fs::MetadataExt;
        let watch_id = self.next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let udata = (watch_id as usize) as *mut libc::c_void;
        let kq_raw = self.kq.as_raw_fd();
        let mut guard = self.watches.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut files = Vec::with_capacity(entries.len());
        let mut watched_identities = std::collections::HashMap::with_capacity(entries.len());
        for (path, file, fflags) in entries {
            let ident = file.as_raw_fd() as usize;
            match kevent_change(
                kq_raw,
                ident,
                libc::EVFILT_VNODE,
                libc::EV_ADD | libc::EV_CLEAR,
                fflags,
                udata,
            ) {
                Ok(()) => {
                    if let Ok(meta) = file.metadata().or_else(|_| std::fs::metadata(&path)) {
                        watched_identities.insert(path, (meta.dev(), meta.ino()));
                    }
                    files.push(file);
                }
                Err(e) => tracing::warn!("shared kqueue cannot register watch fd: {e}"),
            }
        }
        if files.is_empty() {
            return (None, watched_identities);
        }
        guard.insert(
            watch_id,
            WatchSlot {
                files,
                callback: std::sync::Arc::new(std::sync::Mutex::new(Some(on_change))),
            },
        );
        (Some(watch_id), watched_identities)
    }

    fn remove(&self, watch_id: u64) {
        let removed = {
            let mut guard = self.watches.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.remove(&watch_id)
        };
        if let Some(slot) = removed {
            // Closing the files synchronously removes their EVFILT_VNODE filters from `kq`.
            drop(slot.files);
            // Non-blocking try_lock avoids self-deadlock when a callback drops its own DirWatch
            // re-entrantly (the watcher loop clears the callback immediately when it returns true).
            if let Ok(mut cb) = slot.callback.try_lock() {
                *cb = None;
            }
        }
    }
}

impl DirWatch {
    /// Watch only each path's own identity, not directory entries or file contents.
    /// The kernel excludes sibling activity before waking the watcher thread. Symlinks are
    /// watched themselves; callers also supply resolved targets when both identities matter.
    /// macOS: a socket has no vnode kqueue can watch, so the entry changes of the folder that
    /// holds it wake the callback instead (sibling activity there included).
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub(crate) fn start_identities(
        paths: &[PathBuf],
        on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        Self::start_native(paths, true, on_change)
    }

    /// Watch each directory's entries and its own end. Only macOS's watches use it now (the
    /// settings, harness and chat index watches); a host's record watch is [`RecordWatch`].
    #[cfg(target_os = "macos")]
    pub(crate) fn start(
        dirs: &[PathBuf],
        on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        Self::start_native_with_watched(dirs, false, on_change).0
    }

    /// Like [`Self::start`], also returning each watched path's `(dev, ino)` from the opened
    /// kqueue descriptor so callers can detect unlinked/recreated directories without re-arming
    /// healthy watches on partial open failures.
    #[cfg(target_os = "macos")]
    pub(crate) fn start_with_watched(
        dirs: &[PathBuf],
        on_change: impl FnMut() -> bool + Send + 'static,
    ) -> (Option<Self>, std::collections::HashMap<PathBuf, (u64, u64)>) {
        Self::start_native_with_watched(dirs, false, on_change)
    }

    /// Watches every directory of `dirs` that can be opened (a missing one
    /// is skipped with a warning). None when no directory is watched.
    #[cfg(target_os = "macos")]
    fn start_native(
        dirs: &[PathBuf],
        identities_only: bool,
        on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        Self::start_native_with_watched(dirs, identities_only, on_change).0
    }

    #[cfg(target_os = "macos")]
    fn start_native_with_watched(
        dirs: &[PathBuf],
        identities_only: bool,
        on_change: impl FnMut() -> bool + Send + 'static,
    ) -> (Option<Self>, std::collections::HashMap<PathBuf, (u64, u64)>) {
        use std::os::unix::fs::OpenOptionsExt;
        let Some(shared) = SharedKqueueWatcher::global() else {
            return (None, std::collections::HashMap::new());
        };
        // NOTE_EXTEND and NOTE_ATTRIB: a watched file (the harness profile
        // watch) that is truncated or grows without a NOTE_WRITE.
        let identity_events = libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_REVOKE;
        let fflags = if identities_only {
            identity_events
        } else {
            identity_events | libc::NOTE_WRITE | libc::NOTE_EXTEND | libc::NOTE_ATTRIB
        };
        let mut targets: Vec<(&std::path::Path, i32, u32)> = Vec::new();
        for dir in dirs {
            if identities_only
                && is_socket(dir)
                && let Some(folder) = dir.parent().filter(|parent| !parent.as_os_str().is_empty())
            {
                if !targets.iter().any(|(path, flags, _)| *path == folder && *flags == 0) {
                    targets.push((folder, 0, identity_events | libc::NOTE_WRITE));
                }
                continue;
            }
            targets.push((dir, if identities_only { libc::O_SYMLINK } else { 0 }, fflags));
        }
        let mut opened_entries = Vec::new();
        for (dir, open_flags, fflags) in targets {
            // O_EVTONLY: the open descriptor never keeps the volume from unmounting.
            match std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_EVTONLY | open_flags)
                .open(dir)
            {
                Ok(file) => opened_entries.push((dir.to_path_buf(), file, fflags)),
                Err(e) => tracing::warn!("the host cannot watch {}: {e}", dir.display()),
            }
        }
        if opened_entries.is_empty() {
            return (None, std::collections::HashMap::new());
        }
        let (watch_id, watched) = shared.register(opened_entries, Box::new(on_change));
        (watch_id.map(|watch_id| Self { watch_id }), watched)
    }

    #[cfg(target_os = "linux")]
    fn start_native(
        dirs: &[PathBuf],
        identities_only: bool,
        mut on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        use std::os::unix::ffi::OsStrExt;
        // SAFETY: inotify_init1 has no preconditions.
        let raw = unsafe { libc::inotify_init1(libc::IN_CLOEXEC | libc::IN_NONBLOCK) };
        if raw < 0 {
            tracing::warn!(
                "the host cannot watch its record: inotify: {}",
                std::io::Error::last_os_error()
            );
            return None;
        }
        // SAFETY: inotify_init1 returned a new descriptor that nothing else owns.
        let inotify = unsafe { OwnedFd::from_raw_fd(raw) };
        // SAFETY: eventfd has no preconditions.
        let raw_stop = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC) };
        if raw_stop < 0 {
            tracing::warn!(
                "the host cannot watch its record: eventfd: {}",
                std::io::Error::last_os_error()
            );
            return None;
        }
        // SAFETY: eventfd returned a new descriptor that nothing else owns.
        let stop = std::sync::Arc::new(unsafe { OwnedFd::from_raw_fd(raw_stop) });
        // Entry changes and the directory's own end only: no IN_OPEN,
        // IN_ACCESS, IN_CLOSE_* or IN_MODIFY, which a read of the record
        // (the callback's own) or a write to an open file would queue.
        let identity_events = libc::IN_DELETE_SELF | libc::IN_MOVE_SELF;
        let mask = if identities_only {
            identity_events | libc::IN_DONT_FOLLOW
        } else {
            identity_events
                | libc::IN_CREATE
                | libc::IN_DELETE
                | libc::IN_MOVED_FROM
                | libc::IN_MOVED_TO
                | libc::IN_ONLYDIR
        };
        let mut watched = 0;
        for dir in dirs {
            // An unlinked lock can remain open until shutdown: inotify delays DELETE_SELF
            // until its final close, but reports the link-count change as ATTRIB immediately.
            // Do not request ATTRIB for ancestor directories (unrelated mkdir changes nlink).
            let mask = if identities_only
                && std::fs::symlink_metadata(dir).is_ok_and(|metadata| !metadata.is_dir())
            {
                mask | libc::IN_ATTRIB
            } else {
                mask
            };
            let added = std::ffi::CString::new(dir.as_os_str().as_bytes())
                .map_err(std::io::Error::other)
                .and_then(|path| {
                    // SAFETY: a valid inotify descriptor and a NUL-terminated path.
                    let wd = unsafe {
                        libc::inotify_add_watch(inotify.as_raw_fd(), path.as_ptr(), mask)
                    };
                    if wd < 0 { Err(std::io::Error::last_os_error()) } else { Ok(()) }
                });
            match added {
                Ok(()) => watched += 1,
                Err(e) => tracing::warn!("the host cannot watch {}: {e}", dir.display()),
            }
        }
        if watched == 0 {
            return None;
        }
        let thread_stop = stop.clone();
        let spawned = std::thread::Builder::new()
            .name("acpmux-record-watch".into())
            .spawn(move || wait_inotify(&inotify, &thread_stop, &mut on_change));
        if let Err(e) = spawned {
            tracing::warn!("the host cannot watch its record: {e}");
            return None;
        }
        Some(Self { stop })
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    pub(crate) fn start(
        dirs: &[PathBuf],
        mut on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        use notify::Watcher as _;
        let mut done = false;
        let mut watcher =
            notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
                // An access (the callback's own read of the record among
                // them) never changes whether the record is there.
                let access = matches!(&event, Ok(e) if e.kind.is_access());
                if !done && !access {
                    done = on_change();
                }
            })
            .map_err(|e| tracing::warn!("the host cannot watch its record: {e}"))
            .ok()?;
        let mut watched = 0;
        for dir in dirs {
            match watcher.watch(dir, notify::RecursiveMode::NonRecursive) {
                Ok(()) => watched += 1,
                Err(e) => tracing::warn!("the host cannot watch {}: {e}", dir.display()),
            }
        }
        (watched > 0).then_some(Self { _watcher: watcher })
    }
}

/// Runs `on_change` once per batch of inotify events until it returns true
/// or `stop` becomes readable. Every queued event is drained before the
/// check, so a burst of entry changes costs one check.
#[cfg(target_os = "linux")]
fn wait_inotify(
    inotify: &std::os::fd::OwnedFd,
    stop: &std::os::fd::OwnedFd,
    on_change: &mut dyn FnMut() -> bool,
) {
    use std::os::fd::AsRawFd;
    let mut fds = [
        libc::pollfd { fd: inotify.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: stop.as_raw_fd(), events: libc::POLLIN, revents: 0 },
    ];
    // Room for at least one event with the longest name.
    let mut buf = [0u8; 4096];
    loop {
        // SAFETY: two valid pollfds; -1 waits until one is ready.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, -1) };
        if ready < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            tracing::warn!("the host's record watch stopped: poll: {error}");
            return;
        }
        if fds[1].revents != 0 {
            return;
        }
        if fds[0].revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
            tracing::warn!("the host's record watch stopped: inotify descriptor failed");
            return;
        }
        let mut events = false;
        loop {
            // SAFETY: a valid descriptor and a buffer of `buf.len()` bytes.
            let n = unsafe { libc::read(inotify.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
            if n > 0 {
                events = true;
                continue;
            }
            if n == 0 {
                break;
            }
            let error = std::io::Error::last_os_error();
            match error.kind() {
                std::io::ErrorKind::Interrupted => continue,
                std::io::ErrorKind::WouldBlock => break,
                _ => {
                    tracing::warn!("the host's record watch stopped: read: {error}");
                    return;
                }
            }
        }
        if events && on_change() {
            return;
        }
    }
}

/// Shared macOS kqueue dispatch loop: wakes registered callbacks by monotonic `watch_id` in
/// `udata` with the watch table lock released before calling any callback (re-entrancy safe).
#[cfg(target_os = "macos")]
fn wait_shared_events(kq: std::os::fd::RawFd) {
    let empty = libc::kevent {
        ident: 0,
        filter: 0,
        flags: 0,
        fflags: 0,
        data: 0,
        udata: std::ptr::null_mut(),
    };
    let mut events = [empty; 32];
    let mut ready_ids: Vec<u64> = Vec::with_capacity(32);
    loop {
        // SAFETY: `events` holds 32 slots; null timeout blocks until events arrive.
        let count = unsafe {
            libc::kevent(
                kq,
                std::ptr::null(),
                0,
                events.as_mut_ptr(),
                events.len() as libc::c_int,
                std::ptr::null(),
            )
        };
        if count < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            tracing::warn!("shared kqueue watcher stopped: kevent: {error}");
            return;
        }
        if count == 0 {
            continue;
        }
        let Some(shared) = SharedKqueueWatcher::global() else {
            return;
        };
        ready_ids.clear();
        for ev in events.iter().take(count as usize) {
            let id = ev.udata as usize as u64;
            if id != 0 && !ready_ids.contains(&id) {
                ready_ids.push(id);
            }
        }
        for &watch_id in &ready_ids {
            let cb_arc = {
                let guard =
                    shared.watches.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                guard.get(&watch_id).map(|slot| std::sync::Arc::clone(&slot.callback))
            };
            let Some(cb_arc) = cb_arc else {
                continue;
            };
            let done = {
                let mut cb_guard = cb_arc.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                match cb_guard.as_mut() {
                    Some(cb) => match std::panic::catch_unwind(std::panic::AssertUnwindSafe(cb)) {
                        Ok(done) => {
                            if done {
                                *cb_guard = None;
                            }
                            done
                        }
                        Err(_) => {
                            tracing::error!(
                                watch_id,
                                "shared kqueue watcher callback panicked; removing watch"
                            );
                            *cb_guard = None;
                            true
                        }
                    },
                    None => true,
                }
            };
            if done {
                shared.remove(watch_id);
            }
        }
    }
}

/// Watches whether a file still says what its owner needs: an agent host's own record
/// (`host.rs` `watch_record`). `present` is asked after a change that could end it and once at
/// the start; `gone` runs once, the first time it says false. `dirs` hold the file (`files` names
/// where it may be now: a pooled host's record is in the pool or its parent).
///
/// Linux and macOS: the identities of the files and of their directories are watched
/// ([`DirWatch::start_identities`]), not the directories' entries. Every host's record sits in
/// the one hosts directory, so an entry watch woke every host for each record any host or the
/// daemon wrote, renamed or removed there: N hosts, O(N) wakeups per change (CMUX-571: ~4000
/// wakeups/s across ~800 agent hosts at 1000 chats). Presence can only be lost through the
/// watched file itself (removed, renamed away, or replaced by a rename over it, which unlinks
/// it: inotify `IN_ATTRIB`, kqueue `NOTE_DELETE`) or its directory moved or removed, so nothing
/// else needs to wake it. A record rewritten by rename is a new file: after each change that
/// leaves it present, the watch is armed again on the files as they are then, and `present` is
/// asked once more after that, so a change between the check and the new watch is not missed.
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub(crate) struct RecordWatch {
    _inner: std::sync::Arc<RecordInner>,
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
struct RecordInner {
    dirs: Vec<PathBuf>,
    files: Box<dyn Fn() -> Vec<PathBuf> + Send + Sync>,
    present: Box<dyn Fn() -> bool + Send + Sync>,
    gone: std::sync::Mutex<Option<Box<dyn FnOnce() + Send>>>,
    /// The watch on the files as they were at the last check; replaced at each re-arm.
    watch: std::sync::Mutex<Option<DirWatch>>,
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
impl RecordInner {
    fn end(&self) {
        let taken = self.gone.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
        if let Some(gone) = taken {
            gone();
        }
    }

    /// Watches the directories and the files as they are now, then asks `present`: false when
    /// nothing could be watched.
    fn arm(self: &std::sync::Arc<Self>) -> bool {
        let mut paths = self.dirs.clone();
        // A directory reached through a symlink: its own identity too, not only the link's.
        for dir in &self.dirs {
            if let Ok(real) = std::fs::canonicalize(dir)
                && !paths.contains(&real)
            {
                paths.push(real);
            }
        }
        paths.extend((self.files)());
        let weak = std::sync::Arc::downgrade(self);
        // Held from the new watch's start to its swap: a change it reports at once re-arms only
        // after it is in the slot, so that re-arm's watch is never replaced by this older one.
        // Dropping a watch never joins its thread, so no thread waits on this lock while holding it.
        let mut slot = self.watch.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let watch = DirWatch::start_identities(&paths, move || {
            if let Some(inner) = weak.upgrade() {
                inner.changed();
            }
            // Each watch reports one change: `changed` armed the next one, or it ended.
            true
        });
        let armed = watch.is_some();
        // The previous watch (whose thread may be the one running this) ends as it is dropped.
        let previous = std::mem::replace(&mut *slot, watch);
        drop(slot);
        drop(previous);
        if !(self.present)() {
            self.end();
        }
        armed
    }

    fn changed(self: &std::sync::Arc<Self>) {
        if !(self.present)() {
            self.end();
            return;
        }
        self.arm();
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
impl RecordWatch {
    pub(crate) fn start(
        dirs: Vec<PathBuf>,
        files: impl Fn() -> Vec<PathBuf> + Send + Sync + 'static,
        present: impl Fn() -> bool + Send + Sync + 'static,
        gone: impl FnOnce() + Send + 'static,
    ) -> Option<Self> {
        let inner = std::sync::Arc::new(RecordInner {
            dirs,
            files: Box::new(files),
            present: Box::new(present),
            gone: std::sync::Mutex::new(Some(Box::new(gone))),
            watch: std::sync::Mutex::new(None),
        });
        inner.arm().then_some(Self { _inner: inner })
    }
}

/// Elsewhere: the directories' entries, through notify.
#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub(crate) struct RecordWatch {
    _watch: DirWatch,
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
impl RecordWatch {
    pub(crate) fn start(
        dirs: Vec<PathBuf>,
        files: impl Fn() -> Vec<PathBuf> + Send + Sync + 'static,
        present: impl Fn() -> bool + Send + Sync + 'static,
        gone: impl FnOnce() + Send + 'static,
    ) -> Option<Self> {
        let _ = files;
        let present = std::sync::Arc::new(present);
        let gone = std::sync::Arc::new(std::sync::Mutex::new(Some(
            Box::new(gone) as Box<dyn FnOnce() + Send>
        )));
        let end = {
            let gone = gone.clone();
            move || {
                let taken = gone.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
                if let Some(gone) = taken {
                    gone();
                }
            }
        };
        let asked = present.clone();
        let ended = end.clone();
        let watch = DirWatch::start(&dirs, move || {
            if asked() {
                return false;
            }
            ended();
            true
        });
        if !present() {
            end();
        }
        watch.map(|watch| Self { _watch: watch })
    }
}

#[cfg(target_os = "macos")]
impl Drop for DirWatch {
    fn drop(&mut self) {
        if let Some(shared) = SharedKqueueWatcher::global() {
            shared.remove(self.watch_id);
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for DirWatch {
    fn drop(&mut self) {
        use std::os::fd::AsRawFd;
        // Not joined, as on macOS. Any nonzero count makes the eventfd readable.
        let one: u64 = 1;
        // SAFETY: a valid eventfd and an 8-byte value.
        let _ = unsafe {
            libc::write(self.stop.as_raw_fd(), (&raw const one).cast(), std::mem::size_of::<u64>())
        };
    }
}

#[cfg(all(test, acpmux_tests_rest, any(target_os = "linux", target_os = "macos")))]
mod identity_tests {
    use super::DirWatch;
    use std::sync::mpsc;
    use std::time::Duration;

    #[test]
    fn identity_watch_ignores_sibling_activity_but_reports_ancestor_rename() {
        let dir = tempfile::tempdir().unwrap();
        let ancestor = dir.path().join("ancestor");
        let home = ancestor.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let (tx, rx) = mpsc::channel();
        let _watch = DirWatch::start_identities(
            &[dir.path().to_path_buf(), ancestor.clone(), home],
            move || {
                let _ = tx.send(());
                false
            },
        )
        .expect("identity watch starts");
        // These would wake a directory-entry watcher, even if a later callback discards them.
        let sibling = dir.path().join("unrelated");
        std::fs::create_dir(&sibling).unwrap();
        std::fs::write(sibling.join("file"), "unrelated write").unwrap();
        std::fs::rename(&sibling, dir.path().join("other")).unwrap();
        std::fs::remove_dir_all(dir.path().join("other")).unwrap();
        assert_eq!(
            rx.recv_timeout(Duration::from_millis(200)),
            Err(mpsc::RecvTimeoutError::Timeout)
        );
        std::fs::rename(&ancestor, dir.path().join("moved")).unwrap();
        rx.recv_timeout(Duration::from_secs(5)).expect("ancestor rename wakes the watch");
    }

    #[test]
    fn identity_watch_reports_a_symlink_replacement_and_a_lock_removal() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("target");
        std::fs::create_dir(&target).unwrap();
        let link = dir.path().join("link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let (tx, rx) = mpsc::channel();
        let _watch = DirWatch::start_identities(std::slice::from_ref(&link), move || {
            let _ = tx.send(());
            true
        })
        .expect("symlink watch starts");
        let replacement = dir.path().join("replacement");
        std::os::unix::fs::symlink(dir.path(), &replacement).unwrap();
        std::fs::rename(replacement, link).unwrap();
        rx.recv_timeout(Duration::from_secs(5)).expect("symlink replacement wakes the watch");

        let lock = target.join("lock");
        std::fs::write(&lock, "held").unwrap();
        let _held_lock = std::fs::File::open(&lock).unwrap();
        let (tx, rx) = mpsc::channel();
        let _watch = DirWatch::start_identities(std::slice::from_ref(&lock), move || {
            let _ = tx.send(());
            true
        })
        .expect("lock watch starts");
        std::fs::remove_file(lock).unwrap();
        rx.recv_timeout(Duration::from_secs(5)).expect("lock removal wakes the watch");
    }
}

#[cfg(all(test, acpmux_tests_rest, any(target_os = "linux", target_os = "macos")))]
mod record_tests {
    use super::RecordWatch;
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;
    use std::time::Duration;

    /// Writes `path` as a host record is written: a temporary file renamed over it.
    fn write_by_rename(path: &Path, text: &str) {
        let tmp = path.with_extension("tmp");
        std::fs::write(&tmp, text).unwrap();
        std::fs::rename(&tmp, path).unwrap();
    }

    /// A watch on `own`, present while it holds "mine"; how often it asked, and its end.
    fn watch(
        dir: &Path,
        own: &Path,
    ) -> (Option<RecordWatch>, Arc<AtomicUsize>, mpsc::Receiver<()>) {
        let asked = Arc::new(AtomicUsize::new(0));
        let (tx, rx) = mpsc::channel();
        let (file, read, count) = (own.to_path_buf(), own.to_path_buf(), asked.clone());
        let watch = RecordWatch::start(
            vec![dir.to_path_buf()],
            move || std::iter::once(file.clone()).filter(|f| f.exists()).collect::<Vec<PathBuf>>(),
            move || {
                count.fetch_add(1, Ordering::SeqCst);
                std::fs::read_to_string(&read).is_ok_and(|text| text == "mine")
            },
            move || {
                let _ = tx.send(());
            },
        );
        (watch, asked, rx)
    }

    /// CMUX-571: every agent host watched the whole hosts directory, so each record another
    /// host or the daemon wrote, renamed or removed there woke every host: N hosts, O(N)
    /// wakeups per change, O(N^2) for a burst (1000 chats: ~4000 wakeups/s while they settle).
    /// Other records never wake this one's watch.
    #[test]
    fn a_record_watch_sleeps_through_other_hosts_records() {
        let dir = tempfile::tempdir().unwrap();
        let own = dir.path().join("own.json");
        write_by_rename(&own, "mine");
        let (watch, asked, gone) = watch(dir.path(), &own);
        assert!(watch.is_some(), "the record watch starts");
        std::thread::sleep(Duration::from_millis(100));
        let before = asked.load(Ordering::SeqCst);
        for i in 0..100 {
            write_by_rename(&dir.path().join(format!("other-{i}.json")), "theirs");
            std::thread::sleep(Duration::from_millis(1));
        }
        for i in 0..100 {
            std::fs::remove_file(dir.path().join(format!("other-{i}.json"))).unwrap();
        }
        std::thread::sleep(Duration::from_millis(300));
        let woken = asked.load(Ordering::SeqCst) - before;
        eprintln!("record watch: 200 changes to other records asked the record {woken} times");
        assert_eq!(woken, 0, "changes to other records woke this record's watch");
        std::fs::remove_file(&own).unwrap();
        gone.recv_timeout(Duration::from_secs(5)).expect("its own record's removal ends it");
    }

    /// The record rewritten by rename (a new file each time) stays watched: a later rewrite
    /// that no longer names its owner, its removal, or its directory moved away still ends it.
    #[test]
    fn a_record_watch_follows_its_record_through_rewrites() {
        let dir = tempfile::tempdir().unwrap();
        let own = dir.path().join("own.json");
        write_by_rename(&own, "mine");
        let (_watch, _asked, gone) = watch(dir.path(), &own);
        for _ in 0..3 {
            write_by_rename(&own, "mine");
            std::thread::sleep(Duration::from_millis(50));
        }
        std::thread::sleep(Duration::from_millis(200));
        assert!(gone.try_recv().is_err(), "a rewrite that still names its owner ended it");
        write_by_rename(&own, "a newer host");
        gone.recv_timeout(Duration::from_secs(5)).expect("a record naming another host ends it");

        let second = tempfile::tempdir().unwrap();
        let home = second.path().join("hosts");
        std::fs::create_dir(&home).unwrap();
        let own = home.join("own.json");
        write_by_rename(&own, "mine");
        let (_watch, _asked, gone) = watch(&home, &own);
        write_by_rename(&own, "mine");
        std::thread::sleep(Duration::from_millis(100));
        std::fs::remove_file(&own).unwrap();
        gone.recv_timeout(Duration::from_secs(5)).expect("removal after a rewrite ends it");

        write_by_rename(&own, "mine");
        let (_watch, _asked, gone) = watch(&home, &own);
        std::fs::rename(&home, second.path().join("moved")).unwrap();
        gone.recv_timeout(Duration::from_secs(5)).expect("its directory moved away ends it");
    }

    /// A record missing at the start ends it at once.
    #[test]
    fn a_record_watch_on_a_missing_record_ends_at_once() {
        let dir = tempfile::tempdir().unwrap();
        let own = dir.path().join("own.json");
        let (_watch, _asked, gone) = watch(dir.path(), &own);
        gone.recv_timeout(Duration::from_secs(1)).expect("a missing record ends it at once");
    }
}
