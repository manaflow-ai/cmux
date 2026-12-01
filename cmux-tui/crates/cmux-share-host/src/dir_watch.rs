//! The kqueue watch the share host keeps on the node home's entries, so a join (its credential
//! written by rename) starts the host at once, with no timer (moved from acpmux's
//! `agent_host::record_watch`, macOS part). One thread waits in `kevent` with no timeout;
//! dropping [`DirWatch`] triggers a user event that ends it.

use std::path::PathBuf;

/// Live while held. `on_change` returns true when it needs no more events.
pub(crate) struct DirWatch {
    kq: std::sync::Arc<std::os::fd::OwnedFd>,
}

const STOP: usize = 1;

/// Whether `path` itself (not a symlink's target) is a Unix socket.
fn is_socket(path: &std::path::Path) -> bool {
    use std::os::unix::fs::FileTypeExt;
    std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_socket())
}

fn kevent_change(
    kq: std::os::fd::RawFd,
    ident: usize,
    filter: i16,
    flags: u16,
    fflags: u32,
) -> std::io::Result<()> {
    let change =
        libc::kevent { ident, filter, flags, fflags, data: 0, udata: std::ptr::null_mut() };
    // SAFETY: one valid change, no event list, no timeout.
    let rc = unsafe { libc::kevent(kq, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
    if rc < 0 { Err(std::io::Error::last_os_error()) } else { Ok(()) }
}

impl DirWatch {
    /// Watch each directory's entries and its own end.
    pub(crate) fn start(
        dirs: &[PathBuf],
        on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        Self::start_native(dirs, false, on_change)
    }

    /// Watches every directory of `dirs` that can be opened (a missing one
    /// is skipped with a warning). None when no directory is watched.
    fn start_native(
        dirs: &[PathBuf],
        identities_only: bool,
        mut on_change: impl FnMut() -> bool + Send + 'static,
    ) -> Option<Self> {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        use std::os::unix::fs::OpenOptionsExt;
        // SAFETY: kqueue has no preconditions.
        let raw = unsafe { libc::kqueue() };
        if raw < 0 {
            tracing::warn!(
                "the host cannot watch its record: kqueue: {}",
                std::io::Error::last_os_error()
            );
            return None;
        }
        // SAFETY: kqueue returned a new descriptor that nothing else owns.
        let kq = std::sync::Arc::new(unsafe { OwnedFd::from_raw_fd(raw) });
        if let Err(e) =
            kevent_change(raw, STOP, libc::EVFILT_USER, libc::EV_ADD | libc::EV_CLEAR, 0)
        {
            tracing::warn!("the host cannot watch its record: kevent: {e}");
            return None;
        }
        // NOTE_EXTEND and NOTE_ATTRIB: a watched file (the harness profile
        // watch) that is truncated or grows without a NOTE_WRITE.
        let identity_events = libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_REVOKE;
        let fflags = if identities_only {
            identity_events
        } else {
            identity_events | libc::NOTE_WRITE | libc::NOTE_EXTEND | libc::NOTE_ATTRIB
        };
        // What to open, with its open flags and the events it reports. A socket cannot be
        // opened (open(2) fails with EOPNOTSUPP, "Operation not supported on socket"), so kqueue
        // has no vnode of its own to watch: the daemon's socket went unwatched on every Mac, and
        // its warning came before the daemon's readiness line (cx-n1nrjk). The entry changes of
        // the folder that holds it (NOTE_WRITE: the socket removed, renamed or replaced there)
        // stand in for it; that folder is opened through any symlink, so its entries are the
        // socket's. Linux's inotify watches the socket itself.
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
        let mut files = Vec::new();
        for (dir, open_flags, fflags) in targets {
            // O_EVTONLY: the open descriptor never keeps the volume from unmounting.
            let opened = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_EVTONLY | open_flags)
                .open(dir)
                .and_then(|file| {
                    let ident = file.as_raw_fd() as usize;
                    kevent_change(
                        raw,
                        ident,
                        libc::EVFILT_VNODE,
                        libc::EV_ADD | libc::EV_CLEAR,
                        fflags,
                    )
                    .map(|()| file)
                });
            match opened {
                Ok(file) => files.push(file),
                Err(e) => tracing::warn!("the host cannot watch {}: {e}", dir.display()),
            }
        }
        if files.is_empty() {
            return None;
        }
        let thread_kq = kq.clone();
        let spawned = std::thread::Builder::new()
            .name("share-host-join-watch".into())
            .spawn(move || wait_events(&thread_kq, files, &mut on_change));
        if let Err(e) = spawned {
            tracing::warn!("the host cannot watch its record: {e}");
            return None;
        }
        Some(Self { kq })
    }
}

/// Runs `on_change` for each vnode event until it returns true or the stop
/// event comes. The directories in `files` stay open (watched) meanwhile.
fn wait_events(
    kq: &std::os::fd::OwnedFd,
    files: Vec<std::fs::File>,
    on_change: &mut dyn FnMut() -> bool,
) {
    use std::os::fd::AsRawFd;
    let _files = files;
    let mut event = libc::kevent {
        ident: 0,
        filter: 0,
        flags: 0,
        fflags: 0,
        data: 0,
        udata: std::ptr::null_mut(),
    };
    loop {
        // SAFETY: room for one event; a null timeout waits until one arrives.
        let count = unsafe {
            libc::kevent(kq.as_raw_fd(), std::ptr::null(), 0, &mut event, 1, std::ptr::null())
        };
        if count < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            tracing::warn!("the host's record watch stopped: kevent: {error}");
            return;
        }
        if count == 0 {
            continue;
        }
        if event.filter == libc::EVFILT_USER || on_change() {
            return;
        }
    }
}

impl Drop for DirWatch {
    fn drop(&mut self) {
        use std::os::fd::AsRawFd;
        // Not joined: the callback may be blocked handing its event to a
        // loop that is ending; it returns once that receiver is gone.
        let _ = kevent_change(self.kq.as_raw_fd(), STOP, libc::EVFILT_USER, 0, libc::NOTE_TRIGGER);
    }
}
