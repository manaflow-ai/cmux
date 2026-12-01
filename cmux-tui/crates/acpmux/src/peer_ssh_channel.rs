//! A peer's stream rides its host's master as a channel, with no ssh process of its own.
//!
//! Before, every stream to an ssh peer (the link's tunnel, each path probe) was an `ssh -W` mux
//! client the daemon kept running for as long as the stream lived: one process per stream, on top
//! of the host's master. On Leo's Mac the daemon held 63 of them, and 50 more ssh sat orphaned
//! under launchd: a daemon that ends on SIGTERM (a NIGHTLY take-over, an update) never runs
//! `kill_on_drop`, and an `ssh -W` whose stdin closes keeps its channel up for as long as the
//! remote daemon holds the WebSocket open.
//!
//! Now the master listens for the stream itself: `ssh -O forward -L <sock>:127.0.0.1:PORT` asks
//! the master to bind a unix socket next to its ControlPath (`<key>.<port>`) and forward every
//! connection to it to the peer's port. The `-O` client exits as soon as the master answers, and
//! a stream is a plain `connect` to the socket: one master per host, no process per stream,
//! nothing to orphan. The socket is named by host and port, so there is at most one per pair; it
//! lives as long as the master, and the next daemon (a restart within `CONTROL_PERSIST_SECS`)
//! connects to it with no ssh spawn at all. A forward's listener holds no channel, so it does not
//! keep an idle master past its ControlPersist.
//!
//! Anything this cannot do (no master options, a socket path too long, a master that refuses the
//! forward, an older ssh) falls back to the `-W` client, as before. So does Windows, whose
//! daemon has no unix sockets to forward to: there a stream is always `-W`.

#[cfg(unix)]
use super::SOCKET_PATH_MAX;
use crate::peer::Peer;
use crate::peer::ssh_errors;
#[cfg(unix)]
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::time::Duration;

#[cfg(unix)]
/// How long the master gets to bind a forward (`ssh -O forward` is a local round trip).
const FORWARD_WITHIN: Duration = Duration::from_secs(10);

/// A stream's carrier: an `ssh -W` process, a channel of the host's master, or a channel of
/// the daemon's own connection to the host (`peer_ssh_direct.rs`; neither runs a process).
pub(crate) enum Tunnel {
    Process(tokio::process::Child),
    /// The task that carries the stream over its in-process channel; aborting it closes it.
    Direct(tokio::task::JoinHandle<()>),
    #[cfg(unix)]
    /// A handle on the stream's socket, so a stop ends the stream as killing `-W` did.
    Channel(std::os::unix::net::UnixStream),
}

impl Tunnel {
    /// End the stream now (a stop, a replaced link).
    pub(crate) fn end(&mut self) {
        match self {
            Self::Process(child) => {
                let _ = child.start_kill();
            }
            Self::Direct(task) => task.abort(),
            #[cfg(unix)]
            Self::Channel(stream) => {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
        }
    }

    /// The ssh process this stream holds, if any (tests count them).
    #[cfg(test)]
    pub(crate) fn is_process(&self) -> bool {
        matches!(self, Self::Process(_))
    }
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        // A Process ends by `kill_on_drop`; a Channel's socket closes with its last handle, but a
        // reader on the other handle must see it now; a Direct stream's task ends with it.
        match self {
            Self::Process(_) => {}
            Self::Direct(task) => task.abort(),
            #[cfg(unix)]
            Self::Channel(stream) => {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
        }
    }
}

#[cfg(unix)]
/// The socket of the master's forward to `port`: next to the master's own, when it fits.
pub(super) fn forward_path(master: &Path, port: u16) -> Option<PathBuf> {
    let mut name = master.file_name()?.to_os_string();
    name.push(format!(".{port}"));
    let path = master.with_file_name(name);
    // ssh binds the forward itself, at this exact path (no temporary name).
    (path.as_os_str().len() <= SOCKET_PATH_MAX + 17).then_some(path)
}

#[cfg(unix)]
/// The lock beside `local` (`<socket>.lock`), held while one stream asks for its forward;
/// None past `FORWARD_WITHIN` or when it cannot be made.
async fn forward_lock(local: &Path) -> Option<std::fs::File> {
    let mut name = local.as_os_str().to_os_string();
    name.push(".lock");
    let lock = crate::home_fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(PathBuf::from(name))
        .ok()?;
    let deadline = tokio::time::Instant::now() + FORWARD_WITHIN;
    loop {
        match lock.try_lock() {
            Ok(()) => return Some(lock),
            Err(std::fs::TryLockError::WouldBlock) if tokio::time::Instant::now() < deadline => {}
            Err(_) => return None,
        }
        tokio::time::sleep(super::MASTER_POLL).await;
    }
}

#[cfg(unix)]
/// A connected stream, its stop handle, and its failure class: a master that cannot reach the
/// port closes the stream before its first byte, which is what `-W` reports on stderr as
/// "connect failed" (`ssh_errors::FORWARD_REFUSED`, so the listener is read again).
fn channel(stream: tokio::net::UnixStream) -> Option<Opened> {
    let std = stream.into_std().ok()?;
    let handle = std.try_clone().ok()?;
    let stream = tokio::net::UnixStream::from_std(std).ok()?;
    let (seen, set) = tokio::sync::watch::channel(None);
    let errors = ssh_errors::Capture::Set(set);
    let stream = Watched { inner: stream, seen: Some(seen) };
    Some(Opened::Stream(Tunnel::Channel(handle), Box::new(stream), errors))
}

#[cfg(unix)]
/// The stream, telling its failure class whether it closed before its first byte.
struct Watched {
    inner: tokio::net::UnixStream,
    seen: Option<tokio::sync::watch::Sender<Option<Option<&'static str>>>>,
}

#[cfg(unix)]
impl tokio::io::AsyncRead for Watched {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let polled = std::pin::Pin::new(&mut self.inner).poll_read(cx, buf);
        if let std::task::Poll::Ready(read) = &polled
            && let Some(seen) = self.seen.take()
        {
            let got = matches!(read, Ok(())) && buf.filled().len() > before;
            seen.send_replace(Some((!got).then_some(ssh_errors::FORWARD_REFUSED)));
        }
        polled
    }
}

#[cfg(unix)]
impl tokio::io::AsyncWrite for Watched {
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

#[cfg(unix)]
/// What the channel path gave: a stream, or a failed login whose stderr says why.
enum Opened {
    Stream(Tunnel, crate::peer::carriers::BoxDuplex, ssh_errors::Capture),
    LoginFailed(ssh_errors::Capture),
}

#[cfg(unix)]
impl Peer {
    /// `spawn_tunnel`'s stream to `to` over the master, when that applies: a loopback IPv4 port.
    /// A failed login gives no carrier and a stream that ends at once, with the login's stderr as
    /// its failure class, so the caller reports it as it reports a failed `-W`.
    pub(in crate::peer) async fn channel_tunnel(
        &self,
        to: std::net::SocketAddr,
    ) -> Option<(Option<Tunnel>, crate::peer::carriers::BoxDuplex, ssh_errors::Capture)> {
        if to.ip() != std::net::IpAddr::from([127, 0, 0, 1]) {
            return None;
        }
        Some(match self.open_channel(to.port()).await? {
            Opened::Stream(carrier, stream, errors) => (Some(carrier), stream, errors),
            Opened::LoginFailed(errors) => {
                (None, Box::new(tokio::io::join(tokio::io::empty(), tokio::io::sink())), errors)
            }
        })
    }

    /// A stream to `port` on the machine over its master, logging the master in first when there
    /// is none. None: this path does not apply or failed short of the login (use `-W`).
    async fn open_channel(&self, port: u16) -> Option<Opened> {
        if !self.ssh_mux().channels {
            return None;
        }
        let master = self.master_path()?;
        let local = forward_path(&master, port)?;
        // A daemon before this one (or this one's last link) left the forward up: no spawn.
        if !master.exists()
            && let Some(capture) = self.log_in_master().await?
        {
            return Some(Opened::LoginFailed(capture));
        }
        if let Ok(stream) = tokio::net::UnixStream::connect(&local).await {
            return channel(stream);
        }
        // One forward per socket: streams that open at once (a link and its probes, a second
        // daemon in a handoff) wait for the first's, then connect to it.
        let _lock = forward_lock(&local).await?;
        let stale = match tokio::net::UnixStream::connect(&local).await {
            Ok(stream) => return channel(stream),
            // The file is there and nothing listens: its master ended or was replaced.
            Err(e) => e.kind() == std::io::ErrorKind::ConnectionRefused,
        };
        self.forward(&local, port, stale).await?;
        channel(tokio::net::UnixStream::connect(&local).await.ok()?)
    }

    /// Log the host's master in (`ssh -f -N`: it backgrounds once authenticated and persists
    /// `CONTROL_PERSIST_SECS` past its last channel). Some(stderr) when the login failed, None
    /// once the master's socket is there; the outer None when it could not run.
    async fn log_in_master(&self) -> Option<Option<ssh_errors::Capture>> {
        let (host, _) = self.ssh_parts()?;
        let mut command = self.ssh_command();
        command
            .args(login_argv(&host, self.ssh_connect_secs()))
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true);
        let login = self.begin_ssh_login(&command).await.ok()?;
        let Some(login) = login else {
            // Another ssh logged it in while this waited.
            return Some(None);
        };
        let mut child = command.spawn().ok()?;
        let errors = ssh_errors::Capture::start(child.stderr.take());
        let waited = login.wait(self, &mut child).await;
        if waited.is_ok() && self.master_path().is_some_and(|m| m.exists()) {
            // `-f` exits once the master is up; reap it without holding the stream on it.
            // timeout: a reap, not a bound: the master is already up and kill_on_drop ends a child that lingers.
            let _ = tokio::time::timeout(Duration::from_secs(1), child.wait()).await;
            return Some(None);
        }
        let _ = child.start_kill();
        Some(Some(errors))
    }

    /// Ask the master to listen at `local` and forward to the machine's `port`.
    async fn forward(&self, local: &Path, port: u16, stale: bool) -> Option<()> {
        let (host, _) = self.ssh_parts()?;
        // A forward socket no master listens on (its master ended or was replaced) is acpmux's
        // own file, under its private directory: the live master binds it again. A live one is
        // never removed (two streams opening at once share it).
        if stale {
            let _ = crate::home_fs::remove_file(local);
        }
        let mut command = self.ssh_command();
        command
            .args(forward_argv(&host, local.to_str()?, port))
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        let status = tokio::time::timeout(FORWARD_WITHIN, command.status()).await.ok()?.ok()?;
        status.success().then_some(())
    }
}

#[cfg(unix)]
/// `ssh ... -f -N -- DESTINATION`: log the host's master in and leave it in the background;
/// with the master options, it persists past its last channel.
fn login_argv(destination: &str, connect_secs: u64) -> [String; 8] {
    [
        "-o".into(),
        "BatchMode=yes".into(),
        "-o".into(),
        format!("ConnectTimeout={connect_secs}"),
        "-f".into(),
        "-N".into(),
        "--".into(),
        destination.to_owned(),
    ]
}

#[cfg(unix)]
/// `ssh -O forward -L LOCAL:127.0.0.1:PORT -- DESTINATION`: ask the host's master to listen at
/// the unix socket `local` and forward each connection to `port` on the machine.
fn forward_argv(destination: &str, local: &str, port: u16) -> [String; 6] {
    [
        "-O".into(),
        "forward".into(),
        "-L".into(),
        format!("{local}:127.0.0.1:{port}"),
        "--".into(),
        destination.to_owned(),
    ]
}

impl Peer {
    /// `spawn_tunnel`'s stream to `to` over the daemon's own connection to the host, when it
    /// takes this host's route (`peer_ssh_direct.rs`): no ssh process at all.
    pub(in crate::peer) async fn direct_tunnel(
        &self,
        to: std::net::SocketAddr,
    ) -> Option<(Tunnel, crate::peer::carriers::BoxDuplex, ssh_errors::Capture)> {
        let direct = self.ssh_direct_stream(to).await?;
        let (ours, mut theirs) = tokio::io::duplex(64 * 1024);
        // Owned by the peer's scope: its close ends a stream still carried (check-spawn-owner).
        let task = self.scope.spawn(async move {
            let super::direct::DirectStream { mut stream, lease } = direct;
            let _ = tokio::io::copy_bidirectional(&mut stream, &mut theirs).await;
            drop(lease);
        });
        // The channel is open: no ssh stderr to read a failure class from.
        let (_, set) = tokio::sync::watch::channel(Some(None));
        Some((Tunnel::Direct(task), Box::new(ours), ssh_errors::Capture::Set(set)))
    }
}

#[cfg(not(unix))]
impl Peer {
    /// Windows has no master channel to ride: every stream is an `ssh -W` client.
    pub(in crate::peer) async fn channel_tunnel(
        &self,
        _to: std::net::SocketAddr,
    ) -> Option<(Option<Tunnel>, crate::peer::carriers::BoxDuplex, ssh_errors::Capture)> {
        None
    }
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "peer_ssh_channel_tests.rs"]
mod tests;
