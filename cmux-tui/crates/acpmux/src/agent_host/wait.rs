//! Bounded waits on agent hosts. A wait on a running host's answer has a
//! deadline (injected by tests through the `_within` variants) and fails
//! with [`HostTimeout`]. A host's start has none: it ends on the host's
//! answer or its exit (`link::spawn`, P-AUSTIN B10). Every host's death is
//! watched by one shared thread that probes each host's lock without blocking
//! ([`run_watcher`]): the daemon holds one thread however many hosts it waits
//! on, and once every waiter for a host times out or drops, the watcher drops
//! its probe and lock file descriptor and exits when no watched hosts remain.

use super::*;
use crate::no_panic::LockExt;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex as StdMutex, OnceLock};
use std::time::Duration;

/// How long a host may take to answer a translator query.
pub const QUERY_BUDGET: Duration = crate::rpc::ANSWER_WAIT;

/// A wait on an agent host ran past its deadline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostTimeout {
    /// What the daemon waited for.
    pub what: &'static str,
    pub after: Duration,
}

impl std::fmt::Display for HostTimeout {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "agent host {} did not finish within {:?}", self.what, self.after)
    }
}

impl std::error::Error for HostTimeout {}

/// `fut`, or [`HostTimeout`] once `after` passed on tokio's clock.
pub async fn within<T>(
    what: &'static str,
    after: Duration,
    fut: impl std::future::Future<Output = T>,
) -> Result<T, HostTimeout> {
    within_on(&*crate::clock::TokioClock::new(), what, after, fut).await
}

/// [`within`] on an injected clock (`crate::clock`): tests drive the
/// deadline with a `ManualClock` instead of waiting for it.
pub async fn within_on<T>(
    clock: &dyn crate::clock::Clock,
    what: &'static str,
    after: Duration,
    fut: impl std::future::Future<Output = T>,
) -> Result<T, HostTimeout> {
    // A budget past the clock's range has no deadline (as tokio's timeout).
    let Some(at) = clock.now().checked_add(after) else { return Ok(fut.await) };
    let deadline = clock.sleep_until(at);
    tokio::select! {
        // The work first: a result ready together with the deadline wins.
        biased;
        value = fut => Ok(value),
        () = deadline => Err(HostTimeout { what, after }),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Watch {
    Waiting,
    Dead,
    /// The lock could not be taken for another reason: no proof either way.
    Failed,
}

struct DeathWatch {
    state: StdMutex<Watch>,
    changed: Condvar,
    /// The same end for async waiters ([`dead`]).
    ended: tokio::sync::watch::Sender<Watch>,
    /// Live callers awaiting this watch; incremented under `watches()` and decremented on
    /// [`WatchGuard`] drop so abandoned probes and FDs are reaped promptly.
    waiters: AtomicUsize,
}

/// Keeps a [`DeathWatch`] registered while a caller awaits it; dropping the last guard wakes the
/// shared watcher to reap the probe, close its lock fd, and exit the thread if no watches remain.
struct WatchGuard {
    watch: Arc<DeathWatch>,
}

impl Drop for WatchGuard {
    fn drop(&mut self) {
        if self.watch.waiters.fetch_sub(1, Ordering::AcqRel) == 1 {
            // Coordinate with `run_watcher` via `probes` so `notify_one()` cannot fire between
            // its `waiters` check and `wait_timeout`.
            let watcher = watcher();
            let _probes = watcher.probes.lock_or_recover();
            watcher.added.notify_one();
        }
    }
}

fn watches() -> &'static StdMutex<HashMap<PathBuf, Arc<DeathWatch>>> {
    static WATCHES: OnceLock<StdMutex<HashMap<PathBuf, Arc<DeathWatch>>>> = OnceLock::new();
    WATCHES.get_or_init(Default::default)
}

/// Death watches running now (one per host incarnation being waited on).
pub fn death_watches() -> usize {
    watches().lock_or_recover().len()
}

/// The one watch on a live lock file; None when the file is gone (the host
/// is dead). Every watch is checked by one shared thread ([`run_watcher`]),
/// which probes each lock without blocking: the daemon holds one thread for
/// all hosts it waits on, not one blocked in `flock` per host.
fn watch(path: &Path) -> Option<WatchGuard> {
    let mut map = watches().lock_or_recover();
    if let Some(w) = map.get(path) {
        // Increment while holding `watches()` so `reap_if_abandoned` cannot drop `w` concurrently.
        w.waiters.fetch_add(1, Ordering::AcqRel);
        return Some(WatchGuard { watch: w.clone() });
    }
    let file = std::fs::OpenOptions::new().read(true).write(true).open(path).ok()?;
    let w = Arc::new(DeathWatch {
        state: StdMutex::new(Watch::Waiting),
        changed: Condvar::new(),
        ended: tokio::sync::watch::channel(Watch::Waiting).0,
        waiters: AtomicUsize::new(1),
    });
    map.insert(path.to_owned(), w.clone());
    drop(map);
    let watcher = watcher();
    let mut probes = watcher.probes.lock_or_recover();
    probes.push(Probe {
        path: path.to_owned(),
        file,
        watch: w.clone(),
        since: std::time::Instant::now(),
    });
    let start = !watcher.running_flag.load(Ordering::Acquire);
    if start {
        watcher.running_set(true);
    }
    drop(probes);
    watcher.added.notify_one();
    if start {
        let spawned =
            std::thread::Builder::new().name("acpmux-host-deaths".into()).spawn(run_watcher);
        if spawned.is_err() {
            watcher.running_set(false);
            // No thread: end every probe as no proof, as a failed lock did before.
            let ended: Vec<Probe> = std::mem::take(&mut *watcher.probes.lock_or_recover());
            for probe in ended {
                finish(probe, Watch::Failed);
            }
            return Some(WatchGuard { watch: w });
        }
    }
    Some(WatchGuard { watch: w })
}

/// A host lock the shared watcher checks.
struct Probe {
    path: PathBuf,
    file: std::fs::File,
    watch: Arc<DeathWatch>,
    since: std::time::Instant,
}

struct Watcher {
    probes: StdMutex<Vec<Probe>>,
    added: Condvar,
    /// Whether the watcher thread runs; read and set under `probes`.
    running_flag: AtomicBool,
}

impl Watcher {
    fn running_set(&self, on: bool) {
        self.running_flag.store(on, Ordering::Release);
    }
}

fn watcher() -> &'static Watcher {
    static WATCHER: OnceLock<Watcher> = OnceLock::new();
    WATCHER.get_or_init(|| Watcher {
        probes: StdMutex::new(Vec::new()),
        added: Condvar::new(),
        running_flag: AtomicBool::new(false),
    })
}

/// A probe younger than this is checked every [`FAST_EVERY`]: a wait mostly follows a stop the
/// daemon just sent, so the death comes soon. Older ones every [`SLOW_EVERY`].
const FAST_FOR: Duration = Duration::from_secs(3);
const FAST_EVERY: Duration = Duration::from_millis(20);
const SLOW_EVERY: Duration = Duration::from_millis(250);

/// The one watcher thread: each round takes a non-blocking lock on every watched host lock, ends
/// the watches whose host died, and sleeps until the next round or a new watch. It ends when no
/// watch is left; the next watch starts it again.
fn run_watcher() {
    let watcher = watcher();
    let mut probes = watcher.probes.lock_or_recover();
    loop {
        let mut i = 0;
        while let Some(probe) = probes.get(i) {
            if reap_if_abandoned(probe) {
                drop(probes.swap_remove(i));
                continue;
            }
            let status = probe_once(&probe.file);
            match status {
                Watch::Waiting => i = i.saturating_add(1),
                end => finish(probes.swap_remove(i), end),
            }
        }
        if probes.is_empty() {
            watcher.running_set(false);
            return;
        }
        let now = std::time::Instant::now();
        let every = if probes.iter().any(|p| now.duration_since(p.since) < FAST_FOR) {
            FAST_EVERY
        } else {
            SLOW_EVERY
        };
        probes = watcher
            .added
            .wait_timeout(probes, every)
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .0;
    }
}

/// Removes `probe` from `watches()` if no waiter holds a [`WatchGuard`] for it. Re-checks
/// `waiters` under `watches()` so a newly arriving caller in [`watch`] can never observe a
/// removed watch.
fn reap_if_abandoned(probe: &Probe) -> bool {
    if probe.watch.waiters.load(Ordering::Acquire) != 0 {
        return false;
    }
    let mut map = watches().lock_or_recover();
    if probe.watch.waiters.load(Ordering::Acquire) != 0 {
        return false;
    }
    if map.get(&probe.path).is_some_and(|cur| Arc::ptr_eq(cur, &probe.watch)) {
        map.remove(&probe.path);
    }
    true
}

/// Ends one watch with `end` and wakes its waiters.
fn finish(probe: Probe, end: Watch) {
    {
        let mut map = watches().lock_or_recover();
        if map.get(&probe.path).is_some_and(|cur| Arc::ptr_eq(cur, &probe.watch)) {
            map.remove(&probe.path);
        }
    }
    drop(probe.file);
    *probe.watch.state.lock_or_recover() = end;
    probe.watch.changed.notify_all();
    probe.watch.ended.send_replace(end);
}

/// One non-blocking check of the host's lock on `file`: free is dead, held is still waiting.
/// [`cmux_file_lock::FileLock::held_elsewhere`] unlocks what it took before it returns, so a
/// liveness probe never sees this check's lock held.
#[cfg(unix)]
fn probe_once(file: &std::fs::File) -> Watch {
    match cmux_file_lock::FileLock::held_elsewhere(file, cmux_file_lock::Kind::Exclusive) {
        Ok(true) => Watch::Waiting,
        Ok(false) => Watch::Dead,
        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => Watch::Waiting,
        Err(_) => Watch::Failed,
    }
}
/// Windows port: `LockFileEx` there (a later landing); no watch can prove a
/// death yet.
#[cfg(not(unix))]
fn probe_once(_file: &std::fs::File) -> Watch {
    Watch::Failed
}

/// Whether this incarnation's host is dead within `budget`. Blocks up to
/// `budget`: call it off the async runtime (or use [`wait_dead_async`]).
pub fn wait_dead_within(dir: &Path, session_id: &str, start_nonce: &str, budget: Duration) -> bool {
    let Some(guard) = watch(&live_path(dir, session_id, start_nonce)) else { return true };
    let state = guard.watch.state.lock_or_recover();
    let (state, _) = guard
        .watch
        .changed
        .wait_timeout_while(state, budget, |s| *s == Watch::Waiting)
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let dead = *state == Watch::Dead;
    drop(state);
    drop(guard);
    dead
}

/// Resolves once this incarnation's host is dead (true) or its watch failed
/// (false). It has no deadline and holds no runtime thread: race it with one
/// ([`within_on`]). Dropping the future releases its probe if no other caller waits.
pub async fn dead(dir: &Path, session_id: &str, start_nonce: &str) -> bool {
    let Some(guard) = watch(&live_path(dir, session_id, start_nonce)) else { return true };
    let mut ended = guard.watch.ended.subscribe();
    let end = match ended.wait_for(|s| *s != Watch::Waiting).await {
        Ok(end) => *end,
        Err(_) => Watch::Failed,
    };
    drop(guard);
    end == Watch::Dead
}

/// [`wait_dead_within`] on the async runtime: it awaits the shared watch, holding no blocking
/// thread while it waits.
pub async fn wait_dead_async(
    dir: PathBuf,
    session_id: String,
    start_nonce: String,
    budget: Duration,
) -> bool {
    within("death", budget, dead(&dir, &session_id, &start_nonce)).await.unwrap_or(false)
}

/// Whether host `record` is dead now, without waiting: its live lock is in one of its lock
/// directories ([`live_lock_dirs`]) and no process holds it. A claim reads this before it serves
/// a pooled host, because the link's own end (`ChildAgent::is_alive`) comes only once the
/// daemon's reader sees the closed socket, which can be after a session asked for the host.
pub fn host_dead_now(record: &HostRecord) -> bool {
    dead_now_in(&live_lock_dirs(record), &record.session_id, &record.start_nonce)
}

/// [`host_dead_now`] over explicit directories (tests pass a temporary one). The first lock
/// file found decides: held is alive, free is dead. No lock file in any directory is no proof
/// either way (a pooled lock moves between directories when a session takes it): false.
#[cfg(unix)]
fn dead_now_in(dirs: &[PathBuf], session_id: &str, start_nonce: &str) -> bool {
    for dir in dirs {
        let path = live_path(dir, session_id, start_nonce);
        let Ok(file) = crate::home_fs::OpenOptions::new().read(true).write(true).open(&path) else {
            continue;
        };
        // Never leaves this probe's lock held (`held_elsewhere` unlocks before it returns).
        return !cmux_file_lock::FileLock::held_elsewhere(&file, cmux_file_lock::Kind::Exclusive)
            .unwrap_or(true);
    }
    false
}
/// Windows port: no lock probe yet (as [`take_death_lock`]); the link's end decides.
#[cfg(not(unix))]
fn dead_now_in(_dirs: &[PathBuf], _session_id: &str, _start_nonce: &str) -> bool {
    false
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod shared_watcher_tests {
    use super::*;

    /// Sixty live hosts waited on at once hold one watcher thread, not sixty blocked in `flock`,
    /// and each death is still seen.
    #[test]
    fn sixty_watched_hosts_share_one_thread_and_each_death_is_seen() {
        let dir = tempfile::tempdir().unwrap();
        let hosts: Vec<std::fs::File> = (0..60)
            .map(|i| {
                let f =
                    std::fs::File::create(live_path(dir.path(), &format!("w{i}"), "n")).unwrap();
                f.lock().unwrap();
                f
            })
            .collect();
        let before = threads_named("acpmux-host-dea");
        for i in 0..60 {
            assert!(!wait_dead_within(dir.path(), &format!("w{i}"), "n", Duration::from_millis(1)));
        }
        assert!(threads_named("acpmux-host-dea") <= before.max(1), "one shared watcher thread");
        for (i, host) in hosts.into_iter().enumerate() {
            host.unlock().unwrap();
            drop(host);
            assert!(
                wait_dead_within(dir.path(), &format!("w{i}"), "n", Duration::from_secs(5)),
                "host {i}'s death is seen"
            );
        }
    }

    /// Timed-out and cancelled watches must not stay pinned in the shared watcher polling `flock`
    /// at 4 Hz forever: once the last waiter drops, the probe and lock fd are reaped and the
    /// watcher thread exits, while a second concurrent waiter on the same host keeps it alive.
    #[tokio::test]
    async fn abandoned_watches_reap_probes_and_preserve_remaining_waiters() {
        let dir = tempfile::tempdir().unwrap();
        let path = live_path(dir.path(), "reap-live", "n1");
        let host = std::fs::File::create(&path).unwrap();
        host.lock().unwrap();

        // Two concurrent waiters on the same live host: cancelling one keeps the watch alive for
        // the other.
        let dir_owned = dir.path().to_path_buf();
        let waiter = tokio::spawn(async move { dead(&dir_owned, "reap-live", "n1").await });
        // Give the spawned task a moment to register its watch.
        let reg_deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while !watches().lock_or_recover().contains_key(&path) {
            assert!(tokio::time::Instant::now() < reg_deadline, "waiter must register watch");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(
            !wait_dead_async(
                dir.path().to_path_buf(),
                "reap-live".into(),
                "n1".into(),
                Duration::from_millis(20),
            )
            .await
        );
        assert!(
            watches().lock_or_recover().contains_key(&path),
            "remaining waiter must keep the shared watch registered"
        );

        // Once the remaining waiter is cancelled, the probe is reaped promptly even while the
        // host lock stays held.
        waiter.abort();
        let _ = waiter.await;
        let reap_deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while watches().lock_or_recover().contains_key(&path) {
            assert!(
                tokio::time::Instant::now() < reap_deadline,
                "abandoned watch must be reaped once last waiter drops"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            !watcher().probes.lock_or_recover().iter().any(|p| p.path == path),
            "abandoned probe and its lock fd must be dropped from watcher"
        );

        // Re-watching the same host after reaping still detects its death cleanly.
        host.unlock().unwrap();
        drop(host);
        assert!(
            wait_dead_async(
                dir.path().to_path_buf(),
                "reap-live".into(),
                "n1".into(),
                Duration::from_secs(5),
            )
            .await,
            "host death must still be detected after prior watch was reaped"
        );
    }

    /// Threads of this process whose name starts with `prefix` (Linux `/proc`; elsewhere 0).
    fn threads_named(prefix: &str) -> usize {
        let Ok(dir) = std::fs::read_dir("/proc/self/task") else { return 0 };
        dir.filter_map(Result::ok)
            .filter_map(|t| std::fs::read_to_string(t.path().join("comm")).ok())
            .filter(|name| name.starts_with(prefix))
            .count()
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod dead_now_tests {
    use super::*;
    use std::os::fd::AsRawFd;

    #[test]
    fn a_held_lock_is_alive_a_free_one_is_dead_and_none_is_no_proof() {
        let dir = tempfile::tempdir().unwrap();
        let dirs = vec![dir.path().join("pool"), dir.path().to_path_buf()];
        assert!(!dead_now_in(&dirs, "s1", "n1"), "no lock file is no proof");
        let host = std::fs::File::create(live_path(dir.path(), "s1", "n1")).unwrap();
        // SAFETY: an exclusive lock on the descriptor this test owns, as a host takes its own.
        assert_eq!(unsafe { libc::flock(host.as_raw_fd(), libc::LOCK_EX) }, 0);
        assert!(!dead_now_in(&dirs, "s1", "n1"), "a held lock is a live host");
        assert!(!dead_now_in(&dirs, "s1", "n1"), "a probe leaves a held lock held");
        // The host lets go with an explicit unlock, not only by closing its descriptor: a test
        // on another thread that starts a process copies every open descriptor into the child
        // until its exec closes them, and a close here then left that copy holding the lock.
        // SAFETY: same descriptor.
        assert_eq!(unsafe { libc::flock(host.as_raw_fd(), libc::LOCK_UN) }, 0);
        drop(host);
        assert!(dead_now_in(&dirs, "s1", "n1"), "a free lock is a dead host");
        assert!(dead_now_in(&dirs, "s1", "n1"), "a probe releases what it took");
    }
}
