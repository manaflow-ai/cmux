//! Terminal hosts that no live session owns are ended after a grace (Leo
//! 2026-11-09: "well those need to get auto cleaned up...").
//!
//! A session owner adopts, recovers (cx-0tgl LC, `orphan_hosts.rs`) or ends
//! every host under its own record root at its start. A host under the root
//! of another session is seen by no one while that session never starts
//! again: a normal install's host has no orphan grace (cx-t2sqm D1), so it
//! kept its shell and PTY until reboot. On a Mac every build keeps its own
//! state root (`cmux/tags/<tag>/tui` or `cmux/builds/<key>/tui`), so the hosts of an old NIGHTLY or a
//! thrown-away DEV tag sit in roots no other owner read. This owner looks at
//! the other sessions' roots of its own state root and of its siblings
//! ([`state_roots`]) off its restore, on its own thread: a first pass a
//! while after it answers, then one every [`PASS_INTERVAL`].
//!
//! The kill rule. A host is ended only when both hold:
//! 1. no live daemon can own it: its session's guard (`session-locks/`, held
//!    by every owner from its registry open to its exit) is free, and this
//!    owner holds that guard while it ends the host, so the session cannot
//!    start and adopt it meanwhile (such a start fails as during a session
//!    reset, and the app's next ensure starts it). A root whose guard is
//!    held, missing, or cannot be named is never touched; a held one starts
//!    its hosts' times over;
//! 2. it has been seen that way for its grace, counted from the first
//!    sighting of it with its guard free, kept across restarts in this
//!    session's directory ([`STORE_FILE`]), so an owner in a restart loop
//!    still reaps. Each time is saved with what the session's last owner run
//!    left in its session directory (`session_owner_mark`): an owner run
//!    since then (one that adopted or used the host) starts the grace over.
//!    Each reaper counts only its own sightings. `cmux gc`
//!    (`process_census.rs`) reads them one way: its grace starts at the
//!    earliest sighting it ([`SIGHTINGS_FILE`] in a state root) or any reaper
//!    saved that still holds ([`Sightings`]), so gc never ends a host before a
//!    reaper would, and nothing gc or `cmux ps` saw shortens a reaper's grace.
//!
//! Graces: [`LIVE_SHELL_GRACE`] for a host whose shell still runs (the user's
//! work may be in it: a session that has not started for a day while this
//! one ran is taken as gone; its tab, if it comes back, starts a new shell),
//! [`ENDED_SHELL_GRACE`] for one whose shell already ended (a valid exit
//! sidecar of its own incarnation is written; nothing is lost but the PTY it
//! holds; an older incarnation's sidecar keeps the live-shell grace). Only a host
//! proven live is ended (a dead one holds nothing; an unclear one is never
//! ended). A root whose hosts are all dead loses its stale records once
//! they have been seen so for [`ENDED_SHELL_GRACE`]. Bounds: at most
//! [`MAX_ROOTS_PER_PASS`] roots with records, [`MAX_REAPS_PER_PASS`] ends and
//! [`MAX_REMOVALS_PER_PASS`] record removals per pass, roots in a stable
//! order from where the last pass stopped (kept in [`STORE_FILE`]); a pass
//! that reached a cap runs again after [`CATCH_UP_INTERVAL`]. A host whose
//! end failed waits [`PASS_INTERVAL`] before it is tried again, so failures
//! never hold the budget from the hosts and roots after it, and the times of
//! roots that are gone or empty leave the store before its cap applies.
//! Restore never reads these roots.
//!
//! Debug builds only (test seams): `CMUX_TUI_TEST_UNOWNED_HOST_GRACE_MS`
//! replaces both graces, `CMUX_TUI_TEST_UNOWNED_HOST_INTERVAL_MS` the first
//! delay and every interval.

use std::collections::BTreeMap;
use std::path::PathBuf;

use super::*;
use crate::workspace_registry::{SessionOwnerProbe, probe_session_owner};

/// How long a host with a live shell must have no owner before it ends.
pub const LIVE_SHELL_GRACE: Duration = Duration::from_secs(24 * 60 * 60);
/// How long a host whose shell already ended must have no owner.
pub const ENDED_SHELL_GRACE: Duration = Duration::from_secs(10 * 60);
/// The first pass waits this long after the owner answers (its start burst).
const FIRST_PASS_DELAY: Duration = Duration::from_secs(2 * 60);
/// Between passes.
const PASS_INTERVAL: Duration = Duration::from_secs(60 * 60);
/// After a pass that reached [`MAX_REAPS_PER_PASS`].
const CATCH_UP_INTERVAL: Duration = Duration::from_secs(60);
const MAX_ROOTS_PER_PASS: usize = 64;
const MAX_REAPS_PER_PASS: usize = 4;
/// Stale records of all-dead roots removed at most per pass.
const MAX_REMOVALS_PER_PASS: usize = 64;
/// First-seen times kept at most (the oldest go first past it).
const MAX_STORE_ENTRIES: usize = 4096;
/// In this session's directory: when each unowned host was first seen.
pub const STORE_FILE: &str = "unowned-terminal-hosts.json";
/// In a state root: when `cmux gc` (dry run or `--apply`) first saw each
/// unowned host (the same shape as [`STORE_FILE`]), under
/// [`SIGHTINGS_LOCK_FILE`]. `cmux ps` reads it and writes nothing; no reaper
/// reads it.
pub const SIGHTINGS_FILE: &str = "unowned-terminal-host-sightings.json";
const SIGHTINGS_LOCK_FILE: &str = "unowned-terminal-host-sightings.lock";
/// How long a sighting write waits for another's lock before it gives up
/// (a sighting not saved only starts the grace later).
const SIGHTINGS_LOCK_BUDGET: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Timing {
    live_grace: Duration,
    ended_grace: Duration,
    first_delay: Duration,
    interval: Duration,
    catch_up: Duration,
    retry_failed: Duration,
}

impl Timing {
    const STANDARD: Self = Self {
        live_grace: LIVE_SHELL_GRACE,
        ended_grace: ENDED_SHELL_GRACE,
        first_delay: FIRST_PASS_DELAY,
        interval: PASS_INTERVAL,
        catch_up: CATCH_UP_INTERVAL,
        retry_failed: PASS_INTERVAL,
    };

    /// The grace of a live host of an unowned root: shorter once its own
    /// shell ended. `cmux gc` (`process_census.rs`) applies the same rule.
    fn grace(&self, shell_ended: bool) -> Duration {
        if shell_ended { self.ended_grace } else { self.live_grace }
    }

    fn for_owner() -> Self {
        #[cfg(debug_assertions)]
        {
            let millis = |key: &str| {
                std::env::var(key)
                    .ok()
                    .and_then(|value| value.parse::<u64>().ok())
                    .map(Duration::from_millis)
            };
            let mut timing = Self::STANDARD;
            if let Some(grace) = millis("CMUX_TUI_TEST_UNOWNED_HOST_GRACE_MS") {
                timing.live_grace = grace;
                timing.ended_grace = grace;
            }
            if let Some(interval) = millis("CMUX_TUI_TEST_UNOWNED_HOST_INTERVAL_MS") {
                timing.first_delay = interval;
                timing.interval = interval;
                timing.catch_up = interval;
                timing.retry_failed = interval;
            }
            timing
        }
        #[cfg(not(debug_assertions))]
        Self::STANDARD
    }
}

/// The grace a live host of a root no live daemon owns must wait before it
/// is ended, by the reaper and by `cmux gc` alike (debug builds: the
/// reaper's test seam applies to both).
pub(super) fn unowned_host_grace(shell_ended: bool) -> Duration {
    Timing::for_owner().grace(shell_ended)
}

/// What one pass saw.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct PassReport {
    /// Other sessions' roots looked at.
    pub roots: usize,
    /// Of them, roots whose session a live daemon owns.
    pub owned_roots: usize,
    /// Live hosts of unowned roots still in their grace.
    pub in_grace: usize,
    pub reaped: usize,
    /// Stale records of roots whose hosts are all dead, removed.
    pub removed: usize,
    /// Ends that failed (each retried after [`PASS_INTERVAL`]).
    pub failed: usize,
    /// Due hosts whose end failed within [`PASS_INTERVAL`]: not tried yet.
    pub deferred: usize,
    /// The pass stopped at a cap with more left.
    pub capped: bool,
}

/// The reaper thread of one owner; [`UnownedHostReaper::stop`] ends it
/// between two hosts.
pub struct UnownedHostReaper {
    stop: Arc<(Mutex<bool>, Condvar)>,
}

impl UnownedHostReaper {
    pub fn stop(self) {
        let (stopped, changed) = &*self.stop;
        *stopped.lock().unwrap_or_else(PoisonError::into_inner) = true;
        changed.notify_all();
    }
}

impl Mux {
    /// Starts this owner's reaper of other sessions' unowned hosts; none for
    /// a session with no durable state.
    pub fn start_unowned_host_reaper(self: &Arc<Self>) -> Option<UnownedHostReaper> {
        let own_root = self
            .surface_options
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .terminal_host_root
            .clone()?;
        let store = self.session_state_directory()?.join(STORE_FILE);
        let timing = Timing::for_owner();
        let stop = Arc::new((Mutex::new(false), Condvar::new()));
        let thread_stop = stop.clone();
        std::thread::Builder::new()
            .name("unowned-host-reap".into())
            .spawn(move || {
                let stopped = || *thread_stop.0.lock().unwrap_or_else(PoisonError::into_inner);
                let wait = |timeout: Duration| {
                    let (flag, changed) = &*thread_stop;
                    let guard = flag.lock().unwrap_or_else(PoisonError::into_inner);
                    let (guard, _) = changed
                        .wait_timeout_while(guard, timeout, |stopped| !*stopped)
                        .unwrap_or_else(PoisonError::into_inner);
                    !*guard
                };
                let mut next = timing.first_delay;
                while wait(next) {
                    let report = reap_pass(&own_root, &store, now_ms(), timing, &stopped);
                    if report.reaped > 0 || report.failed > 0 || report.removed > 0 {
                        eprintln!(
                            "cmux-tui: ended {} terminal hosts no live session owns ({} failed, \
                             {} failed earlier, {} stale records removed, {} in their grace, {} \
                             of {} other session roots owned)",
                            report.reaped,
                            report.failed,
                            report.deferred,
                            report.removed,
                            report.in_grace,
                            report.owned_roots,
                            report.roots
                        );
                    }
                    next = if report.capped { timing.catch_up } else { timing.interval };
                }
            })
            .ok()?;
        Some(UnownedHostReaper { stop })
    }
}

/// The state roots this owner looks in, sorted: its own, and on the app's
/// per-build layout every build's (`<Application Support>/cmux-next/tags/<tag>/tui`
/// for a build with kept names, `cmux-next/builds/<key>/tui` for any other bundled
/// build: CmuxNextCompat `BuildIdentity.daemonStateDirectory`; `cmux/...` before
/// cmux NEXT had its own folder, both looked in) and the shared root
/// of the builds before cx-6so.41 (`<Application Support>/cmux-tui/sessions`,
/// the platform default `workspace_state_dir`). Each build's owner keeps one
/// of these; a build that is never launched again leaves its hosts in it.
/// Elsewhere (Linux, Windows, a standalone cmux-tui) a state root has no
/// such siblings and only the own one is looked in.
pub(super) fn state_roots(own_state_root: &Path) -> Vec<PathBuf> {
    fn name(path: Option<&Path>) -> Option<&str> {
        path.and_then(Path::file_name).and_then(|name| name.to_str())
    }
    let tag_dir = own_state_root.parent();
    let tags = tag_dir.and_then(Path::parent);
    let base = if name(Some(own_state_root)) == Some("tui")
        && matches!(name(tags), Some("tags" | "builds"))
        && matches!(name(tags.and_then(Path::parent)), Some("cmux" | "cmux-next"))
    {
        tags.and_then(Path::parent).and_then(Path::parent)
    } else if name(Some(own_state_root)) == Some("sessions") && name(tag_dir) == Some("cmux-tui") {
        tag_dir.and_then(Path::parent)
    } else {
        None
    };
    let mut roots = vec![own_state_root.to_path_buf()];
    if let Some(base) = base {
        for (app, builds) in
            [("cmux", "tags"), ("cmux", "builds"), ("cmux-next", "tags"), ("cmux-next", "builds")]
        {
            roots.extend(
                std::fs::read_dir(base.join(app).join(builds))
                    .into_iter()
                    .flatten()
                    .flatten()
                    .map(|entry| entry.path().join("tui"))
                    .filter(|root| root.is_dir()),
            );
        }
        let shared = base.join("cmux-tui").join("sessions");
        if shared.is_dir() {
            roots.push(shared);
        }
    }
    roots.sort();
    roots.dedup();
    roots
}

/// The record roots of the sessions of `state_root` other than `own_root`,
/// each with its session's guard file stem when it can be named, sorted.
pub(super) fn session_roots(state_root: &Path, own_root: &Path) -> Vec<(PathBuf, Option<String>)> {
    #[cfg(unix)]
    let components = crate::workspace_registry::session_guard_components(state_root);
    let mut roots = std::fs::read_dir(state_root)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            if path == own_root || !path.is_dir() {
                return None;
            }
            let name = entry.file_name().into_string().ok()?;
            // Unix: `terminal-hosts-<session hash>`; the guard is
            // `<readable session>-<same hash>`.
            #[cfg(unix)]
            let component = {
                let hash = name.strip_prefix("terminal-hosts-")?;
                let suffix = format!("-{hash}");
                components.iter().find(|component| component.ends_with(&suffix)).cloned()
            };
            // Windows: `<session>.terminal-hosts`.
            #[cfg(not(unix))]
            let component = Some(crate::workspace_registry::session_guard_component(
                name.strip_suffix(".terminal-hosts")?,
            ));
            Some((path, component))
        })
        .collect::<Vec<_>>();
    roots.sort();
    roots
}

/// Every record root of another session this owner looks at, in a stable
/// order: (state root, record root, guard file stem).
fn other_session_roots(own_root: &Path) -> Vec<(PathBuf, PathBuf, Option<String>)> {
    let Some(own_state_root) = own_root.parent() else { return Vec::new() };
    let mut roots = state_roots(own_state_root)
        .into_iter()
        .flat_map(|state_root| {
            session_roots(&state_root, own_root)
                .into_iter()
                .map(move |(root, component)| (state_root.clone(), root, component))
        })
        .collect::<Vec<_>>();
    roots.sort_by(|left, right| left.1.cmp(&right.1));
    roots
}

/// When a pass first saw a host (or a dead record) with no owner, and what
/// its session's last owner run had left then
/// ([`crate::workspace_registry::session_owner_mark`]).
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct Seen {
    first_seen_ms: u64,
    owner_mark: String,
    /// When ending it last failed: it waits [`PASS_INTERVAL`] before it is
    /// tried again, so hosts that cannot be ended never take every pass's
    /// budget from the hosts and roots after them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    failed_ms: Option<u64>,
}

/// Whether the host's exit sidecar is valid and records the end of this
/// record's own shell. Startup keeps the sidecars of older incarnations
/// (`terminal_adoption.rs`), and a replacement launch leaves them in
/// place, so any other sidecar says nothing about the shell running now.
pub(super) fn current_shell_ended(
    record_path: &Path,
    record: &crate::terminal_host_runtime::TerminalHostRecord,
) -> bool {
    matches!(
        crate::terminal_host_runtime::terminal_host_exit_record(record_path),
        Ok(Some((_, exit)))
            if exit.terminal_id == record.terminal_id && exit.incarnation == record.incarnation
    )
}

/// The record root a store key names (`<record root>|<id>|<incarnation>`).
fn key_root(key: &str) -> Option<&str> {
    key.rsplitn(3, '|').nth(2)
}

/// The store key of one host: `<record root>|<terminal id>|<incarnation>`.
pub(super) fn sighting_key(record_root: &Path, terminal_id: &str, incarnation: &str) -> String {
    format!("{}|{terminal_id}|{incarnation}", record_root.display())
}

/// Every saved first sighting of unowned hosts under some state roots: each
/// reaper's ([`STORE_FILE`] in each session directory) and gc's
/// ([`SIGHTINGS_FILE`] in each state root), as `cmux ps` and `cmux gc` read
/// them. Reapers never read it: each keeps its own clock.
#[derive(Debug, Default)]
pub(super) struct Sightings {
    stores: Vec<Store>,
}

impl Sightings {
    pub(super) fn load(state_roots: &[PathBuf]) -> Self {
        let mut stores = Vec::new();
        for state_root in state_roots {
            let census = state_root.join(SIGHTINGS_FILE);
            if census.is_file() {
                stores.push(load_store(&census));
            }
            for entry in std::fs::read_dir(state_root).into_iter().flatten().flatten() {
                let store = entry.path().join(STORE_FILE);
                if entry.file_type().is_ok_and(|kind| kind.is_dir()) && store.is_file() {
                    stores.push(load_store(&store));
                }
            }
        }
        Self { stores }
    }

    /// The earliest saved first sighting of `key` that still holds: saved
    /// with this `owner_mark` (no owner ran since) and not after `now_ms`.
    pub(super) fn first_seen(&self, key: &str, owner_mark: &str, now_ms: u64) -> Option<u64> {
        self.stores
            .iter()
            .filter_map(|store| store.hosts.get(key))
            .filter(|seen| seen.owner_mark == owner_mark && seen.first_seen_ms <= now_ms)
            .map(|seen| seen.first_seen_ms)
            .min()
    }
}

/// What one gc saw of one record root, for [`record_sightings`].
pub(super) struct RootSighting {
    pub(super) record_root: PathBuf,
    /// Its guard was free: its live hosts' keys, with the owner mark. Empty
    /// (its guard held or missing, or no live host) drops its sightings.
    pub(super) live: Vec<String>,
    pub(super) owner_mark: String,
}

/// Saves what a gc saw in `state_root`'s [`SIGHTINGS_FILE`], under its
/// lock: a live host of a free root keeps its first sighting (a new one,
/// or one saved with another owner mark, is seen at `now_ms`); every other
/// host of a root it saw leaves, as do the hosts of roots that are gone.
pub(super) fn record_sightings(
    state_root: &Path,
    roots: &[RootSighting],
    now_ms: u64,
) -> anyhow::Result<()> {
    use cmux_file_lock::{FileLock, Kind};
    let lock_path = state_root.join(SIGHTINGS_LOCK_FILE);
    let mut options = std::fs::OpenOptions::new();
    options.create(true).read(true).write(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    let file = options.open(&lock_path)?;
    let _lock = FileLock::take_within(
        file,
        Kind::Exclusive,
        SIGHTINGS_LOCK_BUDGET,
        Duration::from_millis(10),
    )
    .map_err(std::io::Error::from)?;
    let path = state_root.join(SIGHTINGS_FILE);
    let previous = load_store(&path);
    let mut store = previous.clone();
    store.hosts.retain(|key, _| key_root(key).is_some_and(|root| Path::new(root).is_dir()));
    for root in roots {
        let prefix = format!("{}|", root.record_root.display());
        store.hosts.retain(|key, seen| {
            !key.starts_with(&prefix)
                || (root.live.contains(key)
                    && seen.owner_mark == root.owner_mark
                    && seen.first_seen_ms <= now_ms)
        });
        for key in &root.live {
            store.hosts.entry(key.clone()).or_insert_with(|| Seen {
                first_seen_ms: now_ms,
                owner_mark: root.owner_mark.clone(),
                failed_ms: None,
            });
        }
    }
    if store != previous {
        save_store(&path, &store)?;
    }
    Ok(())
}

/// What the reaper keeps across passes and restarts ([`STORE_FILE`]).
#[derive(Debug, Default, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct Store {
    /// The last record root a pass finished: the next pass starts after it.
    #[serde(default)]
    cursor: Option<PathBuf>,
    /// By `<record root>|<terminal id>|<incarnation>`.
    #[serde(default)]
    hosts: BTreeMap<String, Seen>,
}

fn load_store(path: &Path) -> Store {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Store>(&bytes).ok())
        .unwrap_or_default()
}

/// Writes `store` to `path` through a temporary file and a rename.
fn save_store(path: &Path, store: &Store) -> std::io::Result<()> {
    let mut store = store.clone();
    while store.hosts.len() > MAX_STORE_ENTRIES {
        let Some(newest) = store
            .hosts
            .iter()
            .max_by_key(|(_, seen)| seen.first_seen_ms)
            .map(|(key, _)| key.clone())
        else {
            break;
        };
        store.hosts.remove(&newest);
    }
    let bytes = serde_json::to_vec(&store)?;
    let temporary = path.with_extension("json.tmp");
    std::fs::write(&temporary, bytes)?;
    std::fs::rename(&temporary, path).inspect_err(|_| {
        let _ = std::fs::remove_file(&temporary);
    })
}

/// How a pass left one record root.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Visit {
    /// No records: not counted against [`MAX_ROOTS_PER_PASS`].
    Empty,
    /// Looked at in full.
    Done,
    /// A cap stopped it part way: the next pass starts at it again.
    Unfinished,
}

/// Visits `roots` (sorted) in order from the first after `cursor`, wrapping
/// around, at most [`MAX_ROOTS_PER_PASS`] roots with records. Returns the new
/// cursor (the last root finished) and whether a cap or a stop ended the pass
/// with roots left.
fn walk_roots<T>(
    roots: &[T],
    path: impl Fn(&T) -> &Path,
    cursor: Option<&Path>,
    stopped: &dyn Fn() -> bool,
    mut visit: impl FnMut(&T) -> Visit,
) -> (Option<PathBuf>, bool) {
    let start = cursor.map_or(0, |cursor| roots.partition_point(|root| path(root) <= cursor));
    let mut cursor = cursor.map(Path::to_path_buf);
    let mut counted = 0;
    let (before, after) = roots.split_at_checked(start).unwrap_or((roots, &[]));
    for root in after.iter().chain(before) {
        if stopped() {
            return (cursor, true);
        }
        if counted == MAX_ROOTS_PER_PASS {
            return (cursor, true);
        }
        match visit(root) {
            Visit::Empty => {}
            Visit::Done => counted += 1,
            Visit::Unfinished => return (cursor, true),
        }
        cursor = Some(path(root).to_path_buf());
    }
    (cursor, false)
}

/// Drops the entries of roots not in `visited` whose root no longer holds
/// their record. A root whose listing fails keeps its entries.
fn prune_unvisited_entries(hosts: &HostOps<'_>, store: &mut Store, visited: &HashSet<String>) {
    let mut held = HashMap::<String, Option<HashSet<String>>>::new();
    store.hosts.retain(|key, _| {
        let Some(root) = key_root(key) else { return false };
        if visited.contains(root) {
            return true;
        }
        let records = held.entry(root.to_string()).or_insert_with(|| {
            (hosts.load)(Path::new(root)).ok().map(|records| {
                records
                    .iter()
                    .map(|(_, record)| {
                        format!("{root}|{}|{}", record.terminal_id, record.incarnation)
                    })
                    .collect()
            })
        });
        records.as_ref().is_none_or(|records| records.contains(key))
    });
}

type LoadedRecords =
    anyhow::Result<Vec<(PathBuf, crate::terminal_host_runtime::TerminalHostRecord)>>;

/// How a pass reads and ends hosts: the real record files and host
/// processes, or a test's.
struct HostOps<'a> {
    load: &'a dyn Fn(&Path) -> LoadedRecords,
    liveness: &'a dyn Fn(
        &Path,
        &crate::terminal_host_runtime::TerminalHostRecord,
    ) -> TerminalHostLiveness,
    /// Run under the session guard's coordinator: it must not wait on the
    /// host (see [`request_terminal_host_end`]).
    end: &'a dyn Fn(&crate::terminal_host_runtime::TerminalHostRecord, &Path) -> HostEnd,
    remove: &'a dyn Fn(&Path, &crate::terminal_host_runtime::TerminalHostRecord) -> bool,
}

fn remove_stale_record(
    record_path: &Path,
    record: &crate::terminal_host_runtime::TerminalHostRecord,
) -> bool {
    matches!(
        crate::terminal_host_runtime::remove_stale_terminal_host_record(record_path, record),
        Ok(true)
    )
}

impl HostOps<'static> {
    const REAL: Self = Self {
        load: &crate::terminal_host_runtime::load_terminal_host_records,
        liveness: &terminal_host_record_liveness,
        end: &request_terminal_host_end,
        remove: &remove_stale_record,
    };
}

/// One pass over the other sessions' record roots ([`other_session_roots`]),
/// starting after the root the last pass finished.
fn reap_pass(
    own_root: &Path,
    store_path: &Path,
    now_ms: u64,
    timing: Timing,
    stopped: &dyn Fn() -> bool,
) -> PassReport {
    reap_pass_with(&HostOps::REAL, own_root, store_path, now_ms, timing, stopped)
}

fn reap_pass_with(
    hosts: &HostOps<'_>,
    own_root: &Path,
    store_path: &Path,
    now_ms: u64,
    timing: Timing,
    stopped: &dyn Fn() -> bool,
) -> PassReport {
    let mut report = PassReport::default();
    let previous = load_store(store_path);
    let mut store = previous.clone();
    let roots = other_session_roots(own_root);
    // Times of roots that are gone leave before the store's cap can drop
    // the times of hosts seen since.
    let present =
        roots.iter().map(|(_, root, _)| root.display().to_string()).collect::<HashSet<_>>();
    store.hosts.retain(|key, _| key_root(key).is_some_and(|root| present.contains(root)));
    let mut removed = 0;
    let mut visited = HashSet::new();
    let (cursor, capped) = walk_roots(
        &roots,
        |(_, root, _)| root.as_path(),
        previous.cursor.as_deref(),
        stopped,
        |(state_root, root, component)| {
            // Reached this pass, listed or not: a root whose listing failed
            // keeps its entries, and the prune below never lists it again.
            visited.insert(root.display().to_string());
            let Ok(records) = (hosts.load)(root) else {
                return Visit::Done;
            };
            let prefix = format!("{}|", root.display());
            store.hosts.retain(|key, _| !key.starts_with(&prefix));
            if records.is_empty() {
                return Visit::Empty;
            }
            report.roots += 1;
            // Only while this root's own session guard is held here: no owner
            // of it runs, and none can start and adopt its hosts until the
            // lease drops at the end of this root. A root whose guard is held,
            // missing or cannot be named is never touched.
            let Some(component) = component else {
                report.owned_roots += 1;
                return Visit::Done;
            };
            let lease = match probe_session_owner(state_root, component) {
                SessionOwnerProbe::Unowned(lease) => lease,
                SessionOwnerProbe::Owned | SessionOwnerProbe::NoGuard => {
                    report.owned_roots += 1;
                    return Visit::Done;
                }
            };
            // An owner run since a time was saved (it adopted or used the
            // hosts) starts every grace of this root over.
            let owner_mark = crate::workspace_registry::session_owner_mark(state_root, component);
            let mut visit = Visit::Done;
            let mut dead = Vec::new();
            let mut all_dead = true;
            let mut guard_lost = false;
            for (record_path, record) in records {
                let key = format!("{prefix}{}|{}", record.terminal_id, record.incarnation);
                // A wall clock set back only restarts the count. Only this
                // reaper's own sighting counts: `cmux gc` reads the reapers'
                // times, never the other way around.
                let saved = previous
                    .hosts
                    .get(&key)
                    .filter(|seen| seen.owner_mark == owner_mark && seen.first_seen_ms <= now_ms);
                let first_seen = saved.map_or(now_ms, |seen| seen.first_seen_ms);
                let failed_ms =
                    saved.and_then(|seen| seen.failed_ms).filter(|failed| *failed <= now_ms);
                let seen =
                    Seen { first_seen_ms: first_seen, owner_mark: owner_mark.clone(), failed_ms };
                let unowned_for = Duration::from_millis(now_ms - first_seen);
                match (hosts.liveness)(&record_path, &record) {
                    TerminalHostLiveness::Dead => {
                        dead.push((record_path, record, key, seen, unowned_for));
                        continue;
                    }
                    TerminalHostLiveness::Indeterminate => {
                        all_dead = false;
                        continue;
                    }
                    TerminalHostLiveness::Live => all_dead = false,
                }
                let grace = timing.grace(current_shell_ended(&record_path, &record));
                if unowned_for < grace {
                    report.in_grace += 1;
                    store.hosts.insert(key, seen);
                    continue;
                }
                if failed_ms.is_some_and(|failed| {
                    Duration::from_millis(now_ms - failed) < timing.retry_failed
                }) {
                    report.deferred += 1;
                    store.hosts.insert(key, seen);
                    continue;
                }
                if report.reaped + report.failed >= MAX_REAPS_PER_PASS || stopped() {
                    visit = Visit::Unfinished;
                    store.hosts.insert(key, seen);
                    continue;
                }
                // The end is decided and asked for under the guard's
                // coordinator, right after the check that the guard still
                // names this lease's file: no daemon can make a new guard
                // and own the session in between. The wait for the host's
                // exit comes after the coordinator is released. A guard
                // deleted and made again since it was taken stops this root.
                let requested = if guard_lost {
                    None
                } else {
                    lease.while_guarding(|| (hosts.end)(&record, &record_path))
                };
                let Some(requested) = requested else {
                    guard_lost = true;
                    store.hosts.insert(key, seen);
                    continue;
                };
                let ended = match requested {
                    HostEnd::Done(ended) => ended,
                    HostEnd::Requested(wait) => wait(),
                };
                if ended {
                    eprintln!(
                        "cmux-tui: ended terminal host {} of another session ({}): no live \
                         session owned it for {} s",
                        record.terminal_id,
                        root.display(),
                        unowned_for.as_secs()
                    );
                    report.reaped += 1;
                } else {
                    report.failed += 1;
                    store.hosts.insert(key, Seen { failed_ms: Some(now_ms), ..seen });
                }
            }
            // A root whose hosts are all dead holds only stale records: each
            // is removed (its record, live marker and endpoint, as the owner's
            // own cleanup does) once seen so for the ended-shell grace. A root
            // with a live or unclear host keeps its dead records for that
            // session's next start.
            for (record_path, record, key, seen, unowned_for) in dead {
                if !all_dead || unowned_for < timing.ended_grace {
                    store.hosts.insert(key, seen);
                    continue;
                }
                if removed == MAX_REMOVALS_PER_PASS {
                    visit = Visit::Unfinished;
                    store.hosts.insert(key, seen);
                    continue;
                }
                let gone = if guard_lost {
                    None
                } else {
                    lease.while_guarding(|| (hosts.remove)(&record_path, &record))
                };
                match gone {
                    Some(true) => removed += 1,
                    Some(false) => {
                        store.hosts.insert(key, seen);
                    }
                    None => {
                        guard_lost = true;
                        store.hosts.insert(key, seen);
                    }
                }
            }
            visit
        },
    );
    // Past the cap, the saved roots this pass did not reach (after the root
    // cap) drop the entries of hosts they no longer hold, so a root that went
    // empty never keeps the times of hosts seen since from the store.
    if store.hosts.len() > MAX_STORE_ENTRIES {
        prune_unvisited_entries(hosts, &mut store, &visited);
    }
    report.removed = removed;
    report.capped = capped;
    store.cursor = cursor;
    if store != previous
        && let Err(error) = save_store(store_path, &store)
    {
        eprintln!(
            "cmux-tui: could not save the unowned terminal host times ({}): {error}",
            store_path.display()
        );
    }
    report
}

#[cfg(all(test, unix))]
#[path = "unowned_hosts_tests.rs"]
mod tests;
