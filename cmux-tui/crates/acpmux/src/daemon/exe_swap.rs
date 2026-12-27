//! An update that moves this daemon's executable away (F9): the swap renames the old app bundle
//! under a backup folder (`nightly-update` moves it to `~/.local/state/nightly-update/backup/`)
//! and puts the new one at the installed path. The daemon outlives the app, so until now it kept
//! serving from the backup path, and clients that check their peer's executable refused it
//! (compendium app-and-daemons, "refused the acpmux socket peer: pid N runs .../backup/...").
//!
//! The daemon watches the identity of its installed executable and of every folder above it
//! (the home watch's kernel watch, `home_watch::Owned`, no polling). Once that path is replaced
//! or moved, and a file runs there again, it swaps make-before-break
//! (`cmux_supervise_core::make_before_break`):
//!
//! 1. start the new build beside this daemon: `<installed> --version` must answer;
//! 2. readiness: it answered within [`READY_WITHIN`]. A new build that does not run (a cut copy,
//!    another architecture, a refused signature) is dropped here and this daemon keeps serving;
//! 3. drain and exit for a KeepAlive launchd job; ask the manager to restart a one-shot
//!    launchd job or systemd unit. An unmanaged daemon starts `daemon run --take-over`
//!    of the installed path, which asks this daemon to hand the home over (agents kept) and
//!    serves it next. If that start ends before it asks, this daemon keeps serving.
//!
//! A swap that kept this daemon tries again by itself ([`RETRY_AFTER`]), and a client may ask for
//! it now (`_acpmux/shutdown` with `swapIfReplaced`, [`request_swap`]): the app does that instead
//! of stopping a daemon whose bundle an update replaced.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_supervise_core::{Swap, Swapped};

/// How long after the installed path changed a file there may take to become runnable (its
/// copy and chmod), looked at every [`BUILD_LOOK`].
// timeout: an update that leaves no runnable file is no build yet; the next change looks again.
const BUILD_WITHIN: Duration = Duration::from_secs(10);
const BUILD_LOOK: Duration = Duration::from_millis(100);
/// How long the new build may take to answer `--version`.
// timeout: a new build that hangs at its start is a failed readiness; the old daemon serves on.
pub(crate) const READY_WITHIN: Duration = Duration::from_secs(10);
/// How long a `--take-over` start has to reach its handover request before the swap reads it
/// as failed.
// timeout: a take-over start that never asks is a failed handover; the old daemon serves on.
const HANDOVER_WITHIN: Duration = Duration::from_secs(15);

/// After a swap that kept the old daemon (a new build that did not answer, a take-over start that
/// never asked in time under load), the watch tries again after each of these waits, as long as
/// the installed path still is not the file this daemon runs. Before, a failed swap waited for the
/// next change of the path, so the replaced daemon served on until the app stopped it: the app
/// cannot hand a daemon whose bundle an update replaced this launch's person key (it cannot check
/// that peer), and its stop left every chat without a daemon until a new one started (Leo's
/// NIGHTLY, 2026-11-22 23:44Z: the swap failed at :25, the app stopped the daemon at :35, 4.6 s
/// dark).
// timeout: not a deadline; the waits between swap attempts, each a `--version` and a take-over start.
pub(crate) const RETRY_AFTER: [Duration; 5] = [
    Duration::from_secs(5),
    Duration::from_secs(15),
    Duration::from_secs(30),
    Duration::from_secs(60),
    Duration::from_secs(120),
];

/// How long a swap the update watch started waits for chat starts in flight to finish. A swap
/// restarts the daemon, and a chat whose start it cut ended `chat.lost` even though every
/// running turn was handed over (a fleet lane host, 2026-11-30: `cmux chat --on auto` probes
/// lost while the self-update timer swapped builds every few minutes). A client's swap request
/// is not held: the app asks for it instead of stopping the daemon.
// timeout: hazard is a start that never ends; fallback is the swap, as before this hold.
pub(crate) const START_HOLD: Duration = Duration::from_secs(120);
const START_LOOK: Duration = Duration::from_millis(200);

/// Chat starts (`session/new` on this daemon) in flight now; see [`start_in_flight`].
static STARTS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// One chat start in flight, for as long as this lives.
pub(crate) struct StartInFlight(());

impl Drop for StartInFlight {
    fn drop(&mut self) {
        STARTS.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
    }
}

/// Mark a chat start in flight until the returned guard drops: the update watch holds a swap
/// while any is ([`START_HOLD`]).
pub(crate) fn start_in_flight() -> StartInFlight {
    STARTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    StartInFlight(())
}

/// Wait while `starts` is above zero, at most `bound`; whether none was left at the end.
pub(crate) async fn hold_for_starts(
    starts: &std::sync::atomic::AtomicUsize,
    bound: Duration,
) -> bool {
    let deadline = tokio::time::Instant::now() + bound;
    loop {
        if starts.load(std::sync::atomic::Ordering::Relaxed) == 0 {
            return true;
        }
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(START_LOOK).await;
    }
}

/// How long a swap the update watch started waits for the host to stop being overloaded (1-minute
/// load at or over its cores). A swap hands the home to a new process that reloads all state, and
/// on a loaded host that cold reload piles onto the load that is already there (a fleet host at
/// load 540: two swaps in four minutes, then the app, `cmux-tui` and `fseventsd` at 100%). The old
/// daemon keeps serving meanwhile. A client's swap request is not held.
// timeout: hazard is a host that never calms; fallback is the swap, as before this hold.
pub(crate) const LOAD_HOLD: Duration = Duration::from_secs(600);
const LOAD_LOOK: Duration = Duration::from_secs(5);

/// Wait while `overloaded` says so, looking every `look`, at most `bound`; whether the host was
/// calm at the end.
pub(crate) async fn hold_for_calm(
    mut overloaded: impl FnMut() -> bool,
    bound: Duration,
    look: Duration,
) -> bool {
    let deadline = tokio::time::Instant::now() + bound;
    loop {
        if !overloaded() {
            return true;
        }
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(look).await;
    }
}

/// End `hold` (a wait the watch started on its own) once the owner app is gone (`gone` turns or
/// is true), as if it ended calm. With the app gone no pane holds a connection, so the swap cuts
/// nothing a person sees; held on, it lands once the relaunched app's panes have connected again.
/// Leo's NIGHTLY, 2026-12-08 19Z-21Z: each nightly update quit the app, the new bundle replaced
/// this daemon, the watch held the swap for load, the app came back 2.5 s later and its version
/// handoff restarted the daemon under its fresh panes: one drop per update, 4 in 3 h. A daemon no
/// app owns never sees `gone` turn true, so nothing changes for it.
pub(crate) async fn until_owner_gone(
    mut gone: tokio::sync::watch::Receiver<bool>,
    hold: impl std::future::Future<Output = bool>,
) -> bool {
    let left = async move { gone.wait_for(|gone| *gone).await.is_ok() };
    tokio::select! {
        biased;
        true = left => true,
        held = hold => held,
    }
}

/// Run `hold`, a wait the update watch started on its own (the update lock, chat starts, an
/// overloaded host), unless a client asks for the swap meanwhile ([`request_swap`], `asked`):
/// `Some` with the hold's answer, or `None` when the ask cut it short. The watch sits in the hold,
/// not in its `select!`, so without this the app's ask went unheard until the hold ended: after a
/// Restart to Update on a loaded Mac the app waited its whole `swapWithin` (45 s) for the old
/// daemon, and no chat could start meanwhile (2026-12-01).
pub(crate) async fn unless_asked(
    asked: &tokio::sync::Notify,
    hold: impl std::future::Future<Output = bool>,
) -> Option<bool> {
    tokio::select! {
        biased;
        () = asked.notified() => None,
        held = hold => Some(held),
    }
}

/// How long a swap waits while a host update holds the host's update lock ([`update_lease_held`]).
/// That update installs, restarts this daemon itself and checks the new one, or puts the build it
/// ran back: either way it, not this watch, decides the restart. Before, the watch swapped on its
/// copy and again on its put-back (2026-12-01: the restart window held self-update five passes in
/// a row, and each pass's copy and put-back cost two restarts, ten for one build).
// timeout: hazard is an update that never ends; fallback is the swap, as before this hold.
pub(crate) const LEASE_HOLD: Duration = Duration::from_secs(900);
const LEASE_LOOK: Duration = Duration::from_secs(1);

/// Whether an update holds the host's update lock: the flock on `update.lease` in the default
/// acpmux home (`cli/host_lock.rs`), which the update's own process keeps for its whole length.
/// Tried shared and not waited for, and given back at once: an update that takes it in that
/// instant finds it held and runs at its next pass.
pub(crate) fn update_lease_held(lease: &Path) -> bool {
    let Ok(file) = std::fs::File::open(lease) else { return false };
    cmux_file_lock::FileLock::held_elsewhere(&file, cmux_file_lock::Kind::Shared).unwrap_or(false)
}

/// Whether the file at `installed` is the very build this process runs, byte for byte (Linux:
/// `/proc/self/exe` still reads the file this process started from, whatever replaced its path).
/// An update that put back the build it replaced leaves such a file: nothing to swap to.
pub(crate) fn same_build(installed: &Path) -> bool {
    #[cfg(target_os = "linux")]
    {
        same_bytes(Path::new("/proc/self/exe"), installed)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = installed;
        false
    }
}

/// Whether `a` and `b` hold the same bytes; false when either cannot be read. Only Linux reads
/// its own executable this way (`same_build`).
#[cfg(any(target_os = "linux", test))]
pub(crate) fn same_bytes(a: &Path, b: &Path) -> bool {
    use std::io::Read as _;
    let (Ok(mut fa), Ok(mut fb)) = (std::fs::File::open(a), std::fs::File::open(b)) else {
        return false;
    };
    let (Ok(ma), Ok(mb)) = (fa.metadata(), fb.metadata()) else { return false };
    if ma.len() != mb.len() {
        return false;
    }
    let (mut ba, mut bb) = (vec![0u8; 1 << 16], vec![0u8; 1 << 16]);
    loop {
        let Ok(n) = fa.read(&mut ba) else { return false };
        if n == 0 {
            return true;
        }
        if fb.read_exact(bb.get_mut(..n).unwrap_or_default()).is_err() || ba.get(..n) != bb.get(..n)
        {
            return false;
        }
    }
}

/// The installed path and its identity when the watch started (or when it last found the same
/// build there again), for [`replaced`] and a client's swap request ([`request_swap`]).
static WATCHED: std::sync::Mutex<Option<(PathBuf, super::home_watch::Owned)>> =
    std::sync::Mutex::new(None);
/// A client asked for the swap now (`_acpmux/shutdown` with `swapIfReplaced`).
static SWAP_NOW: tokio::sync::Notify = tokio::sync::Notify::const_new();

/// Why the installed executable is no longer the file this daemon runs, when a runnable build
/// is there now; `None` when it is the same file, the watch is off, or no build runs there yet.
pub(crate) fn replaced() -> Option<String> {
    let (installed, owned) = WATCHED.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
    let why = owned.lost()?;
    runnable(&installed).then_some(why)
}

/// A client's swap request: when an update replaced this daemon's executable and a build runs at
/// the installed path, the watch swaps to it now, make-before-break, instead of the client's stop
/// (the old daemon serves until the new build asks for the home; if it never does, it serves
/// on). Returns why, or `None` (no update to swap to): then the client's stop goes on.
pub(crate) fn request_swap() -> Option<String> {
    let why = replaced()?;
    SWAP_NOW.notify_one();
    Some(why)
}

/// How long the folder this daemon's executable is in may stay gone, with no build back there,
/// before the daemon exits. A daemon started from an app in a job's temporary folder ran on, with
/// no parent, after the job ended and the folder was deleted: it held the account's acpmux home
/// for hours from an app no one could start again. An update moves a bundle away and puts the new
/// one there within seconds, well inside this bound; a host update holding the update lock is
/// waited for first ([`LEASE_HOLD`]).
pub(crate) const INSTALL_GONE_EXIT: Duration = Duration::from_secs(300);
/// How often a gone install folder is looked at again while it stays gone.
const INSTALL_GONE_LOOK: Duration = Duration::from_secs(15);

/// [`INSTALL_GONE_EXIT`], shortened by `ACPMUX_TEST_INSTALL_GONE_EXIT_MS` in every build (the
/// daemon lifecycle test).
fn install_gone_exit() -> Duration {
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_INSTALL_GONE_EXIT_MS").ok().and_then(|v| v.parse().ok())
    {
        return Duration::from_millis(ms);
    }
    INSTALL_GONE_EXIT
}

/// Whether the folder `installed` is in is gone (not found; one that cannot be read is not gone).
pub(crate) fn install_gone(installed: &Path) -> bool {
    installed.parent().is_some_and(|dir| {
        std::fs::symlink_metadata(dir).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
    })
}

/// Why the watch ended: the daemon stops either way.
pub(super) enum Ended {
    /// The new build took over a KeepAlive launchd job: exit for launchd to start it.
    ForLaunchd,
    /// The folder this daemon runs from has been gone [`INSTALL_GONE_EXIT`] with no build back
    /// there: exit, not restart (nothing could start from it again).
    InstallGone(String),
}

/// What woke the watch.
enum Wake {
    /// The kernel watch saw the path or a folder above it change.
    Changed,
    /// A client asked for the swap ([`request_swap`]).
    Asked,
    /// The wait after a failed swap ended ([`RETRY_AFTER`]).
    Retry,
}

/// Watch the installed executable; swap once an update replaced it. The path, its identity and
/// the kernel watch are taken here, when this is called (before the daemon says ready: an update
/// right after ready is then a change, never the baseline); the future resolves only to exit for a KeepAlive job.
pub(super) fn watch(
    args: Vec<String>,
) -> impl std::future::Future<Output = Ended> + Send + 'static {
    let start = start();
    if let Some((installed, owned, _, _)) = &start {
        *WATCHED.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((installed.clone(), owned.clone()));
    }
    async move {
        let Some((installed, mut owned, _watcher, mut rx)) = start else {
            return std::future::pending().await;
        };
        let mut watching = true;
        // The next wait after a failed swap, by attempt; none after the last.
        let mut failed = 0usize;
        // Since when the install folder has been gone ([`install_gone`]), while it is.
        let mut gone_since: Option<Instant> = None;
        let gone_exit = install_gone_exit();
        // lifetime-ok: this watcher is intentionally long-lived and wakes on kernel events or bounded retries.
        loop {
            let retry = failed.checked_sub(1).and_then(|i| RETRY_AFTER.get(i)).copied();
            let mut wake = tokio::select! {
                got = rx.recv(), if watching => match got {
                    Some(()) => Wake::Changed,
                    None => {
                        watching = false;
                        continue;
                    }
                },
                () = SWAP_NOW.notified() => Wake::Asked,
                () = tokio::time::sleep(retry.unwrap_or(Duration::MAX)), if retry.is_some() => Wake::Retry,
                () = tokio::time::sleep(INSTALL_GONE_LOOK.min(gone_exit)), if gone_since.is_some() => Wake::Changed,
            };
            let Some(why) = owned.lost() else {
                failed = 0;
                continue;
            };
            // A host update holds the update lock: it restarts this daemon itself, or puts back
            // the build it replaced ([`LEASE_HOLD`]). Wait for it, then look again.
            let lease = crate::config::default_home().join("update.lease");
            if !matches!(wake, Wake::Asked) && update_lease_held(&lease) {
                tracing::info!(
                    "update: {why}; a host update holds the update lock, so it restarts this daemon itself: the swap waits up to {}s",
                    LEASE_HOLD.as_secs()
                );
                match unless_asked(
                    &SWAP_NOW,
                    hold_for_calm(|| update_lease_held(&lease), LEASE_HOLD, LEASE_LOOK),
                )
                .await
                {
                    None => wake = Wake::Asked,
                    Some(false) => tracing::warn!(
                        "update: the host update still holds the lock after {}s; swapping anyway",
                        LEASE_HOLD.as_secs()
                    ),
                    Some(true) => {}
                }
            }
            if owned.lost().is_none() {
                failed = 0;
                gone_since = None;
                continue;
            }
            // The folder it runs from is gone (a job's temporary app deleted under it): no build
            // comes back there, so past the bound the daemon exits rather than serve on from it.
            if install_gone(&installed) {
                let since = *gone_since.get_or_insert_with(Instant::now);
                if since.elapsed() >= gone_exit {
                    return Ended::InstallGone(format!(
                        "{why}; the folder of {} has been gone {}s with no build back there",
                        installed.display(),
                        since.elapsed().as_secs()
                    ));
                }
                tracing::info!(
                    "update: {why}; the folder of {} is gone: this daemon exits if no build is back there within {}s",
                    installed.display(),
                    gone_exit.saturating_sub(since.elapsed()).as_secs()
                );
                continue;
            }
            gone_since = None;
            // The same build back at the installed path (an update put back the one it replaced,
            // or wrote this build again): no restart, only a new baseline.
            if runnable(&installed)
                && same_build(&installed)
                && let Some(now) = super::home_watch::Owned::now(&[&installed])
            {
                tracing::info!("update: {why}, but with this very build: no swap");
                *WATCHED.lock().unwrap_or_else(|e| e.into_inner()) =
                    Some((installed.clone(), now.clone()));
                owned = now;
                failed = 0;
                continue;
            }
            // The move, the new copy and its mode are separate steps of the update, and the last
            // (a chmod) changes no identity the watch sees: look again until a file runs.
            let mut waited = Duration::ZERO;
            while !runnable(&installed) && waited < BUILD_WITHIN {
                tokio::time::sleep(BUILD_LOOK).await;
                waited += BUILD_LOOK;
            }
            if !runnable(&installed) {
                tracing::info!("update: {why}; waiting for a build at {}", installed.display());
                continue;
            }
            // Who asked for the update, in this line and the host's restart ledger file.
            let asked = dirs::home_dir().map_or_else(
                || crate::update_caller::UNKNOWN.to_owned(),
                |home| {
                    caller_of_swap(
                        &home,
                        &crate::config::home(),
                        &why,
                        &installed,
                        std::time::SystemTime::now(),
                    )
                },
            );
            if !matches!(wake, Wake::Asked) {
                let held = STARTS.load(std::sync::atomic::Ordering::Relaxed);
                if held > 0 {
                    tracing::info!(
                        "update: {held} chat start(s) in flight; holding the swap up to {}s",
                        START_HOLD.as_secs()
                    );
                    match unless_asked(&SWAP_NOW, hold_for_starts(&STARTS, START_HOLD)).await {
                        None => wake = Wake::Asked,
                        Some(false) => tracing::warn!(
                            "update: chat starts still in flight after {}s; swapping anyway",
                            START_HOLD.as_secs()
                        ),
                        Some(true) => {}
                    }
                }
            }
            if !matches!(wake, Wake::Asked)
                && crate::gauges::host_overloaded()
                && super::owner_exit::owner_gone()
            {
                tracing::info!(
                    "update: the host is overloaded, but the owner app is gone: swapping now, before its panes connect again"
                );
            } else if !matches!(wake, Wake::Asked) && crate::gauges::host_overloaded() {
                tracing::info!(
                    "update: the host is overloaded; holding the swap up to {}s",
                    LOAD_HOLD.as_secs()
                );
                match unless_asked(
                    &SWAP_NOW,
                    until_owner_gone(
                        super::owner_exit::gone_watch(),
                        hold_for_calm(crate::gauges::host_overloaded, LOAD_HOLD, LOAD_LOOK),
                    ),
                )
                .await
                {
                    None => wake = Wake::Asked,
                    Some(false) => tracing::warn!(
                        "update: host still overloaded after {}s; swapping anyway",
                        LOAD_HOLD.as_secs()
                    ),
                    Some(true) => {}
                }
            }
            match wake {
                Wake::Changed => {
                    tracing::warn!(
                        "update: {why}; swapping to the build at {} ({asked})",
                        installed.display()
                    )
                }
                Wake::Asked => tracing::warn!(
                    "update: {why}; a client asked for the swap; swapping to the build at {} ({asked})",
                    installed.display()
                ),
                Wake::Retry => tracing::warn!(
                    "update: {why}; trying the swap again (attempt {}) to the build at {} ({asked})",
                    failed + 1,
                    installed.display()
                ),
            }
            let installed = installed.clone();
            let args = args.clone();
            match tokio::task::spawn_blocking(move || {
                let mut steps = ExeSwap { installed, args, restart: service_restart() };
                let outcome = cmux_supervise_core::make_before_break(&mut steps, READY_WITHIN);
                (outcome, steps.restart)
            })
            .await
            {
                Ok((Swapped::New, ServiceRestart::ExitForLaunchd)) => return Ended::ForLaunchd,
                Ok((Swapped::New, _)) => return std::future::pending().await,
                Ok((Swapped::KeptOld(why), _)) => {
                    failed += 1;
                    let next = RETRY_AFTER.get(failed - 1).map_or_else(
                        || "at the next change or a client's ask".to_owned(),
                        |d| format!("in {}s", d.as_secs()),
                    );
                    tracing::warn!(
                        "update: the new build did not take over; this daemon serves on, trying again {next}: {why}"
                    );
                }
                Err(e) => {
                    failed += 1;
                    tracing::warn!("update: the swap task: {e}");
                }
            }
        }
    }
}

type Started = (
    PathBuf,
    super::home_watch::Owned,
    crate::agent_host::record_watch::DirWatch,
    tokio::sync::mpsc::Receiver<()>,
);

/// The installed path, its identity now, and a kernel watch on it and every folder above it.
fn start() -> Option<Started> {
    let installed = std::env::current_exe().ok()?;
    let Some(owned) = super::home_watch::Owned::now(&[&installed]) else {
        tracing::warn!("update watch off: {} cannot be read", installed.display());
        return None;
    };
    let (tx, rx) = tokio::sync::mpsc::channel::<()>(1);
    let mut paths: Vec<PathBuf> = installed.ancestors().map(Path::to_path_buf).collect();
    if let Ok(resolved) = std::fs::canonicalize(&installed) {
        paths.extend(resolved.ancestors().map(Path::to_path_buf));
    }
    paths.retain(|p| !p.as_os_str().is_empty() && p != Path::new("/"));
    paths.sort();
    paths.dedup();
    let Some(watcher) = crate::agent_host::record_watch::DirWatch::start_identities(&paths, {
        move || {
            let _ = tx.try_send(());
            tx.is_closed()
        }
    }) else {
        tracing::warn!("update watch off: no watch on {}", installed.display());
        return None;
    };
    Some((installed, owned, watcher, rx))
}

/// The swap's caller as its log line names it ("asked by host-a host update, from B1 to B2", or
/// "caller unknown" when the updater left no fresh record: an older one), after appending the
/// swap's row to the ledger under `home`; the record is read in `acpmux`, the daemon's acpmux home.
pub(super) fn caller_of_swap(
    home: &Path,
    acpmux: &Path,
    why: &str,
    installed: &Path,
    now: std::time::SystemTime,
) -> String {
    let caller = crate::update_caller::read(acpmux, now);
    let row_why = format!("{why}; swapping to the build at {}", installed.display());
    crate::update_caller::record(home, "exe swap", caller.as_ref(), &row_why, now);
    crate::update_caller::swap_note(caller.as_ref())
}

/// A regular file this user may run.
fn runnable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// The swap's steps for this daemon.
struct ExeSwap {
    installed: PathBuf,
    /// This daemon's own arguments, after its executable.
    args: Vec<String>,
    restart: ServiceRestart,
}

impl Swap for ExeSwap {
    type New = cmux_process::Child;

    fn start_new(&mut self) -> Result<cmux_process::Child, String> {
        // lifetime-ok: wait_timeout reaps readiness; Child drop ends it on timeout/error.
        cmux_process::Command::new(&self.installed)
            .arg("--version")
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::null())
            .spawn()
            .map_err(|e| format!("{}: {e}", self.installed.display()))
    }

    fn ready(&mut self, new: &mut cmux_process::Child, deadline: Instant) -> Result<(), String> {
        let left = deadline.saturating_duration_since(Instant::now());
        let status = new
            .wait_timeout(left)
            .map_err(|e| format!("--version: {e}"))?
            .ok_or("no answer to --version")?;
        if !status.success() {
            return Err(format!("--version exited {status}"));
        }
        Ok(())
    }

    fn hand_over(&mut self, _new: &mut cmux_process::Child) -> Result<(), String> {
        match &self.restart {
            ServiceRestart::ExitForLaunchd => return Ok(()),
            ServiceRestart::Command(restart) => {
                let Some((program, args)) = restart.split_first() else {
                    return Err("empty service-manager restart command".into());
                };
                let command = restart.join(" ");
                let status = cmux_process::Command::new(program)
                    .args(args)
                    .stdin(cmux_process::Stdio::null())
                    .status()
                    .map_err(|e| format!("{command}: {e}"))?;
                restart_outcome(&command, status)?;
                tracing::info!("update: handed over to the new build through {command}");
                return Ok(());
            }
            ServiceRestart::SupervisedButUnresolved { label, pid } => {
                return Err(format!(
                    "launchd job {label} supervises pid {pid}, but its current job could not be resolved; refusing detached takeover"
                ));
            }
            ServiceRestart::Unmanaged => {}
        }
        let (stdout, stderr) = successor_output(&crate::config::home().join("daemon.log"));
        // Its own session, so this daemon's stop does not end it.
        // lifetime-ok: this child is polled through the handover deadline, then reaped or detached.
        let mut successor = cmux_process::Command::new(&self.installed);
        // A daemon started from a chat's shell by an older build kept that chat's marks; the
        // successor drops them (`STARTER_SESSION_MARKS`).
        for k in super::STARTER_SESSION_MARKS {
            successor.env_remove(k);
        }
        // Nor its starter's turn values and git context (`config::is_caller_scoped_key`): a
        // daemon an older build started from a git hook hands the successor none of it.
        for k in crate::config::inherited_caller_scoped_keys() {
            successor.env_remove(k);
        }
        // The variables a daemon is started without (`cmux_process::agent_env`).
        for name in crate::config::not_for_daemon() {
            successor.env_remove(name);
        }
        // It follows the owner this daemon follows now (a relaunched app adopted after an update,
        // `owner_exit::adopt_if_relaunched`), not the pid this daemon inherited, which an update
        // quit; and it learns the owner's executable, so it can adopt the relaunched app too.
        if let Some(pid) = crate::owner_exit::current_pid() {
            successor.env(crate::owner_exit::OWNER_APP_PID_ENV, pid.to_string());
        }
        if let Some(exe) = crate::owner_exit::current_exe() {
            successor.env(crate::owner_exit::OWNER_APP_EXE_ENV, exe);
        }
        // The unmanaged path must not inherit a launchd marker from the daemon that spawned it.
        successor.env_remove("XPC_SERVICE_NAME");
        let mut child = successor
            .args(handover_args(&self.args))
            .stdin(cmux_process::Stdio::null())
            .stdout(stdout)
            .stderr(stderr)
            .new_session()
            .spawn()
            .map_err(|e| format!("{}: {e}", self.installed.display()))?;
        // It took over once it asked this daemon to hand over (`supervision::stopping` holds the
        // handover's cause); it failed if it ended before that. A failed one ends with `child`.
        let deadline = Instant::now() + HANDOVER_WITHIN;
        loop {
            if super::supervision::handing_over() {
                child.detach("the take-over daemon serves this home after this daemon stops");
                return Ok(());
            }
            if let Ok(Some(status)) = child.try_wait() {
                return Err(format!("the take-over start exited {status} before it asked"));
            }
            if Instant::now() >= deadline {
                return Err("the take-over start never asked to take over".into());
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn abort(&mut self, new: cmux_process::Child) {
        // Dropped, it ends and is reaped (`cmux_process::Child`).
        drop(new);
    }
}

/// Where the take-over daemon writes: this home's daemon log, as a daemon a command starts does
/// (`spawn_detached`). It wrote nowhere before, so after the first update a daemon's log stopped
/// for good, and a disconnect after it left no line. A log that cannot be opened leaves it none.
fn successor_output(log: &Path) -> (cmux_process::Stdio, cmux_process::Stdio) {
    let opened = super::open_daemon_log(log).and_then(|out| Ok((out.try_clone()?, out)));
    match opened {
        Ok((out, err)) => (out.into(), err.into()),
        Err(e) => {
            tracing::warn!("update: the take-over daemon writes no log: {e:#}");
            (cmux_process::Stdio::null(), cmux_process::Stdio::null())
        }
    }
}

/// This daemon's arguments (after its executable: `daemon run ...`, or `acp daemon run ...` as
/// `cmux-tui`) for its successor, with `--take-over` right after `run`. Its fds are not the
/// successor's, so `--ready-fd` and `--person-key-fd` stay out (the app that holds the person key
/// gives it again when it checks the daemon it started, `hub/person.rs`), and so do the flags of
/// an earlier restart's exec in place (`--handoff-*`, `daemon/handoff.rs`).
pub(super) fn handover_args(args: &[String]) -> Vec<String> {
    let (run, rest) = super::handoff::split_run(args);
    let mut out: Vec<String> = args.iter().take(run).cloned().collect();
    out.push("--take-over".into());
    out.extend(rest);
    out
}

/// What the end of the service manager's restart command says about the handover. Exit 0: the
/// restart was queued. Killed by SIGTERM: the stop was issued already. The command runs as this
/// daemon's child, so it is in the job it restarts (systemd's unit cgroup, launchd's job), and the
/// manager's stop of that job (`restart --no-block`, `kickstart -k`) sends SIGTERM to it too, in
/// the moment between queueing the restart and exiting. Before this, every hourly update logged
/// "the new build did not take over ... exited signal: 15 (SIGTERM)" while the new build served
/// 0.9 s later (cmuxterm-hq #19255, findings 2026-11-22 section 2).
///
/// Signal 15 alone decides it, not this daemon's own stop flag (`supervision::stopping`): the
/// daemon's SIGTERM is read on the async runtime after its sender is looked up, so the flag can
/// trail the reap of this child, and waiting for it would only add a race. Any other signal or
/// exit code is a failed handover, and this daemon serves on.
fn restart_outcome(command: &str, status: std::process::ExitStatus) -> Result<(), String> {
    use std::os::unix::process::ExitStatusExt as _;
    if status.success() || status.signal() == Some(libc::SIGTERM) {
        Ok(())
    } else {
        Err(format!("{command} exited {status}"))
    }
}

/// How this daemon's lifecycle owner should receive an executable swap.
#[derive(Debug, PartialEq, Eq)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
enum ServiceRestart {
    /// No service manager owns this daemon, so a detached handover is safe.
    Unmanaged,
    /// This job has unconditional KeepAlive; leaving the normal shutdown path restarts it.
    ExitForLaunchd,
    /// Restart through the service manager that owns this daemon.
    Command(Vec<String>),
    /// A launchd marker is present, but its current job could not be resolved to this PID.
    /// Treating this as unmanaged would create a second daemon outside launchd.
    SupervisedButUnresolved { label: String, pid: u32 },
}

/// The service manager's own restart plan for the job that runs this daemon.
fn service_restart() -> ServiceRestart {
    if super::managed_by_acpmux_unit() {
        return ServiceRestart::Command(
            [
                "systemctl",
                "--user",
                "restart",
                "--no-block",
                crate::daemon_service::SYSTEMD_SERVICE,
            ]
            .map(String::from)
            .to_vec(),
        );
    }
    #[cfg(target_os = "macos")]
    {
        let Some(label) = std::env::var("XPC_SERVICE_NAME").ok() else {
            return ServiceRestart::Unmanaged;
        };
        if !is_acpmux_launchd_label(&label) {
            // Terminal and GUI applications also export XPC_SERVICE_NAME. Only an acpmux
            // LaunchAgent/LaunchDaemon label proves that launchd owns this daemon.
            return ServiceRestart::Unmanaged;
        }
        // SAFETY: getuid has no preconditions.
        let uid = unsafe { libc::getuid() };
        let pid = std::process::id();
        #[allow(
            clippy::needless_return,
            reason = "the cfg(not(macos)) tail follows on other OSes"
        )]
        return launchd_restart_plan(&label, uid, pid, |job| {
            let output =
                cmux_process::Command::new("launchctl").args(["print", job]).output().ok()?;
            output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned())
        });
    }
    #[cfg(not(target_os = "macos"))]
    ServiceRestart::Unmanaged
}

/// Whether an XPC marker names one of acpmux's launchd jobs.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn is_acpmux_launchd_label(label: &str) -> bool {
    label == crate::daemon_service::LAUNCHD_LABEL
        || label.starts_with(crate::daemon::login_placement::LABEL_PREFIX)
}

/// Resolve a launchd-owned daemon before choosing its manager restart command.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn launchd_restart_plan(
    label: &str,
    uid: u32,
    pid: u32,
    mut print: impl FnMut(&str) -> Option<String>,
) -> ServiceRestart {
    let gui = format!("gui/{uid}/{label}");
    // The Background domain: a Mac with no GUI login loads com.acpmux.daemon here. Unprobed, the handover fell
    // through to `kickstart -k gui/UID/LABEL`, which launchd answers 113 (no such service), so every update logged
    // "the new build did not take over" and the daemon was restarted again and again.
    let user = format!("user/{uid}/{label}");
    let system = format!("system/{label}");
    let mut gui_without_pid = false;
    let mut user_loaded = false;
    for job in [&gui, &user, &system] {
        let output = print(job);
        if job == &user {
            user_loaded = output.is_some();
        }
        let owner = output
            .as_deref()
            .and_then(|text| launchd_field(text, "pid"))
            .and_then(|pid| pid.parse::<u32>().ok());
        if job == &gui {
            gui_without_pid = owner.is_none();
        }
        if owner == Some(pid) {
            let keepalive = output
                .as_deref()
                .and_then(|text| launchd_field(text, "properties"))
                .is_some_and(|props| props.split('|').any(|prop| prop.trim() == "keepalive"));
            if keepalive {
                return ServiceRestart::ExitForLaunchd;
            }
            // The per-home Aqua job is deliberately one-shot. A clean exit alone leaves it down.
            return ServiceRestart::Command(vec![
                "launchctl".into(),
                "kickstart".into(),
                "-k".into(),
                job.clone(),
            ]);
        }
    }
    // The legacy LaunchAgent has a stable, exact label. If launchctl's GUI output is
    // unavailable or has no parseable pid, keep the old label-specific handoff rather
    // than detaching a second daemon. Hashed LaunchDaemon labels remain fail-closed.
    if label == crate::daemon_service::LAUNCHD_LABEL && gui_without_pid {
        return ServiceRestart::Command(vec![
            "launchctl".into(),
            "kickstart".into(),
            "-k".into(),
            if user_loaded { user } else { gui },
        ]);
    }
    ServiceRestart::SupervisedButUnresolved { label: label.into(), pid }
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn launchd_field<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    // launchctl indents job fields by one tab; resource coalitions have their own nested fields.
    text.lines().find_map(|line| {
        let (name, value) = line.strip_prefix('\t').unwrap_or(line).split_once(" = ")?;
        (name == key).then_some(value)
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "exe_swap_tests.rs"]
mod tests;
