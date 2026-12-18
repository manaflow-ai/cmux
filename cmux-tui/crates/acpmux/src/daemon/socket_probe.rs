//! A daemon socket that drops every client slow to send is bound again.
//!
//! A fleet Mac, 2026-12-10: every `acpmux` command there failed with "daemon connection closed
//! while sending _acpmux/status: the daemon (pid N) is still running but dropped this
//! connection", through a daemon restart, while a raw JSON-RPC client that wrote its line in the
//! same instant it connected was answered. A client that waited 50 ms or more before its first
//! line read EOF or EPIPE on every connection; the CLI, which writes `initialize` and then its
//! request, lost the second write. The listener had come across two restarts by hand-over
//! (`daemon/listener_keeper.rs`, `daemon/listener_handover.rs`), so each restart served the same
//! broken socket again; the daemon logged nothing. `daemon shutdown` and a fresh start, which
//! binds the path anew, ended it: the same probe then read 0, 200 ms and 1 s all answered.
//!
//! The daemon now asks its own socket, as a slow client would, every [`PROBE_EVERY`]: connect,
//! wait [`SLOW_SENDER`], send `initialize`, read the answer. Two probes in a row that the socket
//! closes without an answer (never a slow or busy daemon: a timeout is not a drop) remove the
//! socket's entry, and the home watch binds it again (`daemon/socket_rebind.rs`): a fresh
//! listener, in the hand-over's kept copy too, with the clients' path unchanged.

use std::path::{Path, PathBuf};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// How often the daemon probes its own socket.
pub(super) const PROBE_EVERY: Duration = Duration::from_secs(60);

/// How long the probe waits between connecting and sending: past the 50 ms that broke the CLI.
pub(crate) const SLOW_SENDER: Duration = Duration::from_millis(200);

/// How long the probe waits for the answer. Past it the daemon is only slow: not a drop.
const ANSWER_WITHIN: Duration = Duration::from_secs(10);

const PROBE_LINE: &[u8] = b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientInfo\":{\"name\":\"acpmux-socket-probe\",\"version\":\"1\"}}}\n";

/// What one probe of the socket came to.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Probe {
    /// The socket answered a client that waited [`SLOW_SENDER`] before its line.
    Answered,
    /// The socket closed that client's connection without an answer: the broken socket.
    Dropped(String),
    /// No verdict: no connect, or no answer in time (a busy daemon).
    Unknown(String),
}

/// Probe `socket` as a client that waits `delay` before its first line.
pub(crate) async fn probe(socket: &Path, delay: Duration) -> Probe {
    // A daemon whose accept backlog is full can leave the connect waiting: bound it like the read.
    let mut stream =
        match tokio::time::timeout(ANSWER_WITHIN, tokio::net::UnixStream::connect(socket)).await {
            Ok(Ok(stream)) => stream,
            Ok(Err(e)) => return Probe::Unknown(format!("connect: {e}")),
            Err(_) => return Probe::Unknown("no connect in time".into()),
        };
    tokio::time::sleep(delay).await;
    if let Err(e) = stream.write_all(PROBE_LINE).await {
        return match e.kind() {
            std::io::ErrorKind::BrokenPipe | std::io::ErrorKind::ConnectionReset => {
                Probe::Dropped(format!("the send after {} ms: {e}", delay.as_millis()))
            }
            _ => Probe::Unknown(format!("send: {e}")),
        };
    }
    let mut first = [0u8; 1];
    match tokio::time::timeout(ANSWER_WITHIN, stream.read(&mut first)).await {
        Ok(Ok(0)) => Probe::Dropped(format!(
            "closed without an answer to a line sent {} ms after connecting",
            delay.as_millis()
        )),
        Ok(Ok(_)) => Probe::Answered,
        Ok(Err(e)) if e.kind() == std::io::ErrorKind::ConnectionReset => {
            Probe::Dropped(format!("reset before an answer: {e}"))
        }
        Ok(Err(e)) => Probe::Unknown(format!("read: {e}")),
        Err(_) => Probe::Unknown("no answer in time".into()),
    }
}

/// Spawns [`watch`] on `scope` only when the listener was handed over from a previous daemon.
pub(super) fn spawn_if_handed(
    scope: &cmux_scope::Scope,
    socket: PathBuf,
    handed: bool,
) -> Option<super::AbortOnDrop> {
    handed.then(|| {
        let task = scope.spawn_until_cancelled("socket probe", watch(socket));
        super::AbortOnDrop(task.abort_handle())
    })
}

/// Probe this daemon's handed-over `socket` every [`PROBE_EVERY`] until it answers a slow sender
/// once (proving the handed-over listener is healthy) or drops two probes in a row (removing its
/// entry so the home watch binds a fresh listener).
pub(super) async fn watch(socket: PathBuf) {
    let mut dropped = 0u32;
    loop {
        tokio::time::sleep(PROBE_EVERY).await;
        match probe(&socket, SLOW_SENDER).await {
            Probe::Answered => return,
            Probe::Unknown(why) => tracing::debug!("socket probe: no verdict: {why}"),
            Probe::Dropped(why) => {
                dropped += 1;
                if dropped < 2 {
                    tracing::warn!(
                        "socket probe: the daemon socket dropped a slow client ({why}); probing again"
                    );
                    continue;
                }
                tracing::error!(
                    socket = %socket.display(),
                    "the daemon socket drops every client slow to send ({why}); binding it again"
                );
                match crate::home_fs::remove_file(&socket) {
                    Ok(()) => return,
                    Err(e) => {
                        tracing::warn!("socket probe: could not remove the socket entry: {e}")
                    }
                }
            }
        }
    }
}
