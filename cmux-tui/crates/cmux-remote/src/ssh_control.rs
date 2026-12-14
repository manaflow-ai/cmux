//! One authenticated SSH connection per connect.
//!
//! A connect runs several `ssh` processes: the `remote-probe`, each install
//! step, and the carrier's `remote-link`. Without connection sharing, each one
//! authenticates on its own, so a password-only host asks for the password
//! once per process (https://github.com/manaflow-ai/cmux/issues/38157).
//!
//! [`SshConnectionShare`] opens one OpenSSH control master per target (the
//! only process that authenticates, and the only one that can prompt) and
//! sends every other run through it with `ControlMaster=no` and its private
//! `ControlPath`. The share records how long authentication took in an
//! [`SshAuthClock`], so startup deadlines can leave out the time a person
//! spends typing a password.
//!
//! cmux never reads, types or stores the password: `ssh` prompts on the
//! terminal itself.

use std::collections::HashMap;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, Instant};

use cmux_process::{Child, Command, GroupTether, Stdio};
use tokio::io::{AsyncBufReadExt, AsyncReadExt};
use tokio::sync::Mutex;

use crate::ssh_args::{
    caller_connect_timeout, caller_manages_connection_sharing, private_master_ssh_arguments,
};

/// How long the master may take to connect and authenticate. A person types
/// the password in this window, so it is far longer than a command timeout;
/// Ctrl-C still ends it at once.
pub const SSH_MASTER_AUTH_TIMEOUT: Duration = Duration::from_secs(300);
/// Printed by the master's `LocalCommand`. OpenSSH runs `LocalCommand` after
/// authentication and after the control socket listens (ssh.c
/// `ssh_session2`), so the line is the signal that clients can attach.
const READY_TOKEN: &str = "cmux-ssh-master-ready";
const READY_OUTPUT_LIMIT: u64 = 64 * 1024;
/// `sun_path` is 104 bytes on macOS. OpenSSH binds `<ControlPath>.<16
/// random chars>` first and renames it, so the path needs 17 bytes of room.
const MAX_CONTROL_PATH_BYTES: usize = 104 - 1 - 17;
static NEXT_DIRECTORY_NONCE: AtomicU64 = AtomicU64::new(1);

/// The `ssh` invocation a master serves: runs share a master only when they
/// would reach the same host the same way.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SshTarget {
    pub ssh_binary: String,
    pub destination: String,
    pub port: Option<u16>,
    pub extra_args: Vec<String>,
}

/// How much of the master's stderr an error keeps: its last bytes.
const STDERR_TAIL_BYTES: usize = 2048;
/// How long a master that ended waits for ssh's last stderr words.
const STDERR_SETTLE: Duration = Duration::from_millis(250);
/// ssh's ConnectTimeout for an unattended master open, unless the caller set one: a login that
/// cannot reach the host ends then, and the host's next login may start ([`dial`]).
const MASTER_DIAL_CONNECT_SECS: u64 = 3;
/// What ssh says when the host answered TCP but not with its banner in time: a slow host, so
/// later opens keep the caller's timeout.
const SSH_BANNER_TIMEOUT: &str = "timed out during banner exchange";

/// Why the shared connection could not be opened.
#[derive(Debug)]
pub enum SshConnectionError {
    /// `ssh` could not be started or its control directory made.
    Io(std::io::Error),
    /// `ssh` exited before it authenticated (wrong password, refused key,
    /// unreachable host). `stderr` is the end of what it wrote there; every
    /// byte also went on to this process's stderr as ssh wrote it.
    Exited { status: Option<i32>, stderr: String },
    /// No authenticated connection within [`SSH_MASTER_AUTH_TIMEOUT`] (a person may type a
    /// password), or [`dial::UNATTENDED_LOGIN_TIMEOUT`] when no person can.
    Timeout,
    /// The host's ssh port did not answer a plain TCP connect, so no login was started
    /// ([`dial`]). `reason`: the last probe's failure.
    Unreachable { reason: String },
    /// The host answered, but another login to it was still in flight (one login per host at a
    /// time, [`dial`]): this run gave up waiting for it.
    LoginInFlight,
}

impl SshConnectionError {
    /// ssh reached the host and was refused: a failed authentication or a
    /// host key it will not accept ([`ssh_refused_permanently`]). No redial
    /// can fix that; a person must act.
    pub fn refused_permanently(&self) -> bool {
        matches!(self, Self::Exited { stderr, .. } if ssh_refused_permanently(stderr))
    }

    /// The host or the network is not there now: ssh exited 255 and said so
    /// ([`SSH_TRANSIENT_FAILURES`]: no network, no route, a refused or timed
    /// out TCP connect, a closed connection, no name server), and did not say
    /// it was refused. A later dial, on a network change or after a capped
    /// backoff, may succeed. Anything else is not: an ssh that says nothing
    /// (`LogLevel QUIET` hides a refused login too), a bad configuration, a
    /// signal, or a master that never became ready in time (a person who did
    /// not type the password: a redial would only prompt again).
    pub fn is_transient(&self) -> bool {
        match self {
            Self::Exited { status: Some(255), stderr } => {
                !ssh_refused_permanently(stderr) && ssh_failed_transiently(stderr)
            }
            Self::Unreachable { .. } | Self::LoginInFlight => true,
            Self::Exited { .. } | Self::Io(_) | Self::Timeout => false,
        }
    }
}

impl fmt::Display for SshConnectionError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => write!(formatter, "could not start the SSH connection: {error}"),
            Self::Exited { status, stderr } => {
                match status {
                    Some(status) => write!(
                        formatter,
                        "SSH could not connect and authenticate (ssh exited {status})"
                    )?,
                    None => formatter
                        .write_str("SSH could not connect and authenticate (ssh was stopped)")?,
                }
                match stderr.lines().map(str::trim).rfind(|line| !line.is_empty()) {
                    Some(line) => write!(formatter, ": {line}"),
                    None => Ok(()),
                }
            }
            Self::Timeout => formatter.write_str("SSH did not connect and authenticate in time"),
            Self::LoginInFlight => {
                formatter.write_str("SSH is waiting for another login to this host to finish")
            }
            Self::Unreachable { reason } => {
                write!(formatter, "SSH could not reach the host: {reason}")
            }
        }
    }
}

impl std::error::Error for SshConnectionError {}

/// What ssh prints when it reached the host and was refused: a failed authentication or a host
/// key it will not accept. ssh exits 255 for these as for an unreachable host, but no redial can
/// fix them, so a link that redials must not redial them. Matched without regard to case. The app
/// names the same lines as an authentication or host key failure (`SSHFailure.hostKeyNeedles` and
/// `authNeedles`), so every one of those is here too.
pub const SSH_PERMANENT_REFUSALS: &[&str] = &[
    // Authentication: ssh's own last word once every method failed. Per-key lines
    // (`sign_and_send_pubkey: ...`, `no mutual signature algorithm`) are left out: ssh goes on to
    // the next key, so a later transport failure after one is still worth redialing.
    "Permission denied",
    "Too many authentication failures",
    "No more authentication methods",
    "Authentication failed",
    // Host keys: only the lines that end the connection. Warnings (`Permanently added the ...
    // host key for IP address ...`, the `REMOTE HOST IDENTIFICATION HAS CHANGED` banner, `host
    // key is known for ...`) can precede a connection that goes on, so no bare prefix matches.
    "Host key verification failed",
    "has changed and you have requested strict checking",
    "No matching host key type",
];

/// What ssh prints when the network or the host is not there now: a later dial may succeed.
/// Matched without regard to case. A name that does not resolve is here: offline, the name server
/// is what is missing (a mistyped name stays in the connecting state with this reason, which the
/// app shows).
pub const SSH_TRANSIENT_FAILURES: &[&str] = &[
    "Network is unreachable",
    "Network is down",
    "No route to host",
    "Host is down",
    "Connection refused",
    "Connection timed out",
    "Operation timed out",
    "Connection reset",
    "Connection closed by",
    "Broken pipe",
    "kex_exchange_identification",
    "Could not resolve hostname",
    "Temporary failure in name resolution",
    "Name or service not known",
    "nodename nor servname provided",
];

/// Whether ssh's stderr says the network or host is not there now ([`SSH_TRANSIENT_FAILURES`]).
pub fn ssh_failed_transiently(stderr: &str) -> bool {
    let stderr = stderr.to_lowercase();
    SSH_TRANSIENT_FAILURES.iter().any(|failure| stderr.contains(&failure.to_lowercase()))
}

/// Whether ssh's stderr says the host refused it ([`SSH_PERMANENT_REFUSALS`]).
pub fn ssh_refused_permanently(stderr: &str) -> bool {
    let stderr = stderr.to_lowercase();
    SSH_PERMANENT_REFUSALS.iter().any(|refusal| stderr.contains(&refusal.to_lowercase()))
}

/// Time spent opening authenticated SSH connections, which startup
/// deadlines leave out. Shared across threads; reads never block on ssh.
#[derive(Debug, Default)]
pub struct SshAuthClock {
    state: StdMutex<HashMap<SshTarget, AuthClockState>>,
}

#[derive(Debug, Default)]
struct AuthClockState {
    active: usize,
    active_since: Option<Instant>,
    intervals: Vec<(Instant, Instant)>,
}

impl SshAuthClock {
    /// Authentication time up to `now`, including a run still in progress.
    pub fn excluded(&self, now: Instant) -> Duration {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let intervals = state.values().flat_map(|state| state.intervals_until(now)).collect();
        merged_interval_duration(intervals)
    }

    /// Authentication time for one SSH target, up to `now`.
    pub fn excluded_for(&self, target: &SshTarget, now: Instant) -> Duration {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.get(target).map_or(Duration::ZERO, |state| state.excluded(now))
    }

    /// Authentication time for a set of SSH targets, counting overlapping
    /// prompts once because a deadline advances in wall-clock time.
    pub fn excluded_for_targets(&self, targets: &[SshTarget], now: Instant) -> Duration {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let intervals = targets
            .iter()
            .filter_map(|target| state.get(target))
            .flat_map(|state| state.intervals_until(now))
            .collect();
        merged_interval_duration(intervals)
    }

    fn begin(self: &Arc<Self>, target: SshTarget) -> AuthClockGuard {
        let mut clocks = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let state = clocks.entry(target.clone()).or_default();
        if state.active == 0 {
            state.active_since = Some(Instant::now());
        }
        state.active += 1;
        AuthClockGuard { clock: Arc::clone(self), target }
    }
}

impl AuthClockState {
    fn excluded(&self, now: Instant) -> Duration {
        merged_interval_duration(self.intervals_until(now))
    }

    fn intervals_until(&self, now: Instant) -> Vec<(Instant, Instant)> {
        let mut intervals = self.intervals.clone();
        if let Some(since) = self.active_since {
            intervals.push((since, now));
        }
        intervals
    }

    fn record(&mut self, start: Instant, end: Instant) {
        if let Some((_, previous_end)) = self.intervals.last_mut()
            && start <= *previous_end
        {
            *previous_end = (*previous_end).max(end);
        } else {
            self.intervals.push((start, end));
        }
    }
}

fn merged_interval_duration(mut intervals: Vec<(Instant, Instant)>) -> Duration {
    intervals.sort_unstable_by_key(|(start, _)| *start);
    let Some((mut current_start, mut current_end)) = intervals.pop() else {
        return Duration::ZERO;
    };
    let mut total = Duration::ZERO;
    for (start, end) in intervals.into_iter().rev() {
        if end >= current_start {
            current_start = current_start.min(start);
            current_end = current_end.max(end);
        } else {
            total = total.saturating_add(current_end.saturating_duration_since(current_start));
            current_start = start;
            current_end = end;
        }
    }
    total.saturating_add(current_end.saturating_duration_since(current_start))
}

struct AuthClockGuard {
    clock: Arc<SshAuthClock>,
    target: SshTarget,
}

impl Drop for AuthClockGuard {
    fn drop(&mut self) {
        let mut clocks = self.clock.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(state) = clocks.get_mut(&self.target) else { return };
        state.active = state.active.saturating_sub(1);
        if state.active == 0
            && let Some(since) = state.active_since.take()
        {
            state.record(since, Instant::now());
        }
    }
}

/// Shares one authenticated connection per [`SshTarget`] among every `ssh`
/// run of one connect. Clones share the same masters; the last clone to drop
/// closes them. The default share is off: each run authenticates itself.
#[derive(Clone, Default)]
pub struct SshConnectionShare {
    inner: Option<Arc<ShareInner>>,
}

type SharedTarget = Arc<SharedTargetInner>;

/// One target's entry: what the share holds for it, and its own reconnect generation
/// ([`SshConnectionShare::retry_unavailable`] counts it up only for the targets it names).
#[derive(Default)]
struct SharedTargetInner {
    shared: Mutex<Option<Shared>>,
    reconnect_generation: AtomicU64,
}

struct ShareInner {
    masters: Mutex<HashMap<SshTarget, SharedTarget>>,
    clock: Arc<SshAuthClock>,
    /// Set once an unattended open timed out on a host's banner: later runs get no short
    /// ConnectTimeout of ours.
    slow_banner: AtomicBool,
    /// Runs may dial on their own when no person can answer ssh
    /// ([`SshConnectionShare::with_unattended_dials`]).
    unattended: bool,
    /// The count of network changes, once the caller follows them
    /// ([`SshConnectionShare::follow_network`]).
    network: StdMutex<Option<tokio::sync::watch::Receiver<u64>>>,
    /// Grows each time a dial's probe answered after one failed
    /// ([`SshConnectionShare::reachability`]).
    reachable: tokio::sync::watch::Sender<u64>,
}

impl fmt::Debug for SshConnectionShare {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("SshConnectionShare")
            .field("enabled", &self.inner.is_some())
            .finish_non_exhaustive()
    }
}

impl SshConnectionShare {
    /// A share that opens control masters. OpenSSH control sockets are Unix
    /// sockets, so elsewhere this is the same as [`Self::disabled`].
    pub fn new() -> Self {
        if cfg!(unix) {
            Self {
                inner: Some(Arc::new(ShareInner {
                    masters: Mutex::new(HashMap::new()),
                    clock: Arc::new(SshAuthClock::default()),
                    slow_banner: AtomicBool::new(false),
                    unattended: false,
                    network: StdMutex::new(None),
                    reachable: tokio::sync::watch::channel(0).0,
                })),
            }
        } else {
            Self::disabled()
        }
    }

    pub fn disabled() -> Self {
        Self { inner: None }
    }

    /// When no ssh of this process can prompt, this share's runs may dial the host on their
    /// own: a master open is a dial the share owns, which waits until the host's ssh port
    /// answers and then logs in once ([`dial`]), and a redial opens a new master unless the one
    /// it finds is known to reach the host now ([`Self::fresh_dials`], `redial`). For a caller
    /// that owns its link (`remote connect`); off, every run goes through one master as before.
    pub fn with_unattended_dials(mut self) -> Self {
        if let Some(inner) = self.inner.as_mut().and_then(Arc::get_mut) {
            inner.unattended = true;
        }
        self
    }

    /// The clock of authentication time, or `None` when sharing is off.
    pub fn auth_clock(&self) -> Option<Arc<SshAuthClock>> {
        self.inner.as_ref().map(|inner| Arc::clone(&inner.clock))
    }

    /// Whether a run for `target` may dial the host with a new TCP connection of its own (a new
    /// master, or a run on its own): sharing is on with unattended dials
    /// ([`Self::with_unattended_dials`]), the caller does not manage sharing, and no ssh
    /// of this process can ask a person anything ([`ssh_can_prompt`]). Then the master
    /// authenticated with nothing a person typed, so a new dial authenticates the same
    /// way, without asking for a password. A redial
    /// does that: a master whose connection the network dropped still looks alive until its
    /// keepalive gives up (45 s), and every run sent through it waits that long, so a redial
    /// opens a new master unless the one it finds is known to reach the host now (`redial`).
    pub fn fresh_dials(&self, target: &SshTarget) -> bool {
        self.inner.as_ref().is_some_and(|inner| inner.unattended)
            && !caller_manages_connection_sharing(&target.extra_args)
            && !ssh_can_prompt()
    }

    /// Retry unavailable control sockets on the next reconnect, while keeping
    /// live masters and coalescing concurrent runs for each target.
    pub async fn retry_unavailable(&self, targets: &[SshTarget]) {
        let Some(inner) = &self.inner else { return };
        let masters = inner.masters.lock().await;
        for target in targets {
            if let Some(entry) = masters.get(target) {
                entry.reconnect_generation.fetch_add(1, Ordering::AcqRel);
            }
        }
    }

    /// Options that send one `ssh` run for `target` through the shared
    /// connection, opening it first when none is alive. They go before the
    /// caller's own options so they win. Empty when sharing is off or the
    /// caller set up connection sharing itself (`-S`, `-M`, `ControlPath`,
    /// `ControlMaster`): that run then connects as before.
    pub async fn client_arguments(
        &self,
        target: &SshTarget,
    ) -> Result<Vec<String>, SshConnectionError> {
        self.client_arguments_opening_with(target, &[]).await
    }

    /// [`Self::client_arguments`], where a master this call has to open gets
    /// `open_args` before the target's own options (OpenSSH keeps the first
    /// value it reads). A carrier redial passes its short `ConnectTimeout`:
    /// the master is the first ssh of that redial to dial the host, so a
    /// master opened into a dead network gives up as fast as the link would
    /// instead of sitting in TCP's SYN backoff past the attempt's deadline.
    /// Not part of the share's key: a live master is reused whatever opened it.
    pub async fn client_arguments_opening_with(
        &self,
        target: &SshTarget,
        open_args: &[String],
    ) -> Result<Vec<String>, SshConnectionError> {
        let run = self.shared_run(target, open_args, None).await?;
        Ok(run.map(|run| run.arguments).unwrap_or_default())
    }
}

/// An unattended open's options: the caller's, plus a short ConnectTimeout unless the caller or
/// the target set one or a host was slow to send its banner. OpenSSH keeps the first value it
/// reads.
fn unattended_open_arguments(
    target: &SshTarget,
    open_args: &[String],
    slow_banner: bool,
) -> Vec<String> {
    let mut arguments = open_args.to_vec();
    if caller_connect_timeout(open_args).is_none()
        && caller_connect_timeout(&target.extra_args).is_none()
        && !slow_banner
    {
        arguments.extend(["-o".into(), format!("ConnectTimeout={MASTER_DIAL_CONNECT_SECS}")]);
    }
    arguments
}

/// Whether an ssh this process starts can ask a person for a password or a passphrase: it
/// has a terminal (`/dev/tty`), or `SSH_ASKPASS` names a program that asks.
pub fn ssh_can_prompt() -> bool {
    cmux_process::has_controlling_terminal()
        || std::env::var_os("SSH_ASKPASS").is_some_and(|program| !program.is_empty())
}

/// The options that make one run dial the host on its own: no control master of ours or the
/// person's, and no prompt (a run that could prompt never dials on its own,
/// [`SshConnectionShare::fresh_dials`]).
pub fn own_connection_arguments() -> Vec<String> {
    ["-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "BatchMode=yes"]
        .map(String::from)
        .to_vec()
}

async fn remove_unused_entry(inner: &ShareInner, target: &SshTarget, entry: &SharedTarget) {
    // The map owns one reference. If no waiter retained another reference after
    // its per-target lock was released, discard a failed entry so a later run
    // does not grow the map forever.
    // The map and this caller each retain one reference while this helper runs.
    if Arc::strong_count(entry) != 2 {
        return;
    }
    // Only an empty entry goes: a dial that goes on for the next run (the host does not answer
    // yet, or the run waited for the login slot) keeps probing, and a master another run has just
    // opened stays.
    if !entry.shared.try_lock().is_ok_and(|shared| shared.is_none()) {
        return;
    }
    let mut masters = inner.masters.lock().await;
    if masters.get(target).is_some_and(|current| Arc::ptr_eq(current, entry))
        && Arc::strong_count(entry) == 2
    {
        masters.remove(target);
    }
}

/// What the share holds for one target.
enum Shared {
    Master(Box<ControlMaster>),
    /// ssh authenticated but could not listen on a control socket: runs
    /// connect on their own instead of opening (and prompting for) another
    /// master each time. A reconnect expires this negative cache entry.
    Unavailable(u64),
    /// The share's dial for this target is in flight; runs wait for it ([`dial`]).
    Opening(dial::Opening),
}

/// One `ssh -N` control master, owned by the share. Dropping it ends ssh,
/// which removes its socket.
struct ControlMaster {
    /// `None` only inside `Drop`, which hands it to the thread that ends it.
    process: Option<MasterProcess>,
    socket: PathBuf,
    /// When it became ready, the network change count then, and when the host was last heard
    /// through it ([`redial`]).
    opened_at: Instant,
    /// The network change count when its login began.
    opened_network: u64,
    /// The network change count when it became ready.
    ready_network: u64,
    proof: MasterProof,
    /// Held so the socket's private directory is removed with the master.
    _directory: PrivateDirectory,
}

/// The master's ssh and what ends it with this process.
struct MasterProcess {
    child: Child,
    /// A watchdog in ssh's process group: when this process ends however it
    /// ends (SIGKILL skips every destructor and the `atexit` hook below), the
    /// watchdog's pipe reaches end of file and it kills the group, so the
    /// authenticated connection never outlives its client
    /// ([`cmux_process::GroupTether`]). `None` when ssh stays in a terminal's
    /// foreground group (a person ran the client from a shell, where ssh may
    /// prompt for a password): a group cannot be moved off a terminal
    /// without stopping its prompts, and the terminal's hangup ends it there.
    tether: Option<GroupTether>,
}

impl MasterProcess {
    /// Starts `command` and ties it to this process.
    fn spawn(command: &mut Command) -> std::io::Result<Self> {
        let child = command.spawn()?;
        live_masters::register(&child);
        // A child spawned with no controlling terminal leads its own group
        // (`cmux_process::Command::spawn`); join it at once, while ssh is
        // still our unreaped child.
        let tether = child
            .leads_group()
            .then(|| i32::try_from(child.id()).ok())
            .flatten()
            .and_then(|group| GroupTether::join(group).ok());
        Ok(Self { child, tether })
    }
}

impl ControlMaster {
    /// Starts the master and waits until it has authenticated and listens.
    /// `Ok(None)`: ssh authenticated but has no control socket (its listen
    /// failed); runs then connect on their own, as before.
    /// `login_timeout`: how long ssh may take to authenticate.
    async fn open(
        target: &SshTarget,
        open_args: &[String],
        login_timeout: Duration,
    ) -> Result<Option<Self>, SshConnectionError> {
        let directory = PrivateDirectory::create().map_err(SshConnectionError::Io)?;
        let socket = directory.path().join("s");
        let mut command = Command::new(&target.ssh_binary);
        command
            .args(master_arguments(&socket))
            .args(private_master_ssh_arguments(
                target.port,
                &[open_args, target.extra_args.as_slice()].concat(),
                &target.destination,
            ))
            // ssh prompts for a password on /dev/tty, never stdin.
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            // Read, so a failure can say whether the host refused (a key, a
            // host key) or was not there (the network): every byte still goes
            // on to this process's stderr as ssh writes it.
            .stderr(Stdio::piped());
        // Until ssh is ready, dropping this future (a timeout, a shutdown)
        // must end it: a leftover ssh would keep prompting on the terminal.
        let process = MasterProcess::spawn(&mut command).map_err(SshConnectionError::Io)?;
        let mut pending = PendingMaster(Some(process));
        let Some(process) = pending.0.as_mut() else {
            return Err(SshConnectionError::Exited { status: None, stderr: String::new() });
        };
        let child = &mut process.child;
        let stderr = child.stderr.take().map(StderrTail::forward);
        let Some(stdout) = child.stdout.take() else {
            return Err(SshConnectionError::Io(std::io::Error::other(
                "ssh stdout pipe is unavailable",
            )));
        };
        let ready = match tokio::time::timeout(login_timeout, read_ready_line(stdout)).await {
            Err(_) => return Err(SshConnectionError::Timeout),
            Ok(Err(error)) => return Err(SshConnectionError::Io(error)),
            Ok(Ok(ready)) => ready,
        };
        if !ready || !matches!(child.try_wait(), Ok(None)) {
            // Without the ready line ssh closed stdout because it is exiting. Its last
            // stderr words, and then its exit, get a short bound each to arrive: they say
            // whether a redial can help. Neither waits on the runtime's threads, so an ssh
            // stuck in its own exit path holds nothing up.
            let stderr = match stderr {
                Some(tail) => tail.settled().await,
                None => String::new(),
            };
            let status = match pending.0.take() {
                Some(process) => exit_code_within(process, STDERR_SETTLE).await,
                None => None,
            };
            return Err(SshConnectionError::Exited { status, stderr });
        }
        // Disarm: from here the master's Drop owns ending ssh.
        let Some(process) = pending.0.take() else {
            return Err(SshConnectionError::Exited { status: None, stderr: String::new() });
        };
        let master = Self {
            process: Some(process),
            socket,
            opened_at: Instant::now(),
            opened_network: 0,
            ready_network: 0,
            proof: MasterProof::default(),
            _directory: directory,
        };
        if !socket_exists(&master.socket) {
            return Ok(None);
        }
        Ok(Some(master))
    }

    fn is_alive(&mut self) -> bool {
        let Some(process) = self.process.as_mut() else { return false };
        // A reaped master's pid could be reused: drop it from the exit hook's
        // list first. The caller drops a dead master right after this.
        if !matches!(process.child.try_wait(), Ok(None)) {
            live_masters::unregister(&process.child);
            return false;
        }
        socket_exists(&self.socket)
    }

    /// A run through the master. When the control socket is gone by the time the run starts
    /// (the master died, or a redial replaced it), OpenSSH does not fail: it logs in on its own,
    /// beside whatever login is in flight. `ProxyCommand=false` makes that fallback fail at once
    /// with no connection to the host (ssh tries the control socket first, so a run that reaches
    /// the master never uses it, and given first it wins over a configured ProxyJump); the run
    /// ends with 255 and is redialed like any lost carrier.
    fn client_arguments(&self) -> Vec<String> {
        vec![
            "-o".into(),
            "ControlMaster=no".into(),
            "-o".into(),
            format!("ControlPath={}", control_path_value(&self.socket)),
            "-o".into(),
            "ProxyCommand=false".into(),
        ]
    }
}

impl Drop for ControlMaster {
    fn drop(&mut self) {
        if let Some(mut process) = self.process.take() {
            live_masters::unregister(&process.child);
            let running = matches!(process.child.try_wait(), Ok(None));
            #[cfg(unix)]
            if running && let Ok(pid) = libc::pid_t::try_from(process.child.id()) {
                // SAFETY: `pid` is our own unreaped child, so it names that ssh.
                unsafe {
                    libc::kill(pid, libc::SIGTERM);
                }
            }
            if running && process.tether.is_some() {
                // The watchdog kills the group with SIGKILL when it drops: let ssh end on the
                // SIGTERM first (an event, bounded), off this thread, then drop both.
                // A bounded thread: it ends within DROP_GRACE plus the group's end.
                let _ =
                    std::thread::Builder::new().name("ssh-master-end".into()).spawn(move || {
                        let _ = process.child.exited_within(cmux_process::DROP_GRACE);
                        drop(process);
                    });
            }
        }
        let _ = std::fs::remove_file(&self.socket);
    }
}

/// An ssh that is not yet a ready master. Dropping it kills and reaps ssh.
struct PendingMaster(Option<MasterProcess>);

impl Drop for PendingMaster {
    fn drop(&mut self) {
        if let Some(process) = self.0.as_mut() {
            live_masters::unregister(&process.child);
            if matches!(process.child.try_wait(), Ok(None)) {
                let _ = process.child.kill();
            }
        }
    }
}

/// The exit code of an ssh that is ending, waited for at most `limit` off the runtime's threads
/// (an exit event, not a poll): stdout's end of file comes before the exit can be read. `None`
/// when a signal stopped it or it still runs; it is ended and reaped then, as a pending master is.
async fn exit_code_within(process: MasterProcess, limit: Duration) -> Option<i32> {
    // Off the exit hook's list first: if the blocking task never runs, the process is dropped
    // with no `PendingMaster`, and the hook must not signal its (by then maybe reused) pid.
    live_masters::unregister(&process.child);
    tokio::task::spawn_blocking(move || {
        let mut pending = PendingMaster(Some(process));
        let child = &mut pending.0.as_mut()?.child;
        child.wait_timeout(limit).ok().flatten().and_then(|status| status.code())
    })
    .await
    .ok()
    .flatten()
}

/// What a master's ssh writes to its stderr: passed on to this process's
/// stderr as it comes (ssh speaks to the person there, as it did when the
/// stream was inherited), its last [`STDERR_TAIL_BYTES`] kept for the error.
struct StderrTail {
    bytes: StdMutex<Vec<u8>>,
    closed: tokio::sync::watch::Sender<bool>,
    /// The reader's owner. The reader holds the tail until ssh's stderr ends, so the scope
    /// lives as long as the read and ends with it, inside its own task.
    reader: std::sync::OnceLock<cmux_scope::Scope>,
}

impl StderrTail {
    fn forward(stderr: std::process::ChildStderr) -> Arc<Self> {
        let closed = tokio::sync::watch::channel(false).0;
        let tail = Arc::new(Self {
            bytes: StdMutex::new(Vec::new()),
            closed,
            reader: std::sync::OnceLock::new(),
        });
        let owner = cmux_scope::Scope::new("ssh master stderr");
        owner.spawn_named("ssh master stderr reader", Arc::clone(&tail).read(stderr));
        let _ = tail.reader.set(owner);
        tail
    }

    async fn read(self: Arc<Self>, stderr: std::process::ChildStderr) {
        if let Ok(mut stderr) = tokio::process::ChildStderr::from_std(stderr) {
            let mut own = tokio::io::stderr();
            let mut chunk = [0_u8; 1024];
            while let Ok(read) = stderr.read(&mut chunk).await {
                let Some(bytes) = chunk.get(..read).filter(|bytes| !bytes.is_empty()) else {
                    break;
                };
                // A closed stderr of ours never stops the reading.
                let _ = tokio::io::AsyncWriteExt::write_all(&mut own, bytes).await;
                let mut kept = self.bytes.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                kept.extend_from_slice(bytes);
                let excess = kept.len().saturating_sub(STDERR_TAIL_BYTES);
                kept.drain(..excess);
            }
        }
        self.closed.send_replace(true);
    }

    /// The kept tail once stderr closed, or once [`STDERR_SETTLE`] passed.
    async fn settled(&self) -> String {
        let mut closed = self.closed.subscribe();
        let _ = tokio::time::timeout(STDERR_SETTLE, closed.wait_for(|closed| *closed)).await;
        let bytes = self.bytes.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        String::from_utf8_lossy(&bytes).into_owned()
    }
}

/// Masters this process started and has not reaped. A process exit that
/// skips destructors (`std::process::exit`, a return from `main` with the
/// runtime thread still running) ends them through an `atexit` hook, so the
/// authenticated connection does not linger after cmux.
mod live_masters {
    use std::sync::Mutex;
    #[cfg(unix)]
    use std::sync::Once;

    use cmux_process::Child;

    static PIDS: Mutex<Vec<i32>> = Mutex::new(Vec::new());
    #[cfg(unix)]
    static HOOK: Once = Once::new();

    pub(super) fn register(child: &Child) {
        let Ok(pid) = i32::try_from(child.id()) else { return };
        #[cfg(unix)]
        HOOK.call_once(|| {
            // SAFETY: registers a plain `extern "C"` function with no
            // captured state.
            unsafe {
                libc::atexit(end_all);
            }
        });
        PIDS.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(pid);
    }

    /// Called before the child is reaped or dropped, so a listed pid always
    /// names our own child (a zombie keeps its pid until it is reaped).
    pub(super) fn unregister(child: &Child) {
        let Ok(pid) = i32::try_from(child.id()) else { return };
        PIDS.lock().unwrap_or_else(std::sync::PoisonError::into_inner).retain(|live| *live != pid);
    }

    #[cfg(unix)]
    extern "C" fn end_all() {
        // try_lock: exit may run while another thread holds the lock.
        if let Ok(pids) = PIDS.try_lock() {
            for pid in pids.iter() {
                // SAFETY: every listed pid is an unreaped child of this process.
                unsafe {
                    libc::kill(*pid, libc::SIGTERM);
                }
            }
        }
    }
}

/// Reads ssh's stdout until the ready line (`true`) or EOF (`false`). It
/// does not wait for EOF after the line: OpenSSH before 7.7 keeps stdout
/// open after `LocalCommand`. Shell startup output before the line is
/// skipped, up to a bound.
async fn read_ready_line(stdout: std::process::ChildStdout) -> std::io::Result<bool> {
    let stdout = tokio::process::ChildStdout::from_std(stdout)?;
    let mut lines = tokio::io::BufReader::new(stdout.take(READY_OUTPUT_LIMIT)).lines();
    while let Some(line) = lines.next_line().await? {
        if line.trim() == READY_TOKEN {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Options that make an `ssh -N` run this share's master: it authenticates,
/// listens on `socket`, prints the ready line and opens no session.
fn master_arguments(socket: &Path) -> Vec<String> {
    vec![
        "-N".into(),
        "-o".into(),
        "ControlMaster=yes".into(),
        "-o".into(),
        format!("ControlPath={}", control_path_value(socket)),
        "-o".into(),
        "ControlPersist=no".into(),
        // The master outlives single runs; without keepalives a connection
        // whose path died silently (sleep, a network change) would look
        // alive for the many minutes TCP takes to give up, and every link
        // and reconnect attempt through it would hang.
        "-o".into(),
        "ServerAliveInterval=15".into(),
        "-o".into(),
        "ServerAliveCountMax=3".into(),
        "-o".into(),
        "PermitLocalCommand=yes".into(),
        "-o".into(),
        format!("LocalCommand=echo {READY_TOKEN}"),
    ]
}

/// ssh expands `%` tokens in `ControlPath`.
fn control_path_value(socket: &Path) -> String {
    socket.to_string_lossy().replace('%', "%%")
}

fn socket_exists(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_socket())
    }
    #[cfg(not(unix))]
    {
        path.exists()
    }
}

/// An owner-only directory for one control socket, removed on drop.
struct PrivateDirectory {
    path: PathBuf,
}

impl PrivateDirectory {
    fn create() -> std::io::Result<Self> {
        let mut last_error = None;
        for base in [std::env::temp_dir(), PathBuf::from("/tmp")] {
            // Unguessable, so another local user cannot take the name first
            // in a shared /tmp; mkdir fails rather than reuse an existing one.
            let mut random = [0_u8; 8];
            getrandom::fill(&mut random)
                .map_err(|error| std::io::Error::other(error.to_string()))?;
            let random: String = random.iter().map(|byte| format!("{byte:02x}")).collect();
            let name = format!(
                "cmux-ssh-{random}-{}",
                NEXT_DIRECTORY_NONCE.fetch_add(1, Ordering::Relaxed)
            );
            let path = base.join(name);
            // The socket is `<dir>/s`; ssh_config splits values on spaces.
            let fits = path.as_os_str().len() + 2 <= MAX_CONTROL_PATH_BYTES;
            // ssh_config splits values on spaces and quotes, and newer
            // OpenSSH expands `${VAR}` and unescapes `\\` in ControlPath.
            let unsafe_character =
                |c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '\\' | '$');
            if !fits || path.to_string_lossy().chars().any(unsafe_character) {
                continue;
            }
            let mut builder = std::fs::DirBuilder::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(0o700);
            }
            match builder.create(&path) {
                Ok(()) => return Ok(Self { path }),
                Err(error) => last_error = Some(error),
            }
        }
        Err(last_error.unwrap_or_else(|| {
            std::io::Error::other(
                "no temporary directory is short enough for an SSH control socket",
            )
        }))
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for PrivateDirectory {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[cfg(all(test, unix))]
pub(crate) mod tests;

mod dial;
mod redial;
pub use redial::{MasterProof, SharedRun};
