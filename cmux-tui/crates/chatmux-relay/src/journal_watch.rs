//! Event-driven directory watcher for `journal_forwarder` socket discovery.
//!
//! Replaces the unconditional 15 s `SOCKET_SCAN_INTERVAL` directory poll
//! (`5,760` scans/day) with non-recursive OS filesystem watches (`FSEvents` on
//! macOS, `inotify` on Linux) on the resolver socket directories (or their
//! existing parents while a socket directory has not yet been created). Falls
//! back to periodic scanning only when the OS watcher cannot cover every root.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::Notify;

/// Build match targets containing both the configured paths and their
/// canonicalized forms (for example `/tmp/...` and `/private/tmp/...` on macOS)
/// so OS watcher events match regardless of symlinked temp roots.
fn canonical_match_targets(target_dirs: &[PathBuf]) -> Vec<PathBuf> {
    let mut targets = Vec::with_capacity(target_dirs.len().saturating_mul(2));
    let mut push_unique = |path: PathBuf| {
        if !targets.iter().any(|existing| existing == &path) {
            targets.push(path);
        }
    };
    for dir in target_dirs {
        push_unique(dir.clone());
        if let Ok(canon) = std::fs::canonicalize(dir) {
            push_unique(canon);
        } else if let (Some(parent), Some(name)) = (dir.parent(), dir.file_name())
            && let Ok(canon_parent) = std::fs::canonicalize(parent)
        {
            push_unique(canon_parent.join(name));
        }
    }
    targets
}

/// Whether `event` touches one of the configured socket directories or an entry
/// directly inside one of them. Unrelated files in a watched parent directory
/// (such as `/tmp`) are ignored inside the callback so they never wake Tokio.
fn event_matches_targets(event: &Event, targets: &[PathBuf]) -> bool {
    if event.need_rescan() || event.paths.is_empty() {
        return true;
    }
    if matches!(event.kind, EventKind::Access(_)) {
        return false;
    }
    event
        .paths
        .iter()
        .any(|path| targets.iter().any(|dir| path == dir || path.parent() == Some(dir.as_path())))
}

/// Watches `target_dirs` (or their existing parent directories while absent)
/// and notifies `wake` whenever a socket directory or socket entry changes.
pub(crate) struct SocketDirWatcher {
    target_dirs: Vec<PathBuf>,
    match_targets: Arc<Mutex<Vec<PathBuf>>>,
    watcher: Option<RecommendedWatcher>,
    watched_paths: HashSet<PathBuf>,
    resync_needed: Arc<AtomicBool>,
    wake: Arc<Notify>,
}

impl SocketDirWatcher {
    pub(crate) fn new(target_dirs: Vec<PathBuf>) -> Self {
        let wake = Arc::new(Notify::new());
        let resync_needed = Arc::new(AtomicBool::new(false));
        let match_targets = Arc::new(Mutex::new(canonical_match_targets(&target_dirs)));
        let wake_cb = wake.clone();
        let resync_cb = resync_needed.clone();
        let targets_cb = match_targets.clone();
        let watcher =
            notify::recommended_watcher(move |result: notify::Result<Event>| match result {
                Ok(event) => {
                    let matched = {
                        let targets =
                            targets_cb.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        event_matches_targets(&event, &targets)
                    };
                    if matched {
                        if event.need_rescan() || matches!(event.kind, EventKind::Remove(_)) {
                            resync_cb.store(true, Ordering::Release);
                        }
                        wake_cb.notify_one();
                    }
                }
                Err(_) => {
                    resync_cb.store(true, Ordering::Release);
                    wake_cb.notify_one();
                }
            })
            .ok();
        let mut this = Self {
            target_dirs,
            match_targets,
            watcher,
            watched_paths: HashSet::new(),
            resync_needed,
            wake,
        };
        this.sync_watches();
        this
    }

    pub(crate) fn wake(&self) -> Arc<Notify> {
        self.wake.clone()
    }

    /// Reconciles active OS watches with which `target_dirs` currently exist:
    /// existing targets are watched directly (non-recursively), while missing
    /// targets watch their existing parent so directory creation wakes the loop.
    pub(crate) fn sync_watches(&mut self) {
        let updated_targets = canonical_match_targets(&self.target_dirs);
        *self.match_targets.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            updated_targets;
        let Some(watcher) = self.watcher.as_mut() else {
            return;
        };
        let force_reattach = self.resync_needed.swap(false, Ordering::AcqRel);
        let mut desired = HashSet::new();
        for dir in &self.target_dirs {
            if dir.is_dir() {
                desired.insert(dir.clone());
            } else if let Some(parent) = dir.parent().filter(|parent| parent.is_dir()) {
                desired.insert(parent.to_path_buf());
            }
        }
        let stale: Vec<PathBuf> = self
            .watched_paths
            .iter()
            .filter(|path| force_reattach || !desired.contains(*path))
            .cloned()
            .collect();
        for path in stale {
            let _ = watcher.unwatch(&path);
            self.watched_paths.remove(&path);
        }
        for path in desired {
            if self.watched_paths.contains(&path) {
                continue;
            }
            if watcher.watch(&path, RecursiveMode::NonRecursive).is_ok() {
                self.watched_paths.insert(path);
            }
        }
    }

    /// True when the OS watcher covers every target directory (either directly
    /// or via its existing parent while absent), so periodic polling can stay off.
    pub(crate) fn is_fully_watching(&self) -> bool {
        if self.watcher.is_none() {
            return false;
        }
        self.target_dirs.iter().all(|dir| self.covers_target(dir))
    }

    fn covers_target(&self, dir: &Path) -> bool {
        if dir.is_dir() {
            self.watched_paths.contains(dir)
        } else {
            dir.parent().is_some_and(|parent| self.watched_paths.contains(parent))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn temp_dir(label: &str) -> std::io::Result<PathBuf> {
        let mut bytes = [0_u8; 8];
        let _ = getrandom::fill(&mut bytes);
        let suffix: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
        let dir = std::env::temp_dir().join(format!("cmux-journal-watch-{label}-{suffix}"));
        std::fs::create_dir_all(&dir)?;
        Ok(dir)
    }

    #[test]
    fn event_filter_ignores_unrelated_parent_entries_and_access_events() -> std::io::Result<()> {
        let root = temp_dir("filter")?;
        let target = root.join("cmux-tui-501");
        let targets = canonical_match_targets(std::slice::from_ref(&target));

        let unrelated = Event {
            kind: EventKind::Create(notify::event::CreateKind::File),
            paths: vec![root.join("unrelated.tmp")],
            attrs: Default::default(),
        };
        assert!(!event_matches_targets(&unrelated, &targets));

        let access = Event {
            kind: EventKind::Access(notify::event::AccessKind::Open(
                notify::event::AccessMode::Any,
            )),
            paths: vec![target.join("default.sock")],
            attrs: Default::default(),
        };
        assert!(!event_matches_targets(&access, &targets));

        let dir_created = Event {
            kind: EventKind::Create(notify::event::CreateKind::Folder),
            paths: vec![target.clone()],
            attrs: Default::default(),
        };
        assert!(event_matches_targets(&dir_created, &targets));

        let socket_created = Event {
            kind: EventKind::Create(notify::event::CreateKind::File),
            paths: vec![target.join("default.sock")],
            attrs: Default::default(),
        };
        assert!(event_matches_targets(&socket_created, &targets));

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    #[tokio::test]
    async fn watcher_wakes_on_missing_dir_creation_and_upgrades_to_direct_watch()
    -> std::io::Result<()> {
        let root = temp_dir("upgrade")?;
        let target = root.join("cmux-tui-501");
        let mut watcher = SocketDirWatcher::new(vec![target.clone()]);
        assert!(watcher.is_fully_watching(), "existing parent should cover absent target dir");
        assert!(watcher.watched_paths.contains(&root));

        let wake = watcher.wake();
        let notified = wake.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();

        // Creating the target socket directory wakes the forwarder without polling.
        std::fs::create_dir(&target)?;
        assert!(
            tokio::time::timeout(Duration::from_secs(5), notified).await.is_ok(),
            "creating target socket directory must wake watcher"
        );

        // Syncing upgrades from the parent watch to the direct target directory watch.
        watcher.sync_watches();
        assert!(watcher.is_fully_watching());
        assert!(watcher.watched_paths.contains(&target));
        assert!(!watcher.watched_paths.contains(&root));

        // Creating a file inside the newly watched target directory wakes again.
        let notified2 = wake.notified();
        tokio::pin!(notified2);
        notified2.as_mut().enable();
        std::fs::write(target.join("demo.sock"), b"")?;
        assert!(
            tokio::time::timeout(Duration::from_secs(5), notified2).await.is_ok(),
            "creating an entry inside target dir must wake watcher"
        );

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }
}
