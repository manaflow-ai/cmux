//! One WireGuard tunnel shared by many client processes.
//!
//! A WireGuard key supports one live session: the server remembers the
//! endpoint of the last authenticated sender, so two processes handshaking
//! with the same key steal each other's traffic. The macOS app spawns one
//! `remote connect` sidecar per Cloud VM link, so those sidecars cannot each
//! own the tunnel. The hub owns it instead and exposes SOCKS5 CONNECT on an
//! owner-only Unix socket; each sidecar dials VPC addresses through the hub
//! with [`crate::provider::SocksDialer`].
//!
//! The hub is deliberately narrow: the Unix socket is `0600` and the peer's
//! uid is checked; with a [`HubClientToken`] a client must also present that
//! per-launch token (SOCKS5 username/password), so another program of the
//! same user that finds the socket still cannot reach the VMs' services. The
//! one exception is ssh ([`OPEN_PORTS`]): `cmux wg dial` (an ssh
//! `ProxyCommand`) reaches port 22 without the token, since ssh authenticates
//! both ends itself (the user's key, the host key pinned at enrollment).
//! CONNECT only, literal IP targets only, and only targets inside the
//! tunnel's routes. It
//! is a carrier, not an authority: the cmux Noise handshake still runs end to
//! end inside every tunneled connection.

use std::fmt;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use cmux_wg::{IpNetwork, WgError, WgNet};
use tokio::io::AsyncReadExt;
use tokio::net::UnixStream;
use tokio::sync::{Semaphore, oneshot};
use tokio::task::JoinSet;

use crate::admin::verify_unix_peer_owner;
pub use crate::provider::HubClientToken;
use crate::provider::socks::{
    self, COMMAND_CONNECT, REPLY_ADDRESS_TYPE_NOT_SUPPORTED, REPLY_COMMAND_NOT_SUPPORTED,
    REPLY_CONNECTION_REFUSED, REPLY_GENERAL_FAILURE, REPLY_HOST_UNREACHABLE,
    REPLY_NETWORK_UNREACHABLE, REPLY_NOT_ALLOWED, REPLY_SUCCEEDED, REPLY_TTL_EXPIRED, Target,
};
use crate::unix_socket::{OwnedUnixListener, UnixSocketCleanup, UnixSocketError};

/// Concurrent tunneled connections the hub serves. Each VM link uses at most
/// four lanes; this leaves room for many links plus reconnect overlap.
const MAX_HUB_CONNECTIONS: usize = 256;
/// A client that opens the socket must finish the SOCKS exchange within this
/// bound or it is dropped, so a stuck peer cannot pin a connection slot.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
/// The hub's own bound on one tunneled TCP connect. It sits under ssh's
/// `ConnectTimeout` (10 s, `carrier/ssh.rs`), which covers this connect plus
/// the ssh banner when `cmux wg dial` is the `ProxyCommand`: past this bound
/// the hub answers with why ([`connect_timeout_reply`]) while ssh is still
/// listening, instead of ssh giving up first with only "Connection timed out
/// during banner exchange".
pub(crate) const HUB_CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
/// How long the tunnel's driver may take to say when it last shook hands, for the reply to a
/// client whose connect timed out. It answers in one turn, or it is stuck.
const DRIVER_ANSWER_TIMEOUT: Duration = Duration::from_secs(2);
/// How long the driver is then asked once more before the hub ends as [`HubError::Tunnel`].
const DRIVER_CONFIRM_TIMEOUT: Duration = Duration::from_secs(10);

/// The hub's bounds; a test shortens them.
#[derive(Clone, Copy)]
struct HubTiming {
    connect: Duration,
    driver_answer: Duration,
    driver_confirm: Duration,
}

const TIMING: HubTiming = HubTiming {
    connect: HUB_CONNECT_TIMEOUT,
    driver_answer: DRIVER_ANSWER_TIMEOUT,
    driver_confirm: DRIVER_CONFIRM_TIMEOUT,
};

/// A WireGuard session older than this cannot carry data (boringtun's
/// `REJECT_AFTER_TIME`): a handshake that long ago is no handshake now.
const SESSION_LIFETIME: Duration = Duration::from_secs(180);

#[derive(Debug)]
pub enum HubError {
    Io(io::Error),
    /// The socket path could not be owned (bad directory, already leased).
    Socket(String),
    /// The tunnel's driver is gone or stuck: the hub still took clients, but no connect through it
    /// could ever finish (#86948). Only a new hub helps.
    Tunnel,
}

impl fmt::Display for HubError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => write!(formatter, "hub io: {error}"),
            Self::Socket(detail) => write!(formatter, "hub socket: {detail}"),
            Self::Tunnel => formatter.write_str("hub tunnel: its driver stopped answering"),
        }
    }
}

impl std::error::Error for HubError {}

impl From<UnixSocketError> for HubError {
    fn from(error: UnixSocketError) -> Self {
        match error {
            UnixSocketError::Io(error) => Self::Io(error),
            UnixSocketError::Protocol(detail) => Self::Socket(detail),
        }
    }
}

/// A running hub. Dropping it unlinks the socket and stops serving.
pub struct WireGuardHub {
    path: PathBuf,
    routes: Vec<IpNetwork>,
    socket_cleanup: Arc<UnixSocketCleanup>,
    shutdown: Option<oneshot::Sender<()>>,
    task: Option<tokio::task::JoinHandle<Result<(), HubError>>>,
}

impl fmt::Debug for WireGuardHub {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("WireGuardHub")
            .field("path", &self.path)
            .field("routes", &self.routes)
            .finish_non_exhaustive()
    }
}

impl WireGuardHub {
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Networks the hub will connect to, for the readiness report.
    pub fn routes(&self) -> &[IpNetwork] {
        &self.routes
    }

    /// Resolves once the hub ended by itself, with why: whoever runs it ends too, so that a new
    /// one takes its place.
    pub async fn ended(&mut self) -> HubError {
        let Some(task) = self.task.as_mut() else { return std::future::pending().await };
        let result = task.await;
        self.task = None;
        match result {
            Ok(Err(error)) => error,
            Ok(Ok(())) => HubError::Socket("hub listener ended".into()),
            Err(error) => HubError::Socket(format!("hub listener task failed: {error}")),
        }
    }

    /// Stop accepting, end every tunneled connection, and unlink the socket.
    pub async fn shutdown(mut self) -> Result<(), HubError> {
        if let Some(shutdown) = self.shutdown.take() {
            let _ = shutdown.send(());
        }
        let result = match self.task.take() {
            Some(task) => task
                .await
                .map_err(|error| HubError::Socket(format!("hub listener task failed: {error}")))?,
            None => Ok(()),
        };
        let _ = self.socket_cleanup.unlink();
        result
    }
}

impl Drop for WireGuardHub {
    fn drop(&mut self) {
        // The listener lives in the accept task; unlink here too because
        // aborting only schedules cancellation.
        let _ = self.socket_cleanup.unlink();
        if let Some(shutdown) = self.shutdown.take() {
            let _ = shutdown.send(());
        }
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}

/// Serve SOCKS5 CONNECT for `net` on the Unix socket at `path`. With a
/// `token`, only clients presenting it are served.
///
/// The parent directory is created `0700` if missing and must be owned by
/// this user and not writable by others without the sticky bit; the socket is
/// `0600`; a stale socket from a dead hub is replaced, a live one is refused.
pub async fn serve_wireguard_hub(
    net: Arc<WgNet>,
    path: impl Into<PathBuf>,
    token: Option<HubClientToken>,
) -> Result<WireGuardHub, HubError> {
    serve_with(net, path, token, TIMING).await
}

async fn serve_with(
    net: Arc<WgNet>,
    path: impl Into<PathBuf>,
    token: Option<HubClientToken>,
    timing: HubTiming,
) -> Result<WireGuardHub, HubError> {
    let path = path.into();
    let listener = OwnedUnixListener::bind(path.clone()).await?;
    let socket_cleanup = listener.cleanup();
    let routes = net.routes().to_vec();
    let (shutdown_tx, mut shutdown_rx) = oneshot::channel();
    let permits = Arc::new(Semaphore::new(MAX_HUB_CONNECTIONS));
    let task = tokio::spawn(async move {
        let mut accept_backoff = crate::unix_socket::accept_backoff();
        let mut connections = JoinSet::new();
        loop {
            tokio::select! {
                _ = &mut shutdown_rx => {
                    connections.shutdown().await;
                    return Ok(());
                }
                Some(lost) = connections.join_next(), if !connections.is_empty() => {
                    if matches!(lost, Ok(true)) {
                        connections.shutdown().await;
                        return Err(HubError::Tunnel);
                    }
                }
                accepted = listener.listener().accept() => {
                    let (stream, _) = match accepted {
                        Ok(accepted) => {
                            accept_backoff.reset();
                            accepted
                        }
                        Err(error) => {
                            let Some(delay) = cmux_tui_util::backoff::accept_retry_delay(&mut accept_backoff, &error) else {
                                return Err(HubError::Io(io::Error::new(
                                    error.kind(),
                                    format!("hub Unix listener accept failed: {error}"),
                                )));
                            };
                            // Bounded retry after a transient accept failure
                            // (descriptor exhaustion, aborted connection).
                            tokio::select! {
                                _ = &mut shutdown_rx => {
                                    connections.shutdown().await;
                                    return Ok(());
                                }
                                _ = tokio::time::sleep(delay) => {}
                            }
                            continue;
                        }
                    };
                    if verify_unix_peer_owner(&stream).is_err() {
                        continue;
                    }
                    let Ok(permit) = permits.clone().try_acquire_owned() else {
                        continue;
                    };
                    let net = Arc::clone(&net);
                    let token = token.clone();
                    connections.spawn(async move {
                        let served = serve_connection(&net, stream, token.as_ref(), timing).await;
                        drop(permit);
                        matches!(served, Ok(Served::Unfinished))
                            && driver_lost(&net, timing.driver_confirm).await
                    });
                }
            }
        }
    });
    Ok(WireGuardHub { path, routes, socket_cleanup, shutdown: Some(shutdown_tx), task: Some(task) })
}

/// The ports a client without the hub's token may reach: ssh only, which authenticates
/// both ends itself. The VMs' unauthenticated services (noVNC, the desktop hosts, dev
/// servers) need the token.
pub const OPEN_PORTS: &[u16] = &[22];

/// How one connection went.
#[derive(Debug, PartialEq, Eq)]
enum Served {
    Done,
    /// The tunnel's driver never finished the connect: the bound passed, the client left first, or
    /// the driver is gone.
    Unfinished,
}

/// Whether the tunnel's driver is gone, or leaves a question of one turn unanswered for `within`.
/// A tunnel without a session (this Mac offline, the peer away) still answers, and is not lost.
async fn driver_lost(net: &WgNet, within: Duration) -> bool {
    !matches!(tokio::time::timeout(within, net.time_since_last_handshake()).await, Ok(Ok(_)))
}

/// One SOCKS5 exchange, then a bidirectional copy until either side closes.
async fn serve_connection(
    net: &WgNet,
    mut stream: UnixStream,
    token: Option<&HubClientToken>,
    timing: HubTiming,
) -> Result<Served, socks::SocksError> {
    let greeted = tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        let greeting =
            socks::server_greet(&mut stream, token.map(HubClientToken::as_bytes), true).await?;
        if greeting == socks::Greeting::Refused {
            return Ok(None);
        }
        socks::server_read_request(&mut stream).await.map(|request| Some((greeting, request)))
    })
    .await
    .map_err(|_| socks::SocksError::Protocol("handshake timed out".into()))??;
    let Some((greeting, request)) = greeted else { return Ok(Served::Done) };

    if request.command != COMMAND_CONNECT {
        socks::server_reply(&mut stream, REPLY_COMMAND_NOT_SUPPORTED, None).await?;
        return Ok(Served::Done);
    }
    let target = match request.target {
        Target::Ip(address) => address,
        Target::Domain { .. } => {
            // The hub dials literal addresses only; names would need a
            // resolver inside the tunnel that nothing here provides.
            socks::server_reply(&mut stream, REPLY_ADDRESS_TYPE_NOT_SUPPORTED, None).await?;
            return Ok(Served::Done);
        }
    };
    let open_only = greeting == socks::Greeting::Open;
    if !net.routes_contain(target.ip()) || (open_only && !OPEN_PORTS.contains(&target.port())) {
        socks::server_reply(&mut stream, REPLY_NOT_ALLOWED, None).await?;
        return Ok(Served::Done);
    }
    // SOCKS clients wait for CONNECT to succeed before sending application
    // bytes. A client that leaves during the dial no longer owns a tunnel or
    // a hub slot; cancel here instead of waiting out the TCP SYN timeout.
    let mut premature = [0; 1];
    let connected = tokio::select! {
        result = tokio::time::timeout(timing.connect, net.connect(target)) => match result {
            Ok(result) => result,
            Err(_) => {
                // Bounded too: a stuck driver answers this no more than it did the connect.
                let asked = net.time_since_last_handshake();
                let answer = tokio::time::timeout(timing.driver_answer, asked).await;
                let last_handshake = answer.ok().and_then(Result::ok).flatten();
                // The client may have left by now.
                let reply = connect_timeout_reply(last_handshake);
                let _ = socks::server_reply(&mut stream, reply, None).await;
                return Ok(Served::Unfinished);
            }
        },
        read = stream.read(&mut premature) => {
            if read? != 0 {
                return Err(socks::SocksError::Protocol("data before CONNECT succeeded".into()));
            }
            return Ok(Served::Unfinished);
        }
    };
    let mut tunneled = match connected {
        Ok(tunneled) => tunneled,
        Err(error) => {
            let _ = socks::server_reply(&mut stream, reply_for(&error), None).await;
            let gone = matches!(error, WgError::Shutdown);
            return Ok(if gone { Served::Unfinished } else { Served::Done });
        }
    };
    socks::server_reply(&mut stream, REPLY_SUCCEEDED, Some(tunneled.local_addr())).await?;
    let _ = tokio::io::copy_bidirectional(&mut stream, &mut tunneled).await;
    Ok(Served::Done)
}

/// The reply to a connect that did not finish within [`HUB_CONNECT_TIMEOUT`],
/// split by whether the tunnel itself is up: with no live WireGuard session
/// to the VM (never a handshake, or the last one past [`SESSION_LIFETIME`])
/// it is `host unreachable` (`cmux wg dial` says "no WireGuard handshake with
/// the VM"); with one, the VM's TCP stack did not answer the SYN, which is
/// `TTL expired` ("TCP connect timed out after the WireGuard handshake"). A
/// refused connect is `connection refused` ([`reply_for`]).
pub(crate) fn connect_timeout_reply(last_handshake: Option<Duration>) -> u8 {
    match last_handshake {
        Some(age) if age < SESSION_LIFETIME => REPLY_TTL_EXPIRED,
        _ => REPLY_HOST_UNREACHABLE,
    }
}

fn reply_for(error: &WgError) -> u8 {
    match error {
        WgError::ConnectionRefused(_) => REPLY_CONNECTION_REFUSED,
        WgError::NoTunnelAddress(_) => REPLY_NETWORK_UNREACHABLE,
        _ => REPLY_GENERAL_FAILURE,
    }
}

#[cfg(test)]
#[path = "wireguard_hub_tests.rs"]
mod tests;
