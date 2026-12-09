//! A Windows host's local IPC: the daemon's link socket and the mux owner's
//! socket over `cmux::local_socket`, in place of the Unix socket and its
//! kernel uid check.
//!
//! The transport is AF_UNIX (uds_windows), the one the cmux daemon and
//! acpmux already use on Windows, so one copy of the same-user rules serves
//! all three: the socket directory gets an owner-only protected DACL (a wider
//! existing one is refused), and every accepted peer's token must be our user,
//! at Medium integrity or above, outside an AppContainer. A connect refuses a
//! socket file our user does not own.
//!
//! Tokio has no AF_UNIX stream on Windows. Each connection is spliced to a
//! `tokio::io::duplex` by two blocking threads, one per direction, as acpmux's
//! hub carrier does (`acpmux/src/hub_carrier_session_windows.rs`); the accept
//! is a blocking thread that hands each verified peer to an async task.

use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use cmux::local_socket::{Listener, PeerIdentity, Stream};
use cmux_scope::Scope;
use cmux_tui_util::backoff::Backoff;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};
use tokio::sync::{Semaphore, mpsc, watch};
use tokio::task::JoinHandle;

use crate::crypto::{InboundAuthEvidence, VerifiedKernelPeer};
use crate::daemon::{DaemonError, InboundLink, RemoteDaemon};
use crate::provider::LengthDelimitedLink;

/// The duplex's buffer, and each blocking read's.
const SPLICE_BYTES: usize = 64 * 1024;
/// Concurrent local links, as the Unix listener allows.
const MAX_LOCAL_CONNECTIONS: usize = 64;
const ACCEPT_RETRY_INITIAL_DELAY: Duration = Duration::from_millis(10);
const ACCEPT_RETRY_MAX_DELAY: Duration = Duration::from_millis(250);
/// How long a shutdown waits for the listener task and its links to end
/// after they are cancelled; one still running then is aborted.
const CLOSE_DEADLINE: Duration = Duration::from_secs(2);

/// The daemon's listening link socket. Its scope owns the listener task and
/// every link task; `shutdown` cancels and joins them. Dropping it instead
/// stops the accept thread, removes the socket file and cancels the tasks.
pub struct LocalSocketServer {
    path: PathBuf,
    stopping: Arc<AtomicBool>,
    scope: Scope,
    task: Option<JoinHandle<Result<(), DaemonError>>>,
}

impl LocalSocketServer {
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub async fn shutdown(mut self) -> Result<(), DaemonError> {
        self.stop_accepting();
        let report = self.scope.close(CLOSE_DEADLINE).await;
        let result = match self.task.take() {
            Some(task) => task.await.map_err(|error| {
                DaemonError::Protocol(format!("local socket listener task failed: {error}"))
            })?,
            None => Ok(()),
        };
        if !report.joined() {
            return Err(DaemonError::Protocol(format!("local socket listener close: {report}")));
        }
        result
    }

    /// Ends the blocking accept: it returns on the next connection, so this
    /// makes one, which the thread sees with `stopping` set and drops.
    fn stop_accepting(&self) {
        if !self.stopping.swap(true, Ordering::SeqCst) {
            let _ = cmux::local_socket::connect(&self.path);
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

impl Drop for LocalSocketServer {
    fn drop(&mut self) {
        self.stop_accepting();
    }
}

/// Binds `path` (its directory made owner-only, or refused when wider) and
/// serves each same-user peer as a kernel-evidenced link of `daemon`, the
/// Windows twin of `daemon::serve_unix_with_shutdown`. A listener failure that
/// is not transient sends `true` on `owner_shutdown`.
pub async fn serve_local_with_shutdown(
    daemon: Arc<RemoteDaemon>,
    path: impl Into<PathBuf>,
    maximum_frame_bytes: usize,
    owner_shutdown: Option<watch::Sender<bool>>,
) -> Result<LocalSocketServer, DaemonError> {
    let path = path.into();
    let bind_path = path.clone();
    let listener = tokio::task::spawn_blocking(move || bind_owned(&bind_path))
        .await
        .map_err(|error| DaemonError::Protocol(format!("local socket bind task failed: {error}")))?
        .map_err(|error| {
            DaemonError::Protocol(format!("could not own local socket {}: {error}", path.display()))
        })?;
    let our_user_sid = cmux::local_socket::win::current_identity()
        .map_err(|error| DaemonError::Protocol(format!("could not read our token user: {error}")))?
        .user_sid;
    let stopping = Arc::new(AtomicBool::new(false));
    let (accepted_tx, mut accepted_rx) = mpsc::channel::<io::Result<(Stream, PeerIdentity)>>(1);
    let thread_stopping = stopping.clone();
    // task-owner: the LocalSocketServer; ends when `stopping` is set (the
    // wake-up connect), the receiving task is gone, or accept fails for good.
    std::thread::Builder::new()
        .name("remote-local-accept".into())
        .spawn(move || accept_loop(&listener, &thread_stopping, &accepted_tx))
        .map_err(|error| DaemonError::Protocol(format!("local socket accept thread: {error}")))?;
    let scope = Scope::new("remote local socket listener");
    let links = scope.child("remote local socket links");
    let stop = scope.cancelled();
    let permits = Arc::new(Semaphore::new(MAX_LOCAL_CONNECTIONS));
    let task = scope.spawn_named("remote-local-accept", async move {
        tokio::pin!(stop);
        let ended = loop {
            let (stream, peer) = tokio::select! {
                () = &mut stop => break Ok(()),
                accepted = accepted_rx.recv() => match accepted {
                    Some(Ok(accepted)) => accepted,
                    Some(Err(error)) => {
                        if let Some(owner_shutdown) = &owner_shutdown {
                            let _ = owner_shutdown.send(true);
                        }
                        break Err(DaemonError::Protocol(format!(
                            "local socket accept failed: {error}"
                        )));
                    }
                    None => break Ok(()),
                },
            };
            let Ok(permit) = permits.clone().try_acquire_owned() else {
                let _ = stream.shutdown(std::net::Shutdown::Both);
                continue;
            };
            let (reader, writer) = tokio::io::split(splice(stream));
            let link =
                LengthDelimitedLink::new("local-daemon", maximum_frame_bytes, reader, writer);
            let Some(inbound) =
                InboundLink::same_user_local_socket_peer(Box::new(link), &peer, &our_user_sid)
            else {
                continue;
            };
            let daemon = daemon.clone();
            links.spawn_until_cancelled("remote-local-link", async move {
                let _permit = permit;
                let _ = daemon.accept(inbound).await;
            });
        };
        // The links end with the listener: cancelled and joined here, so
        // their scope is closed before it drops.
        let _ = links.close(CLOSE_DEADLINE).await;
        ended
    });
    Ok(LocalSocketServer { path, stopping, scope, task: Some(task) })
}

/// The blocking accept. A refused peer (another user, a sandbox) is dropped
/// and the loop goes on; a transient error waits a bounded backoff; any other
/// error is sent once and ends the loop.
fn accept_loop(
    listener: &Listener,
    stopping: &AtomicBool,
    accepted: &mpsc::Sender<io::Result<(Stream, PeerIdentity)>>,
) {
    let mut backoff =
        Backoff::new(ACCEPT_RETRY_INITIAL_DELAY, ACCEPT_RETRY_MAX_DELAY).with_jitter(0.0);
    loop {
        let result = listener.accept_with_peer();
        if stopping.load(Ordering::SeqCst) {
            return;
        }
        match result {
            Ok(pair) => {
                backoff.reset();
                if accepted.blocking_send(Ok(pair)).is_err() {
                    return;
                }
            }
            Err(error) if error.kind() == io::ErrorKind::PermissionDenied => {}
            Err(error) => match cmux_tui_util::backoff::accept_retry_delay(&mut backoff, &error) {
                Some(delay) => std::thread::sleep(delay),
                None => {
                    let _ = accepted.blocking_send(Err(error));
                    return;
                }
            },
        }
    }
}

/// `listen`, after removing a socket file no live listener answers on (a
/// daemon that crashed leaves its file). A live one is not replaced: the
/// caller holds the session's start lock, so a second binder is a bug or
/// another daemon, and both answer `AddrInUse`.
fn bind_owned(path: &Path) -> io::Result<Listener> {
    match cmux::local_socket::listen(path) {
        Ok(listener) => Ok(listener),
        Err(error) if error.kind() == io::ErrorKind::PermissionDenied => Err(error),
        Err(error) => {
            if std::fs::symlink_metadata(path).is_err() {
                return Err(error);
            }
            match cmux::local_socket::connect_same_user(path) {
                Ok(_) => Err(io::Error::new(
                    io::ErrorKind::AddrInUse,
                    format!("a live listener already serves {}", path.display()),
                )),
                Err(probe) if probe.kind() == io::ErrorKind::PermissionDenied => Err(probe),
                Err(_) => {
                    std::fs::remove_file(path)?;
                    cmux::local_socket::listen(path)
                }
            }
        }
    }
}

/// The socket at `path`, refused unless our token user owns the socket file,
/// as a duplex for tokio code (the sidecar's mux-control bridge).
pub async fn connect_owned(path: &Path) -> io::Result<DuplexStream> {
    let path = path.to_path_buf();
    let socket = tokio::task::spawn_blocking(move || cmux::local_socket::connect_same_user(&path))
        .await
        .map_err(io::Error::other)??;
    Ok(splice(socket))
}

/// The tokio end of a duplex whose other end is spliced to `socket`. Either
/// end closing ends both directions: a socket EOF or error drops the duplex
/// writer, and the tokio side's close ends the duplex reader, which shuts the
/// socket down.
fn splice(socket: Stream) -> DuplexStream {
    let (ours, theirs) = tokio::io::duplex(SPLICE_BYTES);
    let (mut from_tokio, mut to_tokio) = tokio::io::split(theirs);
    let runtime = tokio::runtime::Handle::current();
    let Ok(mut reader) = socket.try_clone() else {
        // No second handle: the tokio end sees EOF at once.
        return ours;
    };
    let mut writer = socket;
    // Socket -> tokio.
    // task-owner: the duplex's tokio end; ends on a socket EOF or error, or when that end closes.
    // A thread that cannot start drops its ends, which closes both directions.
    let up = runtime.clone();
    let _ = std::thread::Builder::new().name("remote-local-up".into()).spawn(move || {
        let mut buf = vec![0u8; SPLICE_BYTES];
        loop {
            let n = match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let Some(chunk) = buf.get(..n) else { break };
            if up.block_on(to_tokio.write_all(chunk)).is_err() {
                break;
            }
        }
        let _ = up.block_on(to_tokio.shutdown());
        let _ = reader.shutdown(std::net::Shutdown::Both);
    });
    // Tokio -> socket.
    // task-owner: the duplex's tokio end; ends when that end closes or the socket write fails.
    let _ = std::thread::Builder::new().name("remote-local-down".into()).spawn(move || {
        let mut buf = vec![0u8; SPLICE_BYTES];
        loop {
            let n = match runtime.block_on(from_tokio.read(&mut buf)) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let Some(chunk) = buf.get(..n) else { break };
            if writer.write_all(chunk).is_err() {
                break;
            }
        }
        let _ = writer.shutdown(std::net::Shutdown::Both);
    });
    ours
}

impl InboundAuthEvidence {
    /// Kernel evidence for a local socket peer whose token passes
    /// `cmux::local_socket::peer_allowed`: our user, Medium integrity or
    /// above, outside an AppContainer (the Windows twin of the uid check).
    pub(crate) fn verified_same_user_local_socket_peer(
        peer: &PeerIdentity,
        our_user_sid: &str,
    ) -> Option<Self> {
        cmux::local_socket::peer_allowed(peer, our_user_sid)
            .is_ok()
            .then_some(Self::Kernel(VerifiedKernelPeer {}))
    }
}
