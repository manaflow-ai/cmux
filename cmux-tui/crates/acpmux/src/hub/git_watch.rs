//! Part of `Hub`; see `hub/mod.rs`. A shown chat's branch, kept live: every
//! summary's `gitBranch` names the branch its folder has checked out now, so
//! a client's header and Inspector follow a checkout within about a second.
//! The branch it started on (`meta.git_branch`) never changes: the stats and
//! the pull request link read that one (hq#1920).
//!
//! One non-recursive watcher over the git directory that holds each attached
//! session's HEAD (`git_state::head_dir`; a linked worktree's own one under
//! `.git/worktrees/`): a checkout, a switch or a branch rename rewrites HEAD
//! there. No timers and no polling, as `settings_watch.rs`: the event thread
//! gathers a burst and only signals; one task on the runtime reads the git
//! state of every attached session and moves the watch to their folders. A
//! session whose branch differs from the last one acpmux saw gets a `git`
//! record, which watchers hear as `_acpmux/session_changed` kind `git`. An
//! attach or a detach signals too, so the watch follows the chats clients
//! hold, and a checkout made while none held a chat shows on its next attach.
//! A new daemon compares a session's first read with the last `git` record in
//! its log, so a restart tells nothing the log already told; a purge forgets
//! the session.

use super::*;

use std::collections::{HashMap, HashSet};
#[cfg(not(target_os = "macos"))]
use std::path::Path;
use std::path::PathBuf;
#[cfg(not(target_os = "macos"))]
use std::sync::mpsc::RecvTimeoutError;
#[cfg(not(target_os = "macos"))]
use std::time::Instant;

#[cfg(not(target_os = "macos"))]
use notify::Watcher as _;

#[cfg(not(target_os = "macos"))]
use super::harness_watch::MAX_BURST;
use super::harness_watch::{QUIET, WakeTx, wake, wake_slot};
use crate::git_state::{GitState, head_dir};

/// The hub's git watch: the task's wake-up, the task, and the branch each
/// session's folder had at its last read.
#[derive(Default)]
pub(crate) struct GitWatchState {
    signal: StdMutex<Option<WakeTx>>,
    task: StdMutex<Option<tokio::task::JoinHandle<()>>>,
    /// By session id; `None` inside is a detached HEAD or no repository.
    now: StdMutex<HashMap<String, Option<String>>>,
}

impl Drop for GitWatchState {
    fn drop(&mut self) {
        if let Some(task) = self.task.get_mut().unwrap_or_else(|p| p.into_inner()).take() {
            task.abort();
        }
    }
}

/// The watcher and the folders it watches, used only off the runtime.
#[cfg(not(target_os = "macos"))]
struct Watched {
    watcher: notify::RecommendedWatcher,
    dirs: HashSet<PathBuf>,
}

/// macOS: non-recursive kqueue vnode watches multiplexed on `SharedKqueueWatcher`
/// (zero dedicated `FSEvents` or `acpmux-git-watch` OS threads).
#[cfg(target_os = "macos")]
struct Watched {
    watch: Option<crate::agent_host::record_watch::DirWatch>,
    dirs: HashSet<PathBuf>,
    signal: WakeTx,
    fs_dirty: Arc<std::sync::atomic::AtomicBool>,
}

impl Hub {
    /// Watches the HEAD of each attached session's folder. Call once, inside
    /// the runtime (`start_harness_watch` does).
    pub(super) fn start_git_watch(self: &Arc<Self>) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            tracing::warn!("git watch: no async runtime");
            return;
        };
        let (signal, mut wakes) = wake_slot();
        *self.git_watch.signal.lock().unwrap_or_else(|p| p.into_inner()) = Some(signal.clone());
        #[cfg(target_os = "macos")]
        let fs_dirty = Arc::new(std::sync::atomic::AtomicBool::new(false));
        #[cfg(target_os = "macos")]
        let watched = Arc::new(StdMutex::new(Watched {
            watch: None,
            dirs: HashSet::new(),
            signal: signal.clone(),
            fs_dirty: fs_dirty.clone(),
        }));
        #[cfg(not(target_os = "macos"))]
        let (watched, rx) = {
            let (tx, rx) = std::sync::mpsc::channel();
            let watcher = match notify::recommended_watcher(move |event| {
                let _ = tx.send(event);
            }) {
                Ok(watcher) => watcher,
                Err(e) => {
                    tracing::warn!("git watch cannot start: {e}");
                    return;
                }
            };
            (Arc::new(StdMutex::new(Watched { watcher, dirs: HashSet::new() })), rx)
        };
        let hub = Arc::downgrade(self);
        let task = handle.spawn(async move {
            while wakes.recv().await.is_some() {
                // On macOS coalesce bursts of kqueue directory wakes inside this task (no OS
                // thread), while running immediate attach/detach wakes with zero artificial delay.
                #[cfg(target_os = "macos")]
                if fs_dirty.swap(false, Ordering::AcqRel) {
                    tokio::time::sleep(QUIET).await;
                    fs_dirty.store(false, Ordering::Release);
                }
                while wakes.try_recv().is_ok() {}
                let Some(hub) = hub.upgrade() else { break };
                let held = hub.held_sessions();
                let cwds: Vec<PathBuf> = held.iter().map(|(_, cwd)| cwd.clone()).collect();
                // A session with no branch kept yet (this daemon just started)
                // starts from the last one its log told.
                let unseeded: Vec<Option<String>> = {
                    let now = hub.git_watch.now.lock().unwrap_or_else(|p| p.into_inner());
                    held.iter()
                        .map(|(s, _)| (!now.contains_key(&s.id)).then(|| s.id.clone()))
                        .collect()
                };
                let watched = watched.clone();
                let reader = hub.clone();
                let Ok((read, told)) = tokio::task::spawn_blocking(move || {
                    let read = read_and_watch(&watched, cwds);
                    let told: Vec<_> = unseeded
                        .into_iter()
                        .map(|id| id.and_then(|id| reader.git_branch_told(&id)))
                        .collect();
                    (read, told)
                })
                .await
                else {
                    break;
                };
                for (((session, _), branch), told) in held.iter().zip(read).zip(told) {
                    hub.git_branch_read(session, told, branch);
                }
            }
        });
        *self.git_watch.task.lock().unwrap_or_else(|p| p.into_inner()) = Some(task);
        #[cfg(not(target_os = "macos"))]
        {
            let thread = std::thread::Builder::new()
                .name("acpmux-git-watch".into())
                .spawn(move || run(&rx, &signal));
            if let Err(e) = thread {
                tracing::warn!("git watch thread cannot start: {e}");
            }
        }
    }

    /// Wakes the git watch: a client attached or detached.
    pub(super) fn git_watch_wake(&self) {
        if let Some(signal) = &*self.git_watch.signal.lock().unwrap_or_else(|p| p.into_inner()) {
            wake(signal);
        }
    }

    /// The branch `m`'s folder has checked out now: the last read, else the
    /// one it started on.
    pub(super) fn git_branch_now(&self, m: &SessionMeta) -> Option<String> {
        let now = self.git_watch.now.lock().unwrap_or_else(|p| p.into_inner());
        now.get(&m.id).cloned().unwrap_or_else(|| m.git_branch.clone())
    }

    /// Whether the watch keeps a branch for session `id` (tests: a purged
    /// session's is dropped).
    #[doc(hidden)]
    pub fn git_branch_tracked(&self, id: &str) -> bool {
        self.git_watch.now.lock().unwrap_or_else(|p| p.into_inner()).contains_key(id)
    }

    /// The sessions some client holds, with their folders.
    fn held_sessions(&self) -> Vec<(Arc<Session>, PathBuf)> {
        let held: Vec<Arc<Session>> = {
            let sessions = self.sessions.lock().unwrap_or_else(|p| p.into_inner());
            sessions.values().filter(|s| s.attached.load(Ordering::SeqCst) > 0).cloned().collect()
        };
        held.into_iter()
            .map(|s| {
                let cwd = s.meta.lock().unwrap_or_else(|p| p.into_inner()).cwd.clone();
                (s, cwd)
            })
            .collect()
    }

    /// Forgets a purged session's branch.
    pub(super) fn git_branch_forget(&self, id: &str) {
        self.git_watch.now.lock().unwrap_or_else(|p| p.into_inner()).remove(id);
    }

    /// The startup history fold already reads open chats. Keep its last reported branch
    /// (or the initial branch when none was reported), including an explicit detached HEAD,
    /// so the first attach does not start another full history scan. A live read wins.
    pub(super) fn restore_git_branch(&self, session: &Session, branch: Option<String>) {
        let mut now = self.git_watch.now.lock().unwrap_or_else(|p| p.into_inner());
        if !session.purged.load(Ordering::SeqCst) {
            now.entry(session.id.clone()).or_insert(branch);
        }
    }

    /// The branch the last `git` record in session `id`'s log told, if any.
    /// Reads the log: call off the runtime.
    fn git_branch_told(&self, id: &str) -> Option<Option<String>> {
        let mut told = None;
        let _ = self.store.scan_kinds(id, &["git"], &mut |rec| {
            if rec.dir == "mux" {
                told = Some(rec.msg.get("gitBranch").and_then(Value::as_str).map(str::to_owned));
            }
            true
        });
        told
    }

    /// Keeps `branch`, read from `session`'s folder, and tells the watchers
    /// when it is not the branch they were last told: the one kept, else the
    /// one its log `told`, else the one it started on.
    fn git_branch_read(
        &self,
        session: &Session,
        told: Option<Option<String>>,
        branch: Option<String>,
    ) {
        let started = session.meta.lock().unwrap_or_else(|p| p.into_inner()).git_branch.clone();
        let before = {
            let mut now = self.git_watch.now.lock().unwrap_or_else(|p| p.into_inner());
            // Checked under the lock `git_branch_forget` takes after the
            // purge, so a read that raced it keeps nothing.
            if session.purged.load(Ordering::SeqCst) {
                return;
            }
            match now.insert(session.id.clone(), branch.clone()) {
                Some(kept) => kept,
                None => told.unwrap_or(started),
            }
        };
        if before != branch {
            self.append(session, "mux", "git", json!({"gitBranch": branch}));
        }
    }
}

/// The watch moved to the folders' HEADs, then each folder's branch: read
/// after the watch is in place, so a checkout between the two is not missed.
#[cfg(target_os = "macos")]
fn read_and_watch(watched: &StdMutex<Watched>, cwds: Vec<PathBuf>) -> Vec<Option<String>> {
    let wanted: HashSet<PathBuf> = cwds.iter().filter_map(|cwd| head_dir(cwd)).collect();
    {
        let mut watched = watched.lock().unwrap_or_else(|p| p.into_inner());
        if watched.dirs != wanted {
            watched.watch = None;
            watched.dirs.clear();
            if !wanted.is_empty() {
                let dirs: Vec<PathBuf> = wanted.iter().cloned().collect();
                let signal = watched.signal.clone();
                let fs_dirty = watched.fs_dirty.clone();
                let (watch, succeeded) =
                    crate::agent_host::record_watch::DirWatch::start_with_watched(
                        &dirs,
                        move || {
                            fs_dirty.store(true, Ordering::Release);
                            wake(&signal);
                            false
                        },
                    );
                watched.watch = watch;
                watched.dirs = succeeded;
            }
        }
    }
    cwds.iter().map(|cwd| GitState::read(cwd).branch).collect()
}

/// The watch moved to the folders' HEADs, then each folder's branch: read
/// after the watch is in place, so a checkout between the two is not missed.
#[cfg(not(target_os = "macos"))]
fn read_and_watch(watched: &StdMutex<Watched>, cwds: Vec<PathBuf>) -> Vec<Option<String>> {
    let wanted: HashSet<PathBuf> = cwds.iter().filter_map(|cwd| head_dir(cwd)).collect();
    {
        let mut watched = watched.lock().unwrap_or_else(|p| p.into_inner());
        let Watched { watcher, dirs } = &mut *watched;
        dirs.retain(|dir| {
            wanted.contains(dir) || {
                let _ = watcher.unwatch(dir);
                false
            }
        });
        for dir in wanted {
            if !dirs.contains(&dir)
                && watcher.watch(&dir, notify::RecursiveMode::NonRecursive).is_ok()
            {
                dirs.insert(dir);
            }
        }
    }
    cwds.iter().map(|cwd| GitState::read(cwd).branch).collect()
}

/// A change to a HEAD file (git renames `HEAD.lock` over it).
#[cfg(not(target_os = "macos"))]
fn is_head(path: &Path) -> bool {
    path.file_name().is_some_and(|name| name == "HEAD")
}

/// Ends when the watcher is dropped (the channel closes), or when the task
/// is gone (the runtime stopped or the hub dropped).
#[cfg(not(target_os = "macos"))]
fn run(rx: &std::sync::mpsc::Receiver<notify::Result<notify::Event>>, signal: &WakeTx) {
    let matters = |event: notify::Result<notify::Event>| match event {
        // A watcher error may have dropped events: read again.
        Err(_) => true,
        // Reads are not changes: the task's own read would signal again.
        Ok(event) if matches!(event.kind, notify::EventKind::Access(_)) => false,
        Ok(event) => event.need_rescan() || event.paths.iter().any(|p| is_head(p)),
    };
    while let Ok(first) = rx.recv() {
        let started = Instant::now();
        let mut changed = matters(first);
        let mut closed = false;
        loop {
            let left = MAX_BURST.saturating_sub(started.elapsed());
            if left.is_zero() {
                break;
            }
            match rx.recv_timeout(QUIET.min(left)) {
                Ok(event) => changed |= matters(event),
                Err(RecvTimeoutError::Timeout) => break,
                Err(RecvTimeoutError::Disconnected) => {
                    closed = true;
                    break;
                }
            }
        }
        // Only a signal: the read runs on the runtime, never here.
        if changed && !wake(signal) {
            return;
        }
        if closed {
            return;
        }
    }
}
