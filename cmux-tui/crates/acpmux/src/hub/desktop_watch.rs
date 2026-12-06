//! Part of `desktop_bridge.rs`. What wakes the desktop sessions loop (`desktop_bridge.rs`)
//! in place of the 2 s poll it had: a watch on each desktop app's session folder (Claude Code's
//! session registry, Codex's writer locks), which signals when an entry of one is made, removed
//! or renamed, so a session that opens or closes is listed with no timer.
//!
//! A folder that does not exist yet is watched through the folder that holds it (the app's
//! home: an entry made there is the session folder's creation), and the loop looks again at
//! each wake, so the watch moves to the folder once it is there. An app whose home is missing
//! too (not installed) gets no watch: watching further up would be `$HOME`, where every
//! dotfile saved by rename wakes the daemon. It is found at the next settings change or start.
//!
//! macOS and the other Unix systems: kqueue vnode watches (`record_watch::DirWatch`), entries
//! only. Linux: inotify (`quiet_dirs`), which also reports a file changed in place. Windows:
//! notify's watcher (ReadDirectoryChangesW), which reports every change of the folder, as
//! inotify does.

use super::super::harness_watch::{WakeTx, wake};
use std::path::PathBuf;

/// The folders watched for `dirs` now: each that exists, else the folder that holds it when
/// that exists. Sorted, each once.
pub(super) fn watched(dirs: &[PathBuf]) -> Vec<PathBuf> {
    let mut all: Vec<PathBuf> = dirs
        .iter()
        .filter_map(|dir| {
            if dir.is_dir() {
                return Some(dir.clone());
            }
            dir.parent().filter(|parent| parent.is_dir()).map(PathBuf::from)
        })
        .collect();
    all.sort();
    all.dedup();
    all
}

/// The live watch. Dropping it, or [`DesktopWatch::stop`], ends its thread.
pub(super) struct DesktopWatch {
    signal: WakeTx,
    /// What the live watch is on.
    armed: Vec<PathBuf>,
    #[cfg(target_os = "linux")]
    live: Option<crate::quiet_dirs::QuietDirs>,
    #[cfg(all(unix, not(target_os = "linux")))]
    live: Option<crate::agent_host::record_watch::DirWatch>,
    #[cfg(not(unix))]
    live: Option<notify::RecommendedWatcher>,
}

impl DesktopWatch {
    /// A watch on nothing yet, which will signal `signal`.
    pub(super) fn new(signal: WakeTx) -> Self {
        Self { signal, armed: Vec::new(), live: None }
    }

    /// Watches no folder: listing is off.
    pub(super) fn stop(&mut self) {
        self.live = None;
        self.armed.clear();
    }

    /// Watches `dirs` from now on. Called before each scan: the same folders keep their watch,
    /// a folder made since (or gone) moves it.
    pub(super) fn follow(&mut self, dirs: &[PathBuf]) {
        // A folder made between the look and its watch has no event: look again once armed.
        for _ in 0..3 {
            let want = watched(dirs);
            if self.live.is_some() && want == self.armed {
                return;
            }
            self.live = start(&want, self.signal.clone());
            self.armed = if self.live.is_some() { want } else { Vec::new() };
            if self.live.is_none() {
                return;
            }
        }
    }
}

#[cfg(all(unix, not(target_os = "linux")))]
fn start(dirs: &[PathBuf], signal: WakeTx) -> Option<crate::agent_host::record_watch::DirWatch> {
    if dirs.is_empty() {
        return None;
    }
    // True (no more events wanted) once the loop is gone.
    crate::agent_host::record_watch::DirWatch::start(dirs, move || !wake(&signal))
}

/// Windows has no kqueue (`record_watch` is Unix-only): notify's watcher on each folder, which
/// wakes the loop on any change in it.
#[cfg(not(unix))]
fn start(dirs: &[PathBuf], signal: WakeTx) -> Option<notify::RecommendedWatcher> {
    use notify::Watcher as _;
    if dirs.is_empty() {
        return None;
    }
    let watcher = notify::recommended_watcher(move |_: notify::Result<notify::Event>| {
        let _ = wake(&signal);
    });
    let mut watcher = match watcher {
        Ok(watcher) => watcher,
        Err(e) => {
            tracing::warn!("desktop sessions watch cannot start: {e}");
            return None;
        }
    };
    for dir in dirs {
        if let Err(e) = watcher.watch(dir, notify::RecursiveMode::NonRecursive) {
            tracing::warn!("desktop sessions watch cannot watch {}: {e}", dir.display());
            return None;
        }
    }
    Some(watcher)
}

#[cfg(target_os = "linux")]
fn start(dirs: &[PathBuf], signal: WakeTx) -> Option<crate::quiet_dirs::QuietDirs> {
    if dirs.is_empty() {
        return None;
    }
    let (tx, rx) = std::sync::mpsc::channel();
    let targets = dirs.iter().cloned().map(crate::quiet_dirs::Target::Dir).collect();
    let live = match crate::quiet_dirs::QuietDirs::follow(tx, "acpmux-desktop-inotify", targets) {
        Ok(live) => live,
        Err(e) => {
            tracing::warn!("desktop sessions watch cannot start: {e}");
            return None;
        }
    };
    // task-owner: the QuietDirs; its reading thread drops the sender when the watch is dropped,
    // which ends this one. It only signals: the loop reads the folders.
    let spawned =
        std::thread::Builder::new().name("acpmux-desktop-watch".into()).spawn(move || {
            while rx.recv().is_ok() {
                if !wake(&signal) {
                    return;
                }
            }
        });
    if let Err(e) = spawned {
        tracing::warn!("desktop sessions watch thread cannot start: {e}");
        return None;
    }
    Some(live)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "desktop_watch_tests.rs"]
mod tests;
