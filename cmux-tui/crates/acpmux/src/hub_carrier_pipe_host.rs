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

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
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
}

/// The host's socket for the acpmux home `home`.
pub fn socket_path(home: &Path) -> PathBuf {
    home.join(SOCKET_NAME)
}

/// The broker-call host's socket for the acpmux home `home`.
pub fn broker_socket_path(home: &Path) -> PathBuf {
    home.join(BROKER_SOCKET_NAME)
}

/// Whether the daemon hands held pipes to a pipe host (on unless `ACPMUX_PIPE_HOST=0`).
pub fn enabled() -> bool {
    std::env::var_os(SWITCH_ENV).is_none_or(|v| v != "0")
}

/// A connection to the pipe host at `socket`, its header sent; a host is started when none
/// listens. Err: no host could be reached, and the caller keeps the pipe itself.
pub async fn connect(socket: &Path, header: &Header) -> Result<UnixStream, String> {
    let mut conn = match UnixStream::connect(socket).await {
        Ok(conn) => conn,
        Err(_) => {
            start(socket).await?;
            reach(socket).await?
        }
    };
    let mut line = serde_json::to_vec(header).map_err(|e| e.to_string())?;
    line.push(b'\n');
    conn.write_all(&line).await.map_err(|e| format!("the pipe host's header: {e}"))?;
    Ok(conn)
}

/// Wait for a host just started to listen.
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
                    let ran = carry(conn, &parking, &brokers, forward_from.as_deref()).await;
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

/// One held-pipe stream: its header, then the pipe it opens or resumes.
async fn carry<T>(
    conn: T,
    parking: &Arc<Parking<TcpStream>>,
    brokers: &Arc<Parking<DuplexStream>>,
    forward_from: Option<&Path>,
) -> Result<(), String>
where
    T: AsyncRead + AsyncWrite + Send + Unpin,
{
    let mut conn = BufReader::new(conn);
    let header = read_header(&mut conn).await?;
    if header.v != VERSION {
        return Err(format!("header version {} is not {VERSION}", header.v));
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

async fn read_header<R: AsyncBufReadExt + Unpin>(conn: &mut R) -> Result<Header, String> {
    let mut line = Vec::new();
    let read = tokio::time::timeout(HEADER_WAIT, async {
        let mut limited = (&mut *conn).take(HEADER_BYTES as u64);
        limited.read_until(b'\n', &mut line).await
    })
    .await
    .map_err(|_| "no header in time".to_owned())?
    .map_err(|e| e.to_string())?;
    if read == 0 || line.last() != Some(&b'\n') {
        return Err("no header line".into());
    }
    serde_json::from_slice(&line).map_err(|e| format!("the header: {e}"))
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
    Header { v: VERSION, owner: owner.to_owned(), target, broker: None }
}

/// A header for a held broker call owned by `owner` to the broker's `socket`.
pub fn broker_header(owner: &str, socket: &Path) -> Header {
    let unused = std::net::SocketAddr::from(([127, 0, 0, 1], 0));
    Header { v: VERSION, owner: owner.to_owned(), target: unused, broker: Some(socket.to_owned()) }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_pipe_host_tests.rs"]
mod tests;
