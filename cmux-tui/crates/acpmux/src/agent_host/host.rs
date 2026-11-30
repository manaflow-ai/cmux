//! `__agent-host`: runs a harness, keeps its lines till logged.

use super::*;
use crate::claude_stdio::{Outbound, Translator};
use crate::rpc::Message;
use std::collections::VecDeque;
use std::os::fd::{AsRawFd, OwnedFd};
use std::sync::Arc;
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::net::UnixListener;
use tokio::sync::mpsc;

/// A host's own end once no daemon controls it ([`OrphanExit`]).
mod orphan;
use orphan::Orphan;

/// `acpmux __agent-host`: spec on stdin, start, answer on stdout, serve until exit logged.
pub fn main() -> Result<()> {
    // The host must not die when a controller or the bootstrap parent goes
    // away mid-write.
    // SAFETY: setting a signal disposition has no memory-safety preconditions.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
        libc::signal(libc::SIGHUP, libc::SIG_IGN);
    }
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    runtime.block_on(run())
}

async fn run() -> Result<()> {
    let mut stdin = tokio::io::stdin();
    let mut stdout = tokio::io::stdout();
    let spec: SpawnSpec =
        read_frame(&mut stdin).await?.ok_or_else(|| anyhow!("no spawn spec on stdin"))?;
    match start(&spec).await {
        Ok(started) => {
            write_frame(&mut stdout, &BootstrapReply::Ready { record: started.record.clone() })
                .await?;
            detach_stdio();
            started.serve(spec).await
        }
        Err(e) => {
            let message = format!("{e:#}");
            let _ = write_frame(&mut stdout, &BootstrapReply::SpawnFailed { message }).await;
            Err(e)
        }
    }
}

/// Point stdin and stdout at /dev/null so the bootstrap pipes close.
fn detach_stdio() {
    if let Ok(null) = std::fs::OpenOptions::new().read(true).write(true).open("/dev/null") {
        // SAFETY: dup2 onto the standard descriptors of this process.
        unsafe {
            libc::dup2(null.as_raw_fd(), 0);
            libc::dup2(null.as_raw_fd(), 1);
        }
    }
}

struct Started {
    record: HostRecord,
    listener: UnixListener,
    harness: Harness,
    /// Ring and custody copies (`custody.rs`).
    holder: Option<Holder>,
    /// Held for the life of the process: the liveness proof.
    _live: std::fs::File,
}

/// The harness this host runs.
enum Harness {
    /// Started by this host: its child.
    Spawned(tokio::process::Child),
    /// Dead host's harness (`custody.rs`), exit watched by `pidfd` or pid.
    Adopted { pid: u32, stdin: OwnedFd, stdout: OwnedFd, stderr: OwnedFd, pidfd: Option<OwnedFd> },
}

/// The agent holder in a host (`custody.rs`).
struct Holder {
    /// What custody hands over.
    fds: super::custody::HostFds,
    /// Where the stdout reader starts in the ring.
    replay_from: u64,
    /// A replacement host: what it continues from.
    adopt: Option<Adopt>,
}

/// Empty ring, pipe copies. None, warned, if impossible: runs without one.
fn holder_of(child: &tokio::process::Child, spec: &SpawnSpec) -> Option<Holder> {
    use super::custody::{HostFds, Ring, dup, pidfd_open, start_time};
    let made = (|| -> std::io::Result<Holder> {
        let missing = || std::io::Error::other("a harness pipe is missing");
        let pid = child.id().ok_or_else(missing)?;
        let fds = HostFds {
            stdin: dup(child.stdin.as_ref().ok_or_else(missing)?.as_raw_fd())?,
            stdout: dup(child.stdout.as_ref().ok_or_else(missing)?.as_raw_fd())?,
            stderr: dup(child.stderr.as_ref().ok_or_else(missing)?.as_raw_fd())?,
            ring: Arc::new(Ring::create(&spec.hosts_dir)?),
            // Opened while the harness is this host's unreaped child: the pid is its own.
            pidfd: pidfd_open(pid),
            harness_start: start_time(pid),
        };
        Ok(Holder { fds, replay_from: 0, adopt: None })
    })();
    match made {
        Ok(holder) => Some(holder),
        Err(e) => {
            tracing::warn!("agent holder: no output ring for this harness: {e}");
            None
        }
    }
}

/// Adopts a dead host's harness (`custody.rs`), same incarnation and owner token.
async fn start_adopted(spec: &SpawnSpec, adopt: Adopt) -> Result<Started> {
    use super::custody::{HostFds, dup, inherited, pidfd_exited, start_time};
    ensure_private_dir(&spec.hosts_dir)?;
    if let Some(parent) = spec.socket.parent() {
        ensure_private_dir(parent)?;
    }
    let (stdin, stdout, stderr, ring, pidfd) = inherited(&adopt)?;
    let pid = adopt.harness_pid;
    let alive = match &pidfd {
        Some(fd) => !pidfd_exited(fd),
        None => {
            // SAFETY: signal 0 only checks existence.
            let exists = unsafe { libc::kill(pid as i32, 0) == 0 };
            exists && (adopt.harness_start.is_none() || start_time(pid) == adopt.harness_start)
        }
    };
    if !alive {
        bail!("the harness exited before its replacement host started");
    }
    let nonce = random_hex(16)?;
    let live_file = live_path(&spec.hosts_dir, &spec.session_id, &nonce);
    let live = lock_live_file(&live_file)?;
    let mut cleanup = StartCleanup { paths: vec![live_file] };
    let _ = crate::home_fs::remove_file(&spec.socket);
    let listener = UnixListener::bind(&spec.socket)
        .with_context(|| format!("bind {}", spec.socket.display()))?;
    cleanup.paths.push(spec.socket.clone());
    crate::home_fs::set_mode(&spec.socket, 0o600)?;
    let record = HostRecord {
        record_version: RECORD_VERSION,
        session_id: spec.session_id.clone(),
        incarnation: adopt.incarnation.clone(),
        host_pid: std::process::id(),
        start_nonce: nonce,
        harness_pid: Some(pid),
        owner_token: adopt.owner_token.clone(),
        caller_token: adopt.caller_token.clone(),
        protocol_min: PROTOCOL_MIN,
        protocol_max: PROTOCOL_MAX,
        host_build: crate::build_info::build().to_owned(),
        socket: spec.socket.clone(),
        claude_translator: spec.translator.is_some(),
        host_level: HOST_LEVEL,
        // A replacement host is the holder of the harness it took over.
        holder: Some(true),
        local_chatgpt_expiry: spec.local_chatgpt_expiry,
        local_kimi_expiry: spec.local_kimi_expiry,
    };
    write_record_atomic(&record_path(&spec.hosts_dir, &spec.session_id), &record)?;
    cleanup.paths.clear();
    let fds = HostFds {
        stdin: dup(stdin.as_raw_fd())?,
        stdout: dup(stdout.as_raw_fd())?,
        stderr: dup(stderr.as_raw_fd())?,
        ring: Arc::new(ring),
        pidfd: pidfd.as_ref().map(|fd| dup(fd.as_raw_fd())).transpose()?,
        harness_start: adopt.harness_start,
    };
    let holder = Holder { fds, replay_from: adopt.replay_from, adopt: Some(adopt) };
    Ok(Started {
        record,
        listener,
        harness: Harness::Adopted { pid, stdin, stdout, stderr, pidfd },
        holder: Some(holder),
        _live: live,
    })
}

async fn start(spec: &SpawnSpec) -> Result<Started> {
    if let Some(adopt) = spec.holder.as_ref().and_then(|h| h.adopt.clone()) {
        return start_adopted(spec, adopt).await;
    }
    ensure_private_dir(&spec.hosts_dir)?;
    if let Some(parent) = spec.socket.parent() {
        ensure_private_dir(parent)?;
    }
    let nonce = random_hex(16)?;
    // Before anything starts, so a failure leaves nothing running.
    let (incarnation, owner_token) = (random_hex(16)?, random_hex(32)?);
    let live_file = live_path(&spec.hosts_dir, &spec.session_id, &nonce);
    let live = lock_live_file(&live_file)?;
    // Until the start succeeds, every early return removes what it created.
    let mut cleanup = StartCleanup { paths: vec![live_file] };
    let mut cmd = crate::cwd_pin::CwdPin::command(&spec.program, spec.cwd_pin);
    cmd.args(&spec.args)
        .env_clear()
        .envs(spec.env.iter().map(|(k, v)| (k, v)))
        .env_remove(crate::agent_credentials::LOCAL_REDACTION)
        // Found after a kill (`end_left_behind`).
        .env(super::HOST_MARK, &nonce)
        .current_dir(&spec.cwd)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        // Ending the group ends background shells too.
        .process_group(0)
        .kill_on_drop(false);
    // Daemon lowers `background` harnesses after start (`cpu_class.rs`).
    crate::cpu_class::start_at_normal(&mut cmd);
    // Bind before the harness starts, so a failure leaves nothing running.
    let _ = crate::home_fs::remove_file(&spec.socket);
    let listener = UnixListener::bind(&spec.socket)
        .with_context(|| format!("bind {}", spec.socket.display()))?;
    cleanup.paths.push(spec.socket.clone());
    crate::home_fs::set_mode(&spec.socket, 0o600)?;
    let mut child = cmd.spawn().map_err(|e| {
        // Both a missing folder and a missing program fail as ENOENT: say which.
        if e.kind() == std::io::ErrorKind::NotFound && !spec.cwd.exists() {
            anyhow!("the folder {} does not exist", spec.cwd.display())
        } else if e.kind() == std::io::ErrorKind::PermissionDenied && !can_enter(&spec.cwd) {
            // The start's chdir fails as EACCES too, which read as the program's own.
            anyhow!("the folder {} cannot be entered by this user", spec.cwd.display())
        } else {
            anyhow!(e).context(format!("spawn harness process {}", spec.program))
        }
    })?;
    let holder = spec.keeps_holder().then(|| holder_of(&child, spec)).flatten();
    let record = HostRecord {
        record_version: RECORD_VERSION,
        session_id: spec.session_id.clone(),
        incarnation,
        host_pid: std::process::id(),
        start_nonce: nonce,
        harness_pid: child.id(),
        owner_token,
        caller_token: spec.caller_token(),
        protocol_min: PROTOCOL_MIN,
        protocol_max: PROTOCOL_MAX,
        host_build: crate::build_info::build().to_owned(),
        socket: spec.socket.clone(),
        claude_translator: spec.translator.is_some(),
        host_level: HOST_LEVEL,
        holder: Some(holder.is_some()),
        local_chatgpt_expiry: spec.local_chatgpt_expiry,
        local_kimi_expiry: spec.local_kimi_expiry,
    };
    if let Err(e) = write_record_atomic(&record_path(&spec.hosts_dir, &spec.session_id), &record) {
        if let Some(pg) = child.id() {
            // SAFETY: the harness just started as the leader of this group.
            unsafe { libc::killpg(pg as i32, libc::SIGKILL) };
        }
        let _ = child.start_kill();
        return Err(e);
    }
    cleanup.paths.clear();
    Ok(Started { record, listener, harness: Harness::Spawned(child), holder, _live: live })
}

/// Files a host start created, removed on drop unless the start succeeded.
struct StartCleanup {
    paths: Vec<PathBuf>,
}

impl Drop for StartCleanup {
    fn drop(&mut self) {
        for path in &self.paths {
            let _ = crate::home_fs::remove_file(path);
        }
    }
}

fn lock_live_file(path: &Path) -> Result<std::fs::File> {
    let file = crate::home_fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("create {}", path.display()))?;
    // SAFETY: flock on a descriptor this function owns.
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let _ = crate::home_fs::remove_file(path);
        bail!("lock {}", path.display());
    }
    Ok(file)
}

/// Harness stdin writer input, in order.
enum Stdin {
    Line(String),
    /// Answered when prior lines are written.
    Receipt(u64),
}

enum Event {
    /// A stdout line, with the ring offset after it (0 without the agent holder).
    Stdout(Option<(String, u64)>),
    Stderr(Option<String>),
    Exited(Option<i32>),
    Accepted(tokio::net::UnixStream),
    Frame(u64, Option<ControllerFrame>),
    /// Lines written (`true`) or stdin closed first.
    Written(u64, bool),
    /// SIGTERM, or unadoptable (`watch_record`, lost pooled controller).
    Term,
    /// Quiet drain ended: open pipes are setsid escapees'.
    DrainOver(u64),
    /// [`POOLED_OWNER_WAIT`] passed since the host started serving.
    OwnerWaitOver,
    /// Carry's held output read now (`claude_stdio/carry.rs`).
    HoldOver(u64),
    /// Orphan wait ended, or census (`host/orphan.rs`).
    Orphan(u64, Option<bool>),
    /// Translator stdin replies (`claude_stdio/hook_callback.rs`) to write.
    ClaudeReplies,
}

/// A pooled host's wait for its first controller, well past a normal start (a starved
/// daemon may attach late); it waits for no later daemon nor its systemd unit (own scope,
/// `scope.rs`).
// timeout: finite leak bound for an unowned pooled host.
pub(crate) const POOLED_OWNER_WAIT: std::time::Duration = std::time::Duration::from_secs(30 * 60);

/// Debug-only lifetime-test seam, in ms; passed on by `link.rs`.
#[cfg(debug_assertions)]
pub(super) const POOLED_OWNER_WAIT_ENV: &str = "ACPMUX_TEST_POOLED_OWNER_WAIT_MS";

fn pooled_owner_wait() -> std::time::Duration {
    #[cfg(debug_assertions)]
    if let Some(ms) = std::env::var(POOLED_OWNER_WAIT_ENV).ok().and_then(|v| v.parse::<u64>().ok())
    {
        return std::time::Duration::from_millis(ms);
    }
    POOLED_OWNER_WAIT
}

/// A pooled host whose wait for its first controller ended with none.
fn pooled_without_owner(pooled: bool, last_owner: Option<u64>) -> bool {
    pooled && last_owner.is_none()
}

/// After the leader exits and its group is killed: how long pipes may stay quiet while the
/// reader is ready. Back-pressure never cuts output; a setsid escapee holding pipes gets the
/// exit reported after this.
const DRAIN_BUDGET: std::time::Duration = std::time::Duration::from_secs(2);

/// How the host learns of its harness's exit.
enum HarnessExit {
    /// Its own child: waited for, and reaped.
    Child(tokio::process::Child),
    /// A replacement host's harness (`custody.rs`): its exit event only.
    Watch(crate::agent::leader_exit::LeaderExit),
}

/// Encoded frames to one connection's writer (`super::encode_frame`).
#[derive(Clone)]
struct FrameTx(mpsc::UnboundedSender<Arc<[u8]>>);

impl FrameTx {
    /// Errors when disconnected or oversize; the owner is dropped.
    fn send(&self, frame: HostFrame) -> Result<(), ()> {
        self.send_encoded(super::encode_frame(&frame).ok_or(())?)
    }

    fn send_encoded(&self, bytes: Arc<[u8]>) -> Result<(), ()> {
        self.0.send(bytes).map_err(|_| ())
    }
}

struct Controller {
    id: u64,
    tx: FrameTx,
    /// Entries flow only after `Resume`.
    resumed: bool,
}

/// One retained entry ([`State::push`]).
struct Retained {
    h: u64,
    /// Ring offset after its stdout line.
    o: Option<u64>,
    /// The entry's frame, as sent.
    bytes: Arc<[u8]>,
    weight: usize,
    /// A next daemon needs it in its log (`orphan::needs_a_daemon`).
    needed: bool,
}

struct State {
    record: HostRecord,
    spec: SpawnSpec,
    launch_key_index: Option<usize>,
    harness_start: Option<u64>,
    /// Encoded once in `push`, sent as is, weighed by size.
    entries: VecDeque<Retained>,
    weight: usize,
    next_h: u64,
    acked_h: u64,
    max_out_id: i64,
    exit_h: Option<u64>,
    stdout_done: bool,
    stderr_done: bool,
    leader_code: Option<Option<i32>>,
    /// Connections that have not said `Hello` yet.
    pending_conns: Vec<(u64, FrameTx)>,
    controller: Option<Controller>,
    /// Unbounded so a stalled harness never blocks; controllers bound it.
    stdin_tx: mpsc::UnboundedSender<Stdin>,
    translator: Option<Arc<Translator>>,
    /// `codex app-server` bridged in process (`codex_app_server.rs`).
    codex: Option<Arc<crate::codex_app_server::Translator>>,
    pgid: Option<i32>,
    /// The harness leader has not been reaped: its group id is still ours.
    leader_alive: Arc<std::sync::atomic::AtomicBool>,
    /// Stderr lines not kept while over the buffer cap.
    stderr_dropped: u64,
    /// No daemon can adopt this host any more: end like SIGTERM.
    unadoptable: bool,
    /// Processes at end, so ones moved out of the group die too.
    under: Vec<super::tree::Started>,
    /// Last `Hello` connection, even if a failed send dropped it.
    last_owner: Option<u64>,
    /// Test seam [`claim_hello_exit`]: close on `Hello`.
    hello_exit: bool,
    /// Never answer `Hello` (debug builds' test seam, [`claim_hello_stall`]).
    stall_hello: bool,
    /// Post-carry lines (`claude_stdio/carry.rs`), oldest first.
    held: VecDeque<(String, u64)>,
    /// Holding carry's number and whether its own one-time bound passed.
    hold: (u64, bool),
    /// Uncontrolled end (`host/orphan.rs`).
    orphan: Orphan,
    /// The output ended: what a carry held is read, and no carry holds more.
    read_all: bool,
    /// The agent holder (`custody.rs`): the ring and the copies custody hands over.
    holder: Option<Holder>,
    /// The ring is released up to here.
    ring_released: u64,
    /// Ring offset after the last acked line.
    acked_o: u64,
    /// This line's entries; the last gets its ring offset (`on_stdout_at`).
    collect: Option<Vec<Entry>>,
    /// Socket dups until `Hello`, for custody.
    custody_socks: std::collections::HashMap<u64, OwnedFd>,
}

/// [`claim_hello_stall`]'s var; `link.rs` passes it (host env is cleared).
#[cfg(debug_assertions)]
pub(super) const HELLO_STALL_DIR_ENV: &str = "ACPMUX_TEST_HOST_HELLO_STALL_DIR";

/// Debug only: a host that removes a `stall-*` marker from
/// `ACPMUX_TEST_HOST_HELLO_STALL_DIR` never answers `Hello`, like a wedged host.
fn claim_hello_stall() -> bool {
    #[cfg(debug_assertions)]
    if let Some(dir) = std::env::var_os(HELLO_STALL_DIR_ENV)
        && let Ok(entries) = std::fs::read_dir(dir)
    {
        return entries.flatten().any(|e| {
            e.file_name().to_string_lossy().starts_with("stall-")
                && std::fs::remove_file(e.path()).is_ok()
        });
    }
    false
}

/// Debug only: a host removing an `exit-*` marker here hangs up
/// before `Hello`, like an exited host.
#[cfg(debug_assertions)]
pub(super) const HELLO_EXIT_DIR_ENV: &str = "ACPMUX_TEST_HOST_HELLO_EXIT_DIR";

fn claim_hello_exit() -> bool {
    #[cfg(debug_assertions)]
    if let Some(dir) = std::env::var_os(HELLO_EXIT_DIR_ENV)
        && let Ok(entries) = std::fs::read_dir(dir)
    {
        return entries.flatten().any(|e| {
            e.file_name().to_string_lossy().starts_with("exit-")
                && std::fs::remove_file(e.path()).is_ok()
        });
    }
    false
}

/// Debug only: `ACPMUX_TEST_HOST_QUERY_STALL_DIR` in the harness env (a
/// profile's `env`) holds `stall-*` markers; each one removed leaves one
/// `Query` unanswered, to test its timeout.
#[cfg_attr(not(debug_assertions), allow(unused_variables))]
fn claim_query_stall(harness_env: &[(String, String)]) -> bool {
    #[cfg(debug_assertions)]
    if let Some((_, dir)) =
        harness_env.iter().find(|(k, _)| k == "ACPMUX_TEST_HOST_QUERY_STALL_DIR")
        && let Ok(entries) = std::fs::read_dir(dir)
    {
        return entries.flatten().any(|e| {
            e.file_name().to_string_lossy().starts_with("stall-")
                && std::fs::remove_file(e.path()).is_ok()
        });
    }
    false
}

/// Debug only: `ACPMUX_TEST_TRANSLATOR_PANIC` (harness env) panics the
/// Claude translator on an `acpmux_test_panic` line.
#[cfg_attr(not(debug_assertions), allow(unused_variables))]
fn test_translator_panic(harness_env: &[(String, String)], raw: &Value) {
    #[cfg(debug_assertions)]
    if raw.get("type").and_then(Value::as_str) == Some("acpmux_test_panic")
        && harness_env.iter().any(|(k, _)| k == "ACPMUX_TEST_TRANSLATOR_PANIC")
    {
        crate::daemon::test_panic("test: the translator panics on an acpmux_test_panic line");
    }
}

/// Whether this Claude line ends requests.
fn claude_answer(raw: &Value) -> bool {
    matches!(raw.get("type").and_then(Value::as_str), Some("result" | "control_response"))
}

/// A translator call whose panic ends it, not the host (`translator_panicked`).
async fn contained<T>(call: impl std::future::Future<Output = T>) -> Result<T, String> {
    use futures::FutureExt as _;
    std::panic::AssertUnwindSafe(call).catch_unwind().await.map_err(panic_text)
}

/// [`contained`], for the Codex translator's calls, which do not wait.
fn contained_sync<T>(call: impl FnOnce() -> T) -> Result<T, String> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(call)).map_err(panic_text)
}

fn panic_text(payload: Box<dyn std::any::Any + Send>) -> String {
    payload
        .downcast_ref::<&str>()
        .map(|s| (*s).to_owned())
        .or_else(|| payload.downcast_ref::<String>().cloned())
        .unwrap_or_else(|| "a panic with no message".to_owned())
}

impl Started {
    async fn serve(self, spec: SpawnSpec) -> Result<()> {
        let Started { record, listener, harness, holder, _live } = self;
        let (events_tx, mut events) = mpsc::channel::<Event>(1024);
        type Writer = Box<dyn tokio::io::AsyncWrite + Unpin + Send>;
        type Reader = Box<dyn tokio::io::AsyncRead + Unpin + Send>;
        // With the agent holder, stdout is read through its ring (`custody.rs`).
        let ring_reader = |pipe: OwnedFd, holder: &Holder| -> Result<Reader> {
            let ring = holder.fds.ring.clone();
            Ok(Box::new(super::custody::RingPipe::new(pipe, ring, holder.replay_from)?))
        };
        let harness_start = match &harness {
            Harness::Spawned(_) => record.harness_pid.and_then(crate::owner_exit::process_start),
            Harness::Adopted { .. } => {
                holder.as_ref().and_then(|h| h.adopt.as_ref()?.harness_start)
            }
        };
        let (stdin, stdout, stderr, pgid, exit): (
            Writer,
            Reader,
            Reader,
            Option<i32>,
            HarnessExit,
        ) = match harness {
            Harness::Spawned(mut child) => {
                let stdout = child.stdout.take().context("harness stdout")?;
                let stderr = child.stderr.take().context("harness stderr")?;
                let stdin = child.stdin.take().context("harness stdin")?;
                let pgid = child.id().map(|p| p as i32);
                let stdout: Reader = match &holder {
                    Some(h) => ring_reader(stdout.into_owned_fd()?, h)?,
                    None => Box::new(stdout),
                };
                (Box::new(stdin), stdout, Box::new(stderr), pgid, HarnessExit::Child(child))
            }
            Harness::Adopted { pid, stdin, stdout, stderr, pidfd } => {
                let holder = holder.as_ref().context("a replacement host without its ring")?;
                let stdout = ring_reader(stdout, holder)?;
                let stdin = tokio::net::unix::pipe::Sender::from_owned_fd(stdin)?;
                let stderr = tokio::net::unix::pipe::Receiver::from_owned_fd(stderr)?;
                #[cfg(target_os = "linux")]
                let watch = match pidfd {
                    Some(fd) => crate::agent::leader_exit::LeaderExit::from_pidfd(fd),
                    None => crate::agent::leader_exit::LeaderExit::open(pid),
                };
                #[cfg(not(target_os = "linux"))]
                let watch = {
                    drop(pidfd);
                    crate::agent::leader_exit::LeaderExit::open(pid)
                };
                let watch = watch.context("no way to watch the adopted harness's exit")?;
                let pgid = Some(pid as i32);
                (Box::new(stdin), stdout, Box::new(stderr), pgid, HarnessExit::Watch(watch))
            }
        };
        let replay_base = holder.as_ref().map_or(0, |h| h.replay_from);

        // stdin writer: a full pipe never blocks the event loop.
        let (stdin_tx, mut stdin_rx) = mpsc::unbounded_channel::<Stdin>();
        let written = events_tx.clone();
        // task-owner: ends with the queue (the host's state) or the harness's stdin.
        tokio::spawn(async move {
            let mut stdin = stdin;
            while let Some(item) = stdin_rx.recv().await {
                match item {
                    Stdin::Line(line) => {
                        if stdin.write_all(line.as_bytes()).await.is_err()
                            || stdin.flush().await.is_err()
                        {
                            break;
                        }
                    }
                    // Every line queued before it is written.
                    Stdin::Receipt(receipt) => {
                        if written.send(Event::Written(receipt, true)).await.is_err() {
                            return;
                        }
                    }
                }
            }
            // Stdin closed: drop writes (review 83).
            stdin_rx.close();
            while let Some(item) = stdin_rx.recv().await {
                if let Stdin::Receipt(receipt) = item
                    && written.send(Event::Written(receipt, false)).await.is_err()
                {
                    return;
                }
            }
        });
        // One line per permit: over the cap, the pipe backs up.
        let (pace_tx, mut pace_rx) = mpsc::channel::<()>(1);
        {
            let tx = events_tx.clone();
            tokio::spawn(async move {
                // Lossy: a line that is not UTF-8 never ends the pipe (`lossy_lines`).
                let mut lines = crate::lossy_lines::LossyLines::new(BufReader::new(stdout));
                while pace_rx.recv().await.is_some() {
                    let next = lines
                        .next_line()
                        .await
                        .ok()
                        .flatten()
                        .map(|line| (line, replay_base + lines.consumed()));
                    let done = next.is_none();
                    if tx.send(Event::Stdout(next)).await.is_err() || done {
                        break;
                    }
                }
            });
        }
        {
            let tx = events_tx.clone();
            tokio::spawn(async move {
                let mut lines = crate::lossy_lines::LossyLines::new(BufReader::new(stderr));
                loop {
                    let next = lines.next_line().await.ok().flatten();
                    let done = next.is_none();
                    if tx.send(Event::Stderr(next)).await.is_err() || done {
                        break;
                    }
                }
            });
        }
        let leader_alive = Arc::new(std::sync::atomic::AtomicBool::new(true));
        {
            let tx = events_tx.clone();
            let alive = leader_alive.clone();
            let scratch = spec.copilot_scratch.as_ref().map(|scratch| scratch.path.clone());
            let session = spec.session_id.clone();
            let home = spec.hosts_dir.parent().map(Path::to_owned);
            tokio::spawn(async move {
                let clean = || {
                    if let (Some(path), Some(home)) = (&scratch, &home) {
                        crate::agent::copilot_auth::remove_host_launch(home, &session, path);
                    }
                };
                let mut child = match exit {
                    HarnessExit::Child(child) => child,
                    // Not our child: reaped elsewhere, so its group is not proven ours.
                    HarnessExit::Watch(watch) => {
                        watch.exited().await;
                        clean();
                        alive.store(false, std::sync::atomic::Ordering::SeqCst);
                        let _ = tx.send(Event::Exited(None)).await;
                        return;
                    }
                };
                // Kill the group while the zombie leader pins its id, then reap.
                if let Some(pg) = pgid
                    && tokio::task::spawn_blocking(move || wait_exit_unreaped(pg))
                        .await
                        .is_ok_and(|ok| ok)
                {
                    // SAFETY: the unreaped leader keeps this group id ours.
                    unsafe { libc::killpg(pg, libc::SIGKILL) };
                }
                let code = child.wait().await.ok().and_then(|s| s.code());
                clean();
                // Reaped: the group id may be reused; signal it no more.
                alive.store(false, std::sync::atomic::Ordering::SeqCst);
                let _ = tx.send(Event::Exited(code)).await;
            });
        }
        {
            let tx = events_tx.clone();
            let signals_log = signals_log(&spec.hosts_dir);
            let session = spec.session_id.clone();
            tokio::spawn(async move {
                let Ok(mut term) =
                    tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                else {
                    return;
                };
                // Sender logged (`daemon/term_sender.rs`).
                crate::term_sender::record();
                if term.recv().await.is_some() {
                    let sender = crate::term_sender::settled().await;
                    note_term(&signals_log, &session, sender);
                    let _ = tx.send(Event::Term).await;
                }
            });
        }
        // Held for the host's life: dropping it stops the watch.
        let _record_watch = watch_record(&spec, &record.start_nonce, events_tx.clone());
        // Debug only: host ends with its test, as on SIGTERM
        // (`daemon/owner_exit.rs`). Own thread: the send blocks, never drops.
        #[cfg(debug_assertions)]
        {
            let tx = events_tx.clone();
            crate::owner_exit::follow_test_owner(move |_| {
                let _ = tx.blocking_send(Event::Term);
            });
        }
        {
            let tx = events_tx.clone();
            tokio::spawn(async move {
                while let Ok((stream, _)) = listener.accept().await {
                    if tx.send(Event::Accepted(stream)).await.is_err() {
                        break;
                    }
                }
            });
        }

        // No `_acpmux/chat_settings` here: the spec forces
        // `agents.promptSuggestions`.
        crate::claude_stdio::prompt_suggestions::set_managed(spec.prompt_suggestions_managed);
        let translator = spec.translator.as_ref().map(|t| {
            let tr = Translator::new(t.acp_session_id.clone(), &t.mode, &t.model, &t.effort);
            tr.stop_condition.store(t.stop_condition, std::sync::atomic::Ordering::Relaxed);
            if let Some((_, home)) =
                spec.env.iter().find(|(key, _)| key == crate::bg_hook::HOME_ENV)
            {
                let _ = tr.plugin_hook_home.set(home.into());
            }
            if t.fast
                && let Ok(mut fast) = tr.fast.try_lock()
            {
                *fast = true;
            }
            tr.prompt_suggestions.store(t.prompt_suggestions, std::sync::atomic::Ordering::SeqCst);
            tr.set_recap(t.recap.as_deref());
            if let Some(sid) = &t.claude_session_id
                && let Ok(mut slot) = tr.session_id.try_lock()
            {
                *slot = Some(sid.clone());
            }
            if t.resumes_cut_turn {
                tr.owe_resumed();
            }
            tr
        });
        let codex = (spec.translator.is_none() && spec.codex_bridge)
            .then(|| crate::codex_app_server::translator_with(spec.codex_prompt_suggestions));
        let resumed_at = holder.as_ref().and_then(|h| h.adopt.as_ref());
        let (start_h, start_out_id) = resumed_at.map_or((0, 0), |a| (a.last_h, a.max_out_id));
        let mut state = State {
            record,
            launch_key_index: spec.launch_key_index(),
            harness_start,
            spec,
            entries: VecDeque::new(),
            weight: 0,
            next_h: start_h,
            acked_h: start_h,
            max_out_id: start_out_id,
            exit_h: None,
            stdout_done: false,
            stderr_done: false,
            leader_code: None,
            pending_conns: Vec::new(),
            controller: None,
            stdin_tx,
            translator,
            codex,
            pgid,
            leader_alive,
            stderr_dropped: 0,
            unadoptable: false,
            under: Vec::new(),
            last_owner: None,
            hello_exit: claim_hello_exit(),
            stall_hello: claim_hello_stall(),
            held: VecDeque::new(),
            hold: (0, false),
            orphan: Orphan::default(),
            read_all: false,
            ring_released: replay_base,
            acked_o: replay_base,
            holder,
            collect: None,
            custody_socks: std::collections::HashMap::new(),
        };
        // The app-server's initialize goes out at spawn, before the hub's.
        if let Some(cx) = state.codex.clone() {
            state.codex_out(cx.start());
        }
        let mut next_conn = 0u64;
        let mut permit_out = pace_tx.try_send(()).is_ok();
        // The leader exited and its exit is not pushed yet.
        let mut draining = false;
        // Generation of the armed quiet period, if one is armed.
        let mut drain_gen = 0u64;
        let mut drain_armed = false;
        if still_pooled(&state.spec) {
            let tx = events_tx.clone();
            let wait = pooled_owner_wait();
            // task-owner: one bounded wait; the runtime ends it with the host.
            tokio::spawn(async move {
                tokio::time::sleep(wait).await;
                let _ = tx.send(Event::OwnerWaitOver).await;
            });
        }

        if let Some(tr) = &state.translator {
            let ready = tr.replies_ready();
            let tx = events_tx.clone();
            // Ends with the event loop (its channel closes) or the translator.
            tr.scope().spawn_until_cancelled("claude-replies-ready", async move {
                loop {
                    ready.notified().await;
                    if tx.send(Event::ClaudeReplies).await.is_err() {
                        return;
                    }
                }
            });
        }
        state.orphan_follow(&events_tx).await; // Its wait starts with no event (`host/orphan.rs`).
        while let Some(event) = events.recv().await {
            match event {
                // Output after the Exit entry (an escaped process) is dropped.
                Event::Stdout(Some(_)) if state.exit_h.is_some() => {}
                Event::Stderr(Some(_)) if state.exit_h.is_some() => {}
                Event::Stdout(Some(line)) => {
                    permit_out = false;
                    drain_gen += 1;
                    drain_armed = false;
                    state.held.push_back(line);
                    state.read_held(&events_tx).await;
                }
                Event::HoldOver(hold) => {
                    if state.hold.0 == hold {
                        state.hold.1 = true;
                    }
                    state.read_held(&events_tx).await;
                }
                Event::Stdout(None) => {
                    permit_out = false;
                    // What a carry held is read before the output's end.
                    state.read_all = true;
                    state.read_held(&events_tx).await;
                    if state.exit_h.is_none() {
                        state.end_background_shells().await;
                        state.codex_closed();
                    }
                    state.stdout_done = true;
                    state.maybe_push_exit();
                }
                Event::Stderr(Some(line)) => {
                    drain_gen += 1;
                    drain_armed = false;
                    state.on_stderr(line);
                }
                Event::Stderr(None) => {
                    state.stderr_done = true;
                    state.maybe_push_exit();
                }
                Event::Exited(code) => {
                    state.leader_code = Some(code);
                    // Waiter ended the group; its id may be reused now.
                    state.leader_alive.store(false, std::sync::atomic::Ordering::SeqCst);
                    state.maybe_push_exit();
                    draining = state.exit_h.is_none();
                }
                Event::DrainOver(generation) => {
                    let ready = permit_out || state.stdout_done;
                    if draining && generation == drain_gen && ready && state.exit_h.is_none() {
                        tracing::warn!(
                            "harness output stays open after its exit; reporting the exit"
                        );
                        state.end_background_shells().await;
                        state.codex_closed();
                        state.stdout_done = true;
                        state.stderr_done = true;
                        state.maybe_push_exit();
                    }
                }
                Event::ClaudeReplies => state.write_late_claude_replies().await,
                Event::OwnerWaitOver => {
                    if pooled_without_owner(still_pooled(&state.spec), state.last_owner) {
                        tracing::warn!("no daemon attached to this pooled host; ending it");
                        state.unadoptable = true;
                    }
                }
                Event::Term => {
                    // `terminate_unadoptable`: end harness, then host.
                    state.note_under();
                    if state.leader_alive.load(std::sync::atomic::Ordering::SeqCst)
                        && let Some(pg) = state.pgid
                    {
                        // SAFETY: the leader is unreaped, so the group is ours.
                        unsafe { libc::killpg(pg, libc::SIGKILL) };
                    }
                    break;
                }
                Event::Accepted(stream) => {
                    next_conn += 1;
                    let id = next_conn;
                    // Kept so even a holderless host answers custody asks (`custody.rs`).
                    if let Ok(sock) = super::custody::dup(stream.as_raw_fd()) {
                        state.custody_socks.insert(id, sock);
                    }
                    let (mut rd, mut wr) = stream.into_split();
                    // Entries bound it; a slow owner must not be dropped.
                    let (tx, mut rx) = mpsc::unbounded_channel::<Arc<[u8]>>();
                    let tx = FrameTx(tx);
                    tokio::spawn(async move {
                        while let Some(bytes) = rx.recv().await {
                            if wr.write_all(&bytes).await.is_err() || wr.flush().await.is_err() {
                                break;
                            }
                        }
                    });
                    let events = events_tx.clone();
                    tokio::spawn(async move {
                        loop {
                            let frame =
                                read_frame::<_, ControllerFrame>(&mut rd).await.ok().flatten();
                            let done = frame.is_none();
                            if events.send(Event::Frame(id, frame)).await.is_err() || done {
                                break;
                            }
                        }
                    });
                    state.pending_conns.push((id, tx));
                }
                Event::Frame(id, frame) => {
                    state.on_frame(id, frame).await;
                    // The next turn's prompt may have come: what a carry held is read.
                    state.read_held(&events_tx).await;
                }
                Event::Written(receipt, written) => state.receipt(receipt, written),
                Event::Orphan(generation, census) => {
                    state.orphan_look(&events_tx, generation, census).await;
                }
            }
            if state.unadoptable {
                // As SIGTERM: end the harness while its group is ours, then the host.
                state.note_under();
                if state.leader_alive.load(std::sync::atomic::Ordering::SeqCst)
                    && let Some(pg) = state.pgid
                {
                    // SAFETY: the leader is unreaped, so the group is ours.
                    unsafe { libc::killpg(pg, libc::SIGKILL) };
                }
                break;
            }
            if state.finished() {
                break;
            }
            if state.orphan_follow(&events_tx).await {
                break;
            }
            // Nothing more is read while a carry holds what was read (`read_held`).
            let wanted = !state.stdout_done
                && state.weight <= state.spec.buffer_cap
                && state.held.is_empty();
            if wanted && !permit_out && pace_tx.try_send(()).is_ok() {
                permit_out = true;
            }
            // Quiet: reader ready, exit waiting on pipes.
            if draining && state.exit_h.is_some() {
                draining = false;
            }
            if draining && (permit_out || state.stdout_done) && !drain_armed {
                drain_armed = true;
                let tx = events_tx.clone();
                let generation = drain_gen;
                // task-owner: bounded quiet; a later line stales it.
                tokio::spawn(async move {
                    tokio::time::sleep(DRAIN_BUDGET).await;
                    let _ = tx.send(Event::DrainOver(generation)).await;
                });
            }
        }
        // What the harness moved out of its group outlives the group signal.
        super::tree::kill_still_running(&state.under);
        remove_own_artifacts(&state.spec.hosts_dir, &state.record);
        remove_promoted(&state.spec.hosts_dir, &state.record);
        // When on, end the host's scope, double-forks and host (`scope_kill.rs`).
        super::scope_kill::end_own_scope();
        Ok(())
    }
}

/// Entry `h` encoded once as its frame, plus `orphan::needs_a_daemon`. Over the
/// limit: [`over_frame_limit`]'s stand-in, else a stderr note; None if neither fits.
#[cfg(test)]
fn encode_entry(h: u64, entry: &Entry, max: usize) -> Option<(Arc<[u8]>, bool)> {
    encode_entry_at(h, entry, None, max)
}

/// [`encode_entry`], carrying ring offset `o` (`custody.rs`).
fn encode_entry_at(h: u64, entry: &Entry, o: Option<u64>, max: usize) -> Option<(Arc<[u8]>, bool)> {
    let encode = |e: &Entry| {
        super::encode_frame_within(&super::EntryFrame::Entry { h, e, o }, max)
            .map(|bytes| (bytes, orphan::needs_a_daemon(e)))
    };
    encode(entry)
        .or_else(|| encode(&over_frame_limit(h, entry)))
        .or_else(|| encode(&over_frame_limit_note(h)))
}

/// Oversized stand-in: an answer becomes an error answer (same id); else a
/// stderr note.
fn over_frame_limit(h: u64, entry: &Entry) -> Entry {
    if let Entry::In { msg } = entry
        && let Some(id) = msg.get("id").filter(|id| !id.is_null() && msg.get("method").is_none())
    {
        let err = crate::rpc::RpcError::internal("agent answer was over the frame limit");
        return Entry::In { msg: Message::err(id.clone(), err).into_value() };
    }
    over_frame_limit_note(h)
}

fn over_frame_limit_note(h: u64) -> Entry {
    Entry::Err { line: format!("[entry {h} over the frame limit dropped]") }
}

fn redact_launch_key(entry: &mut Entry, key: &str) {
    fn redact_text(text: &mut String, key: &str) {
        if text.contains(key) {
            *text = text.replace(key, "[redacted]");
        }
    }

    fn redact_json(value: &mut Value, key: &str) {
        match value {
            Value::String(text) => redact_text(text, key),
            Value::Array(items) => items.iter_mut().for_each(|item| redact_json(item, key)),
            Value::Object(fields) => {
                if fields.keys().any(|name| name.contains(key)) {
                    *fields = std::mem::take(fields)
                        .into_iter()
                        .map(|(name, value)| {
                            (crate::agent_credentials::redact_line(name, Some(key)), value)
                        })
                        .collect();
                }
                fields.values_mut().for_each(|value| redact_json(value, key));
            }
            _ => {}
        }
    }

    match entry {
        Entry::Tap { msg, .. } | Entry::In { msg } => redact_json(msg, key),
        Entry::Err { line } => redact_text(line, key),
        Entry::Exit { .. } => {}
    }
}

impl State {
    /// Run before the group ends, while the harness parents them.
    fn note_under(&mut self) {
        for p in super::tree::descendants(&self.under_roots()) {
            if !self.under.contains(&p) {
                self.under.push(p);
            }
        }
    }

    /// This host, and a replacement's harness (not our child; `custody.rs`).
    pub(super) fn under_roots(&self) -> Vec<u32> {
        let mut roots = vec![std::process::id()];
        if self.holder.as_ref().is_some_and(|h| h.adopt.is_some())
            && let Some(pid) = self.record.harness_pid
        {
            roots.push(pid);
        }
        roots
    }

    /// Number, keep, send; under the holder, held for [`Self::on_stdout_at`].
    fn push(&mut self, entry: Entry) {
        if let Some(collect) = self.collect.as_mut() {
            collect.push(entry);
            return;
        }
        self.push_at(entry, None);
    }

    /// [`Self::push`], carrying ring offset `o` (`custody.rs`).
    fn push_at(&mut self, mut entry: Entry, o: Option<u64>) {
        if let Some(key) = self.spec.launch_key(self.launch_key_index) {
            redact_launch_key(&mut entry, key);
        }
        self.orphan.note_entry(&entry);
        let h = self.next_h + 1;
        // Serialized once; the bytes are sent and kept (perf100).
        let Some((bytes, needed)) = encode_entry_at(h, &entry, o, super::MAX_FRAME) else {
            // Not even a one-line note fits a frame: nothing to number, send or keep.
            tracing::warn!(h, "an agent host entry and its note are over the frame limit");
            return;
        };
        self.next_h = h;
        if matches!(entry, Entry::Exit { .. }) {
            self.exit_h = Some(h);
        }
        let weight = bytes.len().saturating_add(32);
        if let Some(c) = self.controller.as_ref().filter(|c| c.resumed)
            && c.tx.send_encoded(bytes.clone()).is_err()
        {
            // The connection closed; the next owner resumes from the buffer.
            self.controller = None;
        }
        self.entries.push_back(Retained { h, o, bytes, weight, needed });
        self.weight += weight;
    }

    fn on_stderr(&mut self, line: String) {
        // Diagnostics only: over the cap they are counted, not kept.
        if self.weight > self.spec.buffer_cap {
            self.stderr_dropped += 1;
            return;
        }
        if self.stderr_dropped > 0 {
            let n = std::mem::take(&mut self.stderr_dropped);
            self.push(Entry::Err {
                line: format!("[{n} stderr lines dropped while no controller read them]"),
            });
        }
        self.push(Entry::Err { line });
    }

    fn drop_through(&mut self, h: u64) {
        if h <= self.acked_h {
            return;
        }
        self.acked_h = h.min(self.next_h);
        let mut acked_o = None;
        while self.entries.front().is_some_and(|e| e.h <= self.acked_h) {
            if let Some(e) = self.entries.pop_front() {
                self.weight -= e.weight;
                acked_o = e.o.or(acked_o);
            }
        }
        // What the daemon logged is never read again: its ring bytes go.
        if let (Some(holder), Some(o)) = (&self.holder, acked_o) {
            self.acked_o = self.acked_o.max(o);
            holder.fds.ring.release_through(&mut self.ring_released, o);
        }
    }

    /// Line ending at ring `o`; its last entry bears `o` so a successor
    /// rereads past it once logged (`custody.rs`).
    async fn on_stdout_at(&mut self, line: String, o: u64) {
        if self.holder.is_none() {
            return self.on_stdout(line).await;
        }
        self.collect = Some(Vec::new());
        self.on_stdout(line).await;
        let entries = self.collect.take().unwrap_or_default();
        let last = entries.len();
        for (i, entry) in entries.into_iter().enumerate() {
            self.push_at(entry, (i + 1 == last).then_some(o));
        }
    }

    /// Report live shells stopped before exit (cx-ncc.84).
    async fn end_background_shells(&mut self) {
        if let Some(tr) = self.translator.clone() {
            for m in tr.end_background_shells().await {
                self.push(Entry::In { msg: m.into_value() });
            }
        }
    }

    /// Output held back by the buffer cap or a carry: no reading until a daemon
    /// drains it (`wanted` false).
    pub(super) fn output_held_back(&self) -> bool {
        !self.stdout_done && (self.weight > self.spec.buffer_cap || !self.held.is_empty())
    }

    fn maybe_push_exit(&mut self) {
        if self.exit_h.is_none()
            && self.stdout_done
            && self.stderr_done
            && let Some(code) = self.leader_code
        {
            self.push(Entry::Exit { code });
        }
    }

    /// The harness ended and the controller logged its exit.
    fn finished(&self) -> bool {
        self.exit_h.is_some_and(|h| self.acked_h >= h)
    }

    /// Reads held lines until a carry holds (`carry.rs`); each gets its own
    /// [`crate::claude_stdio::CARRY_HOLD_MAX`].
    async fn read_held(&mut self, events: &mpsc::Sender<Event>) {
        while !self.holds(events) {
            let Some((line, o)) = self.held.pop_front() else { return };
            self.on_stdout_at(line, o).await;
        }
    }

    /// Whether a carry holds the output now: one that holds anew starts its bound.
    fn holds(&mut self, events: &mpsc::Sender<Event>) -> bool {
        let carry = self.translator.as_ref().and_then(|tr| tr.holding());
        let Some(carry) = carry.filter(|_| !self.read_all) else { return false };
        if self.hold.0 != carry {
            self.hold = (carry, false);
            let events = events.clone();
            // task-owner: one bounded wait; the runtime ends it with the host.
            tokio::spawn(async move {
                tokio::time::sleep(crate::claude_stdio::CARRY_HOLD_MAX).await;
                let _ = events.send(Event::HoldOver(carry)).await;
            });
        }
        !self.hold.1
    }

    async fn on_stdout(&mut self, line: String) {
        if line.trim().is_empty() {
            return;
        }
        // A line no frame can carry would wedge every replay.
        if line.len() > MAX_FRAME - 4096 {
            self.push(Entry::Err {
                line: format!(
                    "[stdout line of {} bytes dropped: over the frame limit]",
                    line.len()
                ),
            });
            // An uncarriable answer still ends its request. Claude's other big
            // lines (tool output) are dropped.
            let parsed = serde_json::from_str::<Value>(&line).ok();
            if let Some(cx) = self.codex.clone() {
                if let Some(v) = &parsed {
                    self.codex_answer_failed(
                        &cx,
                        v,
                        "codex app-server answer was over the size limit",
                    );
                }
            } else if let Some(tr) = self.translator.clone() {
                if parsed.as_ref().is_some_and(claude_answer) {
                    let failed = contained(tr.fail_pending("agent answer was over the size limit"));
                    match failed.await {
                        Ok(failed) => failed
                            .into_iter()
                            .for_each(|m| self.push(Entry::In { msg: m.into_value() })),
                        Err(why) => self.translator_panicked("Claude", &why),
                    }
                }
            } else if let Ok(v) = serde_json::from_str::<Value>(&line)
                && let Some(id) = v.get("id").filter(|_| v.get("method").is_none())
            {
                let err = crate::rpc::RpcError::internal("agent answer was over the size limit");
                self.push(Entry::In { msg: Message::err(id.clone(), err).into_value() });
            }
            return;
        }
        if let Some(cx) = self.codex.clone() {
            let raw: Value = match serde_json::from_str(&line) {
                Ok(v) => v,
                Err(_) => {
                    self.push(Entry::Err { line: format!("[non-json stdout] {line}") });
                    return;
                }
            };
            if let Some(kind) = crate::codex_app_server::tap_kind(&raw) {
                self.push(Entry::Tap {
                    dir: TapDir::In,
                    msg: Message::notification(&kind, crate::codex_app_server::logged(&raw))
                        .into_value(),
                });
            }
            match contained_sync(|| cx.from_server(&raw)) {
                Ok(outs) => self.codex_out(outs),
                Err(why) => {
                    self.translator_panicked("Codex", &why);
                    self.codex_answer_failed(&cx, &raw, "the translator panicked on this answer");
                }
            }
            return;
        }
        let Some(tr) = self.translator.clone() else {
            match Message::parse(&line) {
                Ok(m) => self.push(Entry::In { msg: m.into_value() }),
                Err(_) => self.push(Entry::Err { line: format!("[non-json stdout] {line}") }),
            }
            return;
        };
        let raw: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(_) => {
                self.push(Entry::Err { line: format!("[non-json stdout] {line}") });
                return;
            }
        };
        // Raw line logged first under its kind; translating first lets it move.
        let answer = claude_answer(&raw);
        let env = &self.spec.env;
        let translated = contained(async {
            test_translator_panic(env, &raw);
            tr.inbound(&raw).await
        })
        .await;
        self.push(Entry::Tap {
            dir: TapDir::In,
            msg: crate::claude_stdio::logged_line_owned(raw).into_value(),
        });
        let translated = match translated {
            Ok(translated) => translated,
            Err(why) => {
                self.translator_panicked("Claude", &why);
                // An answer it dropped still ends what waits on it.
                if answer {
                    contained(tr.fail_pending("the translator panicked on the agent's answer"))
                        .await
                        .unwrap_or_default()
                } else {
                    Vec::new()
                }
            }
        };
        match contained(tr.take_stdin_replies()).await {
            Ok(replies) => replies.into_iter().for_each(|l| self.write_claude_line(l)),
            Err(why) => self.translator_panicked("Claude", &why),
        }
        for m in translated {
            self.push(Entry::In { msg: m.into_value() });
        }
    }

    /// Translator panic (cmuxterm-hq `docs/handbook/durable-state-beside-crash-prone-code.md`):
    /// drop and log the line; keep the turn (no custody, `custody.rs`).
    fn translator_panicked(&mut self, which: &str, why: &str) {
        self.push(Entry::Err {
            line: format!(
                "[the {which} translator panicked on a line and dropped it: {why}; the agent and its turn go on]"
            ),
        });
    }

    /// Untranslated Codex answer (too big or panicked): its waiters get an error.
    fn codex_answer_failed(
        &mut self,
        cx: &crate::codex_app_server::Translator,
        raw: &Value,
        why: &str,
    ) {
        let Some(id) = raw.get("id").filter(|_| raw.get("method").is_none()) else { return };
        let err = serde_json::json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32603, "message": why}});
        match contained_sync(|| cx.from_server(&err)) {
            Ok(outs) => self.codex_out(outs),
            Err(why) => self.translator_panicked("Codex", &why),
        }
    }

    /// Answer a panicked request with an error.
    fn request_failed(&mut self, message: &Message) {
        if let Message::Request { id, .. } = message {
            let err =
                crate::rpc::RpcError::internal("the agent's translator panicked on this request");
            self.push(Entry::In { msg: Message::err(id.clone(), err).into_value() });
        }
    }

    /// Codex output: server lines, ACP messages.
    fn codex_out(&mut self, outs: Vec<cmux_codex_acp::Out>) {
        let split = crate::codex_app_server::split(outs);
        for l in split.server {
            self.write_codex_line(l);
        }
        for m in split.hub {
            self.push(Entry::In { msg: crate::codex_app_server::into_value(m) });
        }
    }

    /// App-server closed: answer waiters before exit.
    fn codex_closed(&mut self) {
        if let Some(cx) = self.codex.clone() {
            self.codex_out(cx.server_closed("it exited"));
        }
    }

    fn write_codex_line(&mut self, line: Value) {
        self.push(Entry::Tap {
            dir: TapDir::Out,
            msg: Message::notification(
                crate::codex_app_server::STDIN_KIND,
                crate::codex_app_server::redact(&line),
            )
            .to_value(),
        });
        let _ = self.stdin_tx.send(Stdin::Line(crate::codex_app_server::line(&line)));
    }

    /// Logs a receipt (`WRITTEN_METHOD`), delivered exactly once.
    fn receipt(&mut self, receipt: u64, written: bool) {
        self.orphan.unwritten = self.orphan.unwritten.saturating_sub(1);
        let note = serde_json::json!({"receipt": receipt, "written": written});
        self.push(Entry::Tap {
            dir: TapDir::Out,
            msg: Message::notification(super::WRITTEN_METHOD, note).to_value(),
        });
    }

    /// Writes the [`Event::ClaudeReplies`] replies.
    async fn write_late_claude_replies(&mut self) {
        let Some(tr) = self.translator.clone() else { return };
        match contained(tr.take_stdin_replies()).await {
            Ok(replies) => replies.into_iter().for_each(|l| self.write_claude_line(l)),
            Err(why) => self.translator_panicked("Claude", &why),
        }
    }

    fn write_claude_line(&mut self, line: Value) {
        self.push(Entry::Tap {
            dir: TapDir::Out,
            msg: Message::notification("claude.stdin", line.clone()).to_value(),
        });
        let mut s = line.to_string();
        s.push('\n');
        let _ = self.stdin_tx.send(Stdin::Line(s));
    }

    async fn on_line(&mut self, msg: Value) {
        let Ok(message) = Message::from_value(msg) else { return };
        if let Message::Request { id, .. } = &message
            && let Some(n) = id.as_i64()
        {
            self.max_out_id = self.max_out_id.max(n);
        }
        self.orphan.note_request(&message);
        if let Some(cx) = self.codex.clone() {
            self.push(Entry::Tap {
                dir: TapDir::Out,
                msg: crate::codex_app_server::redact(&message.to_value()),
            });
            // Answers and updates the translator gives itself go out as if Codex sent them.
            match contained_sync(|| cx.from_client(&message.to_value())) {
                Ok(outs) => self.codex_out(outs),
                Err(why) => {
                    self.translator_panicked("Codex", &why);
                    self.request_failed(&message);
                }
            }
            return;
        }
        let Some(tr) = self.translator.clone() else {
            self.push(Entry::Tap { dir: TapDir::Out, msg: message.to_value() });
            let _ = self.stdin_tx.send(Stdin::Line(message.to_line()));
            return;
        };
        self.push(Entry::Tap { dir: TapDir::Out, msg: message.to_value() });
        let outbound = match contained(tr.outbound(&message)).await {
            Ok(outbound) => outbound,
            Err(why) => {
                self.translator_panicked("Claude", &why);
                return self.request_failed(&message);
            }
        };
        match outbound {
            Outbound::Lines(lines) => {
                for l in lines {
                    self.write_claude_line(l);
                }
            }
            // An immediate local answer, as if Claude replied.
            Outbound::Reply(reply) => self.push(Entry::In { msg: reply.to_value() }),
            // Written first, so Claude Code reads them; then answered without it.
            Outbound::LinesThenReply(lines, reply) => {
                for l in lines {
                    self.write_claude_line(l);
                }
                self.push(Entry::In { msg: reply.to_value() });
            }
        }
    }

    async fn on_frame(&mut self, id: u64, frame: Option<ControllerFrame>) {
        let is_owner = self.controller.as_ref().is_some_and(|c| c.id == id);
        let Some(frame) = frame else {
            self.custody_socks.remove(&id);
            if is_owner {
                self.controller = None;
            }
            if self.last_owner == Some(id) {
                // An untaken pooled host is its daemon's alone: it ends with it.
                // Promoted and kept hosts stay.
                self.unadoptable |= still_pooled(&self.spec);
            }
            self.pending_conns.retain(|(pid, _)| *pid != id);
            return;
        };
        if let ControllerFrame::Custody { token } = &frame {
            self.custody(id, token);
            return;
        }
        // A connection that says `Hello` is a controller's: never asked for custody.
        self.custody_socks.remove(&id);
        if let ControllerFrame::Hello { min, max, token, .. } = &frame {
            // Answers after exit is logged (`orphan.rs`).
            let waits = self.hello_waits();
            if self.hello_exit {
                // Drop the writer: EOF is the failure signal; the host awaits cleanup.
                self.pending_conns.retain(|(pid, _)| *pid != id);
                return;
            }
            if self.stall_hello || self.orphan.hold_hello(id, &frame, waits) {
                return;
            }
            let Some(pos) = self.pending_conns.iter().position(|(pid, _)| *pid == id) else {
                return;
            };
            let (_, tx) = self.pending_conns.remove(pos);
            if !constant_time_eq(token.as_bytes(), self.record.owner_token.as_bytes()) {
                return;
            }
            let Some(version) = negotiate(*min, *max) else {
                let _ = tx.send(HostFrame::Incompatible {
                    min: PROTOCOL_MIN,
                    max: PROTOCOL_MAX,
                    host_build: self.record.host_build.clone(),
                });
                return;
            };
            if let Some(old) = self.controller.take() {
                let _ = old.tx.send(HostFrame::Superseded);
            }
            let exited = self.exit_h.map(|_| self.leader_code.unwrap_or(None));
            let harness_start = self.harness_start;
            // The base host omitted the start time from Hello even for a live harness.
            #[cfg(all(target_os = "linux", debug_assertions))]
            let harness_start = harness_start.filter(|_| {
                !self
                    .spec
                    .env
                    .iter()
                    .any(|(key, value)| key == "ACPMUX_TEST_LEGACY_HOST_HELLO" && value == "1")
            });
            let _ = tx.send(HostFrame::HostHello {
                version,
                host_build: self.record.host_build.clone(),
                incarnation: self.record.incarnation.clone(),
                harness_pid: self.record.harness_pid,
                harness_start,
                last_h: self.next_h,
                acked_h: self.acked_h,
                max_out_id: self.max_out_id,
                exited,
                launch_credential: super::LaunchCredential(
                    crate::agent_credentials::launched_with(&self.spec.env),
                ),
            });
            self.controller = Some(Controller { id, tx, resumed: false });
            self.last_owner = Some(id);
            return;
        }
        if !is_owner {
            return;
        }
        match frame {
            ControllerFrame::Hello { .. } | ControllerFrame::Custody { .. } => {}
            ControllerFrame::Resume { after } => {
                // The controller logged everything through `after`.
                self.drop_through(after);
                let backlog: Vec<Arc<[u8]>> =
                    self.entries.iter().map(|e| e.bytes.clone()).collect();
                let Some(c) = self.controller.as_mut() else { return };
                for bytes in backlog {
                    if c.tx.send_encoded(bytes).is_err() {
                        self.controller = None;
                        return;
                    }
                }
                c.resumed = true;
            }
            ControllerFrame::Line { msg, receipt } => {
                // Logged before its lines queue: they're fenced (`QUEUED_METHOD`).
                if let Some(receipt) = receipt {
                    let note = serde_json::json!({"receipt": receipt});
                    self.push(Entry::Tap {
                        dir: TapDir::Out,
                        msg: Message::notification(super::QUEUED_METHOD, note).to_value(),
                    });
                }
                self.on_line(msg).await;
                // Answered once all lines are written; never if stdin closed.
                self.orphan.unwritten =
                    self.orphan.unwritten.saturating_add(usize::from(receipt.is_some()));
                if let Some(receipt) = receipt
                    && self.stdin_tx.send(Stdin::Receipt(receipt)).is_err()
                {
                    self.receipt(receipt, false);
                }
            }
            ControllerFrame::Ack { h } => self.drop_through(h),
            ControllerFrame::Terminate { grace_ms } => {
                self.terminate_group(std::time::Duration::from_millis(grace_ms)).await;
                if let Some(c) = self.controller.as_ref() {
                    let _ = c.tx.send(HostFrame::TerminateAck);
                }
            }
            ControllerFrame::Query { .. } if claim_query_stall(&self.spec.env) => {}
            ControllerFrame::Query { id } => {
                let (claude_session_id, modes, config_options) = match self.translator.clone() {
                    Some(tr) => (
                        tr.session_id.lock().await.clone(),
                        Some(tr.modes_value().await),
                        Some(tr.config_options_value().await),
                    ),
                    None => (None, None, None),
                };
                if let Some(c) = self.controller.as_ref() {
                    let _ = c.tx.send(HostFrame::QueryReply {
                        id,
                        claude_session_id,
                        modes,
                        config_options,
                    });
                }
            }
            ControllerFrame::Detach => {
                if let Some(c) = self.controller.take() {
                    let _ = c.tx.send(HostFrame::DetachAck);
                }
            }
        }
    }
}

impl State {
    /// `ControllerFrame::Custody` (`custody.rs`): give the daemon stdio, ring, pidfd and
    /// spec, then close. Bad token, no holder or ended output: `spec: None`, never EOF.
    fn custody(&mut self, id: u64, token: &str) {
        let sock = self.custody_socks.remove(&id);
        let Some(pos) = self.pending_conns.iter().position(|(pid, _)| *pid == id) else { return };
        // Closes once the daemon read it all.
        self.pending_conns.remove(pos);
        let Some(sock) = sock else { return };
        if !constant_time_eq(token.as_bytes(), self.record.owner_token.as_bytes()) {
            super::custody::refuse(sock);
            return;
        }
        // The nonce the harness was started with: this host's, or the first host's.
        let mark = self
            .holder
            .as_ref()
            .and_then(|h| h.adopt.as_ref())
            .and_then(|a| a.harness_mark.clone())
            .unwrap_or_else(|| self.record.start_nonce.clone());
        match self.holder.as_ref().filter(|_| self.exit_h.is_none() && !self.stdout_done) {
            Some(holder) => {
                if let Err(e) = holder.fds.send(sock, &self.spec, self.acked_o, &mark) {
                    tracing::warn!("agent holder: custody not handed over: {e}");
                }
            }
            None => super::custody::refuse(sock),
        }
    }
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// Off-runtime: wait for child `pid` to exit, unreaped (the zombie pins its
/// group id). False on failure: group not proven ours.
fn wait_exit_unreaped(pid: i32) -> bool {
    loop {
        // SAFETY: a zeroed siginfo_t is a valid out-parameter for waitid.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        // SAFETY: waits on this process's own child; WNOWAIT leaves it
        // waitable, so the reaper below still gets its status.
        let rc = unsafe {
            libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOWAIT)
        };
        if rc == 0 {
            return true;
        }
        if std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return false;
        }
    }
}

/// Started in the pool, its record not yet promoted.
fn still_pooled(spec: &SpawnSpec) -> bool {
    spec.hosts_dir.file_name().and_then(|n| n.to_str()) == Some(POOL_DIR_NAME)
        && record_path(&spec.hosts_dir, &spec.session_id).exists()
}

/// This incarnation's record (by nonce) is here, or in the parent once
/// promoted. A newer host's record means unadoptable.
fn record_present(spec: &SpawnSpec, nonce: &str) -> bool {
    if names_this_host(&record_path(&spec.hosts_dir, &spec.session_id), nonce) {
        return true;
    }
    spec.hosts_dir.file_name().and_then(|n| n.to_str()) == Some(POOL_DIR_NAME)
        && spec
            .hosts_dir
            .parent()
            .is_some_and(|hosts| names_this_host(&record_path(hosts, &spec.session_id), nonce))
}

/// `agent-host-signals.log` in the acpmux home, noting each ending SIGTERM: the
/// only host log (manaflow-ai/cmuxterm-hq#6338).
pub(crate) fn signals_log(hosts_dir: &Path) -> PathBuf {
    let hosts = if hosts_dir.file_name().and_then(|n| n.to_str()) == Some(POOL_DIR_NAME) {
        hosts_dir.parent().unwrap_or(hosts_dir)
    } else {
        hosts_dir
    };
    hosts.parent().unwrap_or(hosts).join(SIGNALS_LOG)
}

/// The name of [`signals_log`].
pub(crate) const SIGNALS_LOG: &str = "agent-host-signals.log";

/// Appends a SIGTERM line: when, host, session, sender. Best effort.
fn note_term(log: &Path, session: &str, sender: Option<i32>) {
    use std::io::Write as _;
    let from = sender.map_or_else(|| "an unknown sender".to_owned(), crate::term_sender::describe);
    let line = format!(
        "{} agent host {} (session {session}) stopping: SIGTERM from {from}\n",
        chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Micros, true),
        std::process::id()
    );
    if let Ok(mut file) = crate::home_fs::OpenOptions::new().create(true).append(true).open(log) {
        let _ = file.write_all(line.as_bytes());
    }
}

/// Watches the record (`record_watch.rs` `RecordWatch`, kqueue/inotify). Once
/// gone (home deleted, removed, superseded), even at start, it ends like
/// SIGTERM; a rename-in-place rewrite is still present.
fn watch_record(
    spec: &SpawnSpec,
    nonce: &str,
    tx: mpsc::Sender<Event>,
) -> Option<super::record_watch::RecordWatch> {
    let watched = spec.clone();
    let own = nonce.to_owned();
    let mut dirs = vec![spec.hosts_dir.clone()];
    if spec.hosts_dir.file_name().and_then(|n| n.to_str()) == Some(POOL_DIR_NAME)
        && let Some(hosts) = spec.hosts_dir.parent()
    {
        dirs.push(hosts.to_path_buf());
    }
    let session = spec.session_id.clone();
    let record_dirs = dirs.clone();
    let files = move || {
        record_dirs
            .iter()
            .map(|dir| record_path(dir, &session))
            .filter(|path| path.exists())
            .collect::<Vec<_>>()
    };
    super::record_watch::RecordWatch::start(
        dirs,
        files,
        move || record_present(&watched, &own),
        move || {
            // Watch thread blocks to send; the start check runs on the runtime.
            if tokio::runtime::Handle::try_current().is_ok() {
                let _ = tx.try_send(Event::Term);
            } else {
                let _ = tx.blocking_send(Event::Term);
            }
        },
    )
}

/// Search permission, as a chdir needs.
fn can_enter(dir: &std::path::Path) -> bool {
    use std::os::unix::ffi::OsStrExt as _;
    let Ok(c) = std::ffi::CString::new(dir.as_os_str().as_bytes()) else { return false };
    // SAFETY: `c` is a valid NUL-terminated path for the call's duration.
    unsafe { libc::access(c.as_ptr(), libc::X_OK) == 0 }
}

#[cfg(test)]
#[path = "host_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "host_launch_key_redaction_tests.rs"]
mod launch_key_redaction_tests;
