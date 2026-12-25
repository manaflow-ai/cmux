//! The machine's mirrors: full (never partial) bare clones under
//! `<root>/<tenant>/github.com/<owner>/<repo>.git`, filled under the caller's credentials and
//! served with `git upload-pack --stateless-rpc`.
//!
//! Every git this module runs reads no user or system config (`GIT_CONFIG_GLOBAL=/dev/null`,
//! `GIT_CONFIG_NOSYSTEM=1`): the machine's include would send the mirror's own fetch back
//! through this proxy, and a helper or askpass must never run here. The caller's
//! `Authorization` goes to git as `http.extraHeader` through `GIT_CONFIG_*` environment
//! variables, never on a command line another user could read.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use cmux_process::{Command, Stdio};

const SHORT_TIMEOUT: Duration = Duration::from_secs(60);
const REFSPECS: [&str; 2] = ["+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"];

/// Aggregate mirror cache byte cap; least-recently-used mirrors are evicted once exceeded (`0` disables).
pub const DEFAULT_CAP: u64 = 24 << 30;
/// Grace window after a mirror is served, filled, or kept during which LRU eviction will not remove it.
pub const DEFAULT_EVICT_GRACE: Duration = Duration::from_secs(10 * 60);
/// Environment variable overriding the default aggregate mirror byte cap (`0` disables).
pub const MAX_BYTES_ENV: &str = "CMUX_GIT_CACHE_MAX_BYTES";

/// Marker file touched on serve, fill, and keep so LRU eviction order survives restarts.
const LAST_USED: &str = "cmux-last-used";
/// Temporary sibling suffix used while atomically detaching an evicted mirror before recursive removal.
const EVICTING_SUFFIX: &str = ".evicting-";

static EVICT_SEQ: AtomicU64 = AtomicU64::new(1);

/// RAII guard marking a mirror as actively serving `git upload-pack` so LRU eviction skips it.
pub struct ServeGuard {
    dir: PathBuf,
    serving: Arc<Mutex<HashMap<PathBuf, usize>>>,
}

impl Drop for ServeGuard {
    fn drop(&mut self) {
        let mut map = self.serving.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(count) = map.get_mut(&self.dir) {
            if *count <= 1 {
                map.remove(&self.dir);
            } else {
                *count -= 1;
            }
        }
    }
}

#[derive(Clone)]
struct Evictor {
    root: PathBuf,
    locks: Arc<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>>,
    keeps: Arc<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>>,
    fills: Arc<Mutex<HashMap<PathBuf, Fill>>>,
    serving: Arc<Mutex<HashMap<PathBuf, usize>>>,
    evict_lock: Arc<Mutex<()>>,
    max_bytes: u64,
    evict_grace: Duration,
    evicted_mirrors: Arc<AtomicU64>,
    evicted_bytes: Arc<AtomicU64>,
}

pub struct Mirrors {
    root: PathBuf,
    locks: Arc<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>>,
    /// Held while one clone's pack is written into the mirror (`keep`).
    keeps: Arc<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>>,
    fills: Arc<Mutex<HashMap<PathBuf, Fill>>>,
    /// Active local `git upload-pack` serves per mirror (`ServeGuard`).
    serving: Arc<Mutex<HashMap<PathBuf, usize>>>,
    /// Serializes mirror LRU eviction sweeps.
    evict_lock: Arc<Mutex<()>>,
    /// Aggregate byte cap across all mirrors under `root` (`0` disables eviction).
    max_bytes: u64,
    /// Minimum idle duration before a mirror may be evicted.
    evict_grace: Duration,
    evicted_mirrors: Arc<AtomicU64>,
    evicted_bytes: Arc<AtomicU64>,
    /// Owns the background fills and repacks.
    scope: Arc<cmux_scope::Scope>,
    /// Asks GitHub how big a repository is before its first fill (`expected_fill_bytes`).
    http: Option<reqwest::Client>,
    /// Whether a first fill and all repacks wait for a quiet host (`quiet`, `Config::quiet_gate`).
    quiet_gate: bool,
}

fn safe_component(s: &str) -> String {
    let ok = !s.is_empty()
        && s.len() <= 100
        && !s.starts_with('.')
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b));
    if ok {
        s.to_owned()
    } else {
        crate::auth::caller_key(Some(s.as_bytes())).chars().take(32).collect()
    }
}

/// A git that reads no user or system config and never prompts. Its `Child` ends with its
/// handle (`cmux_process`).
pub fn git() -> Command {
    isolated(Command::new("git"))
}

/// `git` under `nice -n 19` (plus `ionice -c 2 -n 7` on Linux when present): background work yields
/// CPU and disk to clones and chats (`exec` chains, so a timeout's kill still reaches git).
fn low_priority_git() -> Command {
    isolated(crate::low_priority::command())
}

fn isolated(mut cmd: Command) -> Command {
    // Both upload-pack and repack launch pack-objects. Bound delta search even if the Mac
    // becomes busy after admission. Git passes -c to its children, including index-pack.
    if cfg!(target_os = "macos") {
        cmd.args(["-c", "pack.threads=2"]);
    }
    cmd.env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env_remove("GIT_ASKPASS")
        .env_remove("SSH_ASKPASS")
        .env_remove("GIT_CONFIG_PARAMETERS")
        .env_remove("GIT_TRACE")
        .env_remove("GIT_TRACE_CURL")
        .env_remove("GIT_TRACE_PACKET")
        .env_remove("GIT_CURL_VERBOSE")
        .stdin(Stdio::null());
    cmd
}

/// The caller's credentials for one git process, by environment only.
fn with_auth(cmd: &mut Command, authorization: Option<&[u8]>) {
    let mut pairs = vec![("credential.helper", String::new())];
    if let Some(value) = authorization.and_then(|v| std::str::from_utf8(v).ok()) {
        pairs.push(("http.extraHeader", format!("Authorization: {value}")));
    }
    cmd.env("GIT_CONFIG_COUNT", pairs.len().to_string());
    for (i, (key, value)) in pairs.into_iter().enumerate() {
        cmd.env(format!("GIT_CONFIG_KEY_{i}"), key).env(format!("GIT_CONFIG_VALUE_{i}"), value);
    }
}

/// What one finished git said.
pub struct Ran {
    pub success: bool,
    pub status: String,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

/// Runs `cmd` to its end on a blocking thread: `input` on its stdin, stdout and stderr read
/// beside it (so neither pipe can fill and stall it), killed past `limit`.
pub async fn run(cmd: Command, input: Option<Vec<u8>>, limit: Duration) -> Result<Ran, String> {
    run_watched(cmd, input, limit, None).await
}

/// What a watched git checks every `WATCH_EVERY`: `Some(why)` stops it.
type Watch = Box<dyn Fn() -> Option<String> + Send>;
const WATCH_EVERY: Duration = Duration::from_secs(2);

/// `run`, also killed as soon as `watch` answers why (the disk floor, `crate::room`).
async fn run_watched(
    mut cmd: Command,
    input: Option<Vec<u8>>,
    limit: Duration,
    watch: Option<Watch>,
) -> Result<Ran, String> {
    let blocking = tokio::task::spawn_blocking(move || -> Result<Ran, String> {
        if input.is_some() {
            cmd.stdin(Stdio::piped());
        }
        cmd.stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut child = cmd.spawn().map_err(|e| e.to_string())?;
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        std::thread::scope(|threads| {
            let writer = threads.spawn(move || {
                if let (Some(mut pipe), Some(bytes)) = (stdin, input) {
                    let _ = pipe.write_all(&bytes);
                }
            });
            let out = threads.spawn(move || drain(stdout));
            let err = threads.spawn(move || drain(stderr));
            let deadline = std::time::Instant::now() + limit;
            let mut stopped = None;
            let status = loop {
                let left = deadline.saturating_duration_since(std::time::Instant::now());
                let step = if watch.is_some() { left.min(WATCH_EVERY) } else { left };
                match child.wait_timeout(step) {
                    Ok(Some(status)) => break Some(status),
                    Ok(None) => {
                        stopped = watch.as_ref().and_then(|w| w());
                        if stopped.is_some() || left <= step {
                            stop_with_group(&mut child);
                            break None;
                        }
                    }
                    Err(_) => break None,
                }
            };
            let _ = writer.join();
            let stdout = out.join().unwrap_or_default();
            let stderr = err.join().unwrap_or_default();
            match status {
                Some(status) => Ok(Ran {
                    success: status.success(),
                    status: status.to_string(),
                    stdout,
                    stderr,
                }),
                None => Err(stopped.unwrap_or_else(|| "timed out".to_owned())),
            }
        })
    });
    blocking.await.map_err(|e| e.to_string())?
}

/// Kills a git and everything it started, then reaps it. `git fetch` runs `git-remote-https` and
/// `git index-pack` as children; SIGKILL to `git` alone left them running, and each wrote its
/// `objects/pack/tmp_pack_*` on after `clear_partial_writes` had already looked, so the file
/// stayed for good (fs-agent-lane-24, 2026-11-26: seven of them, 7.9 GB, in one mirror). The
/// group goes first, while the leader is unreaped and its group id still ours.
fn stop_with_group(child: &mut cmux_process::Child) {
    #[cfg(unix)]
    if child.leads_group()
        && let Ok(pid) = libc::pid_t::try_from(child.id())
        && pid > 0
    {
        // SAFETY: the group this unreaped child leads; the id cannot name another group yet.
        unsafe { libc::kill(-pid, libc::SIGKILL) };
    }
    let _ = child.kill();
    let _ = child.wait();
}

fn drain<R: Read>(pipe: Option<R>) -> Vec<u8> {
    let mut buf = Vec::new();
    if let Some(mut pipe) = pipe {
        let _ = pipe.read_to_end(&mut buf);
    }
    buf
}

async fn status_ok(cmd: Command, what: &str, limit: Duration) -> bool {
    status_ok_watched(cmd, what, limit, None).await
}

async fn status_ok_watched(
    cmd: Command,
    what: &str,
    limit: Duration,
    watch: Option<Watch>,
) -> bool {
    match run_watched(cmd, None, limit, watch).await {
        Ok(ran) if ran.success => true,
        Ok(ran) => {
            // git redacts credentials in its own messages; the header never appears in stderr.
            let err = String::from_utf8_lossy(&ran.stderr);
            eprintln!(
                "git-cache: {what}: {} {}",
                ran.status,
                err.trim().lines().last().unwrap_or("")
            );
            false
        }
        Err(e) => {
            eprintln!("git-cache: {what}: {e}");
            false
        }
    }
}

/// The disk floor as a watch on `dir`'s filesystem (`crate::room`).
fn floor_watch(dir: &Path) -> Watch {
    let dir = dir.to_owned();
    Box::new(move || (!crate::room::has_room(&dir)).then(|| crate::room::why_not(&dir)))
}

/// What a git stopped mid-write leaves in the mirror (`objects/pack/tmp_*`, `.tmp-*` packs of a
/// repack, `objects/incoming-*` quarantines, a cut fetch's `.keep`: `stale_fetch_keeps`): removed,
/// so a stopped write keeps no space.
fn clear_partial_writes(dir: &Path) {
    clear_partial_writes_older(dir, Duration::ZERO);
}

/// How long a partial write goes unwritten before it counts as left behind. Every writer of the
/// mirror touches its file while it runs, and none runs unwritten for this long (`FILL_TIMEOUT`
/// bounds a whole fill at 30 minutes).
pub const STALE_PARTIAL: Duration = Duration::from_secs(60 * 60);

/// `clear_partial_writes` for the entries not written for `older_than`: what a git killed
/// earlier, a crash or a restart left. Returns (entries, bytes) removed.
fn clear_partial_writes_older(dir: &Path, older_than: Duration) -> (u64, u64) {
    let mut removed = (0u64, 0u64);
    let now = SystemTime::now();
    let objects = dir.join("objects");
    for (at, prefixes) in
        [(objects.join("pack"), &["tmp_", ".tmp-"][..]), (objects.clone(), &["incoming-"][..])]
    {
        let Ok(entries) = std::fs::read_dir(&at) else { continue };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if !prefixes.iter().any(|p| name.starts_with(p)) {
                continue;
            }
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
            if !older_than.is_zero()
                && meta
                    .modified()
                    .ok()
                    .and_then(|m| now.duration_since(m).ok())
                    .is_none_or(|age| age < older_than)
            {
                continue;
            }
            let (ok, bytes) = if meta.is_dir() {
                let bytes = tree_bytes(&path);
                (std::fs::remove_dir_all(&path).is_ok(), bytes)
            } else {
                (std::fs::remove_file(&path).is_ok(), meta.len())
            };
            if ok {
                removed.0 = removed.0.saturating_add(1);
                removed.1 = removed.1.saturating_add(bytes);
            }
        }
    }
    // A cut fetch's lock: no bytes of its own, but while it stays git keeps the pack it locks
    // through every `repack -a -d`, so it counts as one entry and the pack's bytes.
    for keep in stale_fetch_keeps(dir) {
        let pack = keep.with_extension("pack");
        let bytes = std::fs::metadata(&pack).map(|m| m.len()).unwrap_or(0);
        if std::fs::remove_file(&keep).is_ok() {
            removed.0 = removed.0.saturating_add(1);
            removed.1 = removed.1.saturating_add(bytes);
        }
    }
    removed
}

#[path = "mirror_keep.rs"]
mod keep;
#[cfg(test)]
use keep::keep_is_stale;
use keep::{cut_fetch_keeps, has_persistent_keep, stale_fetch_keeps};

fn this_host() -> Option<String> {
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        // SAFETY: the buffer outlives the call and its length is passed with it.
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
        if rc != 0 {
            return None;
        }
        let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        std::str::from_utf8(buf.get(..end)?).ok().map(str::to_owned)
    }
    #[cfg(not(unix))]
    None
}

/// Whether `pid` names a process on this host; an id that cannot be asked about counts as alive.
fn process_alive(pid: u32) -> bool {
    #[cfg(unix)]
    {
        let Ok(pid) = libc::pid_t::try_from(pid) else { return true };
        if pid <= 0 {
            return true;
        }
        // SAFETY: signal 0 only asks whether the process exists; nothing is sent.
        if unsafe { libc::kill(pid, 0) } == 0 {
            return true;
        }
        std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
    }
    #[cfg(not(unix))]
    {
        let _ = pid;
        true
    }
}

fn tree_bytes(path: &Path) -> u64 {
    let Ok(entries) = std::fs::read_dir(path) else { return 0 };
    entries
        .flatten()
        .map(|e| match e.file_type() {
            Ok(t) if t.is_dir() => tree_bytes(&e.path()),
            Ok(_) => e.metadata().map(|m| m.len()).unwrap_or(0),
            Err(_) => 0,
        })
        .sum()
}

/// Every mirror under `root` (`<tenant>/github.com/<owner>/<repo>.git`) gives back the partial
/// writes nothing wrote for `STALE_PARTIAL`. The server runs it once at start, and a fill runs it
/// on its mirror first. Returns (entries, bytes) removed.
pub fn sweep_stale_partial_writes(root: &Path) -> (u64, u64) {
    let mut total = (0u64, 0u64);
    let level = |p: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(p)
            .map(|rd| {
                rd.flatten()
                    .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
                    .map(|e| e.path())
                    .collect()
            })
            .unwrap_or_default()
    };
    for tenant in level(root) {
        for owner in level(&tenant.join("github.com")) {
            for repo in level(&owner) {
                if evicting_dir_is_abandoned(&repo) {
                    let bytes = tree_bytes(&repo);
                    if std::fs::remove_dir_all(&repo).is_ok() {
                        total.0 += 1;
                        total.1 += bytes;
                    }
                    continue;
                }
                let (n, b) = clear_partial_writes_older(&repo, STALE_PARTIAL);
                total.0 += n;
                total.1 += b;
            }
        }
    }
    total
}

fn evicting_dir_is_abandoned(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|n| n.to_str()) else { return false };
    let Some((_, rest)) = name.split_once(EVICTING_SUFFIX) else { return false };
    let pid = rest.split('-').next().and_then(|p| p.parse::<u32>().ok());
    pid.is_some_and(|p| !process_alive(p))
}

fn mirror_dirs(root: &Path) -> Vec<PathBuf> {
    let level = |p: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(p)
            .map(|rd| {
                rd.flatten()
                    .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
                    .map(|e| e.path())
                    .collect()
            })
            .unwrap_or_default()
    };
    let mut out = Vec::new();
    for tenant in level(root) {
        for owner in level(&tenant.join("github.com")) {
            for repo in level(&owner) {
                let is_mirror = repo
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.ends_with(".git") && !n.contains(EVICTING_SUFFIX));
                if is_mirror {
                    out.push(repo);
                }
            }
        }
    }
    out
}

fn lock_in(
    map: &Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>,
    dir: &Path,
) -> Arc<tokio::sync::Mutex<()>> {
    let mut guard = map.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    guard.entry(dir.to_owned()).or_default().clone()
}

impl Evictor {
    fn is_busy(&self, dir: &Path) -> bool {
        let serving = self.serving.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if serving.get(dir).copied().unwrap_or(0) > 0 {
            return true;
        }
        drop(serving);
        let fills = self.fills.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        fills.get(dir).is_some_and(|f| f.running)
    }

    fn evict_over_cap(&self, keep: Option<&Path>) -> (u64, u64) {
        if self.max_bytes == 0 {
            return (0, 0);
        }
        let Ok(_sweep) = self.evict_lock.try_lock() else {
            return (0, 0);
        };
        let mut entries: Vec<(SystemTime, u64, PathBuf)> = mirror_dirs(&self.root)
            .into_iter()
            .map(|path| (Mirrors::last_used(&path), tree_bytes(&path), path))
            .collect();
        let mut total: u64 = entries.iter().map(|e| e.1).sum();
        if total <= self.max_bytes {
            return (0, 0);
        }
        entries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.2.cmp(&b.2)));
        let now = SystemTime::now();
        let mut evicted_count = 0u64;
        let mut evicted_bytes = 0u64;
        for (used, bytes, path) in entries {
            if total <= self.max_bytes {
                break;
            }
            if keep.is_some_and(|k| k == path.as_path()) {
                continue;
            }
            let idle = now.duration_since(used).unwrap_or(Duration::ZERO);
            if idle < self.evict_grace {
                continue;
            }
            if self.is_busy(&path) {
                continue;
            }
            let lock = lock_in(&self.locks, &path);
            let Ok(held_lock) = lock.try_lock() else {
                continue;
            };
            let keep_lock = lock_in(&self.keeps, &path);
            let Ok(held_keep) = keep_lock.try_lock() else {
                continue;
            };
            // Re-check liveness and recency while holding both locks to close any race.
            if self.is_busy(&path) {
                continue;
            }
            let fresh_used = Mirrors::last_used(&path);
            let fresh_idle = SystemTime::now().duration_since(fresh_used).unwrap_or(Duration::ZERO);
            if fresh_idle < self.evict_grace {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let seq = EVICT_SEQ.fetch_add(1, Ordering::Relaxed);
            let staging =
                path.with_file_name(format!("{name}{EVICTING_SUFFIX}{}-{seq}", std::process::id()));
            if std::fs::rename(&path, &staging).is_err() {
                continue;
            }
            drop(held_keep);
            drop(held_lock);
            let _ = std::fs::remove_dir_all(&staging);
            total = total.saturating_sub(bytes);
            evicted_count += 1;
            evicted_bytes = evicted_bytes.saturating_add(bytes);
            eprintln!(
                "git-cache: evicted mirror {} ({} MiB, idle {} s; cache {} MiB / {} MiB cap)",
                path.display(),
                bytes >> 20,
                fresh_idle.as_secs(),
                total >> 20,
                self.max_bytes >> 20,
            );
        }
        if evicted_count > 0 {
            self.evicted_mirrors.fetch_add(evicted_count, Ordering::Relaxed);
            self.evicted_bytes.fetch_add(evicted_bytes, Ordering::Relaxed);
        }
        (evicted_count, evicted_bytes)
    }
}

/// How a watched fetch ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fetched {
    Done,
    /// It failed or timed out with the disk above the floor.
    Failed,
    /// The disk floor refused or stopped it.
    NoRoom,
}

/// After a fetch that did not finish: whether the floor ended it, read before its partial pack is
/// cleared, then the partial writes cleared. Read after the clear, the space the stopped pack held
/// is free again and the floor's stop read as room: `fill_later` then started the same whole
/// download on the next miss, every ~15 min, for good (fs-agent-lane-24, 2026-11-27: a 12 GiB
/// `tmp_pack` of manaflow-ai/cmux written, stopped at the floor and cleared, again and again).
fn after_stop(dir: &Path, has_room: impl Fn(&Path) -> bool) -> Fetched {
    let room = has_room(dir);
    clear_partial_writes(dir);
    if room { Fetched::Failed } else { Fetched::NoRoom }
}

/// How long a mirror the floor stopped waits before another fill is tried: the disk seldom
/// frees itself, and each try downloads again what the last one cleared.
const NO_ROOM_RETRY: Duration = Duration::from_secs(6 * 60 * 60);

/// The marker a finished full fill leaves in a mirror: from then on a missing want is a short
/// incremental fetch away, so it is fetched before the clone is served.
const FILLED: &str = "cmux-filled";
/// The marker a mirror gets when this machine clones its repository partially (`--filter`): such
/// a machine keeps only its own partial copy, so the cache keeps no pack and starts no full fill of
/// that repository (manaflow-ai/cmux's full mirror is about 11 GiB; a Cloud machine's disk is
/// 20 GiB, Leo 2026-11-25: "isn't 20gb a bit... too limited?"). It answers from a full mirror
/// it already has, and from peers; everything else goes to upstream.
const PARTIAL_ONLY: &str = "cmux-partial-only";
/// One background full fill's bound; a fill cut here leaves what it already kept, and the next
/// miss after `fill_retry` starts another from there.
const FILL_TIMEOUT: Duration = Duration::from_secs(30 * 60);
const FILL_RETRY: Duration = Duration::from_secs(10 * 60);
/// The longest wait after fills that keep ending unfinished (`fill_retry`).
const CUT_RETRY_MAX: Duration = Duration::from_secs(24 * 60 * 60);
/// The longest bound a fill gets after fills that keep ending unfinished (`fill_timeout`).
const FILL_TIMEOUT_MAX: Duration = Duration::from_secs(8 * 60 * 60);
/// The marker that counts a mirror's fills in a row that ended unfinished (timed out or failed
/// with room to spare). It outlives a restart of the cache, so a relaunch does not reset the wait.
const FILL_CUTS: &str = "cmux-fill-cuts";
/// How long a filled mirror's incremental fetch may hold a clone before it goes upstream.
const SYNC_TIMEOUT: Duration = Duration::from_secs(5 * 60);
/// How long a clone's own sync fetch (from a peer, or a filled mirror's upstream increment) may run before
/// the clone goes upstream instead. The caller sees no byte while it runs, and fleet git ends a transfer
/// after 60 s under 1 B/s (`http.lowSpeedTime`), so this stays well under that. On a heavily loaded
/// Mac, clones through the cache took 80-150 s and died `curl 28` with the 5 min bound, while the same
/// clone direct took 10 s.
const CLONE_SYNC_LIMIT: Duration = Duration::from_secs(20);
/// How long a clone waits for another clone's pack to be kept before going upstream itself.
pub const KEEP_WAIT: Duration = Duration::from_secs(10 * 60);
/// Where a kept pack's wants are named, so the next fill negotiates from them (deleted once a
/// fill holds the same tips under `refs/heads` and `refs/tags`).
const KEPT_REFS: &str = "refs/cmux-kept/";
/// How many bytes of a kept pack go by between two looks at the disk floor.
const KEEP_CHECK_BYTES: usize = 64 << 20;

/// Fill state of one mirror: when its last fill started, and whether it still runs.
#[derive(Clone, Copy)]
struct Fill {
    started: std::time::Instant,
    running: bool,
    /// The last fill was refused or stopped by the disk floor.
    no_room: bool,
}

/// How long after a fill starts the next one may start. A fill that ends unfinished for any other
/// reason than the floor leaves nothing: its partial pack is cleared, so the next start downloads
/// the whole repository again. On a heavily loaded Mac a first fill of manaflow-ai/cmux (about 4.3M
/// objects, at the lowest priority) ran past its 30-minute bound every time, and each miss 10 min
/// later started the same whole download again, for good: a near-full clone always running,
/// unpacking into the cache and keeping the file-event daemon busy. Each fill cut in a row doubles
/// the wait, up to `CUT_RETRY_MAX`; a finished fill resets it.
fn fill_retry(no_room: bool, cuts: u32) -> Duration {
    if no_room {
        return NO_ROOM_RETRY;
    }
    FILL_RETRY.saturating_mul(1u32.checked_shl(cuts.min(16)).unwrap_or(u32::MAX)).min(CUT_RETRY_MAX)
}

/// How long a fill may run after `cuts` fills in a row ended unfinished. A fill cut mid-transfer
/// keeps nothing: `git fetch` writes no part of a pack it has not finished, and `after_stop` clears
/// the partial one. So a fill that needs longer than `FILL_TIMEOUT` on a loaded Mac never finished
/// at a fixed bound, however long it waited between tries. Each cut doubles the bound, up to
/// `FILL_TIMEOUT_MAX`, so a fill that makes any headway at the lowest priority finishes on a later
/// try and its download is not paid again; a finished fill resets it.
fn fill_timeout(cuts: u32) -> Duration {
    FILL_TIMEOUT
        .saturating_mul(1u32.checked_shl(cuts.min(16)).unwrap_or(u32::MAX))
        .min(FILL_TIMEOUT_MAX)
}

/// The fills of `dir` in a row that ended unfinished (`FILL_CUTS`), 0 when none.
fn fill_cuts(dir: &Path) -> u32 {
    std::fs::read_to_string(dir.join(FILL_CUTS))
        .ok()
        .and_then(|t| t.trim().parse().ok())
        .unwrap_or(0)
}

/// When the last fill of `dir` that ended unfinished ended (`FILL_CUTS`' time).
fn last_cut(dir: &Path) -> Option<SystemTime> {
    std::fs::metadata(dir.join(FILL_CUTS)).ok()?.modified().ok()
}

/// Records how a fill of `dir` ended: a finished one clears the count, an unfinished one (not the
/// floor's) adds one; the floor's own stop keeps its 6 h wait and leaves the count as it is.
fn record_fill_end(dir: &Path, ok: bool, no_room: bool) -> u32 {
    if ok {
        let _ = std::fs::remove_file(dir.join(FILL_CUTS));
        return 0;
    }
    let cuts = fill_cuts(dir);
    if no_room || !dir.is_dir() {
        return cuts;
    }
    let cuts = cuts.saturating_add(1);
    let _ = std::fs::write(dir.join(FILL_CUTS), format!("{cuts}\n"));
    cuts
}

/// Bytes the mirror's packs (and loose objects) hold now.
fn pack_bytes(dir: &Path) -> u64 {
    fn walk(p: &Path) -> u64 {
        let Ok(entries) = std::fs::read_dir(p) else { return 0 };
        entries
            .flatten()
            .map(|e| match e.file_type() {
                Ok(t) if t.is_dir() => walk(&e.path()),
                Ok(t) if t.is_file() => e.metadata().map(|m| m.len()).unwrap_or(0),
                _ => 0,
            })
            .sum()
    }
    walk(&dir.join("objects"))
}

/// GitHub's API address for the repository a mirror's upstream URL names
/// (`https://github.com/OWNER/REPO.git`), or `None` for another upstream (the edge, a peer, a test).
fn api_repo_url(upstream_url: &str) -> Option<String> {
    let rest = upstream_url.strip_prefix("https://github.com/")?;
    let (owner, repo) = rest.trim_end_matches('/').split_once('/')?;
    let repo = repo.strip_suffix(".git").unwrap_or(repo);
    let ok = |s: &str| {
        !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    };
    (ok(owner) && ok(repo) && !repo.contains('/'))
        .then(|| format!("https://api.github.com/repos/{owner}/{repo}"))
}

/// The repository's size from GitHub's answer (`size`, in KiB), in bytes.
fn api_size_bytes(body: &[u8]) -> Option<u64> {
    let v: serde_json::Value = serde_json::from_slice(body).ok()?;
    v.get("size")?.as_u64().map(|kib| kib.saturating_mul(1024))
}

/// How many more bytes a first fill of `dir` will write: GitHub's size of the repository less
/// what the mirror already holds (a cut fill resumes). `None` when it cannot be known (no client,
/// another upstream, GitHub did not answer); the fill then starts under the floor watch alone.
async fn expected_fill_bytes(
    http: Option<&reqwest::Client>,
    upstream_url: &str,
    authorization: Option<&[u8]>,
    dir: &Path,
) -> Option<u64> {
    let (http, url) = (http?, api_repo_url(upstream_url)?);
    let mut req = http
        .get(&url)
        .header("accept", "application/vnd.github+json")
        .timeout(Duration::from_secs(15));
    if let Some(value) = authorization {
        req = req.header("authorization", value);
    }
    let resp = req.send().await.ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let size = api_size_bytes(&resp.bytes().await.ok()?)?;
    Some(size.saturating_sub(pack_bytes(dir)))
}

impl Mirrors {
    pub fn new(root: PathBuf) -> Self {
        Self {
            root,
            locks: Arc::new(Mutex::new(HashMap::new())),
            keeps: Arc::new(Mutex::new(HashMap::new())),
            fills: Arc::new(Mutex::new(HashMap::new())),
            serving: Arc::new(Mutex::new(HashMap::new())),
            evict_lock: Arc::new(Mutex::new(())),
            max_bytes: DEFAULT_CAP,
            evict_grace: DEFAULT_EVICT_GRACE,
            evicted_mirrors: Arc::new(AtomicU64::new(0)),
            evicted_bytes: Arc::new(AtomicU64::new(0)),
            scope: Arc::new(cmux_scope::Scope::new("git-cache mirrors")),
            http: None,
            quiet_gate: true,
        }
    }

    /// Sets the aggregate mirror byte cap (`0` disables LRU eviction).
    pub fn with_max_bytes(mut self, max_bytes: u64) -> Self {
        self.max_bytes = max_bytes;
        self
    }

    /// Sets the minimum idle grace window before a mirror may be evicted.
    pub fn with_evict_grace(mut self, grace: Duration) -> Self {
        self.evict_grace = grace;
        self
    }

    /// Whether heavy work waits for a quiet host (`Config::quiet_gate`).
    pub fn with_quiet_gate(mut self, on: bool) -> Self {
        self.quiet_gate = on;
        self
    }

    fn evictor(&self) -> Evictor {
        Evictor {
            root: self.root.clone(),
            locks: self.locks.clone(),
            keeps: self.keeps.clone(),
            fills: self.fills.clone(),
            serving: self.serving.clone(),
            evict_lock: self.evict_lock.clone(),
            max_bytes: self.max_bytes,
            evict_grace: self.evict_grace,
            evicted_mirrors: self.evicted_mirrors.clone(),
            evicted_bytes: self.evicted_bytes.clone(),
        }
    }

    /// Records a serve, fill, or keep against `dir` so LRU eviction keeps recently used mirrors.
    pub fn touch(dir: &Path) {
        if !dir.is_dir() {
            return;
        }
        let marker = dir.join(LAST_USED);
        if let Ok(file) = std::fs::File::options().append(true).open(&marker) {
            let _ = file.set_modified(SystemTime::now());
        } else {
            let _ = std::fs::write(&marker, b"");
        }
    }

    /// Most recent observed activity timestamp for `dir` (`LAST_USED` when present, else newest
    /// metadata file in the bare mirror).
    pub fn last_used(dir: &Path) -> SystemTime {
        let marker = dir.join(LAST_USED);
        if let Ok(m) = std::fs::metadata(&marker)
            && let Ok(t) = m.modified()
        {
            return t;
        }
        let candidates = [
            dir.join(FILLED),
            dir.join("FETCH_HEAD"),
            dir.join("packed-refs"),
            dir.join("HEAD"),
            dir.join("objects/pack"),
            dir.to_path_buf(),
        ];
        candidates
            .iter()
            .filter_map(|p| std::fs::metadata(p).ok()?.modified().ok())
            .max()
            .unwrap_or_else(SystemTime::now)
    }

    /// Marks `dir` as actively serving a local `git upload-pack` and refreshes its LRU timestamp.
    pub fn begin_serve(&self, dir: &Path) -> ServeGuard {
        let key = dir.to_owned();
        {
            let mut map = self.serving.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            *map.entry(key.clone()).or_insert(0) += 1;
        }
        Self::touch(dir);
        ServeGuard { dir: key, serving: self.serving.clone() }
    }

    /// Evicts least-recently-used idle mirrors until aggregate mirror bytes fit under `max_bytes`.
    /// Never evicts `keep`, mirrors with active fill/keep/upload-pack locks, or mirrors used within
    /// `evict_grace`. Returns `(evicted_mirrors, evicted_bytes)`.
    pub fn evict_over_cap(&self, keep: Option<&Path>) -> (u64, u64) {
        self.evictor().evict_over_cap(keep)
    }

    /// Runs `evict_over_cap` asynchronously on a blocking task so callers never stall on disk I/O.
    pub fn evict_later(&self, keep: Option<PathBuf>) {
        if self.max_bytes == 0 {
            return;
        }
        let evictor = self.evictor();
        self.scope.spawn_until_cancelled("evict mirrors", async move {
            let _ =
                tokio::task::spawn_blocking(move || evictor.evict_over_cap(keep.as_deref())).await;
        });
    }

    /// Cumulative `(evicted_mirrors, evicted_bytes)` reclaimed by LRU eviction since start.
    pub fn eviction_stats(&self) -> (u64, u64) {
        (self.evicted_mirrors.load(Ordering::Relaxed), self.evicted_bytes.load(Ordering::Relaxed))
    }

    /// This host as the heavy-work gate sees it: with the gate off, a host no one works at.
    async fn host(gate: bool) -> crate::quiet::Host {
        if gate { crate::quiet::Host::now().await } else { crate::quiet::Host::SERVER }
    }

    /// The client a first fill asks GitHub's API for the repository's size with.
    pub fn with_http(mut self, http: reqwest::Client) -> Self {
        self.http = Some(http);
        self
    }

    /// The tenant's mirror of `repo_key` (`owner/repo`, already validated and lowercased).
    pub fn dir(&self, tenant: &str, repo_key: &str) -> PathBuf {
        let (owner, repo) = repo_key.split_once('/').unwrap_or(("_", repo_key));
        self.root
            .join(safe_component(tenant))
            .join("github.com")
            .join(safe_component(owner))
            .join(format!("{}.git", safe_component(repo)))
    }

    fn lock(&self, dir: &Path) -> Arc<tokio::sync::Mutex<()>> {
        lock_in(&self.locks, dir)
    }

    fn keep_lock(&self, dir: &Path) -> Arc<tokio::sync::Mutex<()>> {
        lock_in(&self.keeps, dir)
    }

    /// Whether the mirror holds every one of `wants`.
    pub async fn has_all(dir: &Path, wants: &[String]) -> bool {
        if wants.is_empty() || !dir.join("HEAD").is_file() {
            return false;
        }
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["cat-file", "--batch-check=%(objectname) %(objecttype)"]);
        let input = wants.iter().map(|w| format!("{w}\n")).collect::<String>().into_bytes();
        let Ok(ran) = run(cmd, Some(input), SHORT_TIMEOUT).await else { return false };
        let out = String::from_utf8_lossy(&ran.stdout);
        ran.success
            && out.lines().count() == wants.len()
            && !out.lines().any(|l| l.ends_with(" missing"))
    }

    pub fn filled(dir: &Path) -> bool {
        dir.join(FILLED).is_file()
    }

    /// Whether this machine clones the repository partially (`PARTIAL_ONLY`).
    pub fn partial_only(dir: &Path) -> bool {
        dir.join(PARTIAL_ONLY).is_file()
    }

    /// Drops the partial-only mark (`PARTIAL_ONLY`): the disk holds a full mirror after all.
    pub fn unmark_partial_only(dir: &Path) {
        if std::fs::remove_file(dir.join(PARTIAL_ONLY)).is_ok() {
            eprintln!(
                "git-cache: {} has room for a full mirror: partial-only mark dropped",
                dir.display()
            );
        }
    }

    /// Marks the repository partial-only here (`PARTIAL_ONLY`); a filled mirror is left as it is.
    pub fn mark_partial_only(dir: &Path) {
        if Self::filled(dir) || Self::partial_only(dir) {
            return;
        }
        if std::fs::create_dir_all(dir).is_ok()
            && std::fs::write(dir.join(PARTIAL_ONLY), b"").is_ok()
        {
            eprintln!("git-cache: {} is cloned partially here: no full mirror kept", dir.display());
        }
    }

    async fn init(dir: &Path) -> bool {
        if dir.join("HEAD").is_file() {
            return true;
        }
        if let Some(parent) = dir.parent()
            && let Err(e) = tokio::fs::create_dir_all(parent).await
        {
            eprintln!("git-cache: create {}: {e}", parent.display());
            return false;
        }
        let mut cmd = git();
        cmd.args(["init", "--bare", "--quiet"]).arg(dir);
        if !status_ok(cmd, "init", SHORT_TIMEOUT).await {
            return false;
        }
        for (key, value) in [
            ("gc.auto", "0"),
            ("uploadpack.allowFilter", "true"),
            ("uploadpack.allowAnySHA1InWant", "true"),
            ("core.logAllRefUpdates", "false"),
        ] {
            let mut cmd = git();
            cmd.arg("-C").arg(dir).args(["config", key, value]);
            if !status_ok(cmd, "config", SHORT_TIMEOUT).await {
                return false;
            }
        }
        true
    }

    async fn fetch(
        cmd: Command,
        dir: &Path,
        url: &str,
        authorization: Option<&[u8]>,
        what: &str,
        limit: Duration,
    ) -> bool {
        Self::fetch_outcome(cmd, dir, url, authorization, what, limit).await == Fetched::Done
    }

    /// `fetch`, saying whether the disk floor ended it (`Fetched::NoRoom`).
    async fn fetch_outcome(
        mut cmd: Command,
        dir: &Path,
        url: &str,
        authorization: Option<&[u8]>,
        what: &str,
        limit: Duration,
    ) -> Fetched {
        with_auth(&mut cmd, authorization);
        // `index-pack` inflates every blob under `core.bigFileThreshold` (512 MB by default) whole to
        // hash it; on a 16 GB mini a whole-repository fill held a 3 GB footprint (2026-12-12,
        // `quiet`). Streaming every blob over 64 MB bounds it; a background fill has no hurry.
        cmd.args(["-c", "core.bigFileThreshold=64m"]);
        cmd.arg("-C").arg(dir).args(["fetch", "--quiet", "--no-write-fetch-head", "--prune"]);
        cmd.arg(url).args(REFSPECS);
        if !crate::room::has_room(dir) {
            eprintln!("git-cache: {what}: not started: {}", crate::room::why_not(dir));
            return Fetched::NoRoom;
        }
        if status_ok_watched(cmd, what, limit, Some(floor_watch(dir))).await {
            return Fetched::Done;
        }
        after_stop(dir, crate::room::has_room)
    }

    /// Makes the mirror hold `wants` without a whole download in the clone's way: from the
    /// peers in order, then, for a mirror a full fill already filled, upstream's increment.
    /// `false` sends the clone upstream (`keep` writes that answer into the mirror, and
    /// `fill_later` fills the rest in the background).
    pub async fn ensure(
        &self,
        dir: &Path,
        upstream_url: &str,
        peer_urls: &[String],
        authorization: Option<&[u8]>,
        wants: &[String],
        sync_upstream: bool,
    ) -> bool {
        if Self::has_all(dir, wants).await {
            return true;
        }
        let lock = self.lock(dir);
        // A background fill holds the lock for long; a clone does not wait on it (it goes upstream).
        let Ok(_held) = lock.try_lock() else {
            return false;
        };
        if Self::has_all(dir, wants).await {
            return true;
        }
        if !Self::init(dir).await {
            return false;
        }
        for peer in peer_urls {
            if Self::fetch(git(), dir, peer, authorization, "fetch peer", CLONE_SYNC_LIMIT).await
                && Self::has_all(dir, wants).await
            {
                return true;
            }
        }
        // Only a whole clone waits for the mirror to fetch upstream first: its pack is large, so
        // serving it here saves the download. A fetch with haves, a depth or a filter asks for a
        // small pack: the mirror's own fetch of every ref is the slower of the two, so github.com
        // answers it at once and the mirror fills behind it (`fill_later`).
        sync_upstream
            && Self::filled(dir)
            && Self::fetch(
                git(),
                dir,
                upstream_url,
                authorization,
                "fetch upstream",
                CLONE_SYNC_LIMIT,
            )
            .await
            && Self::has_all(dir, wants).await
    }

    /// The right to write this answer into the mirror: one clone's pack at a time per mirror.
    pub fn try_keep(&self, dir: &Path) -> Option<tokio::sync::OwnedMutexGuard<()>> {
        if !crate::room::has_room(dir) {
            eprintln!("git-cache: {} keeps no pack: {}", dir.display(), crate::room::why_not(dir));
            return None;
        }
        self.keep_lock(dir).try_lock_owned().ok()
    }

    /// Waits (at most `limit`) for a pack another clone is writing into the mirror; `true` when
    /// one was being written.
    pub async fn wait_keep(&self, dir: &Path, limit: Duration) -> bool {
        let lock = self.keep_lock(dir);
        if lock.try_lock().is_ok() {
            return false;
        }
        let _ = tokio::time::timeout(limit, lock.lock()).await;
        true
    }

    /// Writes upstream's answer to a whole clone into the mirror as it streams to the caller:
    /// `chunks` are the answer's bytes, the pack goes to `git index-pack --stdin` (which checks
    /// its trailer, so a cut answer keeps nothing), and the wants become refs the next fill
    /// negotiates from. The pack's size on success.
    pub async fn keep(
        dir: &Path,
        v2: bool,
        wants: &[String],
        mut chunks: tokio::sync::mpsc::Receiver<bytes::Bytes>,
    ) -> Result<u64, String> {
        use tokio::io::AsyncWriteExt;
        if !Self::init(dir).await {
            return Err("init failed".to_owned());
        }
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["index-pack", "--stdin"]);
        cmd.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped());
        let mut child = cmd.spawn().map_err(|e| e.to_string())?;
        let stdin = child.stdin.take().ok_or("no stdin")?;
        let mut stdin = tokio::process::ChildStdin::from_std(stdin).map_err(|e| e.to_string())?;
        let stderr = child.stderr.take();
        let mut demux = crate::pkt::PackDemux::new(v2);
        let mut failed = None;
        let mut since_check = 0usize;
        while let Some(chunk) = chunks.recv().await {
            since_check += chunk.len();
            if since_check >= KEEP_CHECK_BYTES {
                since_check = 0;
                if !crate::room::has_room(dir) {
                    failed = Some(crate::room::why_not(dir));
                    break;
                }
            }
            match demux.feed(&chunk) {
                Ok(pack) if pack.is_empty() => {}
                Ok(pack) => {
                    if let Err(e) = stdin.write_all(&pack).await {
                        failed = Some(format!("index-pack: {e}"));
                        break;
                    }
                }
                Err(e) => {
                    failed = Some(e);
                    break;
                }
            }
        }
        drop(stdin);
        if failed.is_none() && !demux.whole() {
            failed = Some("the answer ended before its pack did".to_owned());
        }
        let status = tokio::task::spawn_blocking(move || {
            if failed.is_some() {
                let _ = child.kill();
            }
            let status = child.wait_timeout(KEEP_WAIT);
            if !matches!(status, Ok(Some(_))) {
                let _ = child.kill();
            }
            let err = drain(stderr);
            (failed, status, err)
        })
        .await
        .map_err(|e| e.to_string())?;
        if !matches!(&status, (None, Ok(Some(s)), _) if s.success()) {
            clear_partial_writes(dir);
        }
        match status {
            (Some(why), _, _) => return Err(why),
            (None, Ok(Some(s)), _) if s.success() => {}
            (None, Ok(Some(s)), err) => {
                let err = String::from_utf8_lossy(&err);
                return Err(format!("index-pack {s}: {}", err.trim().lines().last().unwrap_or("")));
            }
            (None, _, _) => return Err("index-pack timed out".to_owned()),
        }
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["update-ref", "--stdin"]);
        // One ref per object: a want named twice (HEAD and its branch) is one update.
        let unique: std::collections::BTreeSet<&String> = wants.iter().collect();
        let refs =
            unique.iter().map(|w| format!("update {KEPT_REFS}{w} {w}\n")).collect::<String>();
        match run(cmd, Some(refs.into_bytes()), SHORT_TIMEOUT).await {
            Ok(ran) if ran.success => Ok(demux.pack_bytes()),
            Ok(ran) => Err(format!("update-ref {}", ran.status)),
            Err(e) => Err(format!("update-ref: {e}")),
        }
    }

    /// One background full fill of the mirror from upstream at the lowest CPU and I/O priority
    /// (`nice -n 19`, `ionice -c 2 -n 7`), bounded by `fill_timeout` (longer after each cut fill), at most one per mirror and
    /// one start per `fill_retry` (longer after each cut fill). Resumable: the fill negotiates from every pack the mirror
    /// already kept or fetched, so a cut fill's next start fetches only what is still missing.
    /// The clone that asked never waits on it.
    pub fn fill_later(&self, dir: PathBuf, upstream_url: String, authorization: Option<Vec<u8>>) {
        if Self::partial_only(&dir) {
            return;
        }
        // A filled mirror's refresh is an optimisation (clones are served from what it holds and
        // upstream for the rest): while the machine is busy it waits for the next miss.
        if Self::filled(&dir) && busy() {
            return;
        }
        let now = std::time::Instant::now();
        {
            let mut fills = self.fills.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let cuts = fill_cuts(&dir);
            if let Some(f) = fills.get(&dir)
                && (f.running || now.duration_since(f.started) < fill_retry(f.no_room, cuts))
            {
                return;
            }
            // A restart forgets `fills`; the count on disk keeps the wait after cut fills.
            if cuts > 0
                && let Some(at) = last_cut(&dir)
                && SystemTime::now().duration_since(at).unwrap_or_default()
                    < fill_retry(false, cuts)
            {
                return;
            }
            let room = crate::room::has_room(&dir);
            fills.insert(dir.clone(), Fill { started: now, running: room, no_room: !room });
            if !room {
                eprintln!(
                    "git-cache: fill {} not started: {}",
                    dir.display(),
                    crate::room::why_not(&dir)
                );
                return;
            }
        }
        let lock = self.lock(&dir);
        let keep_lock = self.keep_lock(&dir);
        let fills = self.fills.clone();
        let evictor = self.evictor();
        let http = self.http.clone();
        let gate = self.quiet_gate;
        self.scope.spawn_until_cancelled("fill mirror", async move {
            let mut refused = false;
            // A deferred fill keeps its normal retry interval without counting as a failed fetch.
            let admission = if Self::filled(&dir) {
                crate::quiet::Host::refresh(gate)
            } else {
                Self::host(gate).await.quiet()
            };
            if let Err(why) = admission {
                eprintln!("git-cache: fill {} waits for a quiet host: {why}", dir.display());
                let mut fills = fills.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if let Some(f) = fills.get_mut(&dir) {
                    f.running = false;
                }
                return;
            }
            let (ok, stopped_by_floor) = {
                let _held = lock.lock().await;
                let (n, bytes) = clear_partial_writes_older(&dir, STALE_PARTIAL);
                if n > 0 {
                    eprintln!(
                        "git-cache: {} gave back {n} partial writes left behind, {} MiB",
                        dir.display(),
                        bytes >> 20
                    );
                }
                let fresh = !Self::filled(&dir);
                if fresh {
                    let named =
                        Self::adopt_cut_fetch_packs(&dir, &upstream_url, authorization.as_deref())
                            .await;
                    if named > 0 {
                        eprintln!(
                            "git-cache: {} named {named} tips a cut fill's pack holds; the fill \
                             fetches only the rest",
                            dir.display()
                        );
                    }
                }
                // A first fill is the whole repository: it must end above the floor, not just
                // start there. A filled mirror's fetch is an increment the floor watch bounds.
                if fresh
                    && let Some(need) = expected_fill_bytes(
                        http.as_ref(),
                        &upstream_url,
                        authorization.as_deref(),
                        &dir,
                    )
                    .await
                    && !crate::room::has_room_for(&dir, need)
                {
                    eprintln!(
                        "git-cache: fill {} not started: {}",
                        dir.display(),
                        crate::room::why_not_for(&dir, need)
                    );
                    refused = true;
                }
                if fresh && !refused {
                    let n =
                        Self::adopt_held_tips(&dir, &upstream_url, authorization.as_deref()).await;
                    if n > 0 {
                        eprintln!(
                            "git-cache: fill {} negotiates from {n} tips already held",
                            dir.display()
                        );
                    }
                }
                let fetched = if !refused && Self::init(&dir).await {
                    Self::fetch_outcome(
                        low_priority_git(),
                        &dir,
                        &upstream_url,
                        authorization.as_deref(),
                        "fill",
                        fill_timeout(fill_cuts(&dir)),
                    )
                    .await
                } else {
                    Fetched::Failed
                };
                let ok = fetched == Fetched::Done;
                if ok {
                    let _ = std::fs::write(dir.join(FILLED), b"");
                    Self::touch(&dir);
                    Self::drop_kept_refs(&dir).await;
                    let sizes = pack_sizes(&dir);
                    if fresh || consolidation(&sizes) != Consolidate::None {
                        // A failed keep clears partial writes, including a repack's temporary
                        // pack. Sample the host after waiting for the keep to finish.
                        let _keeps = keep_lock.lock().await;
                        let host = Self::host(gate).await;
                        let plan = after_fill(fresh, &host, &sizes);
                        if plan != Consolidate::None {
                            Self::consolidate(&dir, plan, &host).await;
                        }
                    }
                }
                (ok, fetched == Fetched::NoRoom)
            };
            eprintln!(
                "git-cache: fill {} {} in {:.1} s",
                dir.display(),
                if ok {
                    "done"
                } else if refused {
                    "refused by the floor"
                } else if stopped_by_floor {
                    "stopped by the floor (next try in 6 h)"
                } else {
                    "stopped (resumes on the next miss)"
                },
                now.elapsed().as_secs_f64()
            );
            let no_room = refused || stopped_by_floor;
            let cuts = record_fill_end(&dir, ok, no_room);
            if cuts > 0 && !no_room {
                eprintln!(
                    "git-cache: fill {} ended unfinished {cuts} times in a row: next try in {} min, \
                     bounded at {} min",
                    dir.display(),
                    fill_retry(false, cuts).as_secs() / 60,
                    fill_timeout(cuts).as_secs() / 60
                );
            }
            {
                let mut fills = fills.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if let Some(f) = fills.get_mut(&dir) {
                    f.running = false;
                    f.no_room = no_room;
                }
            }
            if ok && evictor.max_bytes > 0 {
                let keep = dir.clone();
                let _ = tokio::task::spawn_blocking(move || evictor.evict_over_cap(Some(&keep)))
                    .await;
            }
        });
    }

    /// Names, under `KEPT_REFS`, the upstream tips the packs a cut `git fetch` finished hold, and
    /// drops the `.keep` it left on them; returns how many tips. `git fetch` writes the whole pack
    /// and its `fetch-pack` keep before it checks connectivity and writes the refs; a fill killed
    /// between the two (`FILL_TIMEOUT`) left a complete pack no ref named, so the next fill had no
    /// haves and downloaded the whole repository again, beside it. gcp-agent-lane-4, 2026-11-27:
    /// manaflow-ai/cmux's first fill wrote its 17.4 GB pack at 21:37, timed out at 21:43 with 0
    /// refs, and the 22:53 fill was writing the same 17 GB again (the lane at 92% used). Run only
    /// under the mirror's lock, where no fetch of the cache runs, so every such keep is stale.
    async fn adopt_cut_fetch_packs(
        dir: &Path,
        upstream_url: &str,
        authorization: Option<&[u8]>,
    ) -> usize {
        let keeps = cut_fetch_keeps(dir);
        if keeps.is_empty() {
            return 0;
        }
        let mut cmd = git();
        with_auth(&mut cmd, authorization);
        cmd.arg("-C").arg(dir).args(["ls-remote", "--heads", "--tags", "--refs", upstream_url]);
        let tips: std::collections::BTreeSet<String> = match run(cmd, None, SYNC_TIMEOUT).await {
            Ok(ran) if ran.success => String::from_utf8_lossy(&ran.stdout)
                .lines()
                .filter_map(|l| l.split_whitespace().next())
                .filter(|o| matches!(o.len(), 40 | 64) && o.bytes().all(|b| b.is_ascii_hexdigit()))
                .map(str::to_owned)
                .collect(),
            _ => return 0,
        };
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["cat-file", "--batch-check=%(objectname) %(objecttype)"]);
        let input = tips.iter().map(|t| format!("{t}\n")).collect::<String>();
        let Ok(ran) = run(cmd, Some(input.into_bytes()), SHORT_TIMEOUT).await else { return 0 };
        let held: Vec<String> = String::from_utf8_lossy(&ran.stdout)
            .lines()
            .filter_map(|l| l.split_once(' '))
            .filter(|(o, kind)| *kind != "missing" && tips.contains(*o))
            .map(|(o, _)| o.to_owned())
            .collect();
        if !held.is_empty() {
            let mut cmd = git();
            cmd.arg("-C").arg(dir).args(["update-ref", "--stdin"]);
            let refs =
                held.iter().map(|o| format!("update {KEPT_REFS}{o} {o}\n")).collect::<String>();
            if !run(cmd, Some(refs.into_bytes()), SHORT_TIMEOUT).await.is_ok_and(|r| r.success) {
                return 0;
            }
        }
        // Without its keep, a pack no ref reaches is git's to drop and a named one is repacked.
        for keep in keeps {
            let _ = std::fs::remove_file(keep);
        }
        held.len()
    }

    /// Whether a fill of `dir` runs now.
    pub fn filling(&self, dir: &Path) -> bool {
        let fills = self.fills.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        fills.get(dir).is_some_and(|f| f.running)
    }

    /// Names under `KEPT_REFS` every upstream tip an unfilled mirror's packs already hold, so the
    /// fill negotiates from them and downloads only the rest. A fetch cut after its pack was
    /// indexed leaves that pack and no ref (`stale_fetch_keeps`); `git fetch` negotiates only from
    /// refs, so without this each fill downloaded the whole repository again beside it. The pack
    /// a fetch sends a mirror with no refs holds everything its tips reach, so a held tip is whole.
    /// The number of tips named.
    async fn adopt_held_tips(dir: &Path, url: &str, authorization: Option<&[u8]>) -> usize {
        let has_pack = std::fs::read_dir(dir.join("objects").join("pack")).is_ok_and(|rd| {
            rd.flatten().any(|e| e.path().extension().is_some_and(|x| x == "pack"))
        });
        if !has_pack {
            return 0;
        }
        let mut cmd = git();
        with_auth(&mut cmd, authorization);
        cmd.arg("-C").arg(dir).args(["ls-remote", "--quiet", url, "refs/heads/*", "refs/tags/*"]);
        let Ok(ran) = run(cmd, None, SYNC_TIMEOUT).await else { return 0 };
        if !ran.success {
            return 0;
        }
        let tips: std::collections::BTreeSet<String> = String::from_utf8_lossy(&ran.stdout)
            .lines()
            .filter_map(|l| l.split('\t').next())
            .filter(|id| id.len() >= 40 && id.bytes().all(|b| b.is_ascii_hexdigit()))
            .map(str::to_owned)
            .collect();
        if tips.is_empty() {
            return 0;
        }
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["cat-file", "--batch-check=%(objectname) %(objecttype)"]);
        let input = tips.iter().map(|t| format!("{t}\n")).collect::<String>().into_bytes();
        let Ok(ran) = run(cmd, Some(input), SHORT_TIMEOUT).await else { return 0 };
        let held: Vec<String> = String::from_utf8_lossy(&ran.stdout)
            .lines()
            .filter(|l| !l.ends_with(" missing"))
            .filter_map(|l| l.split(' ').next())
            .map(str::to_owned)
            .collect();
        if held.is_empty() {
            return 0;
        }
        let refs = held.iter().map(|w| format!("update {KEPT_REFS}{w} {w}\n")).collect::<String>();
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["update-ref", "--stdin"]);
        match run(cmd, Some(refs.into_bytes()), SHORT_TIMEOUT).await {
            Ok(ran) if ran.success => held.len(),
            _ => 0,
        }
    }

    async fn drop_kept_refs(dir: &Path) {
        let mut cmd = git();
        cmd.arg("-C").arg(dir).args(["for-each-ref", "--format=delete %(refname)", KEPT_REFS]);
        let Ok(ran) = run(cmd, None, SHORT_TIMEOUT).await else { return };
        if ran.success && !ran.stdout.is_empty() {
            let mut cmd = git();
            cmd.arg("-C").arg(dir).args(["update-ref", "--stdin"]);
            let _ = run(cmd, Some(ran.stdout), SHORT_TIMEOUT).await;
        }
    }

    /// Rewrites the mirror's packs as `plan` says, under the mirror's lock (the caller holds it
    /// and the keep lock): no fetch, keep or fill runs beside it, so none of their failures can
    /// clear the repack's `.tmp-*` pack mid-write. gcp-codex-lane-5, 2026-11-28 13:33: the only
    /// repack, spawned beside serving after the first fill, failed "unable to rename temporary
    /// file" and never ran again, and the mirror grew to 73 packs, 20.6 GiB.
    async fn consolidate(dir: &Path, plan: Consolidate, host: &crate::quiet::Host) {
        let plan = if plan == Consolidate::Full && has_persistent_keep(dir) {
            eprintln!(
                "git-cache: {} downgrading Full repack to Geometric: persistent .keep pack present",
                dir.display()
            );
            Consolidate::Geometric
        } else {
            plan
        };
        let sizes = pack_sizes(dir);
        let largest = sizes.iter().copied().max().unwrap_or(0);
        // A Full the floor refuses rolls up the increments instead (repack::fit_full), or the
        // mirror only ever grows by a pack a fill.
        let plan = if plan == Consolidate::Full {
            let room = crate::room::space(dir)
                .map(|(avail, total)| avail.saturating_sub(crate::room::floor_bytes(total)));
            match fit_full(&sizes, pack_bytes(dir), room) {
                Consolidate::Full => Consolidate::Full,
                other => {
                    eprintln!(
                        "git-cache: {} Full repack does not fit above the floor: {other:?} instead",
                        dir.display()
                    );
                    other
                }
            }
        } else {
            plan
        };
        let keep_pack = match plan {
            Consolidate::Increments => match largest_pack(dir) {
                Some(name) => Some(name),
                None => return,
            },
            _ => None,
        };
        // A repack writes its new pack beside the old ones before it drops them.
        let need = match plan {
            Consolidate::None => return,
            Consolidate::Full => pack_bytes(dir),
            Consolidate::Geometric | Consolidate::Increments => {
                sizes.iter().sum::<u64>().saturating_sub(largest)
            }
        };
        if !crate::room::has_room_for(dir, need) {
            eprintln!("git-cache: repack not started: {}", crate::room::why_not_for(dir, need));
            return;
        }
        // A repack is housekeeping: while the machine is busy (CPU busy or iowait high) it waits for
        // the next fill. A `repack -a -d --write-bitmap-index` ran 20+ minutes beside 16 gits on a
        // machine at load 65 on 15 cores.
        if busy() {
            eprintln!("git-cache: {} repack skipped: machine busy", dir.display());
            return;
        }
        // On an interactive Mac even a failed or no-op roll-up must not repeat on every fill.
        if host.interactive && !claim_repack(dir, SystemTime::now()) {
            return;
        }
        let before = pack_bytes(dir);
        let mut cmd = low_priority_git();
        cmd.arg("-C").arg(dir);
        match plan {
            Consolidate::Full if host.bitmaps() => {
                cmd.args(["repack", "-a", "-d", "-q", "--write-bitmap-index"])
            }
            Consolidate::Full => cmd.args(["repack", "-a", "-d", "-q", "--no-write-bitmap-index"]),
            // The base pack stays as it is; only what the others add beside it is written.
            Consolidate::Increments => cmd
                .args(["repack", "-a", "-d", "-q", "--no-write-bitmap-index"])
                .arg(format!("--keep-pack={}", keep_pack.as_deref().unwrap_or_default())),
            _ => cmd.args(["repack", "-d", "-q", "--geometric=2"]),
        };
        if status_ok_watched(cmd, "repack", FILL_TIMEOUT, Some(floor_watch(dir))).await {
            eprintln!(
                "git-cache: {} repacked ({plan:?}): {} packs, {} MiB -> {} packs, {} MiB",
                dir.display(),
                sizes.len(),
                before >> 20,
                pack_sizes(dir).len(),
                pack_bytes(dir) >> 20
            );
        } else {
            clear_partial_writes(dir);
        }
    }
}

/// CPU % (user+system, no iowait) above which background git waits; never a load average.
const BUSY_CPU_PCT: f64 = 90.0;
/// iowait % above which background git waits: the disk is the short resource, not the CPU.
const BUSY_IOWAIT_PCT: f64 = 30.0;
/// The shortest span a CPU reading covers; a call inside it reuses the last verdict.
pub(crate) const BUSY_WINDOW: Duration = Duration::from_secs(2);

pub(crate) fn is_busy(cpu_pct: f64, iowait_pct: f64) -> bool {
    cpu_pct >= BUSY_CPU_PCT || iowait_pct >= BUSY_IOWAIT_PCT
}

/// How long the first reading waits for a second, so it judges a real span.
const BUSY_FIRST_SETTLE: Duration = Duration::from_millis(200);

type BusyState = Option<(std::time::Instant, crate::cpu::Ticks, bool)>;

/// The verdict from the kept reading and a new one; a call inside `BUSY_WINDOW` reuses the last.
fn busy_step(
    last: &mut BusyState,
    at: std::time::Instant,
    read: &mut dyn FnMut() -> Option<crate::cpu::Ticks>,
    settle: Duration,
) -> bool {
    let Some(now) = read() else {
        return false;
    };
    match *last {
        Some((then, _, verdict)) if at.duration_since(then) < BUSY_WINDOW => verdict,
        Some((_, ticks, _)) => {
            let verdict = crate::cpu::split(&ticks, &now).is_some_and(|(c, io)| is_busy(c, io));
            *last = Some((at, now, verdict));
            verdict
        }
        None => {
            std::thread::sleep(settle);
            let verdict = read()
                .and_then(|later| crate::cpu::split(&now, &later))
                .is_some_and(|(c, io)| is_busy(c, io));
            *last = Some((at, now, verdict));
            verdict
        }
    }
}

/// Whether CPU, disk or RAM is short now (false when unreadable).
pub(crate) fn busy() -> bool {
    use std::sync::Mutex;
    if cfg!(target_os = "macos") {
        return crate::busy_mac::busy();
    }
    static LAST: Mutex<BusyState> = Mutex::new(None);
    let mut last = LAST.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    busy_step(&mut last, std::time::Instant::now(), &mut crate::cpu::ticks, BUSY_FIRST_SETTLE)
        || crate::busy_mac::short_of_memory(crate::cpu::free_memory_pct())
}

#[cfg(test)]
mod busy_tests {
    use super::{BusyState, busy_step, is_busy};
    use std::time::{Duration, Instant};

    /// F1: the first call must judge a real span, not say "not busy" because it has nothing to compare.
    #[test]
    fn the_first_sample_under_existing_load_is_busy() {
        // idle ticks barely move, user ticks jump: a pinned CPU
        let mut reads =
            vec![[1000, 0, 1000, 5000, 0, 0, 0, 0], [1900, 0, 1100, 5010, 0, 0, 0, 0]].into_iter();
        let mut last: BusyState = None;
        assert!(busy_step(&mut last, Instant::now(), &mut || reads.next(), Duration::ZERO));
        assert!(last.is_some(), "the verdict is kept for the next call");
    }

    #[test]
    fn the_first_sample_on_an_idle_host_is_not_busy() {
        let mut reads =
            vec![[1000, 0, 1000, 5000, 0, 0, 0, 0], [1010, 0, 1010, 6000, 0, 0, 0, 0]].into_iter();
        let mut last: BusyState = None;
        assert!(!busy_step(&mut last, Instant::now(), &mut || reads.next(), Duration::ZERO));
    }

    #[test]
    fn an_unreadable_host_is_never_busy() {
        let mut last: BusyState = None;
        assert!(!busy_step(&mut last, Instant::now(), &mut || None, Duration::ZERO));
    }

    #[test]
    fn cpu_and_disk_are_judged_apart() {
        assert!(is_busy(95.0, 0.0));
        assert!(is_busy(10.0, 40.0));
        assert!(!is_busy(89.0, 29.0));
        // A machine at load 65 on 15 cores with idle CPU and quiet disk is not busy.
        assert!(!is_busy(25.0, 1.0));
    }
}

#[path = "mirror_repack.rs"]
mod repack;
use repack::{
    Consolidate, after_fill, claim_repack, consolidation, fit_full, largest_pack, pack_sizes,
};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dir_is_per_tenant_and_safe() {
        let m = Mirrors::new(PathBuf::from("/c"));
        assert_eq!(m.dir("team-1", "o/r"), PathBuf::from("/c/team-1/github.com/o/r.git"));
        assert_ne!(m.dir("team-1", "o/r"), m.dir("team-2", "o/r"));
        let odd = m.dir("../x", "o/r");
        assert!(odd.starts_with("/c/") && !odd.to_string_lossy().contains(".."));
    }

    #[tokio::test]
    async fn a_partially_cloned_repository_is_never_filled() {
        let root = tempfile::tempdir().unwrap();
        let m = Mirrors::new(root.path().to_owned());
        let dir = m.dir("machine", "manaflow-ai/cmux");
        Mirrors::mark_partial_only(&dir);
        assert!(Mirrors::partial_only(&dir));
        m.fill_later(dir.clone(), "http://127.0.0.1:9/never".to_owned(), None);
        assert!(!m.filling(&dir), "a partial-only repository started a full fill");
        assert!(!dir.join("objects").exists(), "a partial-only repository got a mirror");
    }

    #[test]
    fn a_fill_cut_again_and_again_waits_longer_each_time() {
        assert_eq!(fill_retry(false, 0), FILL_RETRY);
        assert_eq!(fill_retry(false, 1), FILL_RETRY * 2);
        assert_eq!(fill_retry(false, 3), FILL_RETRY * 8);
        assert_eq!(fill_retry(false, 40), CUT_RETRY_MAX);
        assert_eq!(fill_retry(true, 0), NO_ROOM_RETRY);
        assert_eq!(fill_retry(true, 5), NO_ROOM_RETRY);
    }

    #[test]
    fn a_fill_cut_again_and_again_gets_a_longer_bound_each_time() {
        assert_eq!(fill_timeout(0), FILL_TIMEOUT);
        assert_eq!(fill_timeout(1), FILL_TIMEOUT * 2);
        assert_eq!(fill_timeout(2), FILL_TIMEOUT * 4);
        assert_eq!(fill_timeout(40), FILL_TIMEOUT_MAX);
    }

    /// A first fill of a big repository on a loaded Mac took longer than `FILL_TIMEOUT` (cut at
    /// 1,800-1,806 s again and again, its partial pack cleared each time). At a fixed bound it never
    /// finished; with the bound read from the cut count on disk it finishes on its third try.
    #[test]
    fn a_fill_that_needs_longer_than_its_first_bound_finishes_on_its_third_try() {
        let dir = tempfile::tempdir().unwrap();
        let needs = Duration::from_secs(100 * 60);
        let mut tries = 0;
        loop {
            tries += 1;
            let ok = fill_timeout(fill_cuts(dir.path())) >= needs;
            record_fill_end(dir.path(), ok, false);
            if ok || tries == 10 {
                break;
            }
        }
        assert_eq!(tries, 3, "cut twice, finished on the third try");
        assert_eq!(fill_cuts(dir.path()), 0, "a finished fill clears the count");
        assert_eq!(fill_timeout(fill_cuts(dir.path())), FILL_TIMEOUT);
    }

    #[test]
    fn the_cut_count_grows_per_cut_fill_and_a_finished_fill_clears_it() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(fill_cuts(dir.path()), 0);
        assert_eq!(record_fill_end(dir.path(), false, false), 1);
        assert_eq!(record_fill_end(dir.path(), false, false), 2);
        // The floor's stop has its own 6 h wait and leaves the count alone.
        assert_eq!(record_fill_end(dir.path(), false, true), 2);
        assert_eq!(fill_cuts(dir.path()), 2);
        assert!(last_cut(dir.path()).is_some());
        assert_eq!(record_fill_end(dir.path(), true, false), 0);
        assert_eq!(fill_cuts(dir.path()), 0);
    }

    #[tokio::test]
    async fn a_mirror_whose_last_fill_was_cut_starts_no_fill_until_its_wait_ends() {
        let root = tempfile::tempdir().unwrap();
        let m = Mirrors::new(root.path().to_owned());
        let dir = m.dir("machine", "manaflow-ai/cmux");
        std::fs::create_dir_all(&dir).unwrap();
        // A fill cut just now, as a cache restarted since would find it on disk.
        record_fill_end(&dir, false, false);
        m.fill_later(dir.clone(), "http://127.0.0.1:9/never".to_owned(), None);
        assert!(!m.filling(&dir), "a fill started again right after one was cut");
    }

    #[test]
    fn a_filled_mirror_is_not_marked_partial_only() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("r.git");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(FILLED), b"").unwrap();
        Mirrors::mark_partial_only(&dir);
        assert!(!Mirrors::partial_only(&dir));
    }

    #[test]
    fn a_first_fill_asks_github_for_the_repository_size() {
        assert_eq!(
            api_repo_url("https://github.com/Manaflow-AI/cmux.git").as_deref(),
            Some("https://api.github.com/repos/Manaflow-AI/cmux")
        );
        assert_eq!(
            api_repo_url("https://github.com/o/r").as_deref(),
            Some("https://api.github.com/repos/o/r")
        );
        for other in [
            "http://127.0.0.1:9/o/r.git",
            "https://edge.example/o/r.git",
            "https://github.com/o/r/x.git",
        ] {
            assert_eq!(api_repo_url(other), None, "{other}");
        }
        // manaflow-ai/cmux's answer on 2026-11-26 was about this size.
        assert_eq!(
            api_size_bytes(br#"{"size": 16252928, "name": "cmux"}"#),
            Some(16_252_928 * 1024)
        );
        assert_eq!(api_size_bytes(b"{}"), None);
        assert_eq!(api_size_bytes(b"not json"), None);
    }

    #[test]
    fn a_filled_mirror_rolls_up_its_increments_and_drops_a_second_copy() {
        const G: u64 = 1 << 30;
        const M: u64 = 1 << 20;
        assert_eq!(consolidation(&[]), Consolidate::None);
        assert_eq!(consolidation(&[17 * G]), Consolidate::None);
        // A few increments beside the big pack wait.
        assert_eq!(consolidation(&[17 * G, 50 * M, 8 * M, 115 * M]), Consolidate::None);
        // gcp-codex-lane-5, 2026-11-28: 72 increments, 3.5 GiB, beside the 17 GiB pack.
        let mut lane5 = vec![17 * G];
        lane5.extend(std::iter::repeat_n(50 * M, 72));
        assert_eq!(consolidation(&lane5), Consolidate::Geometric);
        // fs-agent-lane-20: the repository several times over.
        assert_eq!(consolidation(&[17 * G, 17 * G, 17 * G, 16 * G]), Consolidate::Full);
        assert_eq!(consolidation(&[17 * G, 5 * G]), Consolidate::Full);
    }

    /// Leo's Mac, 2026-12-10: a finished first fill of manaflow-ai/cmux was followed by a full
    /// repack with a bitmap over all 4.37M objects. On an interactive Mac a first fill is left as
    /// the one pack it wrote; both kinds of rewrite wait for a quiet host.
    /// A server keeps its full repack with a bitmap.
    #[test]
    fn an_interactive_mac_never_rewrites_the_whole_repository_while_in_use() {
        use crate::quiet::Host;
        const G: u64 = 1 << 30;
        const M: u64 = 1 << 20;
        let busy = Host {
            interactive: true,
            user_idle: Some(Duration::ZERO),
            cpu_pct: Some(97.0),
            cpus: 15,
            free_memory_pct: Some(60),
        };
        let quiet = Host {
            interactive: true,
            user_idle: Some(Duration::from_secs(3600)),
            cpu_pct: Some(5.0),
            cpus: 15,
            free_memory_pct: Some(60),
        };
        // Before: every first fill ended in `repack -a -d --write-bitmap-index`.
        assert_eq!(after_fill(true, &Host::SERVER, &[17 * G]), Consolidate::Full);
        assert!(Host::SERVER.bitmaps());
        // After, on a Mac: the first fill's one pack stays as written, busy or quiet.
        assert_eq!(after_fill(true, &busy, &[17 * G]), Consolidate::None);
        assert_eq!(after_fill(true, &quiet, &[17 * G]), Consolidate::None);
        // A second copy of the repository: rewritten only once the Mac is quiet, without a bitmap.
        assert_eq!(after_fill(false, &busy, &[17 * G, 17 * G]), Consolidate::None);
        assert_eq!(after_fill(false, &quiet, &[17 * G, 17 * G]), Consolidate::Full);
        assert!(!quiet.bitmaps());
        // Many increments and a second copy on a busy Mac: defer the entire rewrite.
        let mut many = vec![17 * G, 6 * G];
        many.extend(std::iter::repeat_n(50 * M, 20));
        assert_eq!(after_fill(false, &busy, &many), Consolidate::None);
        // The increments alone roll up only when quiet.
        let mut lane5 = vec![17 * G];
        lane5.extend(std::iter::repeat_n(50 * M, 72));
        assert_eq!(after_fill(false, &busy, &lane5), Consolidate::None);
        assert_eq!(after_fill(false, &quiet, &lane5), Consolidate::Geometric);
        assert_eq!(after_fill(false, &Host::SERVER, &lane5), Consolidate::Geometric);
    }

    #[tokio::test]
    async fn a_full_rewrite_without_bitmaps_leaves_one_pack_and_no_bitmap() -> std::io::Result<()> {
        let up = tempfile::tempdir().unwrap();
        sh_git(up.path(), &["init", "-q", "-b", "main"]);
        std::fs::write(up.path().join("a"), "a").unwrap();
        sh_git(up.path(), &["add", "a"]);
        sh_git(
            up.path(),
            &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "a"],
        );
        let mirror = tempfile::tempdir().unwrap();
        sh_git(mirror.path(), &["init", "-q", "--bare"]);
        let url = format!("file://{}", up.path().display());
        sh_git(
            mirror.path(),
            &[
                "-c",
                "fetch.unpackLimit=1",
                "fetch",
                "-q",
                url.as_str(),
                "+refs/heads/*:refs/heads/*",
            ],
        );
        std::fs::write(up.path().join("b"), "b").unwrap();
        sh_git(up.path(), &["add", "b"]);
        sh_git(
            up.path(),
            &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "b"],
        );
        sh_git(
            mirror.path(),
            &[
                "-c",
                "fetch.unpackLimit=1",
                "fetch",
                "-q",
                url.as_str(),
                "+refs/heads/*:refs/heads/*",
            ],
        );
        assert_eq!(packs(mirror.path()).len(), 2);
        let mac = crate::quiet::Host { interactive: true, ..crate::quiet::Host::SERVER };
        // A previous attempt left the same layout. Another fill must not rewrite it yet.
        assert!(claim_repack(mirror.path(), SystemTime::now()));
        Mirrors::consolidate(mirror.path(), Consolidate::Full, &mac).await;
        assert_eq!(packs(mirror.path()).len(), 2);
        std::fs::remove_file(mirror.path().join(repack::LAST_REPACK))?;
        Mirrors::consolidate(mirror.path(), Consolidate::Full, &mac).await;
        assert_eq!(packs(mirror.path()).len(), 1);
        let bitmaps = std::fs::read_dir(mirror.path().join("objects/pack"))
            .unwrap()
            .flatten()
            .filter(|e| e.path().extension().is_some_and(|x| x == "bitmap"))
            .count();
        assert_eq!(bitmaps, 0);
        Ok(())
    }

    #[tokio::test]
    async fn a_consolidation_leaves_one_pack_and_counts_no_kept_one() {
        let up = tempfile::tempdir().unwrap();
        sh_git(up.path(), &["init", "-q", "-b", "main"]);
        let mirror = tempfile::tempdir().unwrap();
        sh_git(mirror.path(), &["init", "-q", "--bare"]);
        let url = up.path().to_str().unwrap().to_owned();
        for i in 0..4 {
            std::fs::write(up.path().join("a"), format!("{i}").repeat(4096)).unwrap();
            sh_git(up.path(), &["add", "a"]);
            sh_git(
                up.path(),
                &[
                    "-c",
                    "user.name=t",
                    "-c",
                    "user.email=t@t",
                    "commit",
                    "-q",
                    "-m",
                    &i.to_string(),
                ],
            );
            sh_git(
                mirror.path(),
                &["-c", "fetch.unpackLimit=1", "fetch", "-q", &url, "+refs/heads/*:refs/heads/*"],
            );
        }
        let n = packs(mirror.path()).len();
        assert!(n >= 3, "{n} packs");
        assert_eq!(pack_sizes(mirror.path()).len(), n);
        Mirrors::consolidate(mirror.path(), Consolidate::Full, &crate::quiet::Host::SERVER).await;
        assert_eq!(packs(mirror.path()).len(), 1);
        assert_eq!(sh_git(mirror.path(), &["rev-list", "--count", "main"]), "4");
        // A pack with a `.keep` beside it is not counted as one git may rewrite.
        let one = mirror.path().join("objects/pack").join(&packs(mirror.path())[0]);
        std::fs::write(one.with_extension("keep"), b"operator").unwrap();
        assert!(pack_sizes(mirror.path()).is_empty());
        sh_git(mirror.path(), &["fsck", "--no-progress"]);
    }

    #[tokio::test]
    async fn a_mirror_holding_part_of_the_repository_needs_only_the_rest() {
        let dir = tempfile::tempdir().unwrap();
        let pack = dir.path().join("objects/pack");
        std::fs::create_dir_all(&pack).unwrap();
        std::fs::write(pack.join("pack-a.pack"), vec![0u8; 4096]).unwrap();
        assert_eq!(pack_bytes(dir.path()), 4096);
        // No client: unknown, so the fill is left to the floor watch.
        assert_eq!(
            expected_fill_bytes(None, "https://github.com/o/r.git", None, dir.path()).await,
            None
        );
    }

    #[test]
    fn a_stopped_write_leaves_no_partial_pack() {
        let dir = tempfile::tempdir().unwrap();
        let pack = dir.path().join("objects/pack");
        std::fs::create_dir_all(&pack).unwrap();
        std::fs::create_dir_all(dir.path().join("objects/incoming-abc/pack")).unwrap();
        for name in
            ["tmp_pack_X1", "tmp_idx_X1", ".tmp-123-pack-a.pack", "pack-keep.pack", "pack-keep.idx"]
        {
            std::fs::write(pack.join(name), b"x").unwrap();
        }
        clear_partial_writes(dir.path());
        let mut left: Vec<String> = std::fs::read_dir(&pack)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        left.sort();
        assert_eq!(left, ["pack-keep.idx", "pack-keep.pack"]);
        assert!(!dir.path().join("objects/incoming-abc").exists());
    }

    fn age(path: &Path, secs: u64) {
        let t = SystemTime::now() - Duration::from_secs(secs);
        std::fs::File::options().write(true).open(path).unwrap().set_modified(t).unwrap();
    }

    #[test]
    fn a_sweep_gives_back_only_partial_writes_left_for_an_hour() {
        let root = tempfile::tempdir().unwrap();
        let mirror = root.path().join("lane-vm/github.com/o/r.git");
        let pack = mirror.join("objects/pack");
        std::fs::create_dir_all(&pack).unwrap();
        for name in ["tmp_pack_old", "tmp_pack_live", ".tmp-1-pack-old.pack", "pack-a.pack"] {
            std::fs::write(pack.join(name), vec![0u8; 1000]).unwrap();
        }
        let hour = STALE_PARTIAL.as_secs();
        age(&pack.join("tmp_pack_old"), hour + 60);
        age(&pack.join(".tmp-1-pack-old.pack"), hour + 60);
        age(&pack.join("pack-a.pack"), 10 * hour);
        age(&pack.join("tmp_pack_live"), 60);
        assert_eq!(sweep_stale_partial_writes(root.path()), (2, 2000));
        let mut left: Vec<String> = std::fs::read_dir(&pack)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        left.sort();
        assert_eq!(left, ["pack-a.pack", "tmp_pack_live"], "a pack and a live write stay");
        assert_eq!(sweep_stale_partial_writes(&root.path().join("missing")), (0, 0));
    }

    #[test]
    fn only_a_gone_fetchs_keep_counts_as_stale() {
        let here = this_host().expect("hostname");
        let me = std::process::id();
        assert!(keep_is_stale(&format!("fetch-pack {} on {here}\n", i32::MAX), Some(&here)));
        assert!(!keep_is_stale(&format!("fetch-pack {me} on {here}\n"), Some(&here)), "live");
        assert!(keep_is_stale(&format!("fetch-pack {me} on another-host\n"), Some(&here)));
        assert!(!keep_is_stale("", Some(&here)), "an empty keep is an operator's");
        assert!(!keep_is_stale("held by hand\n", Some(&here)));
        assert!(!keep_is_stale(&format!("receive-pack 1 on {here}"), Some(&here)));
        assert!(!keep_is_stale(&format!("fetch-pack {} on {here}", i32::MAX), None));
    }

    /// fs-agent-lane-34, 2026-11-27: a fill cut after `index-pack` left a 16 GB pack under its
    /// `fetch-pack` lock. The clear drops the lock and nothing else, so a repack can drop the pack.
    #[test]
    fn a_cut_fetchs_lock_goes_and_its_pack_stays() {
        let root = tempfile::tempdir().unwrap();
        let mirror = root.path().join("lane-vm/github.com/o/r.git");
        let pack = mirror.join("objects/pack");
        std::fs::create_dir_all(&pack).unwrap();
        let here = this_host().expect("hostname");
        for name in ["pack-cut.pack", "pack-cut.idx", "pack-live.pack", "pack-hand.pack"] {
            std::fs::write(pack.join(name), vec![0u8; 1000]).unwrap();
        }
        std::fs::write(pack.join("pack-cut.keep"), format!("fetch-pack {} on {here}\n", i32::MAX))
            .unwrap();
        let me = std::process::id();
        std::fs::write(pack.join("pack-live.keep"), format!("fetch-pack {me} on {here}\n"))
            .unwrap();
        std::fs::write(pack.join("pack-hand.keep"), b"").unwrap();
        assert_eq!(sweep_stale_partial_writes(root.path()), (1, 1000));
        let mut left: Vec<String> = std::fs::read_dir(&pack)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        left.sort();
        assert_eq!(
            left,
            [
                "pack-cut.idx",
                "pack-cut.pack",
                "pack-hand.keep",
                "pack-hand.pack",
                "pack-live.keep",
                "pack-live.pack"
            ]
        );
    }

    fn git_ok(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@t")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@t")
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    }

    /// A mirror whose packs hold upstream's tips but no ref names them (a cut fill): the next
    /// fill names the held tips, so its fetch negotiates from them; a tip it lacks stays unnamed.
    #[tokio::test]
    async fn a_fill_negotiates_from_the_tips_a_cut_fetch_left() {
        let tmp = tempfile::tempdir().unwrap();
        let up = tmp.path().join("up");
        std::fs::create_dir_all(&up).unwrap();
        git_ok(&up, &["init", "--quiet", "-b", "main"]);
        git_ok(&up, &["commit", "--quiet", "--allow-empty", "-m", "one"]);
        let held = git_ok(&up, &["rev-parse", "HEAD"]);
        let mirror = tmp.path().join("m.git");
        git_ok(tmp.path(), &["init", "--quiet", "--bare", "m.git"]);
        let url = up.to_string_lossy().into_owned();
        git_ok(&mirror, &["fetch", "--quiet", &url, "+refs/heads/*:refs/heads/*"]);
        git_ok(&mirror, &["repack", "-a", "-d", "-q"]);
        git_ok(&mirror, &["update-ref", "-d", "refs/heads/main"]);
        git_ok(&up, &["commit", "--quiet", "--allow-empty", "-m", "two"]);
        git_ok(&up, &["branch", "old", &held]);
        assert_eq!(Mirrors::adopt_held_tips(&mirror, &url, None).await, 1);
        let named = git_ok(&mirror, &["for-each-ref", "--format=%(refname)", KEPT_REFS]);
        assert_eq!(named, format!("{KEPT_REFS}{held}"));
        let empty = tmp.path().join("e.git");
        git_ok(tmp.path(), &["init", "--quiet", "--bare", "e.git"]);
        assert_eq!(Mirrors::adopt_held_tips(&empty, &url, None).await, 0, "no pack, no ask");
    }

    /// The writer's own bug: a stopped `git fetch` left `index-pack` running, which wrote its
    /// `tmp_pack_*` after the clear. A stop now ends the whole group, so a grandchild that would
    /// write a file after the stop never does.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_stop_ends_the_children_of_the_git_it_stops() {
        let dir = tempfile::tempdir().unwrap();
        let late = dir.path().join("tmp_pack_late");
        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c").arg(format!("(sleep 3; : > '{}') & sleep 30", late.display()));
        // The daemon's gits lead their groups (it has no terminal); a test run from one must ask.
        cmd.process_group(0);
        let got = run_watched(
            cmd,
            None,
            Duration::from_secs(60),
            Some(Box::new(|| Some("under the floor".to_owned()))),
        )
        .await;
        assert_eq!(got.err().as_deref(), Some("under the floor"));
        tokio::time::sleep(Duration::from_secs(5)).await;
        assert!(!late.exists(), "a child of the stopped process wrote after the stop");
    }

    #[test]
    fn a_fetch_the_floor_stopped_reads_no_room_though_clearing_its_pack_frees_the_disk() {
        let dir = tempfile::tempdir().unwrap();
        let pack = dir.path().join("objects/pack");
        std::fs::create_dir_all(&pack).unwrap();
        std::fs::write(pack.join("tmp_pack_X1"), b"x").unwrap();
        // The disk is under the floor while the stopped pack is there and above it once cleared.
        let room = |d: &Path| !d.join("objects/pack/tmp_pack_X1").exists();
        assert_eq!(after_stop(dir.path(), room), Fetched::NoRoom);
        assert!(!pack.join("tmp_pack_X1").exists());
        // A failure with room to spare is a plain failure: the next miss may try again soon.
        assert_eq!(after_stop(dir.path(), room), Fetched::Failed);
    }

    fn sh_git(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            // A fetch starts a detached `git maintenance run --auto`, which can repack or mark
            // packs behind the test's back and race its pack counts. Tests count packs, so off.
            .env("GIT_CONFIG_COUNT", "2")
            .env("GIT_CONFIG_KEY_0", "maintenance.auto")
            .env("GIT_CONFIG_VALUE_0", "false")
            .env("GIT_CONFIG_KEY_1", "gc.auto")
            .env("GIT_CONFIG_VALUE_1", "0")
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    }

    fn packs(dir: &Path) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(dir.join("objects/pack"))
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|n| n.ends_with(".pack"))
            .collect();
        names.sort();
        names
    }

    /// gcp-agent-lane-4, 2026-11-27: a fill timed out after its fetch wrote the whole pack and
    /// before it wrote a ref, and the next fill downloaded the whole repository again.
    #[tokio::test]
    async fn a_pack_a_cut_fill_finished_is_named_so_the_next_fill_fetches_only_the_rest() {
        let up = tempfile::tempdir().unwrap();
        sh_git(up.path(), &["init", "-q", "-b", "main"]);
        std::fs::write(up.path().join("a"), b"one").unwrap();
        sh_git(up.path(), &["add", "a"]);
        sh_git(
            up.path(),
            &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one"],
        );
        sh_git(up.path(), &["tag", "v1"]);
        let tip = sh_git(up.path(), &["rev-parse", "HEAD"]);
        let url = format!("file://{}", up.path().display());
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("m.git");
        assert!(Mirrors::init(&dir).await);
        assert_eq!(Mirrors::adopt_cut_fetch_packs(&dir, &url, None).await, 0, "no keep, no work");
        // A fetch this small is unpacked into loose objects; the real one is one pack.
        let mut args = vec!["-c", "fetch.unpackLimit=1", "fetch", "-q", url.as_str()];
        args.extend(REFSPECS);
        sh_git(&dir, &args);
        // What the cut fill left: the pack and fetch's keep on it, no ref.
        let before = packs(&dir);
        assert_eq!(before.len(), 1);
        let keep = dir.join("objects/pack").join(before[0].replace(".pack", ".keep"));
        std::fs::write(&keep, b"fetch-pack 2647434 on lane-vm\n").unwrap();
        sh_git(&dir, &["update-ref", "-d", "refs/heads/main"]);
        sh_git(&dir, &["update-ref", "-d", "refs/tags/v1"]);
        assert_eq!(sh_git(&dir, &["for-each-ref"]), "");

        assert_eq!(Mirrors::adopt_cut_fetch_packs(&dir, &url, None).await, 1);
        assert!(!keep.exists(), "the stale keep stays");
        assert_eq!(
            sh_git(&dir, &["for-each-ref", "--format=%(refname)"]),
            format!("{KEPT_REFS}{tip}")
        );
        // The next fill negotiates from the named tip: it writes no second pack.
        sh_git(&dir, &args);
        assert_eq!(packs(&dir), before, "the next fill downloaded the repository again");
    }

    #[tokio::test]
    async fn a_watch_stops_a_running_git_and_says_why() {
        let mut cmd = Command::new("sleep");
        cmd.arg("30");
        let started = std::time::Instant::now();
        let got = run_watched(
            cmd,
            None,
            Duration::from_secs(60),
            Some(Box::new(|| Some("under the floor".to_owned()))),
        )
        .await;
        assert_eq!(got.err().as_deref(), Some("under the floor"));
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    fn make_fake_mirror(m: &Mirrors, repo: &str, size: usize, age_secs: u64) -> PathBuf {
        let dir = m.dir("local", repo);
        std::fs::create_dir_all(dir.join("objects/pack")).unwrap();
        std::fs::write(
            dir.join("HEAD"),
            b"ref: refs/heads/main
",
        )
        .unwrap();
        std::fs::write(dir.join("objects/pack/pack-a.pack"), vec![b'x'; size]).unwrap();
        Mirrors::touch(&dir);
        age(&dir.join(LAST_USED), age_secs);
        dir
    }

    #[test]
    fn mirror_lru_eviction_removes_oldest_until_under_cap() {
        let root = tempfile::tempdir().unwrap();
        let m = Mirrors::new(root.path().to_owned())
            .with_max_bytes(50_000)
            .with_evict_grace(Duration::from_secs(60));
        let a = make_fake_mirror(&m, "org/oldest", 20_000, 600);
        let b = make_fake_mirror(&m, "org/middle", 20_000, 300);
        let c = make_fake_mirror(&m, "org/newest", 20_000, 120);

        let (count, bytes) = m.evict_over_cap(None);
        assert_eq!(count, 1);
        assert!(bytes >= 20_000);
        assert!(!a.exists(), "oldest mirror should be evicted");
        assert!(b.exists(), "middle mirror should remain");
        assert!(c.exists(), "newest mirror should remain");
        assert_eq!(m.eviction_stats(), (count, bytes));
    }

    #[test]
    fn mirror_lru_eviction_respects_touch_and_keep_target() {
        let root = tempfile::tempdir().unwrap();
        let m = Mirrors::new(root.path().to_owned())
            .with_max_bytes(45_000)
            .with_evict_grace(Duration::from_secs(60));
        let a = make_fake_mirror(&m, "org/a", 20_000, 900);
        let b = make_fake_mirror(&m, "org/b", 20_000, 600);
        let c = make_fake_mirror(&m, "org/c", 20_000, 300);

        // Keep A explicitly even though it is oldest -> B goes instead.
        let (count, _) = m.evict_over_cap(Some(&a));
        assert_eq!(count, 1);
        assert!(a.exists(), "explicit keep target must not be evicted");
        assert!(!b.exists(), "next oldest mirror should be evicted");
        assert!(c.exists());

        // Touch A so C becomes oldest, then tighten cap -> C goes instead of A.
        let m2 = Mirrors::new(root.path().to_owned())
            .with_max_bytes(25_000)
            .with_evict_grace(Duration::from_secs(60));
        Mirrors::touch(&a);
        age(&a.join(LAST_USED), 120);
        let (count, _) = m2.evict_over_cap(None);
        assert_eq!(count, 1);
        assert!(a.exists(), "recently touched mirror must survive");
        assert!(!c.exists(), "older mirror C should be evicted");
    }

    #[test]
    fn mirror_lru_eviction_skips_active_serve_locks_and_grace_window() {
        let root = tempfile::tempdir().unwrap();
        let m = Mirrors::new(root.path().to_owned())
            .with_max_bytes(10_000)
            .with_evict_grace(Duration::from_secs(600));
        let serving_dir = make_fake_mirror(&m, "org/serving", 20_000, 3600);
        let locked_dir = make_fake_mirror(&m, "org/filling", 20_000, 3500);
        let keeping_dir = make_fake_mirror(&m, "org/keeping", 20_000, 3400);
        let recent_dir = make_fake_mirror(&m, "org/recent", 20_000, 30);
        let idle_dir = make_fake_mirror(&m, "org/idle", 20_000, 1200);

        let guard = m.begin_serve(&serving_dir);
        age(&serving_dir.join(LAST_USED), 3600);
        let fill_lock = m.lock(&locked_dir);
        let _held_fill = fill_lock.try_lock().unwrap();
        let keep_lock = m.keep_lock(&keeping_dir);
        let _held_keep = keep_lock.try_lock().unwrap();

        let (count, _) = m.evict_over_cap(None);
        assert_eq!(count, 1, "only the idle unlocked mirror outside grace should be evicted");
        assert!(!idle_dir.exists());
        assert!(serving_dir.exists(), "mirror with active upload-pack guard must stay");
        assert!(locked_dir.exists(), "mirror with active fill lock must stay");
        assert!(keeping_dir.exists(), "mirror with active keep lock must stay");
        assert!(recent_dir.exists(), "mirror within grace window must stay");

        drop(guard);
        let (count, _) = m.evict_over_cap(None);
        assert_eq!(count, 1, "once serve guard drops, idle serving_dir can be evicted");
        assert!(!serving_dir.exists());
    }

    #[test]
    fn mirror_lru_eviction_disabled_when_cap_is_zero() {
        let root = tempfile::tempdir().unwrap();
        let m =
            Mirrors::new(root.path().to_owned()).with_max_bytes(0).with_evict_grace(Duration::ZERO);
        let a = make_fake_mirror(&m, "org/a", 20_000, 3600);
        assert_eq!(m.evict_over_cap(None), (0, 0));
        assert!(a.exists());
    }

    #[test]
    fn sweep_cleans_abandoned_evicting_dirs_with_dead_pid() {
        let root = tempfile::tempdir().unwrap();
        let m = Mirrors::new(root.path().to_owned());
        let abandoned = m.dir("local", "org/dead").with_file_name("dead.git.evicting-99999999-1");
        std::fs::create_dir_all(&abandoned).unwrap();
        std::fs::write(abandoned.join("blob"), vec![0u8; 4096]).unwrap();

        let (n, bytes) = sweep_stale_partial_writes(root.path());
        assert_eq!(n, 1);
        assert_eq!(bytes, 4096);
        assert!(!abandoned.exists());
    }
}

#[cfg(test)]
#[path = "mirror_keep_tests.rs"]
mod keep_tests;
