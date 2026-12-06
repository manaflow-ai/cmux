//! The `cloud` role on Linux: one worker thread that blocks in `poll` over
//! the role's control socket, inotify on `/var/lib/cmux` (the driver's
//! `bind.json`), the agent socket and its clients, and the daemon's
//! activity stream, with the senders' earliest deadline as the timeout.
//! There is no tick; an idle bound machine wakes once per heartbeat.
//!
//! Resume comes from the supervisor (`HostEvent::Resumed`, its clock-set
//! wake or its pause watch's, after a metadata read confirmed the id),
//! replacing the interim agent's `OnClockChange` timer. A
//! `{"resume": true}` socket line still works.

use crate::json::JsonField;
use std::fs::{self, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_server::cloud_http::JsonPoster;
use cmux_server_core::install_key::{InstallKey, SystemRandom};
use cmux_server_core::role::{HostEvent, Role, RoleContext, RoleError, StopContext};
use serde_json::{Value, json};

use super::agent_socket::listen;
use super::carrier_server::{BindGeneration, CarrierServer, Resumes};
use super::client::{BindResult, CloudClient, Http, Store, ensure_install_key, ensure_wg_key};
use super::github;
use super::github_minter::{Ask, Minter, Stop};
use super::handoff::{self, HandoffReport};
use super::sender::{Answer, Backoff, OpRequest};
use super::session::Session;
use super::trajectory::Layout;
use super::trajectory_thread::{AcpmuxImporter, Trajectories};
use super::wire::{
    AGENT_SOCKET, AGENT_STATE_FILE, BIND_FILE, BOUND_FILE, Bound, DAEMON_ACTIVITY_CAPABILITY,
    DAEMON_INFO_FILE, DAEMON_SOCKET_FILE, DESKTOP_CAPABILITY, DESKTOP_SOCKET_UNIT, DaemonInfo,
    STATE_DIR, daemon_info_from_identify, heartbeat_ms_for,
};
use crate::config::Paths;
use crate::daemon_spec::{ROOT_HOME, WORK_HOME, WORK_USER, binary_path};
use crate::linux::fds::Inotify;
use crate::linux::spawn::lookup_user;

/// The dev-only heartbeat test override (read once at role start).
pub const HEARTBEAT_ENV: &str = "CMUX_VM_AGENT_HEARTBEAT_MS";
/// Where a trajectory restore stages its bundles (the work user's, 0700).
pub const TRAJECTORY_STAGING: &str = "/var/lib/cmux-trajectory-restore";
const MAX_LINE: usize = 64 * 1024;
/// The ceiling of the activity stream's reconnect backoff (`Worker::activity_reset`).
const ACTIVITY_RETRY_MAX_MS: u64 = 5_000;
/// How often a session host without `subscribe-activity` is asked again. One `identify` that
/// answered without it used to latch the stream off for the process's life: a session host that
/// came up (or was swapped) later stayed `blind_report`, never paused.
const ACTIVITY_UNSUPPORTED_RETRY_MS: u64 = 30_000;

/// What the Auto mode socket runs when `_acpmux/watchdog_hold` says the VM is about to pause: every Cloud poster's
/// idle keep-alive closes while the guest still runs, every request in flight fails, and none goes out until the
/// resume ([`cmux_server::cloud_http::pausing_now`], cmux#68285). It was `network_changed`, which fails only the
/// requests in flight: the idle pools (carrier ticket asks, reports, the heartbeat sender) stayed open, and the far
/// end's answer or idle close woke the paused VM (cmuxterm-hq run 46583327754, 1 h round: `lastrcv=4` on this
/// process's socket to `:443` at the 05:04:39Z wake).
pub(crate) const PAUSE_HOOK: fn() = cmux_server::cloud_http::pausing_now;

pub(crate) fn log_line(line: &str) {
    log(line);
}

fn log(line: &str) {
    eprintln!("cmux-host: cloud: {line}");
}

pub(crate) fn wall_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

fn random_unit() -> f64 {
    let mut buf = [0u8; 4];
    // SAFETY: writes at most 4 bytes into `buf`.
    let n = unsafe { libc::getrandom(buf.as_mut_ptr().cast(), 4, 0) };
    if n != 4 {
        return 0.5;
    }
    f64::from(u32::from_le_bytes(buf)) / (f64::from(u32::MAX) + 1.0)
}

/// Files under the agent's root: atomic (temp file + rename), parents 0700.
pub struct FileStore {
    paths: Paths,
    /// Tests: the next step of a write that fails.
    #[cfg(test)]
    fail_next: std::cell::Cell<Option<WriteStep>>,
}

/// The steps of a write that can fail (tests inject one).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WriteStep {
    Write,
    Permissions,
    Rename,
    Link,
}

/// A temp file removed when dropped, so no failure path leaves one behind.
struct TempGuard {
    path: PathBuf,
}

impl Drop for TempGuard {
    fn drop(&mut self) {
        match fs::remove_file(&self.path) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => log(&format!("{}: temp file cleanup: {e}", self.path.display())),
        }
    }
}

impl FileStore {
    pub fn new(paths: Paths) -> FileStore {
        FileStore {
            paths,
            #[cfg(test)]
            fail_next: std::cell::Cell::new(None),
        }
    }

    fn at(&self, file: &str) -> PathBuf {
        self.paths.at(file)
    }

    /// Tests: makes `step` of the next write fail.
    #[cfg(test)]
    pub fn fail_next(&self, step: WriteStep) {
        self.fail_next.set(Some(step));
    }

    fn step(&self, step: WriteStep) -> io::Result<()> {
        #[cfg(test)]
        if self.fail_next.get() == Some(step) {
            self.fail_next.set(None);
            return Err(io::Error::other(format!("injected {step:?} failure")));
        }
        let _ = step;
        Ok(())
    }

    /// A finished temp file next to `path`, holding `text` with `mode`. The
    /// guard removes it when dropped (a rename that moved it leaves nothing).
    fn temp_beside(&self, path: &Path, text: &str, mode: u32) -> Result<TempGuard, String> {
        let dir = path.parent().ok_or("no parent directory")?;
        fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        let tmp = dir.join(format!(
            ".{}.tmp-{}",
            path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            std::process::id()
        ));
        let mut out = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(mode)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp)
            .map_err(|e| format!("{}: {e}", tmp.display()))?;
        let guard = TempGuard { path: tmp };
        self.step(WriteStep::Write)
            .and_then(|()| out.write_all(text.as_bytes()))
            .map_err(|e| e.to_string())?;
        self.step(WriteStep::Permissions)
            .and_then(|()| out.set_permissions(fs::Permissions::from_mode(mode)))
            .map_err(|e| e.to_string())?;
        Ok(guard)
    }
}

impl Store for FileStore {
    fn read(&self, file: &str) -> Option<String> {
        fs::read_to_string(self.at(file)).ok()
    }

    fn present(&self, file: &str) -> Result<bool, String> {
        let path = self.at(file);
        match fs::symlink_metadata(&path) {
            Ok(_) => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(format!("{}: {e}", path.display())),
        }
    }

    fn write(&mut self, file: &str, text: &str, mode: u32) -> Result<(), String> {
        let path = self.at(file);
        let tmp = self.temp_beside(&path, text, mode)?;
        self.step(WriteStep::Rename)
            .and_then(|()| fs::rename(&tmp.path, &path))
            .map_err(|e| format!("{}: {e}", path.display()))
    }

    fn create_new(&mut self, file: &str, text: &str, mode: u32) -> Result<bool, String> {
        let path = self.at(file);
        let tmp = self.temp_beside(&path, text, mode)?;
        // link() fails on any existing entry (a file, a dangling symlink, a
        // directory), so a record written after the caller's check is kept.
        // The temp name goes when `tmp` drops, linked or not.
        let linked = self.step(WriteStep::Link).and_then(|()| fs::hard_link(&tmp.path, &path));
        drop(tmp);
        match linked {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(false),
            Err(e) => Err(format!("{}: {e}", path.display())),
        }
    }

    fn remove(&mut self, file: &str) {
        let _ = fs::remove_file(self.at(file));
    }
}

pub use super::poster_http::PosterHttp;
#[cfg(test)]
pub(crate) use super::poster_http::TEST_ORIGIN;

/// One `identify` on the daemon's control socket. `timeout` bounds the whole
/// exchange, not each read, and the reply line is at most `MAX_LINE`.
pub fn query_identify(socket: &Path, timeout: Duration) -> io::Result<Value> {
    let deadline = Instant::now() + timeout;
    let mut stream = UnixStream::connect(socket)?;
    let left = deadline.saturating_duration_since(Instant::now());
    stream.set_write_timeout(Some(left.max(Duration::from_millis(1))))?;
    stream.write_all(b"{\"id\":1,\"cmd\":\"identify\"}\n")?;
    let mut line = Vec::new();
    let mut chunk = [0u8; 4096];
    while !line.contains(&b'\n') {
        if line.len() > MAX_LINE {
            return Err(io::Error::other("daemon identify line over 64 KB"));
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(io::Error::from(io::ErrorKind::TimedOut));
        }
        stream.set_read_timeout(Some(left))?;
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => line.extend_from_slice(read_part(&chunk, n)?),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    let end = line.iter().position(|b| *b == b'\n').unwrap_or(line.len());
    if end > MAX_LINE {
        return Err(io::Error::other("daemon identify line over 64 KB"));
    }
    let reply: Value =
        serde_json::from_slice(line.get(..end).unwrap_or_default()).map_err(io::Error::other)?;
    if *reply.field("ok") == true && reply.field("data").is_object() {
        Ok(reply.field("data").clone())
    } else {
        Err(io::Error::other("daemon identify refused"))
    }
}

/// The daemon socket path the bake recorded.
pub fn daemon_socket(paths: &Paths) -> Option<PathBuf> {
    let raw = fs::read_to_string(paths.at(DAEMON_SOCKET_FILE)).ok()?;
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| PathBuf::from(trimmed))
}

/// Live identify first; the bake-recorded `daemon.json` when the daemon
/// does not answer. Never an empty list. Either way the image's own
/// desktop ([`DESKTOP_CAPABILITY`]) is added when it has one.
pub fn resolve_daemon_info(paths: &Paths) -> Result<DaemonInfo, String> {
    if let Some(socket) = daemon_socket(paths)
        && let Ok(identify) = query_identify(&socket, Duration::from_secs(2))
    {
        return Ok(with_desktop(paths, daemon_info_from_identify(&identify, false)));
    }
    let recorded = fs::read_to_string(paths.at(DAEMON_INFO_FILE))
        .map_err(|_| "no daemon identify and no recorded daemon.json".to_owned())?;
    let info: DaemonInfo = serde_json::from_str(&recorded).map_err(|e| e.to_string())?;
    Ok(with_desktop(paths, info.with_activity(false, false, false)))
}

/// How long an update's flip or a rollback waits for its `stopping` report before it restarts
/// the services ([`report_stopping`]).
pub const STOPPING_REPORT_BOUND: Duration = Duration::from_secs(2);

/// One `cloud.vm.status.report` with state `stopping`, sent right before an update's flip or a
/// rollback restarts the services (`updater/role.rs` `restart_after_flip`), so the Cloud clears
/// the machine's ready and hands no spare out while its services restart (2026-11-15 04:23Z: a
/// warm spare flipped at 04:23:23Z, was claimed 41 s later, and its chat never connected). The
/// restarted service says `degraded` until its session host answers ([`Session::after_restart`]).
///
/// It waits at most `bound` ([`STOPPING_REPORT_BOUND`]): the token mint and the report run on a
/// thread of their own, and one past the bound is left to finish or die with the restart. Every
/// failure (not bound, no key, no answer) is the caller's to log; it never stops the restart.
/// Any process may call it (the service's updater, `cmux host update check`, the guard): it
/// reads `bound.json`, the install key and the daemon block the Cloud role last reported.
pub fn report_stopping(paths: &Paths, bound: Duration) -> Result<(), String> {
    let paths = paths.clone();
    within(bound, move || {
        let poster = JsonPoster::new()?;
        report_stopping_with(&paths, PosterHttp(poster))
    })
}

/// [`report_stopping`]'s request on `http`, unbounded (the caller bounds it).
pub(crate) fn report_stopping_with<H: Http>(paths: &Paths, http: H) -> Result<(), String> {
    let store = FileStore::new(paths.clone());
    let saved = store.read(BOUND_FILE).ok_or("not bound (no bound.json)")?;
    let bound: Bound = serde_json::from_str(&saved).map_err(|e| format!("bound.json: {e}"))?;
    let key = store
        .read(super::wire::INSTALL_KEY_FILE)
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .and_then(|v| v.field("pkcs8").as_str().map(str::to_owned))
        .ok_or("no install key")?;
    let key = InstallKey::from_pkcs8_base64url(&key, &SystemRandom::new())?;
    // The block the running Cloud role last reported (its state file), else the daemon's own.
    let daemon = store
        .read(AGENT_STATE_FILE)
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .and_then(|v| serde_json::from_value::<DaemonInfo>(v.field("daemon").clone()).ok())
        .map_or_else(|| resolve_daemon_info(paths), Ok)?;
    let mut reporter = super::sender::Reporter::new(&bound.machine, daemon);
    let request = reporter
        .set_state(super::sender::MachineState::Stopping, 0)
        .ok_or("no stopping report due")?;
    let mut client = CloudClient::new(http, bound, key);
    match client.op(&request, wall_ms()) {
        answer if answer.ok() => Ok(()),
        Answer::Http { status, .. } => Err(format!("the Cloud answered HTTP {status}")),
        Answer::Transport => Err("no answer from the Cloud".to_owned()),
    }
}

/// Runs `work` on a thread of its own and waits at most `bound` for it: past the bound the
/// thread is left to finish on its own, and the caller goes on.
pub(crate) fn within<T: Send + 'static>(
    bound: Duration,
    work: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("cmux-host-stopping".to_owned())
        .spawn(move || {
            let _ = tx.send(work());
        })
        .map_err(|e| format!("spawning the report: {e}"))?;
    match rx.recv_timeout(bound) {
        Ok(done) => done,
        Err(RecvTimeoutError::Timeout) => Err(format!("no answer within {} ms", bound.as_millis())),
        Err(RecvTimeoutError::Disconnected) => Err("the report ended without an answer".to_owned()),
    }
}

/// `info` with [`DESKTOP_CAPABILITY`] exactly when the image installed the
/// desktop's socket unit (a recorded daemon.json never decides it).
fn with_desktop(paths: &Paths, mut info: DaemonInfo) -> DaemonInfo {
    info.capabilities.retain(|c| c != DESKTOP_CAPABILITY);
    if paths.at(DESKTOP_SOCKET_UNIT).is_file() {
        info.capabilities.push(DESKTOP_CAPABILITY.to_owned());
    }
    info
}

/// `wg genkey | wg pubkey` (wireguard-tools in the base image).
fn wg_keypair() -> Result<(String, String), String> {
    use std::process::{Command, Stdio};
    let private =
        Command::new("wg").arg("genkey").output().map_err(|e| format!("wg genkey: {e}"))?;
    if !private.status.success() {
        return Err("wg genkey failed".to_owned());
    }
    let mut child = Command::new("wg")
        .arg("pubkey")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| format!("wg pubkey: {e}"))?;
    child
        .stdin
        .take()
        .ok_or("wg pubkey: no stdin")?
        .write_all(&private.stdout)
        .map_err(|e| e.to_string())?;
    let public = child.wait_with_output().map_err(|e| e.to_string())?;
    if !public.status.success() {
        return Err("wg pubkey failed".to_owned());
    }
    let text = |b: &[u8]| String::from_utf8_lossy(b).trim().to_owned();
    Ok((text(&private.stdout), text(&public.stdout)))
}

/// The `cloud` role.
pub struct CloudRole {
    paths: Paths,
    worker: Option<WorkerHandle>,
    bootstrap: Option<super::bootstrap_role::RoleBridge>,
    /// This service is the restart a flip or a rollback queued ([`CloudRole::after_queued_restart`]).
    restarted: bool,
}

struct WorkerHandle {
    thread: JoinHandle<()>,
    control: UnixStream,
    /// Disconnects when the worker thread ends.
    done: Receiver<()>,
    /// Set before `stop`: from then on the minter hands out no token,
    /// even if the worker is stuck in a request past the deadline.
    github_stop: Arc<Stop>,
    /// Noted on `HostEvent::Resumed`: the carrier ticket thread reads it
    /// directly, never through the worker's loop.
    resumes: Arc<Resumes>,
}

impl CloudRole {
    pub fn new(paths: Paths) -> CloudRole {
        CloudRole { paths, worker: None, bootstrap: None, restarted: false }
    }

    /// With `restarted` (the gate's [`crate::updater::gate::Gate::service_started_at`]), the
    /// first session's reports say `degraded` until the restarted session host answers
    /// `identify` ([`Session::after_restart`]).
    pub fn after_queued_restart(mut self, restarted: bool) -> Self {
        self.restarted = restarted;
        self
    }

    pub fn with_root_bootstrap(
        mut self,
        host: Option<Arc<cmux_link::root_bootstrap::Host>>,
    ) -> Self {
        self.bootstrap = host.map(super::bootstrap_role::RoleBridge::new);
        self
    }

    fn send(&mut self, word: &str) {
        if let Some(worker) = self.worker.as_mut() {
            let _ = worker.control.write_all(format!("{word}\n").as_bytes());
        }
    }

    fn halt(&mut self, deadline: Instant) -> Result<(), RoleError> {
        if let Some(worker) = self.worker.as_ref() {
            worker.github_stop.set();
        }
        let bootstrap = self.bootstrap.as_ref().map(|bridge| bridge.stop(deadline)).transpose();
        self.send("stop");
        let Some(worker) = self.worker.take() else {
            return bootstrap.map(|_| ()).map_err(|error| RoleError(error.to_string()));
        };
        // The worker ends after its current request (each is bounded by
        // 20 s); a later deadline is reported, not waited out.
        let wait = deadline.saturating_duration_since(Instant::now());
        match worker.done.recv_timeout(wait) {
            Err(RecvTimeoutError::Timeout) => {
                Err(RoleError("cloud worker did not stop by the deadline".to_owned()))
            }
            _ => {
                let _ = worker.thread.join();
                bootstrap.map(|_| ()).map_err(|error| RoleError(error.to_string()))
            }
        }
    }
}

impl Role for CloudRole {
    fn name(&self) -> &str {
        "cloud"
    }

    fn start(&mut self, ctx: &RoleContext) -> Result<(), RoleError> {
        let Some(instance_id) = ctx.instance_id.clone() else { return Ok(()) };
        if self.worker.is_some() {
            return Ok(());
        }
        // The pausing mark the platform writes runs the same hook as the pausing line from
        // acpmux, so the host goes quiet before a pause even when acpmux does not tell it
        // (`pausing_mark.rs`).
        super::pausing_mark::watch_once(PAUSE_HOOK);
        let bootstrap = self.bootstrap.as_mut().and_then(|bridge| bridge.start().ok());
        let (ours, theirs) = UnixStream::pair().map_err(|e| RoleError(e.to_string()))?;
        let paths = self.paths.clone();
        let heartbeat_env = std::env::var(HEARTBEAT_ENV).ok();
        let (done_tx, done) = std::sync::mpsc::channel::<()>();
        let github_stop = Arc::new(Stop::default());
        let worker_stop = Arc::clone(&github_stop);
        let resumes = Arc::new(Resumes::default());
        let worker_resumes = Arc::clone(&resumes);
        // Only the first worker of this process is the queued restart.
        let restarted = std::mem::take(&mut self.restarted);
        let thread = std::thread::Builder::new()
            .name("cmux-host-cloud".to_owned())
            .spawn(move || {
                let _done = done_tx;
                let worker = Worker::new(
                    paths,
                    instance_id,
                    heartbeat_env,
                    theirs,
                    worker_stop,
                    worker_resumes,
                )
                .map(|mut worker| {
                    worker.bootstrap = bootstrap;
                    worker.restarted = restarted;
                    worker
                });
                if let Err(e) = worker.and_then(|mut w| w.run()) {
                    log(&format!("worker stopped: {e}"));
                }
            })
            .map_err(|e| RoleError(e.to_string()))?;
        self.worker = Some(WorkerHandle { thread, control: ours, done, github_stop, resumes });
        Ok(())
    }

    fn stop(&mut self, ctx: &StopContext) -> Result<(), RoleError> {
        self.halt(ctx.deadline)
    }

    fn on_event(&mut self, event: &HostEvent) -> Result<(), RoleError> {
        match event {
            HostEvent::Resumed => {
                // Before anything asks: the pause's quiet (`cloud_http::pausing`) ends, so the asks below go out.
                cmux_server::cloud_http::resumed();
                // First: the carrier ticket thread asks for a fresh ticket while the session host finds its
                // registration from before the pause dead.
                if let Some(worker) = &self.worker {
                    worker.resumes.note();
                }
                if let Some(bridge) = &self.bootstrap {
                    let _ = bridge.resume();
                }
                self.send("resume");
                Ok(())
            }
            // The late network attach lands about a second after the bind: a bind in flight over the old
            // addresses would otherwise hang to its 20 s bound.
            HostEvent::AddressesChanged => {
                cmux_server::cloud_http::network_changed();
                Ok(())
            }
            // No request is held open into a snapshot.
            HostEvent::Parked { deadline } | HostEvent::Shutdown { deadline } => {
                self.halt(*deadline)
            }
            _ => Ok(()),
        }
    }
}

/// How long a failed bind waits before its retry. One the machine's address change failed (a fresh machine's network
/// attach lands about a second after it boots) goes again at once, without growing the backoff.
fn bind_retry_wait(backoff: &mut Backoff, network_changed: bool) -> u64 {
    if network_changed { 0 } else { backoff.next(0, random_unit()) }
}

/// When an unbound worker's bind retries after a resume at `now` (monotonic ms): at once when a
/// retry was waiting (`retry_at` later than now), else as it was (None: nothing to move).
/// A bound worker has no bind to retry; its session's own resume runs instead.
fn bind_retry_after_resume(bound: bool, retry_at: Option<u64>, now: u64) -> Option<u64> {
    (!bound && retry_at.is_some_and(|at| at > now)).then_some(now)
}

struct Client {
    stream: UnixStream,
    buf: Vec<u8>,
    output: Vec<u8>,
    sent: usize,
    eof: bool,
    write_deadline: Option<u64>,
}

struct Activity {
    stream: Option<UnixStream>,
    buf: Vec<u8>,
    connected: bool,
    retry_at: Option<u64>,
    backoff: Backoff,
    /// The last `identify` lacked `subscribe-activity`: asked again every
    /// [`ACTIVITY_UNSUPPORTED_RETRY_MS`], logged once.
    unsupported: bool,
}

struct Live {
    client: CloudClient<PosterHttp>,
    session: Session,
}

struct Worker {
    bootstrap: Option<super::bootstrap_role::WorkerBridge>,
    /// Working-set prefetch on resume (`resume_prefetch.rs`), a hidden setting, default off.
    prefetch: Option<super::resume_prefetch::Runner>,
    paths: Paths,
    store: FileStore,
    instance_id: String,
    heartbeat_env: Option<String>,
    control: UnixStream,
    control_buf: Vec<u8>,
    inotify: Inotify,
    listener: Option<UnixListener>,
    clients: Vec<Client>,
    activity: Activity,
    live: Option<Live>,
    /// GitHub token asks, off the poll loop (`github_minter.rs`).
    github: Minter<PosterHttp>,
    /// The session host's relay Register tickets, on their own socket and thread (`carrier_server.rs`).
    carrier: Option<CarrierServer<PosterHttp>>,
    /// Auto mode's store for the machine's daemon, on its own socket and threads
    /// (`auto_session_server.rs`).
    auto_sessions: Option<super::auto_session_server::AutoSessions<PosterHttp>>,
    /// The carrier grant keyset's own fetch (`carrier_keyset.rs`).
    keyset: super::carrier_keyset::Refresher<PosterHttp>,
    /// ACP chats kept in cmux Cloud and restored on a replacement (`trajectory_thread.rs`).
    trajectories: Option<Trajectories<PosterHttp>>,
    /// This machine's inference gateway bearer, while the person made it their gateway (gateway_token.rs).
    gateway_token: Option<super::gateway_token::GatewayToken>,
    /// The person's usage-sharing choice and the idle edge, from the status report replies
    /// (`additions.rs`), and the thread that lists and sends their additions at that edge.
    additions_gate: super::additions::Gate,
    additions: Option<super::additions_thread::Additions>,
    /// The cmux vault's pull: what devices sealed to this machine, into machine-secrets.env (`vault_thread.rs`).
    vault: Option<super::vault_thread::VaultPull>,
    bind_retry_at: Option<u64>,
    bind_backoff: Backoff,
    /// A carrier bind waiting for the session host's Noise key (its
    /// identity file appears once the host has started): the bind token it
    /// waits for and when the wait began. A new token starts a new wait.
    noise_key_wait: Option<(String, u64)>,
    /// The workload probe (`workload.rs`): its memory and when it runs next (while bound).
    workload: super::workload::Tracker,
    workload_at: Option<u64>,
    /// The pressure probe (`pressure.rs`): its memory and when it reads next (while bound).
    pressure: super::pressure::Tracker,
    pressure_at: Option<u64>,
    /// A failed hotplug write was logged (`hotplug.rs`): once a process, not once a second.
    hotplug_failed_logged: bool,
    rng: SystemRandom,
    epoch: Instant,
    /// This service is the restart a flip or a rollback queued: the first session starts
    /// degraded ([`Session::after_restart`]).
    restarted: bool,
}

impl Worker {
    fn new(
        paths: Paths,
        instance_id: String,
        heartbeat_env: Option<String>,
        control: UnixStream,
        github_stop: Arc<Stop>,
        resumes: Arc<Resumes>,
    ) -> io::Result<Worker> {
        let state_dir = paths.at(STATE_DIR);
        fs::create_dir_all(&state_dir)?;
        fs::set_permissions(&state_dir, fs::Permissions::from_mode(0o700))?;
        let inotify = Inotify::new()?;
        inotify.watch_dir(&state_dir)?;
        control.set_nonblocking(true)?;
        let trajectories =
            spawn_trajectories(&paths).map_err(|e| log(&format!("trajectory mirror: {e}"))).ok();
        forget_harness_login_state(&paths);
        let keyset = super::carrier_keyset::Refresher::spawn(paths.clone(), log)?;
        // Before the bind, like the carrier socket: a call made meanwhile is answered `vm.unbound`.
        let auto_sessions = listen(&paths, super::auto_session_server::AUTO_SESSION_SOCKET)
            .and_then(|l| {
                // Before a pause every request in flight fails at once, so none is answered into
                // the paused VM and wakes it (`auto_session_server.rs`, "A pause").
                let hooks =
                    super::auto_session_server::Hooks { now: wall_ms, log, pausing: PAUSE_HOOK };
                super::auto_session_server::AutoSessions::spawn(
                    l,
                    hooks,
                    Arc::clone(&github_stop),
                    &resumes,
                )
            })
            .map_err(|e| log(&format!("auto-session socket: {e}")))
            .ok();
        // Before the bind: a ticket asked meanwhile waits for it there, not in the poll loop.
        let carrier = listen(&paths, super::carrier_server::CARRIER_SOCKET)
            .and_then(|l| {
                let hooks = super::carrier_server::Hooks {
                    now: wall_ms,
                    log,
                    ask_wait: super::carrier_server::ASK_WAIT,
                };
                CarrierServer::spawn(l, hooks, Arc::clone(&github_stop), resumes)
            })
            .map_err(|e| log(&format!("carrier socket: {e}")))
            .ok();
        let paths_for_prefetch = paths.clone();
        Ok(Worker {
            bootstrap: None,
            store: FileStore::new(paths.clone()),
            paths,
            instance_id,
            heartbeat_env,
            control,
            control_buf: Vec::new(),
            inotify,
            listener: None,
            clients: Vec::new(),
            activity: Activity {
                stream: None,
                buf: Vec::new(),
                connected: false,
                retry_at: None,
                backoff: Backoff::new(500, ACTIVITY_RETRY_MAX_MS),
                unsupported: false,
            },
            live: None,
            github: Minter::spawn(wall_ms, log, github_stop)?,
            carrier,
            auto_sessions,
            keyset,
            trajectories,
            gateway_token: None,
            additions_gate: super::additions::Gate::default(),
            additions: None,
            vault: None,
            bind_retry_at: None,
            bind_backoff: Backoff::new(2_000, 600_000),
            noise_key_wait: None,
            workload: super::workload::Tracker::default(),
            workload_at: None,
            pressure: super::pressure::Tracker::default(),
            pressure_at: None,
            hotplug_failed_logged: false,
            rng: SystemRandom::new(),
            epoch: Instant::now(),
            restarted: false,
            prefetch: super::resume_prefetch::Runner::new(
                super::resume_prefetch::Runner::state_dir(&paths_for_prefetch),
            )
            .map_err(|e| log(&format!("resume prefetch: {e}")))
            .ok(),
        })
    }

    /// Monotonic milliseconds for the deadlines.
    fn now(&self) -> u64 {
        self.epoch.elapsed().as_millis() as u64
    }

    fn run(&mut self) -> io::Result<()> {
        self.listener =
            listen(&self.paths, AGENT_SOCKET).map_err(|e| log(&format!("agent socket: {e}"))).ok();
        if self.store.read(BIND_FILE).is_some() {
            self.bind_now();
        } else if let Some(saved) = self.store.read(BOUND_FILE) {
            self.resume_bound(&saved);
        } else {
            log("no bind.json and no bound.json; waiting for bind.json");
        }
        loop {
            if let Some(bridge) = &self.bootstrap {
                bridge.drive();
            }
            let deadline = [
                self.live.as_ref().and_then(|l| l.session.next_deadline()),
                self.bind_retry_at,
                self.activity.retry_at,
                self.workload_at,
                self.pressure_at,
            ]
            .into_iter()
            .flatten()
            .chain(self.clients.iter().filter_map(|c| c.write_deadline))
            .min();
            let timeout_ms =
                deadline.map_or(-1, |at| at.saturating_sub(self.now()).min(i32::MAX as u64) as i32);
            let mut fds = vec![
                libc::pollfd { fd: self.control.as_raw_fd(), events: libc::POLLIN, revents: 0 },
                libc::pollfd { fd: self.inotify.raw(), events: libc::POLLIN, revents: 0 },
            ];
            let listener_at = self.listener.as_ref().map(|l| {
                fds.push(libc::pollfd { fd: l.as_raw_fd(), events: libc::POLLIN, revents: 0 });
                fds.len() - 1
            });
            let activity_at = self.activity.stream.as_ref().map(|s| {
                fds.push(libc::pollfd { fd: s.as_raw_fd(), events: libc::POLLIN, revents: 0 });
                fds.len() - 1
            });
            let prefetch_at = self.prefetch.as_ref().map(|p| {
                fds.push(libc::pollfd { fd: p.fd(), events: libc::POLLIN, revents: 0 });
                fds.len() - 1
            });
            let clients_from = fds.len();
            // Only these clients have a pollfd in this pass; `accept` below
            // adds new ones, which are read from the next pass on.
            let polled_clients = self.clients.len();
            for c in &self.clients {
                fds.push(libc::pollfd {
                    fd: c.stream.as_raw_fd(),
                    events: (if c.eof { 0 } else { libc::POLLIN })
                        | if c.output.is_empty() { 0 } else { libc::POLLOUT },
                    revents: 0,
                });
            }
            let bootstrap_wakes = self.bootstrap.as_ref().and_then(|bridge| bridge.wake_set());
            if let Some(wakes) = &bootstrap_wakes {
                fds.extend(wakes.fds());
            }
            // SAFETY: `fds` is a valid array of `fds.len()` pollfd entries.
            let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout_ms) };
            if n < 0 {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::EINTR) {
                    continue;
                }
                return Err(err);
            }
            let ready = |i: usize| fds.get(i).is_some_and(|fd| fd.revents != 0);
            if ready(0) && self.control_words()? {
                return Ok(());
            }
            // The retained bootstrap descriptors wake the next loop's drive.
            if ready(1) {
                let bind = self.inotify.read_events()?.iter().any(|e| e.name == "bind.json");
                if bind {
                    self.bind_now();
                }
            }
            if listener_at.is_some_and(ready) {
                self.accept();
            }
            if activity_at.is_some_and(ready) {
                self.read_activity();
            }
            if prefetch_at.is_some_and(ready) {
                self.prefetch_done();
            }
            let readable: Vec<usize> =
                (0..polled_clients).filter(|i| ready(clients_from + i)).collect();
            if self.read_clients(&readable) {
                return Ok(());
            }
            let now = self.now();
            self.clients.retain(|c| c.write_deadline.is_none_or(|at| at > now));
            self.fire_deadlines();
        }
    }

    /// The resume's prefetch finished: its outcome goes into the wake block.
    fn prefetch_done(&mut self) {
        let Some((resumed_at, block)) = self.prefetch.as_ref().and_then(|p| p.take()) else {
            return;
        };
        log(&format!("resume prefetch: {block}"));
        let now = self.now();
        if let Some(live) = self.live.as_mut() {
            let reqs = live.session.prefetch_done(resumed_at, block, now);
            self.drive(reqs);
        }
    }

    /// `resume` and `stop` from the role; `true` when the worker must end.
    fn control_words(&mut self) -> io::Result<bool> {
        let mut buf = [0u8; 256];
        loop {
            match self.control.read(&mut buf) {
                Ok(0) => return Ok(true),
                Ok(n) => self.control_buf.extend_from_slice(read_part(&buf, n)?),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        let words: Vec<String> = take_lines(&mut self.control_buf);
        for word in words {
            match word.as_str() {
                "stop" => {
                    return Ok(true);
                }
                "resume" => {
                    // What may have woken the guest, before the pooled connection below is dropped: a peer's
                    // close of it reads CLOSE_WAIT only until then (wake_sockets.rs).
                    let sockets = super::wake_sockets::read_wake_sockets();
                    // Connections from before a pause are stale: the resume report below gets a fresh HTTPS
                    // connection instead of hanging.
                    if let Some(live) = &self.live {
                        live.client.reset_transport();
                    }
                    if let Some(vault) = &self.vault {
                        vault.wake();
                    }
                    if let Some(bridge) = &mut self.bootstrap {
                        bridge.resume();
                        if self.live.is_some() {
                            bridge.enrolled();
                        }
                    }
                    let now = self.now();
                    let wall = wall_ms();
                    let arm = self.prefetch.as_ref().and_then(|p| p.resumed(wall));
                    if let Some(live) = self.live.as_mut() {
                        let reqs = live.session.resume_with_sockets(now, wall, Some(sockets));
                        if let Some(arm) = arm {
                            live.session.prefetch_started(arm);
                        }
                        self.drive(reqs);
                    }
                    // A bind waiting out its backoff from before the stop retries now: the
                    // stop froze the monotonic clock its retry runs on, and what failed it
                    // (the network, a clock set to the snapshot's time) changed with the resume.
                    if let Some(at) =
                        bind_retry_after_resume(self.live.is_some(), self.bind_retry_at, now)
                    {
                        self.bind_backoff.reset();
                        // This pass's `fire_deadlines` binds.
                        self.bind_retry_at = Some(at);
                    }
                }
                _ => {}
            }
        }
        Ok(false)
    }

    fn accept(&mut self) {
        let Some(listener) = self.listener.as_ref() else { return };
        while let Ok((stream, _)) = listener.accept() {
            // Every client is taken: each is one descriptor and a line of at most MAX_LINE.
            if stream.set_nonblocking(true).is_err() {
                continue;
            }
            self.clients.push(Client {
                stream,
                buf: Vec::new(),
                output: Vec::new(),
                sent: 0,
                eof: false,
                write_deadline: None,
            });
        }
    }

    fn read_clients(&mut self, readable: &[usize]) -> bool {
        let mut closed = Vec::new();
        let mut lines = Vec::new();
        for &i in readable {
            let Some(client) = self.clients.get_mut(i) else { continue };
            match read_available(&mut client.stream, &mut client.buf) {
                Ok(open) => {
                    lines.extend(take_lines(&mut client.buf).into_iter().map(|line| (i, line)));
                    client.eof = !open;
                    if client.buf.len() > MAX_LINE {
                        closed.push(i);
                    }
                }
                Err(_) => closed.push(i),
            }
        }
        let mut asks: Vec<(usize, Ask)> = Vec::new();
        for (i, line) in lines {
            if asks.iter().any(|(asker, _)| *asker == i) {
                continue;
            }
            if closed.contains(&i) {
                continue;
            }
            if let Some(ask) = super::carrier_keyset::ask_of_line(&line) {
                let reply = match ask {
                    Ok(kid) => {
                        self.keyset.unknown_kid(kid);
                        json!({ "ok": true })
                    }
                    Err(why) => github::refusal("request.invalid", &why),
                };
                let Some(client) = self.clients.get_mut(i) else { continue };
                if !client.output.is_empty() {
                    closed.push(i);
                    continue;
                }
                client.output = serde_json::to_vec(&reply).unwrap_or_default();
                client.output.push(b'\n');
                client.write_deadline = Some(self.epoch.elapsed().as_millis() as u64 + 1000);
                continue;
            }
            if let Some(ask) = agent_ask(&line, &self.paths) {
                asks.push((i, ask));
                continue;
            }
            let now = self.now();
            let Some(live) = self.live.as_mut() else { continue };
            let (reqs, note) = live.session.line(&line, now);
            if let Some(note) = note {
                log(&note);
            }
            self.drive(reqs);
        }
        let now = self.now();
        for &i in readable {
            if asks.iter().any(|(asker, _)| *asker == i) {
                continue;
            }
            let Some(client) = self.clients.get_mut(i) else { continue };
            if client.write_deadline.is_some_and(|deadline| deadline <= now) {
                closed.push(i);
                continue;
            }
            while client.sent < client.output.len() {
                let Some(pending) = client.output.get(client.sent..) else {
                    closed.push(i);
                    break;
                };
                match client.stream.write(pending) {
                    Ok(0) => {
                        closed.push(i);
                        break;
                    }
                    Ok(n) => client.sent += n,
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => {
                        closed.push(i);
                        break;
                    }
                }
            }
            if client.sent == client.output.len() {
                client.output.clear();
                client.sent = 0;
                client.write_deadline = None;
                if client.eof {
                    closed.push(i);
                }
            }
        }
        closed.extend(asks.iter().map(|(i, _)| *i));
        closed.sort_unstable();
        closed.dedup();
        for i in closed.into_iter().rev() {
            let client = self.clients.remove(i);
            if let Some(pos) = asks.iter().position(|(asker, _)| *asker == i) {
                self.github.ask(asks.swap_remove(pos).1, client.stream);
            }
        }
        false
    }

    fn bind_now(&mut self) {
        self.bind_retry_at = None;
        if self.store.read(BIND_FILE).is_none() {
            return;
        }
        let key = match ensure_install_key(&mut self.store, &self.instance_id, &self.rng) {
            Ok(loaded) => loaded.key,
            Err(e) => return log(&format!("install key: {e}")),
        };
        let wg = match ensure_wg_key(&mut self.store, &self.instance_id, wg_keypair) {
            Ok(public) => public,
            Err(e) => return log(&format!("wireguard key: {e}")),
        };
        let daemon = match resolve_daemon_info(&self.paths) {
            Ok(daemon) => daemon,
            Err(e) => return log(&format!("daemon info: {e}")),
        };
        let http = match JsonPoster::new() {
            Ok(poster) => PosterHttp(poster),
            Err(e) => return log(&e),
        };
        // Only a bind with a relay carrier sends its daemon's Noise key, and
        // it must: the device's dial requires it (#37211). The token is not
        // spent yet, so the bind waits for the key, as long as the token
        // lives (`daemon_noise_key::wait_after`), and never goes without it.
        let carrier_token = self
            .store
            .read(BIND_FILE)
            .and_then(|text| super::wire::parse_bind_file(&text).ok())
            .filter(|file| file.carrier.is_some())
            .map(|file| file.bind_token);
        let noise_key = carrier_token.as_ref().and_then(|_| self.daemon_noise_key());
        if let Some(token) = carrier_token.filter(|_| noise_key.is_none()) {
            let now = self.now();
            let started = match &self.noise_key_wait {
                Some((waiting, at)) if *waiting == token => *at,
                _ => {
                    log("bind: waiting for the session host's Noise key");
                    self.noise_key_wait = Some((token, now));
                    now
                }
            };
            match super::daemon_noise_key::wait_after(now.saturating_sub(started)) {
                Some(delay) => self.bind_retry_at = Some(now + delay),
                None => log(
                    "bind: the session host's Noise key did not appear while the bind token lives; not binding until a new bind.json",
                ),
            }
            return;
        }
        self.noise_key_wait = None;
        // A never-bound machine takes the channel's build before this bind
        // (`updater::role::before_first_bind`), not five minutes after it.
        #[cfg(target_os = "linux")]
        crate::updater::role::before_first_bind(&self.paths);
        let changes = cmux_server::cloud_http::network_changes();
        // The bind writes carrier.json; the keyset refresher's write waits.
        let carrier_lock = self.keyset.carrier_lock();
        let carrier_held = carrier_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // The updater's connect hold, then the request (`hold_then_bind`).
        let carrier_generation = self.carrier.as_ref().map(CarrierServer::bind_generation);
        let result = super::client::hold_then_bind(
            &self.paths,
            &mut self.store,
            &http,
            &key,
            &wg,
            &daemon,
            noise_key.as_deref(),
            wall_ms(),
        );
        drop(carrier_held);
        let Some(result) = result else {
            log(
                "bind: waits for the restart gate (a restart of this service is pending, or the gate failed)",
            );
            self.bind_retry_at = Some(self.now() + 30_000);
            return;
        };
        log(&format!("bind: {}", result.describe()));
        match result {
            BindResult::Bound(bound, first_ticket) => {
                self.bind_backoff.reset();
                // The compiler cache settings the bind kept, for acpmux (`sccache_env.rs`).
                crate::sccache_env::publish(&self.paths);
                if let Err(e) = super::client::record_owner_kind(&mut self.store) {
                    log(&format!("vm-kind write: {e}"));
                }
                self.start_live(*bound, key, http, daemon, carrier_generation.zip(first_ticket));
            }
            BindResult::Retry(_) => {
                let changed = cmux_server::cloud_http::network_changes() != changes;
                self.bind_retry_at =
                    Some(self.now() + bind_retry_wait(&mut self.bind_backoff, changed));
            }
            _ => {}
        }
    }

    /// The session host's Noise static public key, from its identity file
    /// under the home the supervisor spawned it with (the layout marker).
    fn daemon_noise_key(&self) -> Option<String> {
        let marker = fs::read_to_string(self.paths.at(crate::config::LAYOUT_MARKER_FILE)).ok();
        let home = super::daemon_noise_key::session_home(marker.as_deref())?;
        let file = super::daemon_noise_key::identity_path(&home, crate::daemon_spec::SESSION);
        super::daemon_noise_key::read(&self.paths.at(&file.to_string_lossy()))
    }

    /// The agent restarted on a bound machine: report again, unless the
    /// instance id changed since bind (the server does not know the new key).
    fn resume_bound(&mut self, saved: &str) {
        let bound: Bound = match serde_json::from_str(saved) {
            Ok(bound) => bound,
            Err(e) => return log(&format!("bound.json unreadable: {e}")),
        };
        // A machine bound by an older build may have no kind record yet; one
        // that has a record keeps it.
        if let Err(e) = super::client::record_owner_kind(&mut self.store) {
            log(&format!("vm-kind write: {e}"));
        }
        let loaded = match ensure_install_key(&mut self.store, &self.instance_id, &self.rng) {
            Ok(loaded) => loaded,
            Err(e) => return log(&format!("install key: {e}")),
        };
        if loaded.rotated {
            return log(
                "instance id changed since bind and no new bind.json; not reporting with a key the server does not know",
            );
        }
        let daemon = match resolve_daemon_info(&self.paths) {
            Ok(daemon) => daemon,
            Err(e) => return log(&format!("daemon info: {e}")),
        };
        match JsonPoster::new() {
            Ok(poster) => self.start_live(bound, loaded.key, PosterHttp(poster), daemon, None),
            Err(e) => log(&e),
        }
    }

    /// `first_ticket`: the bind answer's relay Register ticket, kept for the
    /// session host's first Register (`carrier_server.rs`).
    fn start_live(
        &mut self,
        bound: Bound,
        key: InstallKey,
        http: PosterHttp,
        daemon: DaemonInfo,
        first_ticket: Option<(BindGeneration, Value)>,
    ) {
        let heartbeat = heartbeat_ms_for(bound.env, self.heartbeat_env.as_deref());
        if heartbeat != super::wire::DEFAULT_HEARTBEAT_MS {
            log(&format!("heartbeat test override: {heartbeat} ms (dev only)"));
        }
        match github_client(&bound, &key) {
            Ok(client) => self.github.bound(client),
            Err(e) => log(&format!("github minter: {e}")),
        }
        if let Some(carrier) = self.carrier.as_ref() {
            match github_client(&bound, &key) {
                // A machine with a relay carrier keeps the bind's ticket, or asks for its first one now
                // (`carrier_server.rs`).
                Ok(client) => carrier.bound_with_ticket(
                    client,
                    self.paths.at(crate::carrier_entry::CARRIER_FILE).is_file(),
                    first_ticket,
                ),
                Err(e) => log(&format!("carrier ticket: {e}")),
            }
        }
        if let Some(auto_sessions) = self.auto_sessions.as_ref() {
            // Each call's thread makes or reuses a client of this bind: the same install key,
            // its own HTTPS connection.
            let (bind, pkcs8) = (bound.clone(), key.pkcs8().to_vec());
            auto_sessions.bound(&bound.machine, move || {
                let key = InstallKey::from_pkcs8(&pkcs8, &SystemRandom::new())?;
                github_client(&bind, &key)
            });
        }
        match github_client(&bound, &key) {
            Ok(client) => self.keyset.bound(client),
            Err(e) => log(&format!("carrier keyset: {e}")),
        }
        if let Some(trajectories) = self.trajectories.as_ref() {
            match github_client(&bound, &key) {
                Ok(client) => trajectories.bound(client),
                Err(e) => log(&format!("trajectory mirror: {e}")),
            }
        }
        self.gateway_token = None;
        match github_client(&bound, &key) {
            Ok(client) => {
                self.gateway_token =
                    super::gateway_token::GatewayToken::spawn(client, wall_ms, log)
                        .map_err(|e| log(&format!("inference gateway token: {e}")))
                        .ok();
            }
            Err(e) => log(&format!("inference gateway token: {e}")),
        }
        // A new binding knows no choice yet: off until a report's reply says on.
        self.additions_gate = super::additions::Gate::default();
        self.additions = None;
        match github_client(&bound, &key) {
            Ok(client) => {
                let store = FileStore::new(self.paths.clone());
                self.additions = super::additions_thread::Additions::spawn(
                    client,
                    self.paths.clone(),
                    store,
                    wall_ms,
                    log,
                )
                .map_err(|e| log(&format!("additions: {e}")))
                .ok();
            }
            Err(e) => log(&format!("additions: {e}")),
        }
        // The vault's first pull runs as its thread starts: at bind, and at an agent start on a bound machine.
        self.vault = None;
        match github_client(&bound, &key) {
            Ok(client) => {
                self.vault = super::vault_thread::VaultPull::spawn(
                    client,
                    self.paths.clone(),
                    FileStore::new(self.paths.clone()),
                    wall_ms,
                    random_unit,
                    log,
                )
                .map_err(|e| log(&format!("vault: {e}")))
                .ok();
            }
            Err(e) => log(&format!("vault: {e}")),
        }
        // The first report carries the updater's block: after an update's restart, its swap. After a flip's
        // or a rollback's restart, degraded until the session host answers `identify` (`connect_activity`).
        let restarted = std::mem::take(&mut self.restarted);
        if restarted {
            log("the restart a flip or rollback queued: degraded until the session host answers");
        }
        // Each machine its own hostname (it was `cmux` on every one), before anything reads it.
        super::hostname::apply_logged(&self.paths, &bound.machine, log);
        let mut session = Session::new(&bound.machine, daemon, heartbeat)
            .with_updater(crate::updater::look::report(&self.paths))
            .after_restart(restarted);
        let reqs = session.start(self.now());
        super::wake_sockets::learn_peers(&self.paths, &bound.api_origin);
        self.live = Some(Live { client: CloudClient::new(http, bound, key), session });
        if let Some(bridge) = &self.bootstrap {
            bridge.enrolled();
        }
        self.activity = self.activity_reset();
        self.connect_activity();
        self.drive(reqs);
        // A new session knows no workload yet: the first probe now, the first result one interval on.
        self.workload = super::workload::Tracker::default();
        self.workload_at = Some(self.now());
        self.pressure = super::pressure::Tracker::default();
        self.pressure_at = Some(self.now());
    }

    fn activity_reset(&self) -> Activity {
        Activity {
            stream: None,
            buf: Vec::new(),
            connected: false,
            retry_at: None,
            // Until the stream is live the Cloud reads the machine as `blind_report` and never pauses
            // it, and a start's session host comes up seconds after the agent: a 60 s ceiling left a
            // stream up to a minute late. A connect to an absent socket costs nothing, so 5 s at most.
            backoff: Backoff::new(500, ACTIVITY_RETRY_MAX_MS),
            unsupported: false,
        }
    }

    /// Opens one `subscribe-activity` stream when the daemon serves it.
    fn connect_activity(&mut self) {
        self.activity.retry_at = None;
        if self.live.is_none() {
            return;
        }
        let paths = self.paths.clone();
        let mut identified = None;
        let attempt = daemon_socket(&paths)
            .ok_or_else(|| io::Error::other("no daemon socket"))
            .and_then(|socket| {
                let identify = query_identify(&socket, Duration::from_secs(2))?;
                // The running session host's block, not the bake's (Session::daemon_identified).
                identified =
                    Some(with_desktop(&paths, daemon_info_from_identify(&identify, false)));
                let caps = identify.field("capabilities").as_array().cloned().unwrap_or_default();
                if !caps.iter().any(|c| c == DAEMON_ACTIVITY_CAPABILITY) {
                    return Ok(None);
                }
                let mut stream = UnixStream::connect(&socket)?;
                stream.write_all(b"{\"id\":1,\"cmd\":\"subscribe-activity\"}\n")?;
                stream.set_nonblocking(true)?;
                Ok(Some(stream))
            });
        if let Some(daemon) = identified {
            let now = self.now();
            if let Some(live) = self.live.as_mut() {
                let reqs = live.session.daemon_identified(&daemon, now);
                self.drive(reqs);
            }
        }
        match attempt {
            Ok(Some(stream)) => {
                if std::mem::take(&mut self.activity.unsupported) {
                    log("activity: the session host now serves subscribe-activity");
                }
                self.activity.stream = Some(stream);
            }
            Ok(None) => {
                if !std::mem::replace(&mut self.activity.unsupported, true) {
                    log("activity: the daemon does not serve subscribe-activity; asking again");
                }
                self.activity.retry_at = Some(self.now() + ACTIVITY_UNSUPPORTED_RETRY_MS);
            }
            Err(_) => self.activity_dropped(),
        }
    }

    fn read_activity(&mut self) {
        let Some(stream) = self.activity.stream.as_mut() else { return };
        // A line over `MAX_LINE` drops the stream like an EOF, so the buffer never grows past it.
        let (lines, open) = read_lines(stream, &mut self.activity.buf);
        for line in lines {
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                log("activity: unreadable daemon line ignored");
                continue;
            };
            let now = self.now();
            let mut reqs = Vec::new();
            if *msg.field("ok") == true && !self.activity.connected {
                self.activity.connected = true;
                self.activity.backoff.reset();
                if let Some(live) = self.live.as_mut() {
                    reqs.extend(live.session.activity_stream(true, now));
                }
            }
            let activity = if *msg.field("event") == "activity-changed" {
                Some(msg.field("activity"))
            } else if *msg.field("ok") == true {
                Some(msg.field("data").field("activity"))
            } else {
                None
            };
            if let (Some(a), Some(live)) = (activity.filter(|a| a.is_object()), self.live.as_mut())
            {
                reqs.extend(live.session.daemon_activity(a, now));
            }
            self.drive(reqs);
        }
        if !open {
            self.activity_dropped();
        }
    }

    /// The stream dropped (the daemon restarted): `activity` off, reconnect
    /// with backoff.
    fn activity_dropped(&mut self) {
        self.activity.stream = None;
        self.activity.buf.clear();
        if self.activity.connected {
            self.activity.connected = false;
            let now = self.now();
            if let Some(live) = self.live.as_mut() {
                let reqs = live.session.activity_stream(false, now);
                self.drive(reqs);
            }
        }
        if self.live.is_some() && self.activity.retry_at.is_none() {
            self.activity.retry_at =
                Some(self.now() + self.activity.backoff.next(0, random_unit()));
        }
    }

    fn fire_deadlines(&mut self) {
        let now = self.now();
        if self.bind_retry_at.is_some_and(|at| at <= now) {
            self.bind_now();
        }
        if self.activity.retry_at.is_some_and(|at| at <= now) {
            self.connect_activity();
        }
        if self.workload_at.is_some_and(|at| at <= self.now()) {
            self.probe_workload();
        }
        if self.pressure_at.is_some_and(|at| at <= self.now()) {
            self.probe_pressure();
        }
        let now = self.now();
        if let Some(live) = self.live.as_mut() {
            let reqs = live.session.fire(now);
            self.drive(reqs);
        }
    }

    /// One pressure probe (`pressure.rs`); the next one an interval later. A probe that does not
    /// read reports nothing short.
    fn probe_pressure(&mut self) {
        let now = self.now();
        self.pressure_at = Some(now + super::pressure::PROBE_INTERVAL_MS);
        // A grow's hot-added memory and vCPUs online now, not behind udev (`hotplug.rs`).
        let onlined = super::hotplug::online_hot_added(self.paths.root());
        if onlined.memory_auto_online || !onlined.cpus.is_empty() {
            log(&format!(
                "hotplug: memory auto-online {}, vCPUs onlined {:?} at {}",
                onlined.memory_auto_online,
                onlined.cpus,
                wall_ms()
            ));
        }
        if !onlined.failed.is_empty() && !self.hotplug_failed_logged {
            self.hotplug_failed_logged = true;
            log(&format!("hotplug: could not online: {}", onlined.failed.join("; ")));
        }
        let Some(live) = self.live.as_mut() else { return };
        let block = super::pressure::read(self.paths.root())
            .and_then(|r| self.pressure.observe(&r, wall_ms()).to_json());
        if block.as_ref() != live.session.pressure_block() {
            // One line a change (the read-back reads it: `journalctl -u cmux-host | grep pressure`).
            let shown = |b: Option<&Value>| b.map_or_else(|| "none".to_owned(), Value::to_string);
            log(&format!(
                "pressure: {} (was {}) at {}",
                shown(block.as_ref()),
                shown(live.session.pressure_block()),
                wall_ms()
            ));
        }
        let reqs = live.session.pressure(block, now);
        self.drive(reqs);
    }

    /// One workload probe (`workload.rs`); the next one an interval later. A probe that does not
    /// read makes the workload unknown, and the report then drops `activity-workload`.
    fn probe_workload(&mut self) {
        let now = self.now();
        self.workload_at = Some(now + super::workload::PROBE_INTERVAL_MS);
        let Some(live) = self.live.as_mut() else { return };
        // The updater's block, read on the same tick (a small file; a report only when it changed).
        let reqs = live.session.updater(crate::updater::look::report(&self.paths), now);
        self.drive(reqs);
        let Some(live) = self.live.as_mut() else { return };
        // And the applied machine.toml's idle window (a lane: 300 s), read on the same tick.
        let window = cmux_cloud_start_core::machine_config::idle::read(self.paths.root());
        let reqs = live.session.idle_window(window, now);
        self.drive(reqs);
        let Some(live) = self.live.as_mut() else { return };
        let snapshot = super::workload::read_snapshot(self.paths.root(), now);
        // Whether acpmux runs at all: none for a count's lifetime makes 0 turns a known 0.
        let reqs = live.session.acpmux_running(snapshot.as_ref().map(|s| s.acpmux_running()), now);
        self.drive(reqs);
        let Some(live) = self.live.as_mut() else { return };
        let seen = match snapshot {
            // The first probe has no CPU baseline yet: it changes nothing.
            Some(snapshot) => match self.workload.observe(&snapshot, wall_ms()) {
                Some(workload) => Some(workload),
                None => return,
            },
            None => {
                self.workload = super::workload::Tracker::default();
                None
            }
        };
        let reqs = live.session.workload(seen, now);
        self.drive(reqs);
    }

    /// Sends each request and feeds its answer back until nothing is due.
    fn drive(&mut self, mut queue: Vec<OpRequest>) {
        while let Some(req) = queue.pop() {
            let Some(live) = self.live.as_mut() else { return };
            let answer = live.client.op(&req, wall_ms());
            let now = self.epoch.elapsed().as_millis() as u64;
            let (next, note) = live.session.answered(&req, &answer, now, random_unit());
            if let Some(note) = &note {
                log(note);
            }
            if req.op == super::wire::STATUS_REPORT_OP {
                self.write_state(&req, &answer);
                // At the edge into idle with the person's choice on (never otherwise): list and
                // send on the additions thread.
                if self.additions_gate.report_answered(&req.params, &answer)
                    && let Some(additions) = &self.additions
                {
                    additions.collect();
                }
            }
            queue.extend(next);
        }
    }

    fn write_state(&mut self, req: &OpRequest, answer: &Answer) {
        let Some(live) = self.live.as_ref() else { return };
        let (ok, applied, status) = match answer {
            Answer::Http { status, body } => {
                let ok = *status == 200 && *body.field("ok") == true;
                (ok, ok.then(|| *body.field("value").field("applied") == true), Some(*status))
            }
            Answer::Transport => (false, None, None),
        };
        let state = json!({
            "last_report": { "reason": req.reason, "ok": ok, "applied": applied, "at": wall_ms(), "status": status },
            "daemon": live.session.reporter.daemon().to_json(),
            "heartbeat_ms": live.session.reporter.heartbeat_ms(),
            "wake": live.session.wake_latest(),
        });
        // Diagnostic only; a failed write is ignored.
        let _ = self.store.write(AGENT_STATE_FILE, &format!("{state}\n"), 0o644);
    }
}

/// The acpmux home of the user whose home is `home`: the default `~/.acpmux`, as the image runs
/// acpmux. The one place cmux-host names it (the trajectory mirror, `clone_mark::marker`).
pub fn acpmux_home(home: &Path) -> PathBuf {
    home.join(".acpmux")
}

/// Where the trajectory mirror finds acpmux: the work user's home when the
/// image has that user (the session host's layout, `linux/spawn.rs`
/// `select_layout`), else root's. Its staging folder for restores is that
/// user's (0700): the thread writes bundles as that user.
fn spawn_trajectories(paths: &Paths) -> io::Result<Trajectories<PosterHttp>> {
    let user = lookup_user(WORK_USER)
        .or_else(|| lookup_user("root"))
        .ok_or_else(|| io::Error::other("no work user and no root user"))?;
    let home = if user.uid == 0 { PathBuf::from(ROOT_HOME) } else { PathBuf::from(WORK_HOME) };
    let staging = paths.at(TRAJECTORY_STAGING);
    match fs::symlink_metadata(&staging) {
        Ok(meta) if !meta.is_dir() => {
            return Err(io::Error::other(format!("{} is not a folder", staging.display())));
        }
        Ok(_) => {}
        Err(_) => fs::create_dir_all(&staging)?,
    }
    std::os::unix::fs::lchown(&staging, Some(user.uid), Some(user.gid))?;
    fs::set_permissions(&staging, fs::Permissions::from_mode(0o700))?;
    let acpmux = acpmux_home(&home);
    let layout = Layout { sessions: acpmux.join("sessions"), home: home.clone(), staging };
    let importer = AcpmuxImporter {
        bin: binary_path(&home),
        user: user.name.clone(),
        uid: user.uid,
        gid: user.gid,
        home,
        socket: acpmux.join("acpmux.sock"),
    };
    let identity = Some((user.uid, user.gid));
    Trajectories::spawn(layout, Box::new(importer), identity, wall_ms, random_unit, log)
}

/// The harness-login sync (removed) kept its state here on machines that ran
/// it. The state held fingerprints and revisions only, never a login; it is
/// removed so nothing reads it again. A person's login stays in Claude Code's
/// and Codex's own files on the machine's disk, and a new machine of theirs
/// gets it from their own machine's snapshot, never from a cmux store.
const OLD_HARNESS_LOGIN_STATE: &str = "/var/lib/cmux/harness-login-sync.json";

fn forget_harness_login_state(paths: &Paths) {
    match fs::remove_file(paths.at(OLD_HARNESS_LOGIN_STATE)) {
        Ok(()) => log("harness login: removed the old sync state"),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => log(&format!("harness login: old sync state: {e}")),
    }
}

/// The minter's own client for the bound machine: the same install key,
/// its own HTTPS poster and bearer cache.
fn github_client(bound: &Bound, key: &InstallKey) -> Result<CloudClient<PosterHttp>, String> {
    let key = InstallKey::from_pkcs8(key.pkcs8(), &SystemRandom::new())?;
    Ok(CloudClient::new(PosterHttp(JsonPoster::new()?), bound.clone(), key))
}

/// The ask of a `{"github_token": {...}}` or `{"handoff_report": {...}}`
/// line (checked), or `None` for every other line (the session's).
fn agent_ask(line: &str, paths: &Paths) -> Option<Ask> {
    let msg: Value = serde_json::from_str(line).ok()?;
    if let Some(ask) = msg.get(github::REQUEST_KEY) {
        return Some(github::TokenAsk::from_json(ask).into());
    }
    if let Some(ask) = msg.get(super::github_repos::REQUEST_KEY) {
        return Some(super::github_repos::ReposAsk::from_json(ask).into());
    }
    if let Some(ask) = msg.get(super::preview::REQUEST_KEY) {
        return Some(Ask::Preview(super::preview::PreviewAsk::from_json(ask)));
    }
    if let Some(ask) = msg.get(super::github_status::REQUEST_KEY) {
        return Some(Ask::GithubStatus(super::github_status::check_ask(ask)));
    }
    if let Some(ask) = msg.get(super::agent_home_pull::REQUEST_KEY) {
        return Some(Ask::AgentHomePull(super::agent_home_pull::check_ask(ask)));
    }
    if let Some(ask) = msg.get(super::carrier_ticket::REQUEST_KEY) {
        return Some(Ask::CarrierTicket(super::carrier_ticket::check_ask(ask)));
    }
    if let Some(ask) = msg.get(super::apps_call::CALL_KEY) {
        return Some(Ask::AppsCall(Box::new(super::apps_call::check_call(ask))));
    }
    if let Some(ask) = super::github_minter::machine_ask(&msg) {
        return Some(ask);
    }
    if let Some(ask) = msg.get(super::mcp_call::CALL_KEY) {
        return Some(Ask::McpCall(Box::new(super::mcp_call::check_call(ask))));
    }
    if let Some(ask) = msg.get(super::apps_call::LISTENER_KEY) {
        // The machine's own `proc`, as the workload probe reads it (`workload.rs`).
        let proc_root = paths.root().join("proc");
        return Some(Ask::AppsListener(super::apps_call::check_listener(ask), proc_root));
    }
    use super::apps_spawn::{RUN_ROOT, RunPaths, SPAWN_KEY, STATUS_KEY, STOP_KEY, check_run};
    for key in [SPAWN_KEY, STATUS_KEY, STOP_KEY] {
        if let Some(ask) = msg.get(key) {
            let run =
                RunPaths { proc_root: paths.root().join("proc"), run_root: paths.at(RUN_ROOT) };
            return Some(Ask::AppsRun(Box::new((check_run(key, ask), run))));
        }
    }
    let report = msg.get(handoff::REQUEST_KEY)?;
    Some(HandoffReport::from_json(report).into())
}

/// Reads what is available; `Ok(false)` at end of stream.
fn read_available(stream: &mut UnixStream, buf: &mut Vec<u8>) -> io::Result<bool> {
    let mut chunk = [0u8; 4096];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => return Ok(false),
            Ok(n) => {
                buf.extend_from_slice(read_part(&chunk, n)?);
                if buf.len() > MAX_LINE {
                    return Ok(true);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(true),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
}

/// The complete lines available now, and whether the stream is still usable:
/// `false` at end of stream, on a read error, or when the unfinished line is
/// over `MAX_LINE`. So `buf` never holds more than `MAX_LINE` plus one read.
fn read_lines(stream: &mut UnixStream, buf: &mut Vec<u8>) -> (Vec<String>, bool) {
    let open = read_available(stream, buf).unwrap_or(false);
    let lines = take_lines(buf);
    (lines, open && buf.len() <= MAX_LINE)
}

/// The first `n` bytes of a read buffer; a reader that claims more than
/// the buffer holds is an error.
fn read_part(buf: &[u8], n: usize) -> io::Result<&[u8]> {
    buf.get(..n).ok_or_else(|| io::Error::other("read returned more than its buffer"))
}

/// Complete lines out of `buf` (the rest stays).
fn take_lines(buf: &mut Vec<u8>) -> Vec<String> {
    let mut out = Vec::new();
    while let Some(nl) = buf.iter().position(|b| *b == b'\n') {
        // `nl` is a position in `buf`, so the range is in bounds.
        let mut line: Vec<u8> = buf.drain(..=nl).collect();
        line.pop();
        out.push(String::from_utf8_lossy(&line).into_owned());
    }
    out
}

/// `cmux host cloud probe-activity`: the daemon advertises vm-activity-v1
/// and a `subscribe-activity` stream answers with a snapshot.
pub fn probe_activity(paths: &Paths, timeout: Duration) -> Result<Value, String> {
    let socket = daemon_socket(paths).ok_or_else(|| format!("{DAEMON_SOCKET_FILE} is missing"))?;
    let identify = query_identify(&socket, timeout).map_err(|e| format!("identify: {e}"))?;
    let caps = identify.field("capabilities").as_array().cloned().unwrap_or_default();
    if !caps.iter().any(|c| c == DAEMON_ACTIVITY_CAPABILITY) {
        return Err(format!("daemon does not advertise {DAEMON_ACTIVITY_CAPABILITY}"));
    }
    let mut stream = UnixStream::connect(&socket).map_err(|e| e.to_string())?;
    stream.set_read_timeout(Some(timeout)).map_err(|e| e.to_string())?;
    stream.write_all(b"{\"id\":1,\"cmd\":\"subscribe-activity\"}\n").map_err(|e| e.to_string())?;
    let mut line = String::new();
    BufReader::new(stream)
        .read_line(&mut line)
        .map_err(|_| "activity stream did not connect".to_owned())?;
    let msg: Value = serde_json::from_str(&line).map_err(|e| e.to_string())?;
    if *msg.field("ok") != true || !msg.field("data").field("activity").is_object() {
        return Err("activity stream did not connect".to_owned());
    }
    let change = super::wire::activity_from_daemon(msg.field("data").field("activity"));
    let mut activity = super::wire::Activity::default();
    change.apply(&mut activity);
    Ok(json!({ "capability": true, "connected": true, "activity": activity.to_json() }))
}

/// `cmux host cloud daemon-info`: the daemon block from a live identify.
pub fn print_daemon_info(paths: &Paths, timeout: Duration) -> Result<Value, String> {
    let socket = daemon_socket(paths).ok_or_else(|| format!("{DAEMON_SOCKET_FILE} is missing"))?;
    let identify = query_identify(&socket, timeout).map_err(|e| format!("identify: {e}"))?;
    Ok(daemon_info_from_identify(&identify, false).to_json())
}

#[cfg(test)]
#[path = "role_tests.rs"]
mod role_tests;

#[cfg(all(test, target_os = "linux"))]
#[path = "carrier_register_harness_tests.rs"]
mod carrier_register_harness;
