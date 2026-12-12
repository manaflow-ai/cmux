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
//! state of every attached session and moves the watch to their folders. An
//! attach or a detach reads only the sessions it newly holds: one already held
//! has its HEAD watched, and its folder's walk up to `.git` is kept, so a
//! client opening chat after chat no longer reads every held chat's git state
//! again each time (3.4% of the daemon's CPU with 25 live chats). A
//! session whose branch differs from the last one acpmux saw gets a `git`
//! record, which watchers hear as `_acpmux/session_changed` kind `git`. An
//! attach or a detach signals too, so the watch follows the chats clients
//! hold, and a checkout made while none held a chat shows on its next attach.
//! A new daemon compares a session's first read with the last `git` record in
//! its log, so a restart tells nothing the log already told; a purge forgets
//! the session.

use super::*;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::mpsc::RecvTimeoutError;
use std::time::Instant;

use notify::Watcher as _;

use super::harness_watch::{MAX_BURST, QUIET, WakeTx, wake, wake_slot};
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
struct Watched {
    watcher: notify::RecommendedWatcher,
    dirs: HashSet<PathBuf>,
    /// Each held session's folder and its HEAD's folder at the read that
    /// started holding it, by session id.
    heads: HashMap<String, (PathBuf, Option<PathBuf>)>,
}

impl Hub {
    /// Watches the HEAD of each attached session's folder. Call once, inside
    /// the runtime (`start_harness_watch` does).
    pub(super) fn start_git_watch(self: &Arc<Self>) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            tracing::warn!("git watch: no async runtime");
            return;
        };
        let (tx, rx) = std::sync::mpsc::channel();
        // Set by the watch's thread before it signals: a HEAD changed (or the
        // watcher may have dropped events), so every held chat reads again.
        let head_changed = Arc::new(AtomicBool::new(false));
        let watcher = match notify::recommended_watcher(move |event| {
            let _ = tx.send(event);
        }) {
            Ok(watcher) => watcher,
            Err(e) => {
                tracing::warn!("git watch cannot start: {e}");
                return;
            }
        };
        let watched = Arc::new(StdMutex::new(Watched {
            watcher,
            dirs: HashSet::new(),
            heads: HashMap::new(),
        }));
        let (signal, mut wakes) = wake_slot();
        *self.git_watch.signal.lock().unwrap_or_else(|p| p.into_inner()) = Some(signal.clone());
        let hub = Arc::downgrade(self);
        let changed = head_changed.clone();
        let task = handle.spawn(async move {
            while wakes.recv().await.is_some() {
                while wakes.try_recv().is_ok() {}
                let Some(hub) = hub.upgrade() else { break };
                let all = changed.swap(false, Ordering::SeqCst);
                let held = hub.held_sessions();
                let cwds: Vec<(String, PathBuf)> =
                    held.iter().map(|(s, cwd)| (s.id.clone(), cwd.clone())).collect();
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
                    let read = read_and_watch(&watched, &cwds, all);
                    let told: Vec<_> = unseeded
                        .into_iter()
                        .zip(&read)
                        .map(|(id, read)| {
                            id.filter(|_| read.is_some()).and_then(|id| reader.git_branch_told(&id))
                        })
                        .collect();
                    (read, told)
                })
                .await
                else {
                    break;
                };
                for (((session, _), branch), told) in held.iter().zip(read).zip(told) {
                    if let Some(branch) = branch {
                        hub.git_branch_read(session, told, branch);
                    }
                }
            }
        });
        *self.git_watch.task.lock().unwrap_or_else(|p| p.into_inner()) = Some(task);
        let thread = std::thread::Builder::new()
            .name("acpmux-git-watch".into())
            .spawn(move || run(&rx, &signal, &head_changed));
        if let Err(e) = thread {
            tracing::warn!("git watch thread cannot start: {e}");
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

/// The watch moved to the held folders' HEADs, then the branch of each folder
/// `held` newly holds (or of each one, `all`): read after the watch is in
/// place, so a checkout between the two is not missed. `None` for a session
/// held before and read then: its HEAD is watched, and a change to it reads
/// every one again (`all`).
fn read_and_watch(
    watched: &StdMutex<Watched>,
    held: &[(String, PathBuf)],
    all: bool,
) -> Vec<Option<Option<String>>> {
    let mut fresh = vec![false; held.len()];
    {
        let mut watched = watched.lock().unwrap_or_else(|p| p.into_inner());
        let Watched { watcher, dirs, heads } = &mut *watched;
        let mut kept = HashMap::with_capacity(held.len());
        for ((id, cwd), fresh) in held.iter().zip(&mut fresh) {
            let head = match heads.remove(id) {
                // A folder outside a repository has no HEAD to watch: read it
                // each time, so a `git init` there shows at the next attach.
                Some((was, head)) if !all && was == *cwd && head.is_some() => head,
                _ => {
                    *fresh = true;
                    head_dir(cwd)
                }
            };
            kept.insert(id.clone(), (cwd.clone(), head));
        }
        *heads = kept;
        let wanted: HashSet<PathBuf> =
            heads.values().filter_map(|(_, head)| head.clone()).collect();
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
    held.iter()
        .zip(fresh)
        .map(|((_, cwd), fresh)| fresh.then(|| GitState::read(cwd).branch))
        .collect()
}

/// A change to a HEAD file (git renames `HEAD.lock` over it).
fn is_head(path: &Path) -> bool {
    path.file_name().is_some_and(|name| name == "HEAD")
}

/// Ends when the watcher is dropped (the channel closes), or when the task
/// is gone (the runtime stopped or the hub dropped).
fn run(
    rx: &std::sync::mpsc::Receiver<notify::Result<notify::Event>>,
    signal: &WakeTx,
    head_changed: &AtomicBool,
) {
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
        if changed {
            head_changed.store(true, Ordering::SeqCst);
            if !wake(signal) {
                return;
            }
        }
        if closed {
            return;
        }
    }
}
