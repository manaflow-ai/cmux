//! Part of `Hub`; see `hub/mod.rs`. Which chats have an agent host that may still run, kept in
//! memory for the reads that build a row (`residency.rs` `residency_of`).
//!
//! Why: a row's `residency` asks whether the chat's host runs. The answer came from the host
//! records on disk (`hosts.rs` `read_host_records`: one directory listing, then one file read,
//! one parse and one lock probe per host), read again by the first row built each second, under
//! one mutex every other row build waited on. With about 200 chats at work under one daemon a
//! 10 s sample had 455 of 906 `delivery::deliver` samples in that read: 97 reading, 358 waiting
//! for the lock (Aziz, 2026-12-06). A row build is on the path of every delivered event, so it
//! must cost the same beside 2 hosts as beside 200, and read no file.
//!
//! So the set is read off the row path and a row build only loads a pointer ([`HostView::live`]).
//!
//! # When the set is read again
//!
//! Never on a timer, never by a row. The records change only when a host starts or ends, and the
//! daemon is at every such point itself. It says so ([`Hub::hosts_changed`]) and the set is read
//! again on a blocking thread:
//!
//! - a host started for a chat (`hosted_spawn.rs` `start_hosted`), or a pooled host was promoted
//!   into the hosts directory (`pool` `adopt_pooled`);
//! - a chat's agent ended or was let go: its exit (`Inbound::Exited`), a detach, a close, a cold
//!   start given up;
//! - a host's link closed while its agent was not known to have ended (`Inbound::LinkBroken`: the
//!   host was killed, or another owner took it);
//! - the daemon removed a host's record (`agent_host::remove_artifacts`) or ended a host it never
//!   adopted (`end_unadopted_host`);
//! - a chat's status crossed between "a harness is up" and "none is" (`write_status`): every
//!   start and stop does, so one of the points above that a later change forgets is still seen;
//! - the start's adoption pass ended (`adopt_agent_hosts`).
//!
//! A daemon that takes over after a restart reads the records once as it loads the store
//! ([`HostView::seed`]), before any row is built.
//!
//! # A host that is still ending
//!
//! A host tells its daemon of its agent's exit before it removes its own record and lets go of
//! its lock, so the read that follows that word can still find the host alive. And a host this
//! daemon holds no link to (one it could not adopt) ends with no word at all. For both, the point
//! names the chat ([`Hub::hosts_changed`] `ending`): while that chat's host is still found alive,
//! its death is awaited on the lock it holds for its life (`agent_host::dead`, the one thread
//! that already watches every awaited host), and the set is read again when it dies. So a dead
//! host is shown as running only until its lock drops, as before, and never until a next event.
//!
//! # What a failed read means
//!
//! Records that cannot be read prove no host gone: the last set is kept, as the read it replaces
//! kept it.

use super::*;
use std::sync::atomic::AtomicBool;

/// One read of the host records, as the view keeps it.
pub(super) struct HostEvidence {
    /// Sessions whose agent host may still run (a live or unproven record).
    pub(super) live: HashSet<String>,
    /// Of those, each host whose lock was found held, with the nonce that names its lock.
    pub(super) held: HashMap<String, String>,
    /// The directory the records and locks are in.
    pub(super) dir: std::path::PathBuf,
}

type Reader = Arc<dyn Fn() -> Option<HostEvidence> + Send + Sync>;

pub(crate) struct HostView {
    /// What a row reads: swapped whole by a read, never locked.
    live: arc_swap::ArcSwap<HashSet<String>>,
    /// Reads the records (tests point it at a folder of their own).
    reader: StdMutex<Reader>,
    /// Changes said so far, and the last one a read has covered.
    wanted: AtomicU64,
    applied: tokio::sync::watch::Sender<u64>,
    /// Wakes the task that reads ([`HostView::run`]).
    wake: tokio::sync::Notify,
    running: AtomicBool,
    /// Chats whose host's death is awaited while it is still found alive.
    ending: StdMutex<HashSet<String>>,
    /// How often the records were read: the tests' count of work.
    loads: AtomicU64,
}

impl Default for HostView {
    fn default() -> Self {
        Self {
            live: arc_swap::ArcSwap::from_pointee(HashSet::new()),
            reader: StdMutex::new(Arc::new(|| {
                Hub::read_host_evidence(&crate::agent_host::hosts_dir())
            })),
            wanted: AtomicU64::new(0),
            applied: tokio::sync::watch::channel(0).0,
            wake: tokio::sync::Notify::new(),
            running: AtomicBool::new(false),
            ending: Default::default(),
            loads: AtomicU64::new(0),
        }
    }
}

impl HostView {
    /// The chats whose host may run, as the last read found them. No lock, no file.
    pub(super) fn live(&self) -> Arc<HashSet<String>> {
        self.live.load_full()
    }

    /// The start's own read of the records (`load_from_store`), or a test's set.
    pub(super) fn seed(&self, live: HashSet<String>) {
        self.live.store(Arc::new(live));
    }

    /// One chat's host found alive by a read made for it alone (`session_meta`).
    pub(super) fn add(&self, id: &str) {
        self.live.rcu(|live| {
            let mut live = HashSet::clone(live);
            live.insert(id.to_owned());
            live
        });
    }

    fn reader(&self) -> Reader {
        self.reader.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Reads the records and keeps what they say. A failed read keeps the last set. Blocking.
    fn read(&self) -> Option<HostEvidence> {
        self.loads.fetch_add(1, Ordering::SeqCst);
        let read = (self.reader())()?;
        self.live.store(Arc::new(read.live.clone()));
        // A chat whose host is gone has no death left to wait for.
        self.ending.lock().unwrap_or_else(|e| e.into_inner()).retain(|id| read.live.contains(id));
        Some(read)
    }

    /// The records changed, or may have (module docs). `ending`: a chat whose host is ending or
    /// may have died. `spawn` starts the task that reads; with no runtime to run it (a plain
    /// thread), the records are read here.
    fn changed(
        self: &Arc<Self>,
        ending: Option<&str>,
        spawn: impl FnOnce(std::pin::Pin<Box<dyn Future<Output = ()> + Send>>),
    ) {
        if let Some(id) = ending {
            self.ending.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_owned());
        }
        let want = self.wanted.fetch_add(1, Ordering::SeqCst) + 1;
        if tokio::runtime::Handle::try_current().is_err() {
            self.read();
            self.applied.send_if_modified(|applied| {
                let newer = *applied < want;
                *applied = (*applied).max(want);
                newer
            });
            return;
        }
        if !self.running.swap(true, Ordering::SeqCst) {
            let view = self.clone();
            spawn(Box::pin(async move { view.run().await }));
        }
        self.wake.notify_one();
    }

    /// The one task that reads the records: once per change said (changes said while a read runs
    /// share the next one), and once more when a host that was ending dies.
    async fn run(self: Arc<Self>) {
        use futures_util::StreamExt as _;
        let mut deaths = futures_util::stream::FuturesUnordered::new();
        // Hosts whose death was seen: never awaited again, so a lock that reads held to the
        // record read and free to the watch cannot turn this task into a loop.
        let mut seen: HashSet<(String, String)> = HashSet::new();
        loop {
            let want = self.wanted.load(Ordering::SeqCst);
            if *self.applied.borrow() < want {
                let view = self.clone();
                // bare blocking (daemon): one read of the host records per change, off the workers
                let read = tokio::task::spawn_blocking(move || view.read()).await.ok().flatten();
                if let Some(read) = read {
                    let ending = self.ending.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    deaths.clear();
                    for id in ending {
                        let Some(nonce) = read.held.get(&id).cloned() else { continue };
                        if seen.contains(&(id.clone(), nonce.clone())) {
                            continue;
                        }
                        let dir = read.dir.clone();
                        deaths.push(async move {
                            let dead = crate::agent_host::dead(&dir, &id, &nonce).await;
                            (id, nonce, dead)
                        });
                    }
                }
                self.applied.send_replace(want);
                continue;
            }
            tokio::select! {
                () = self.wake.notified() => {}
                Some((id, nonce, dead)) = deaths.next(), if !deaths.is_empty() => {
                    if dead {
                        seen.insert((id, nonce));
                        self.wanted.fetch_add(1, Ordering::SeqCst);
                    } else {
                        // The watch failed: no proof either way, and nothing more to wait for.
                        self.ending.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
                    }
                }
            }
        }
    }

    /// How often the records were read.
    #[cfg(test)]
    pub(crate) fn loads(&self) -> u64 {
        self.loads.load(Ordering::SeqCst)
    }

    /// Tests: read the records with `reader` from now on.
    #[cfg(test)]
    pub(super) fn set_reader(&self, reader: Reader) {
        *self.reader.lock().unwrap_or_else(|e| e.into_inner()) = reader;
    }

    /// Tests: the records read as `live` from now on, with no lock to follow.
    #[cfg(test)]
    pub(crate) fn read_as(&self, live: HashSet<String>) {
        self.set_reader(Arc::new(move || {
            Some(HostEvidence {
                live: live.clone(),
                held: HashMap::new(),
                dir: std::path::PathBuf::new(),
            })
        }));
    }

    /// Tests: resolves once a read covers every change said before this call.
    #[cfg(test)]
    pub(crate) async fn settled(&self) {
        let want = self.wanted.load(Ordering::SeqCst);
        let mut applied = self.applied.subscribe();
        let _ = applied.wait_for(|applied| *applied >= want).await;
    }

    /// Tests: resolves once the view no longer holds `id`, read again as hosts die.
    #[cfg(test)]
    pub(crate) async fn gone(&self, id: &str) {
        let mut applied = self.applied.subscribe();
        while self.live().contains(id) {
            if applied.changed().await.is_err() {
                return;
            }
        }
    }
}

impl Hub {
    /// The agent host records changed, or may have: the set a row reads is read again, off the
    /// row's path (module docs). `ending`: the chat whose host is ending or may have died.
    pub(crate) fn hosts_changed(&self, ending: Option<&str>) {
        self.store_load.hosts.changed(ending, |read| {
            // task-owner: the hub's one reader of the host records; it waits for the next change
            // and ends with the hub's scope.
            drop(self.scope.spawn_until_cancelled("host-view", read));
        });
    }

    /// The start's adoption pass ended: the records are read here, once, as the pass read them
    /// itself, and each host it left with no agent in this daemon (one it could not adopt, or
    /// whose hello it missed) is followed to its death, because such a host ends with no word to
    /// this daemon. An adopted host is not followed: its link says when it ends.
    pub(super) fn hosts_adopted(&self) {
        let Some(read) = self.store_load.hosts.read() else {
            self.hosts_changed(None);
            return;
        };
        for id in &read.live {
            let linked = self
                .session_get(id)
                .is_some_and(|s| s.child.try_lock().is_ok_and(|child| child.is_some()));
            if !linked {
                self.hosts_changed(Some(id));
            }
        }
    }

    /// Tests: the view of the host records.
    #[cfg(test)]
    pub(crate) fn host_view(&self) -> &Arc<HostView> {
        &self.store_load.hosts
    }

    /// Tests: read the host records in `dir` instead of this home's.
    #[cfg(test)]
    pub(crate) fn read_hosts_in(&self, dir: &std::path::Path) {
        let dir = dir.to_owned();
        self.store_load.hosts.set_reader(Arc::new(move || Self::read_host_evidence(&dir)));
    }
}

/// Tests: agent hosts that are records and held locks in a folder of the test's own, with no
/// process behind them. The lock is the test's own open file, as a host holds its own.
#[cfg(all(test, unix))]
pub(crate) struct FakeHosts {
    dir: tempfile::TempDir,
    locks: HashMap<String, std::fs::File>,
}

#[cfg(all(test, unix))]
impl FakeHosts {
    const NONCE: &'static str = "00ff";

    pub(crate) fn new() -> Self {
        let dir = tempfile::tempdir().expect("a temporary hosts folder");
        crate::agent_host::ensure_private_dir(dir.path()).expect("a private hosts folder");
        Self { dir, locks: HashMap::new() }
    }

    pub(crate) fn dir(&self) -> &std::path::Path {
        self.dir.path()
    }

    fn lock_path(&self, id: &str) -> std::path::PathBuf {
        self.dir.path().join(format!("{id}.{}.live", Self::NONCE))
    }

    /// A host starts for chat `id`: its lock is taken, then its record is written.
    pub(crate) fn start(&mut self, id: &str) {
        let lock = std::fs::File::create(self.lock_path(id)).expect("the host's lock file");
        lock.lock().expect("the host's lock");
        self.locks.insert(id.to_owned(), lock);
        let record = crate::agent_host::HostRecord {
            record_version: crate::agent_host::RECORD_VERSION,
            session_id: id.to_owned(),
            incarnation: format!("inc-{id}"),
            host_pid: std::process::id(),
            start_nonce: Self::NONCE.to_owned(),
            harness_pid: None,
            owner_token: "token".to_owned(),
            caller_token: None,
            protocol_min: crate::agent_host::PROTOCOL_MIN,
            protocol_max: crate::agent_host::PROTOCOL_MAX,
            host_build: "test".to_owned(),
            socket: crate::agent_host::socket_path(self.dir.path(), id),
            claude_translator: false,
            host_level: crate::agent_host::HOST_LEVEL,
            holder: None,
            local_chatgpt_expiry: None,
            local_kimi_expiry: None,
        };
        let path = crate::agent_host::record_path(self.dir.path(), id);
        crate::agent_host::write_record_atomic(&path, &record).expect("the host's record");
    }

    /// The host of `id` lets go of its lock and nothing else: killed, its record left behind.
    pub(crate) fn kill(&mut self, id: &str) {
        if let Some(lock) = self.locks.remove(id) {
            // An explicit unlock, not only a close: a process another test starts meanwhile
            // copies every open descriptor until its exec, and would keep the lock held.
            lock.unlock().expect("the host's lock is let go");
        }
    }

    /// The host of `id` ends as a host does (`agent_host::remove_own_artifacts`): its record
    /// goes first, its lock last.
    pub(crate) fn exit(&mut self, id: &str) {
        let _ = std::fs::remove_file(crate::agent_host::record_path(self.dir.path(), id));
        self.kill(id);
        let _ = std::fs::remove_file(self.lock_path(id));
    }
}

#[cfg(all(test, acpmux_tests_hub, unix))]
#[path = "host_view_tests.rs"]
mod tests;
