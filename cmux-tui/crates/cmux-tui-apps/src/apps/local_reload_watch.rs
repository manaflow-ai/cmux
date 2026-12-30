use super::*;

/// The watch thread over `dirs` (`watched_dirs`).
pub(super) fn watch(me: &Weak<Supervisor>, dirs: Vec<PathBuf>) {
    let (sender, events) = channel();
    let files = sender.clone();
    let watcher = notify::recommended_watcher(move |event| {
        let _ = files.send(Wake::File(event));
    });
    let mut watcher = match watcher {
        Ok(watcher) => watcher,
        Err(error) => {
            eprintln!("cmux-tui: apps local reload watch unavailable: {error}");
            return;
        }
    };
    // Each folder's entry in its parent (or, while the parent is missing,
    // the nearest existing ancestor's next missing name) is watched for the
    // folder appearing, vanishing or being replaced (`Folders`). It is armed
    // before the folders, so a folder replaced after they are armed hints.
    // Its first hint only says it is armed: the folders are armed and read
    // next anyway.
    let mut armed = false;
    let entries = cmux_config::watch::Watcher::start(dirs.clone(), move || {
        if std::mem::replace(&mut armed, true) {
            let _ = sender.send(Wake::Folder);
        }
    });
    let _entries = match entries {
        Ok(entries) => Some(entries),
        Err(error) => {
            eprintln!("cmux-tui: apps local folder watch unavailable: {error}");
            None
        }
    };
    let mut folders = Folders::default();
    folders.arm(&mut watcher, &dirs);
    // Only events inside the watched app folders count. FSEvents names the
    // real path, so a folder under a symlink (`/tmp`, a linked `~/.config`)
    // is matched by its resolved spelling too.
    let mut roots = watch_roots(&dirs);
    // FSEvents reports only what changes after its stream starts, and the
    // startup catalog (`Inner::local_prints`) was read before this thread armed it: a write in
    // between (a loaded machine, an app saved as cmux starts) had no event
    // and was never read. Read once more now that the watch is on.
    let customize = match me.upgrade() {
        Some(supervisor) => {
            drop(supervisor.reload_local_apps_now());
            supervisor.config.sources.customize.clone()
        }
        None => return,
    };
    loop {
        let relevant = |path: &Path| roots.iter().any(|(root, _)| path.starts_with(root));
        let root = |path: &Path| roots.iter().any(|(root, _)| path == root);
        let package = |path: &Path| package_of(&roots, customize.as_deref(), path);
        let Some(burst) = next_burst(&events, &relevant, &root, &package) else { return };
        if burst.folder {
            // Armed before the read: the read sees every file written before
            // the new folder was watched, and the watch every write after.
            folders.arm(&mut watcher, &dirs);
            roots = watch_roots(&dirs);
        }
        let Some(supervisor) = me.upgrade() else { return };
        supervisor.reload_local_apps_in(&burst.scope, |_| {});
    }
}

/// The package folder (as configured, the spelling `PrintsBefore::take`
/// uses) that `path` is in: the customize folder, or the subfolder of a
/// package folder it is under. `None` for a watched folder itself, whose
/// event can mean any of its packages.
pub(super) fn package_of(
    roots: &[(PathBuf, PathBuf)],
    customize: Option<&Path>,
    path: &Path,
) -> Option<PathBuf> {
    let (spelling, dir) = roots
        .iter()
        .filter(|(spelling, _)| path.starts_with(spelling))
        .max_by_key(|(spelling, _)| spelling.as_os_str().len())?;
    let first = path.strip_prefix(spelling).ok()?.components().next()?;
    if customize == Some(dir.as_path()) {
        return Some(dir.clone());
    }
    Some(dir.join(first.as_os_str()))
}

/// What woke the watch thread.
pub(super) enum Wake {
    /// A file event from the recursive folder watch.
    File(notify::Result<notify::Event>),
    /// A watched folder's entry changed: it appeared, vanished or was
    /// replaced, or a missing folder on the way to it did.
    Folder,
}

/// The burst `next_burst` drained.
pub(super) struct Burst {
    /// It held a `Wake::Folder`, or a watched folder itself was removed or
    /// renamed: the folders are armed again.
    pub(super) folder: bool,
    /// The package folders its events name; every folder when it held a
    /// folder hint, a lost-events signal or an event on a watched folder.
    pub(super) scope: Scope,
}

impl Burst {
    pub(super) fn add(
        &mut self,
        wake: Wake,
        relevant: &dyn Fn(&Path) -> bool,
        root: &dyn Fn(&Path) -> bool,
        package: &dyn Fn(&Path) -> Option<PathBuf>,
    ) {
        let event = match wake {
            Wake::Folder => {
                self.folder = true;
                self.scope = Scope::All;
                return;
            }
            Wake::File(event) => event,
        };
        if folder_gone(&event, root) {
            self.folder = true;
            self.scope = Scope::All;
        }
        if !is_change(&event, relevant) {
            return;
        }
        let named: Option<Vec<PathBuf>> = match &event {
            Ok(event) if !event.need_rescan() => {
                event.paths.iter().filter(|path| relevant(path)).map(|path| package(path)).collect()
            }
            _ => None,
        };
        match (named, &mut self.scope) {
            (Some(named), Scope::Folders(folders)) => folders.extend(named),
            (None, scope) => *scope = Scope::All,
            (Some(_), Scope::All) => {}
        }
    }
}

/// The local folders with a recursive watch.
///
/// A kernel watch follows the folder, not its path: on Linux inotify's watch
/// ends with the old folder (IN_DELETE_SELF, IN_IGNORED) or stays on it after
/// a rename (IN_MOVE_SELF), so a folder deleted and made again (a `git
/// checkout`, an editor that saves a folder by replacing it, `rm -rf` then a
/// copy) was never watched again, and its saves were not reloaded until the
/// daemon restarted. The folder's entry in its parent is watched instead
/// (`cmux_config::watch`, which climbs to the nearest existing ancestor
/// while the parent is missing too), and each of its hints arms every folder
/// again. Its identity cannot tell whether its watch is still on: a folder
/// deleted and made again at once often gets the freed inode number back,
/// with no watch on it. On macOS the folder watch is notify's FSEvents,
/// which watches a path, so it already reported the new folder; there the
/// entry watch is cmux_config's kqueue vnode watch. Arming again restarts
/// the FSEvents stream (once for the unwatch and once for the watch, per
/// folder) on this thread, and the read after it covers what changed while
/// the stream was down.
#[derive(Default)]
pub(super) struct Folders(HashSet<PathBuf>);

impl Folders {
    /// Watches each folder in `dirs` that exists, dropping its old watch
    /// first: a renamed folder keeps its watch, and its events would come
    /// under this path.
    pub(super) fn arm(&mut self, watcher: &mut impl notify::Watcher, dirs: &[PathBuf]) {
        for dir in dirs {
            if self.0.remove(dir) {
                let _ = watcher.unwatch(dir);
            }
            if dir.is_dir() && watcher.watch(dir, notify::RecursiveMode::Recursive).is_ok() {
                self.0.insert(dir.clone());
            }
        }
    }
}

/// Each folder as configured and, when it differs, as resolved: the folder
/// itself when it exists, else its parent resolved with its name (a
/// customize folder the user has not made yet), each with the folder as
/// configured.
pub(super) fn watch_roots(dirs: &[PathBuf]) -> Vec<(PathBuf, PathBuf)> {
    let mut roots = Vec::new();
    for dir in dirs {
        roots.push((dir.to_path_buf(), dir.to_path_buf()));
        let resolved = std::fs::canonicalize(dir).ok().or_else(|| {
            let parent = std::fs::canonicalize(dir.parent()?).ok()?;
            Some(parent.join(dir.file_name()?))
        });
        if let Some(resolved) = resolved.filter(|resolved| resolved != dir) {
            roots.push((resolved, dir.to_path_buf()));
        }
    }
    roots
}

/// Waits for a folder hint or an event that can mean a change (`is_change`),
/// then drains the burst queued behind it, with the package folders its
/// events name (`package`). `None` when the watch ended.
pub(super) fn next_burst(
    events: &Receiver<Wake>,
    relevant: &dyn Fn(&Path) -> bool,
    root: &dyn Fn(&Path) -> bool,
    package: &dyn Fn(&Path) -> Option<PathBuf>,
) -> Option<Burst> {
    loop {
        let first = events.recv().ok()?;
        if let Wake::File(event) = &first
            && !is_change(event, relevant)
        {
            continue;
        }
        let mut burst = Burst { folder: false, scope: Scope::Folders(HashSet::new()) };
        burst.add(first, relevant, root, package);
        while let Ok(wake) = events.try_recv() {
            burst.add(wake, relevant, root, package);
        }
        return Some(burst);
    }
}

/// Whether `event` says a watched folder itself (`root`) was removed or
/// renamed. notify ends its own record of a deleted folder's watch only when
/// it reads the kernel's event: read late, it can end the watch just armed
/// on the new folder, so the folders are armed again after it.
pub(super) fn folder_gone(
    event: &notify::Result<notify::Event>,
    root: &dyn Fn(&Path) -> bool,
) -> bool {
    use notify::event::ModifyKind;
    let Ok(event) = event else { return false };
    matches!(event.kind, EventKind::Remove(_) | EventKind::Modify(ModifyKind::Name(_)))
        && event.paths.iter().any(|path| root(path))
}

/// Whether `event` can mean a watched file changed. A read is no change:
/// inotify reports every open, and the reload's own reads open the watched
/// folders and files, so waking on them read again in a loop that never
/// slept. A finished write is a change. An overflowed queue (a `Rescan` event
/// that names no path) or a watch error may have lost events: read again.
pub(super) fn is_change(
    event: &notify::Result<notify::Event>,
    relevant: &dyn Fn(&Path) -> bool,
) -> bool {
    let Ok(event) = event else { return true };
    if event.need_rescan() {
        return true;
    }
    match event.kind {
        EventKind::Access(AccessKind::Close(AccessMode::Write)) => {}
        EventKind::Access(_) => return false,
        _ => {}
    }
    event.paths.iter().any(|path| relevant(path))
}

/// Runs `work` with the calling thread at user-initiated QoS, then puts its
/// class back (acpmux `qos::ThreadOnScreen`: an unspecified class goes back
/// as default, the class such a thread runs at). A thread already above
/// user-initiated (a connection carrying the person's keys,
/// `server/input_qos.rs`) keeps its class. Off macOS it only runs `work`.
pub(super) fn on_screen<T>(work: impl FnOnce() -> T) -> T {
    #[cfg(target_os = "macos")]
    {
        use libc::qos_class_t::{
            QOS_CLASS_DEFAULT, QOS_CLASS_UNSPECIFIED, QOS_CLASS_USER_INITIATED,
        };
        let mut was = QOS_CLASS_UNSPECIFIED;
        let mut relative = 0;
        // SAFETY: reads the calling thread's own class into locals.
        unsafe { libc::pthread_get_qos_class_np(libc::pthread_self(), &mut was, &mut relative) };
        // SAFETY: sets the calling thread's own class; no pointer is passed.
        let raised = (was as u32) < (QOS_CLASS_USER_INITIATED as u32)
            && unsafe { libc::pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0) } == 0;
        let out = work();
        if raised {
            let back =
                if was as u32 == QOS_CLASS_UNSPECIFIED as u32 { QOS_CLASS_DEFAULT } else { was };
            // SAFETY: as above.
            unsafe { libc::pthread_set_qos_class_self_np(back, relative) };
        }
        out
    }
    #[cfg(not(target_os = "macos"))]
    work()
}
