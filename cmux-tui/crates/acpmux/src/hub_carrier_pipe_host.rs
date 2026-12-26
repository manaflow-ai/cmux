//! The pipe host: the far end of every held pipe (RFD 0127 cut 4) lives in a process of its own,
//! so an ssh session through the carrier lives through *this* machine's acpmux restarting too
//! (cmux#56113; design cmuxterm-hq `docs/design/carrier-circuit-host.md`).
//!
//! Leo, 2026-11-23: "we ought to have more graceful handoffs... similar to network drains".
//!
//! Before this, the daemon kept each held pipe's sshd connection and resume log in its own
//! memory (`hub_carrier_resume.rs` `PARKING`). The dialer's restart was covered: the far daemon
//! parked the pipe and the dialer resumed it. This machine's own restart was not: the parked
//! pipes died with the daemon, the dialer's resume got "no such pipe", and ssh ended with a
//! broken pipe. On a lane VM that self-updates every 30 min, that was every drop of the
//! broker's `ssh -R` hold.
//!
//! Now the daemon only carries bytes. `acpmux __pipe-host SOCKET` holds the [`Parking`] table,
//! each pipe's sshd connection and its resume log. For each held-pipe stream the daemon connects
//! to the host's unix socket, sends one header line (who owns the pipe, and the loopback target
//! the gate admitted), and copies bytes between the stream and that connection. When the daemon
//! goes, the connection ends as a broken circuit does: the host parks the pipe for
//! [`RESUME_GRACE`], the dialer's hold dials again through the new daemon, and the pipe resumes
//! with no byte lost or doubled ([`cmux_remote::resume_hold`]). The handshake is the same, so
//! the dialer needs no change.
//!
//! The host is started by the first daemon that needs it, in a session and a systemd scope of
//! its own (`agent_host/scope.rs`), so neither a `systemctl --user restart acpmux.service` nor
//! a self-update signals it. It ends once it has held no pipe for [`IDLE_EXIT`], so a new
//! binary takes over at the next idle moment. `ACPMUX_PIPE_HOST=0` keeps pipes in the daemon,
//! as before; so does a host that does not start.
//!
//! A host that is never idle kept an old build after an update, and kept the socket from a
//! host on the new one. So it watches the file it runs from (`exe_handover.rs`, RFD 0224): at
//! a dial, or within [`EXE_CHECK`] after an update replaced it, the host moves its socket
//! aside to `SOCKET.draining-PID` and takes no new pipe; the next dial starts a host on the new
//! build; a resume of a pipe the old host holds reaches it through the new host ([`forward`]);
//! and the old host ends once it holds nothing (the design's "updates only when it holds no
//! circuits").
//!
//! Held lane-gh broker calls (`CircuitService::LaneGhBrokerResume`) live in a host of their own,
//! on [`BROKER_SOCKET_NAME`], whose header names the broker socket (`broker`): the host opens
//! the call's budgeted relay to that socket (`hub_carrier_broker.rs` `relay`) and holds it, so a
//! call in flight on a broker host (a carrier owner every Mac dials) lives through that host's
//! acpmux updating to a new build. A host of its own socket, so a host from before broker
//! headers is never sent one.
//!
//! The dial side (design "Next slice: the dial side"): a held pipe this daemon dialed used to be
//! held here, in the daemon, so this machine's own daemon restarting cut the client's connection
//! and its stream. Now the daemon hands the client's connection itself (`SCM_RIGHTS`) to a host
//! on [`DIAL_SOCKET_NAME`], with the circuit it already dialed as the first transport and a
//! [`Dial`] in the header. That host runs the hold ([`cmux_remote::resume_hold::hold`]): when the
//! daemon goes, the host asks whichever daemon is up for a new circuit stream
//! (`_acpmux/remote.circuit`, which holds nothing), waiting a restart out within
//! [`RESUME_GRACE`], and resumes the pipe. The client sees one connection that never broke.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use crate::exe_handover::EXE_CHECK;
use cmux_remote::resume_hold::{self, Parking, RESUME_GRACE};
use serde::{Deserialize, Serialize};
use tokio::io::DuplexStream;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::{TcpStream, UnixListener, UnixStream};

/// The argument that selects the pipe host mode of the acpmux binary.
pub const PIPE_HOST_ARG: &str = "__pipe-host";
/// The env switch: `0` keeps held pipes in the daemon.
pub const SWITCH_ENV: &str = "ACPMUX_PIPE_HOST";
/// The host's socket, in the acpmux home.
const SOCKET_NAME: &str = "pipe-host.sock";
/// The socket of the host that holds broker calls (headers with `broker`), in the acpmux home.
pub const BROKER_SOCKET_NAME: &str = "pipe-host-broker.sock";
/// The socket of the host that holds pipes this machine dialed (headers with `dial`).
pub const DIAL_SOCKET_NAME: &str = "pipe-host-dial.sock";
/// How long a host with no pipe and no stream stays before it ends.
pub const IDLE_EXIT: Duration = Duration::from_secs(10 * 60);
/// The header line's bound, and how long a connection may take to send it.
const HEADER_BYTES: usize = 4096;
const HEADER_WAIT: Duration = Duration::from_secs(5);
/// How long a daemon waits for a host it started to listen.
const START_WAIT: Duration = Duration::from_secs(3);
/// The header's version: a host refuses one it does not know by closing the connection.
const VERSION: u32 = 1;
/// How often a draining host checks whether it holds nothing and may end.
const DRAIN_CHECK: Duration = Duration::from_millis(200);
/// What a draining host's socket is renamed to: `SOCKET.draining-PID`.
const DRAINING: &str = ".draining-";
/// The most client bytes a dial header may say follow it.
const PENDING_BYTES: usize = 64 << 20;
/// How long a daemon may take to answer `_acpmux/remote.circuit` (its dial included).
const CIRCUIT_WAIT: Duration = Duration::from_secs(30);
/// The bound on that answer's line.
const CIRCUIT_REPLY_BYTES: u64 = 64 * 1024;
/// The bound on that hello's reply.
const HELLO_REPLY_BYTES: u64 = 1024 * 1024;

/// The one line a daemon sends before a held-pipe stream's bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Header {
    pub v: u32,
    /// The stream's Noise-proven `daemonId`: only it may resume the pipe.
    pub owner: String,
    /// The loopback address the daemon's gate admitted.
    pub target: std::net::SocketAddr,
    /// A held broker call: the broker socket the daemon's gate admitted for `owner`; `target`
    /// is then unused. Only sent to the host on [`BROKER_SOCKET_NAME`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub broker: Option<PathBuf>,
    /// A pipe this machine dialed: the client's connection came with the header by descriptor,
    /// and the stream is the first circuit. Only sent to the host on [`DIAL_SOCKET_NAME`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dial: Option<Dial>,
}

/// How the dial host gets another circuit stream for a pipe it holds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Dial {
    /// The daemon socket asked for a new stream (`_acpmux/remote.circuit`).
    pub daemon: PathBuf,
    /// That request's params: the far machine and the service.
    pub params: serde_json::Value,
    /// How many client bytes, read by the daemon and not yet carried, follow the header.
    #[serde(default)]
    pub pending: usize,
}

impl Dial {
    pub fn new(daemon: PathBuf, params: serde_json::Value) -> Self {
        Self { daemon, params, pending: 0 }
    }
}

/// The host's socket for the acpmux home `home`.
pub fn socket_path(home: &Path) -> PathBuf {
    home.join(SOCKET_NAME)
}

/// The broker-call host's socket for the acpmux home `home`.
pub fn broker_socket_path(home: &Path) -> PathBuf {
    home.join(BROKER_SOCKET_NAME)
}

/// The dial host's socket for the acpmux home `home`.
pub fn dial_socket_path(home: &Path) -> PathBuf {
    home.join(DIAL_SOCKET_NAME)
}

/// Whether the daemon hands held pipes to a pipe host (on unless `ACPMUX_PIPE_HOST=0`).
pub fn enabled() -> bool {
    std::env::var_os(SWITCH_ENV).is_none_or(|v| v != "0")
}

/// A connection to the pipe host at `socket`, its header sent; a host is started when none
/// listens. Err: no host could be reached, and the caller keeps the pipe itself.
pub async fn connect(socket: &Path, header: &Header) -> Result<UnixStream, String> {
    let mut conn = open(socket).await?;
    let mut line = serde_json::to_vec(header).map_err(|e| e.to_string())?;
    line.push(b'\n');
    conn.write_all(&line).await.map_err(|e| format!("the pipe host's header: {e}"))?;
    Ok(conn)
}

/// A connection to the pipe host at `socket`; a host is started when none listens.
async fn open(socket: &Path) -> Result<UnixStream, String> {
    match UnixStream::connect(socket).await {
        Ok(conn) => Ok(conn),
        Err(_) => {
            start(socket).await?;
            reach(socket).await
        }
    }
}

/// What [`hold_dialed`] gives back when no host took the pipe: the caller holds it itself.
pub struct NotHanded<S> {
    pub cli: std::os::unix::net::UnixStream,
    pub pending: Vec<u8>,
    pub first: S,
    pub why: String,
}

/// The daemon's half of a pipe it dialed: hand the client's connection `cli` (and `pending`, its
/// bytes this daemon read and did not carry) to the dial host, which holds the pipe from then on,
/// then carry `first` (the circuit this daemon dialed) to the host until either way ends. This
/// daemon's restart then ends only that first transport; the host redials through the next one.
pub async fn hold_dialed<S>(
    cli: std::os::unix::net::UnixStream,
    pending: Vec<u8>,
    mut dial: Dial,
    first: S,
) -> Result<(), NotHanded<S>>
where
    S: AsyncRead + AsyncWrite + Send + Unpin,
{
    let socket = dial_socket_path(&crate::config::home());
    let conn = match open(&socket).await.and_then(|conn| conn.into_std().map_err(|e| e.to_string()))
    {
        Ok(conn) => conn,
        Err(why) => return Err(NotHanded { cli, pending, first, why }),
    };
    dial.pending = pending.len();
    let unused = std::net::SocketAddr::from(([127, 0, 0, 1], 0));
    let header =
        Header { v: VERSION, owner: String::new(), target: unused, broker: None, dial: Some(dial) };
    let sent = tokio::task::spawn_blocking(move || {
        let handed = send_dial(&conn, &header, &cli, &pending);
        (conn, cli, pending, handed)
    })
    .await;
    let (conn, cli, pending, handed) = match sent {
        Ok(sent) => sent,
        Err(e) => {
            // The client's connection went with the task: nothing is left to hold.
            tracing::warn!("pipe host: a dialed pipe's hand-off task ended: {e}");
            return Ok(());
        }
    };
    match handed {
        Handed::Not(why) => return Err(NotHanded { cli, pending, first, why }),
        // The host has the client's connection; this daemon's copy closes, never shut down.
        Handed::Sent => drop(cli),
        Handed::Partly(why) => {
            tracing::warn!("pipe host: a dialed pipe's hand-off broke after its descriptor: {why}");
            return Ok(());
        }
    }
    let host = match conn.set_nonblocking(true).and_then(|()| UnixStream::from_std(conn)) {
        Ok(host) => host,
        Err(e) => {
            tracing::warn!("pipe host: a dialed pipe's first transport: {e}");
            return Ok(());
        }
    };
    bridge(first, host).await;
    Ok(())
}

async fn reach(socket: &Path) -> Result<UnixStream, String> {
    let deadline = tokio::time::Instant::now() + START_WAIT;
    let mut wait = Duration::from_millis(10);
    loop {
        match UnixStream::connect(socket).await {
            Ok(conn) => return Ok(conn),
            Err(e) if tokio::time::Instant::now() >= deadline => {
                return Err(format!("the pipe host did not listen within {START_WAIT:?}: {e}"));
            }
            Err(_) => {
                tokio::time::sleep(wait).await;
                wait = (wait * 2).min(Duration::from_millis(200));
            }
        }
    }
}

/// The last host this daemon started: kept so it is reaped (`try_wait`) when the next one
/// starts, never left a zombie past that.
static STARTED: std::sync::Mutex<Option<cmux_process::Child>> = std::sync::Mutex::new(None);

/// How a dial header went to the host.
enum Handed {
    /// Header, descriptor and pending bytes all sent.
    Sent,
    /// Nothing was sent: the caller still holds the client's connection alone.
    Not(String),
    /// The descriptor went, and then the write broke: the host may hold the client already.
    Partly(String),
}

/// Send `header` with the client's connection `cli` attached (`SCM_RIGHTS`), then `pending`.
fn send_dial(
    conn: &std::os::unix::net::UnixStream,
    header: &Header,
    cli: &std::os::unix::net::UnixStream,
    pending: &[u8],
) -> Handed {
    use std::io::Write as _;
    use std::os::fd::AsRawFd as _;
    let mut line = match serde_json::to_vec(header) {
        Ok(line) => line,
        Err(e) => return Handed::Not(e.to_string()),
    };
    line.push(b'\n');
    if line.len() > HEADER_BYTES {
        return Handed::Not(format!("the dial header is {} bytes", line.len()));
    }
    let blocking =
        conn.set_nonblocking(false).and_then(|()| conn.set_write_timeout(Some(HEADER_WAIT)));
    if let Err(e) = blocking {
        return Handed::Not(e.to_string());
    }
    if let Err(e) = cmux_unix_socket::descriptor::send(conn, &line, cli.as_raw_fd()) {
        return Handed::Not(format!("the dial header: {e}"));
    }
    let mut writer = conn;
    match writer.write_all(pending).and_then(|()| conn.set_write_timeout(None)) {
        Ok(()) => Handed::Sent,
        Err(e) => Handed::Partly(format!("the pending bytes: {e}")),
    }
}

/// Start `acpmux __pipe-host SOCKET` in a session and a scope of its own.
async fn start(socket: &Path) -> Result<(), String> {
    let me = crate::self_command::SelfCommand::current()
        .map_err(|e| format!("this binary's path: {e}"))?;
    let mut child = me
        .process_command(&[std::ffi::OsStr::new(PIPE_HOST_ARG), socket.as_os_str()])
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .env_remove("RUST_LOG")
        // Its own session: it outlives the daemon and is in no harness's process group.
        .new_session()
        .spawn()
        .map_err(|e| format!("start the pipe host: {e}"))?;
    child.detach("the pipe host keeps held pipes through this daemon's restart");
    let pid = child.id();
    {
        let mut started = STARTED.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(mut last) = started.take() {
            let _ = last.try_wait();
        }
        *started = Some(child);
    }
    crate::agent_host::scope::place(pid).await;
    Ok(())
}

/// Entry point of `acpmux __pipe-host SOCKET`.
pub fn main(args: &[std::ffi::OsString]) -> anyhow::Result<()> {
    let socket = args
        .first()
        .map(PathBuf::from)
        .ok_or_else(|| anyhow::anyhow!("usage: acpmux {PIPE_HOST_ARG} SOCKET"))?;
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    runtime.block_on(async move {
        let Some(listener) = bind(&socket)? else {
            // Another host serves this socket.
            return Ok(());
        };
        let ended = serve(listener, Parking::new(RESUME_GRACE), IDLE_EXIT).await;
        // The path this host listened on at the end: its draining path once it handed over, so
        // the socket a host on the new build bound since stays.
        let _ = std::fs::remove_file(ended.unwrap_or(socket));
        Ok(())
    })
}

/// Bind `socket`, or None when a live host already serves it. A stale file is replaced.
pub fn bind(socket: &Path) -> std::io::Result<Option<UnixListener>> {
    use std::os::unix::fs::PermissionsExt as _;
    match UnixListener::bind(socket) {
        Ok(listener) => {
            std::fs::set_permissions(socket, std::fs::Permissions::from_mode(0o600))?;
            Ok(Some(listener))
        }
        Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
            if std::os::unix::net::UnixStream::connect(socket).is_ok() {
                return Ok(None);
            }
            std::fs::remove_file(socket)?;
            let listener = UnixListener::bind(socket)?;
            std::fs::set_permissions(socket, std::fs::Permissions::from_mode(0o600))?;
            Ok(Some(listener))
        }
        Err(e) => Err(e),
    }
}

pub use crate::exe_handover::ExeWatch;

/// Serve held-pipe streams on `listener` into `parking` until no pipe and no stream was held
/// for `idle`.
pub async fn serve(
    listener: UnixListener,
    parking: Arc<Parking<TcpStream>>,
    idle: Duration,
) -> Option<PathBuf> {
    serve_watching(listener, parking, idle, ExeWatch::current()).await
}

/// [`serve`], handing over once the binary `watch` names is replaced (module docs). Returns the
/// path the host listened on when it ended.
pub async fn serve_watching(
    listener: UnixListener,
    parking: Arc<Parking<TcpStream>>,
    idle: Duration,
    watch: Option<ExeWatch>,
) -> Option<PathBuf> {
    let brokers: Arc<Parking<DuplexStream>> = Parking::new(RESUME_GRACE);
    let streams = Arc::new(AtomicUsize::new(0));
    let mut listening: Option<PathBuf> =
        listener.local_addr().ok().and_then(|addr| addr.as_pathname().map(Path::to_path_buf));
    // pipe-host.log beside the socket: the host runs with no stderr, so a debug line is never seen.
    let log: Option<PathBuf> = listening.as_ref().map(|path| path.with_extension("log"));
    // The live socket path: a host that is not draining hands unknown resumes on from it.
    let live = listening.clone();
    let mut draining = false;
    // Each stream's task; dropped with the host when it ends.
    let tasks = cmux_scope::Scope::new("pipe host");
    let mut idle_at = tokio::time::Instant::now() + idle;
    loop {
        let now = tokio::time::Instant::now();
        let wake = if draining { now + DRAIN_CHECK } else { idle_at.min(now + EXE_CHECK) };
        let accepted = tokio::time::timeout_at(wake, listener.accept()).await;
        if !draining && watch.as_ref().is_some_and(ExeWatch::replaced) {
            draining = hand_over(&mut listening, log.as_deref(), streams.load(Ordering::SeqCst));
        }
        let empty =
            || streams.load(Ordering::SeqCst) == 0 && parking.is_empty() && brokers.is_empty();
        match accepted {
            Ok(Ok((conn, _))) => {
                idle_at = tokio::time::Instant::now() + idle;
                if !same_user(&conn) {
                    continue;
                }
                let (parking, brokers) = (parking.clone(), brokers.clone());
                let streams = streams.clone();
                let log = log.clone();
                // Only a host that is not draining hands resumes on, so one never loops.
                let forward_from = if draining { None } else { live.clone() };
                streams.fetch_add(1, Ordering::SeqCst);
                tasks.spawn_named("pipe host stream", async move {
                    let ran = match read_header_fd(conn).await {
                        Ok((header, cli, conn)) => {
                            carry(
                                BufReader::new(conn),
                                header,
                                cli,
                                &parking,
                                &brokers,
                                forward_from.as_deref(),
                            )
                            .await
                        }
                        Err(why) => Err(why),
                    };
                    tracing::debug!("pipe host: a stream ended: {ran:?}");
                    note_ended(log.as_deref(), &ran);
                    streams.fetch_sub(1, Ordering::SeqCst);
                });
            }
            Ok(Err(e)) => {
                tracing::warn!("pipe host: accept: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            Err(_) if draining => {
                if empty() {
                    note(log.as_deref(), "pipe host: drained after its binary was replaced");
                    return listening;
                }
            }
            Err(_) => {
                if tokio::time::Instant::now() >= idle_at {
                    if empty() {
                        return listening;
                    }
                    idle_at = tokio::time::Instant::now() + idle;
                }
            }
        }
    }
}

/// Move this host's socket aside to `SOCKET.draining-PID`, so the next dial starts a host on
/// the new build. False when it could not be moved: the host then serves on as before.
fn hand_over(listening: &mut Option<PathBuf>, log: Option<&Path>, streams: usize) -> bool {
    let Some(live) = listening.clone() else {
        return false;
    };
    let mut name = live.clone().into_os_string();
    name.push(format!("{DRAINING}{}", std::process::id()));
    let aside = PathBuf::from(name);
    match std::fs::rename(&live, &aside) {
        Ok(()) => {
            note(
                log,
                &format!(
                    "pipe host: its binary was replaced; {streams} streams drain on {}, new ones go to a host on the new build",
                    aside.display()
                ),
            );
            *listening = Some(aside);
            true
        }
        Err(e) => {
            note(log, &format!("pipe host: its binary was replaced but its socket stays: {e}"));
            false
        }
    }
}

/// The bound on pipe-host.log; past it the log moves to pipe-host.log.1 and starts again.
const LOG_BYTES: u64 = 1024 * 1024;

/// One line in `log` for a stream that ended any way but a finished pipe (a bad header, a
/// loopback target that refused, a resume of no such pipe, a break), with no debug flag.
fn note_ended(log: Option<&Path>, ran: &Result<(), String>) {
    let why = match ran {
        Ok(()) => return,
        Err(why) if why == "Finished" => return,
        Err(why) => why,
    };
    note(log, &format!("pipe host: a stream ended before its pipe finished: {why}"));
}

/// One line in `log`, bounded as [`LOG_BYTES`] says.
fn note(log: Option<&Path>, line: &str) {
    use std::io::Write as _;
    let Some(log) = log else {
        return;
    };
    if std::fs::metadata(log).is_ok_and(|meta| meta.len() > LOG_BYTES) {
        let _ = std::fs::rename(log, log.with_extension("log.1"));
    }
    let at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0);
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(log) {
        let _ = writeln!(file, "{at} {line}");
    }
}

/// Only this user's processes may use the host (the socket is 0600 in a private home; this
/// checks it again by the peer's credentials).
fn same_user(conn: &UnixStream) -> bool {
    // SAFETY: getuid has no preconditions.
    let me = unsafe { libc::getuid() };
    crate::server::stream_peer_uid(conn) == Some(me)
}

/// One held-pipe stream after its header (and the client's connection a dial header came with):
/// the pipe it opens or resumes.
async fn carry(
    mut conn: BufReader<UnixStream>,
    header: Header,
    cli: Option<std::os::fd::OwnedFd>,
    parking: &Arc<Parking<TcpStream>>,
    brokers: &Arc<Parking<DuplexStream>>,
    forward_from: Option<&Path>,
) -> Result<(), String> {
    if header.v != VERSION {
        return Err(format!("header version {} is not {VERSION}", header.v));
    }
    if let Some(dial) = header.dial {
        // A dialed pipe is held here, never handed to a draining host: no handshake is read first.
        let cli = cli.ok_or("a dial header came with no client connection")?;
        return carry_dial(conn, dial, cli).await;
    }
    // The resume handshake, read here so a resume of a pipe a draining host holds goes there.
    let mut hello = [0u8; resume_hold::HANDSHAKE_LEN];
    tokio::time::timeout(HEADER_WAIT, conn.read_exact(&mut hello))
        .await
        .map_err(|_| "no resume handshake in time".to_owned())?
        .map_err(|e| format!("the resume handshake: {e}"))?;
    if let (Some(token), Some(live)) = (resume_hold::named_pipe(&hello), forward_from) {
        let here = match header.broker {
            Some(_) => brokers.holds(&token, &header.owner),
            None => parking.holds(&token, &header.owner),
        };
        if !here && let Some((mut drainer, answer)) = forward(live, &header, &hello).await {
            // The dialer reads the draining host's answer as this host's; the rest is carried.
            conn.write_all(&answer).await.map_err(|e| format!("a forwarded answer: {e}"))?;
            let carried = tokio::io::copy_bidirectional(&mut conn, &mut drainer).await;
            return match carried {
                Ok(_) => Err("Finished".into()),
                Err(e) => Err(format!("a resume carried to a draining host: {e}")),
            };
        }
    }
    let conn = Prefixed { prefix: hello, at: 0, inner: conn };
    drop(cli);
    if let Some(socket) = header.broker {
        // A held broker call: the budgeted relay to the broker's socket the daemon's gate
        // admitted for this owner, opened here so it outlives the daemon.
        let owner = header.owner.clone();
        let connect = || {
            let (socket, owner) = (socket.clone(), owner.clone());
            async move { Ok::<_, std::io::Error>(crate::hub_carrier::broker::relay(socket, owner)) }
        };
        let ran = brokers.serve(conn, &header.owner, connect).await;
        return Err(format!("{ran:?}"));
    }
    if !header.target.ip().is_loopback() {
        return Err(format!("{} is not a loopback target", header.target));
    }
    // The daemon bridges the dialer's resume handshake right behind the header, so the reader
    // may already hold its first bytes: the pipe is served from the reader, never its inner
    // stream, or those bytes are lost and the dialer reads EOF.
    let target = header.target;
    let connect = || async move {
        let local = TcpStream::connect(target).await?;
        let _ = local.set_nodelay(true);
        Ok::<_, std::io::Error>(local)
    };
    let ran = parking.serve(conn, &header.owner, connect).await;
    Err(format!("{ran:?}"))
}

/// The draining host (`LIVE.draining-PID`) that holds the pipe `hello` resumes, and its
/// answer: the connection to carry the rest of the stream to. None when none holds it.
async fn forward(
    live: &Path,
    header: &Header,
    hello: &[u8],
) -> Option<(UnixStream, [u8; resume_hold::HANDSHAKE_LEN])> {
    let dir = live.parent()?;
    let mut prefix = live.file_name()?.to_owned();
    prefix.push(DRAINING);
    let prefix = prefix.to_string_lossy().into_owned();
    let mut line = serde_json::to_vec(header).ok()?;
    line.push(b'\n');
    for entry in std::fs::read_dir(dir).ok()?.flatten() {
        if !entry.file_name().to_string_lossy().starts_with(&prefix) {
            continue;
        }
        // A draining host whose backlog is full would hold this dial: one that does not
        // take it in time is passed over like one that refused.
        let Ok(Ok(mut drainer)) =
            tokio::time::timeout(HEADER_WAIT, UnixStream::connect(entry.path())).await
        else {
            continue;
        };
        let asked = async {
            drainer.write_all(&line).await?;
            drainer.write_all(hello).await?;
            let mut answer = [0u8; resume_hold::HANDSHAKE_LEN];
            drainer.read_exact(&mut answer).await?;
            Ok::<_, std::io::Error>(answer)
        };
        let Ok(Ok(answer)) = tokio::time::timeout(HEADER_WAIT, asked).await else {
            continue;
        };
        if resume_hold::named_pipe(&answer).is_some() {
            return Some((drainer, answer));
        }
    }
    None
}

/// A stream whose first bytes were read already: they are read again first, then the rest.
struct Prefixed<T> {
    prefix: [u8; resume_hold::HANDSHAKE_LEN],
    at: usize,
    inner: T,
}

impl<T: AsyncRead + Unpin> AsyncRead for Prefixed<T> {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let this = &mut *self;
        if this.at < this.prefix.len() {
            let n = (this.prefix.len() - this.at).min(buf.remaining());
            buf.put_slice(&this.prefix[this.at..this.at + n]);
            this.at += n;
            return std::task::Poll::Ready(Ok(()));
        }
        std::pin::Pin::new(&mut this.inner).poll_read(cx, buf)
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for Prefixed<T> {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        std::pin::Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// A stream's header line, read a byte at a time so nothing past it is taken, and the descriptor
/// (the client's connection) a dial header comes with.
async fn read_header_fd(
    conn: UnixStream,
) -> Result<(Header, Option<std::os::fd::OwnedFd>, UnixStream), String> {
    let conn = conn.into_std().map_err(|e| e.to_string())?;
    let read = tokio::task::spawn_blocking(move || {
        let read = read_header_blocking(&conn);
        (conn, read)
    })
    .await
    .map_err(|e| format!("the header task: {e}"))?;
    let (conn, (line, cli)) = match read {
        (conn, Ok(read)) => (conn, read),
        (_, Err(why)) => return Err(why),
    };
    conn.set_nonblocking(true).map_err(|e| e.to_string())?;
    let conn = UnixStream::from_std(conn).map_err(|e| e.to_string())?;
    let header = serde_json::from_slice(&line).map_err(|e| format!("the header: {e}"))?;
    Ok((header, cli, conn))
}

fn read_header_blocking(
    conn: &std::os::unix::net::UnixStream,
) -> Result<(Vec<u8>, Option<std::os::fd::OwnedFd>), String> {
    let deadline = std::time::Instant::now() + HEADER_WAIT;
    conn.set_nonblocking(false).map_err(|e| e.to_string())?;
    let mut line = Vec::new();
    let mut cli = None;
    while line.last() != Some(&b'\n') {
        if line.len() >= HEADER_BYTES {
            return Err("no header line".into());
        }
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return Err("no header in time".into());
        }
        conn.set_read_timeout(Some(left)).map_err(|e| e.to_string())?;
        let (byte, fd) = cmux_unix_socket::descriptor::receive(conn, 1)
            .map_err(|e| format!("the header: {e}"))?;
        if let Some(fd) = fd {
            if cli.is_some() {
                return Err("a header came with more than one descriptor".into());
            }
            cli = Some(fd);
        }
        line.extend_from_slice(&byte);
    }
    conn.set_read_timeout(None).map_err(|e| e.to_string())?;
    Ok((line, cli))
}

/// A pipe this machine dialed: hold the client's connection `cli` here, `conn` (the daemon's
/// first circuit, bridged) its first transport and each `_acpmux/remote.circuit` stream after a
/// break the next ones, so the dialing daemon's restart costs the client a pause, never its
/// connection.
async fn carry_dial(
    mut conn: BufReader<UnixStream>,
    dial: Dial,
    cli: std::os::fd::OwnedFd,
) -> Result<(), String> {
    if dial.pending > PENDING_BYTES {
        return Err(format!("{} pending bytes is past the bound", dial.pending));
    }
    let mut pending = vec![0u8; dial.pending];
    tokio::time::timeout(HEADER_WAIT, conn.read_exact(&mut pending))
        .await
        .map_err(|_| "the pending bytes did not arrive in time".to_owned())?
        .map_err(|e| format!("the pending bytes: {e}"))?;
    let cli = std::os::unix::net::UnixStream::from(cli);
    cli.set_nonblocking(true).map_err(|e| e.to_string())?;
    let cli = UnixStream::from_std(cli).map_err(|e| e.to_string())?;
    let (read, write) = cli.into_split();
    let local = tokio::io::join(std::io::Cursor::new(pending).chain(read), write);
    let mut first = Some(conn);
    let circuits = Arc::new(Circuits::new(dial));
    let connect = || {
        let ready = first.take();
        let circuits = circuits.clone();
        async move {
            match ready {
                Some(ready) => Ok(ready),
                None => circuits.next().await,
            }
        }
    };
    let mut held = std::pin::pin!(cmux_remote::resume_hold::hold(local, connect, RESUME_GRACE));
    // Asked now, while the first circuit carries the pipe, so a break waits for no answer.
    let held = tokio::select! {
        held = &mut held => held,
        _ = circuits.learn() => held.await,
    };
    match held {
        cmux_remote::resume_hold::Held::Finished => Err("Finished".into()),
        cmux_remote::resume_hold::Held::Failed(why) => Err(why),
    }
}

/// The circuits of one held pipe, and whether its daemon said that it serves them.
struct Circuits {
    dial: Dial,
    /// Only a yes is kept. A daemon that says no may be a newer one after the next break.
    serves: AtomicBool,
}

impl Circuits {
    fn new(dial: Dial) -> Self {
        Self { dial, serves: AtomicBool::new(false) }
    }

    /// Asks the daemon what it serves, and keeps a yes.
    async fn learn(&self) -> Option<bool> {
        let said = lists_circuits(&self.dial.daemon).await;
        if said == Some(true) {
            self.serves.store(true, Ordering::Relaxed);
        }
        said
    }

    /// The next circuit after a break. A daemon that lists none is not asked for one; a daemon
    /// that gives no list is, as before the capability.
    async fn next(&self) -> Result<BufReader<UnixStream>, String> {
        if !self.serves.load(Ordering::Relaxed) && self.learn().await == Some(false) {
            return Err("the daemon does not serve circuits".into());
        }
        circuit(&self.dial).await
    }
}

/// Whether the capabilities of the daemon at `socket` name `remote-circuit-v1` or, for a daemon
/// from before that id, `remote-pipe-v1` (every build that has the method lists it). None: it
/// gives no list.
async fn lists_circuits(socket: &Path) -> Option<bool> {
    use crate::capabilities::{REMOTE_CIRCUIT, REMOTE_PIPE};
    let conn = tokio::time::timeout(CIRCUIT_WAIT, UnixStream::connect(socket)).await.ok()?.ok()?;
    let hello = async {
        let mut conn = BufReader::new(conn);
        let request = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": crate::rpc::method::INITIALIZE,
            "params": {"protocolVersion": 1, "clientInfo": {"name": "acpmux-pipe-host"}},
        });
        conn.get_mut().write_all(format!("{request}\n").as_bytes()).await.ok()?;
        let mut limited = conn.take(HELLO_REPLY_BYTES);
        let mut line = Vec::new();
        while limited.read_until(b'\n', &mut line).await.ok()? > 0 {
            let said: serde_json::Value = serde_json::from_slice(&line).ok()?;
            if said.get("id").and_then(serde_json::Value::as_u64) == Some(1) {
                let ids = said.pointer("/result/_meta/acpmux/capabilities")?.as_array()?;
                return Some(ids.iter().any(|id| id == REMOTE_CIRCUIT || id == REMOTE_PIPE));
            }
            line.clear();
        }
        None
    };
    tokio::time::timeout(CIRCUIT_WAIT, hello).await.ok()?
}

/// A new circuit stream for `dial`, from whichever daemon serves its socket now: the
/// `_acpmux/remote.circuit` request, its one-line answer, then the stream's bytes.
pub async fn circuit(dial: &Dial) -> Result<BufReader<UnixStream>, String> {
    let conn = tokio::time::timeout(CIRCUIT_WAIT, UnixStream::connect(&dial.daemon))
        .await
        .map_err(|_| "the daemon socket: no answer".to_string())?
        .map_err(|e| format!("the daemon socket: {e}"))?;
    let mut conn = BufReader::new(conn);
    let request = serde_json::json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": crate::remote_circuit::METHOD,
        "params": dial.params,
    });
    let mut line = serde_json::to_vec(&request).map_err(|e| e.to_string())?;
    line.push(b'\n');
    conn.get_mut().write_all(&line).await.map_err(|e| format!("the circuit request: {e}"))?;
    let mut reply = Vec::new();
    tokio::time::timeout(CIRCUIT_WAIT, async {
        let mut limited = (&mut conn).take(CIRCUIT_REPLY_BYTES);
        limited.read_until(b'\n', &mut reply).await
    })
    .await
    .map_err(|_| format!("the daemon did not answer the circuit within {CIRCUIT_WAIT:?}"))?
    .map_err(|e| format!("the circuit answer: {e}"))?;
    if reply.last() != Some(&b'\n') {
        return Err("the daemon ended before it answered the circuit".into());
    }
    let reply: serde_json::Value =
        serde_json::from_slice(&reply).map_err(|e| format!("the circuit answer: {e}"))?;
    if let Some(error) = reply.get("error") {
        let message = error.get("message").and_then(serde_json::Value::as_str).unwrap_or("refused");
        return Err(format!("the daemon refused the circuit: {message}"));
    }
    Ok(conn)
}

/// The daemon's half of one held-pipe stream: carry `stream` to the host until either way ends.
/// The pipe frames its own end, so a way that ends is a break: the other way stops too, and the
/// host parks the pipe at once rather than when its grace is out.
pub async fn bridge<S>(stream: S, host: UnixStream)
where
    S: AsyncRead + AsyncWrite + Send + Unpin,
{
    let (mut stream_read, mut stream_write) = tokio::io::split(stream);
    let (mut host_read, mut host_write) = host.into_split();
    tokio::select! {
        _ = tokio::io::copy(&mut stream_read, &mut host_write) => {}
        _ = tokio::io::copy(&mut host_read, &mut stream_write) => {}
    }
}

/// A header for a pipe owned by `owner` to `target`.
pub fn header(owner: &str, target: std::net::SocketAddr) -> Header {
    Header { v: VERSION, owner: owner.to_owned(), target, broker: None, dial: None }
}

/// A header for a held broker call owned by `owner` to the broker's `socket`.
pub fn broker_header(owner: &str, socket: &Path) -> Header {
    let unused = std::net::SocketAddr::from(([127, 0, 0, 1], 0));
    Header {
        v: VERSION,
        owner: owner.to_owned(),
        target: unused,
        broker: Some(socket.to_owned()),
        dial: None,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_pipe_host_tests.rs"]
mod tests;
