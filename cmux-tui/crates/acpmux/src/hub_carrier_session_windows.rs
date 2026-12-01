//! A session circuit on a Windows machine (Leo, 2026-11-29: "oh and we should be able to just
//! send commands to the remote machine by default, mac or linux or windows"): the cmux-tui
//! session daemon listens on an AF_UNIX socket there too (`cmux::local_socket`, uds_windows), but
//! tokio has no AF_UNIX stream on Windows. The circuit gets a `tokio::io::duplex` whose far end
//! two tasks splice to the socket, one per direction, so the carrier's `pump` serves it exactly as
//! it serves a unix socket on a Mac or Linux box. The tasks belong to this module's
//! `cmux_scope::Scope`; each blocking socket call runs on tokio's blocking pool, and the socket is
//! shut down once both tasks are gone, so a closed scope never leaves a read parked on it.
//!
//! The socket is reached only through `connect_same_user`: a socket file another user owns is
//! refused, the same rule as the unix gate's `owned_socket` (`session_service.rs`).

use std::io::{Read, Write};
use std::path::Path;
use std::sync::{Arc, OnceLock};

use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

/// The duplex's buffer, and each blocking read's.
const SPLICE_BYTES: usize = 64 * 1024;

/// The owner of every session circuit's splice tasks.
fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("hub carrier windows session splices"))
}

/// The session socket at `path`, owned by this user, as a duplex the circuit carries.
pub(crate) async fn connect_session(path: &Path) -> std::io::Result<DuplexStream> {
    let path = path.to_path_buf();
    let socket = tokio::task::spawn_blocking(move || cmux::local_socket::connect_same_user(&path))
        .await
        .map_err(std::io::Error::other)??;
    Ok(splice(socket))
}

/// Shuts the socket down when the last splice task lets go of it, finished or aborted: that ends
/// a blocking read still parked on the other handle.
struct Closer(cmux::local_socket::Stream);

impl Drop for Closer {
    fn drop(&mut self) {
        let _ = self.0.shutdown(std::net::Shutdown::Both);
    }
}

/// The circuit's end of a duplex whose other end is spliced to `socket`. Either side's end ends
/// both directions: a socket EOF or error drops the duplex writer, and the circuit's close ends
/// the duplex reader, which shuts the socket down.
fn splice(socket: cmux::local_socket::Stream) -> DuplexStream {
    let (ours, theirs) = tokio::io::duplex(SPLICE_BYTES);
    let (mut from_circuit, mut to_circuit) = tokio::io::split(theirs);
    let (Ok(reader), Ok(closer)) = (socket.try_clone(), socket.try_clone()) else {
        // No second handle: the circuit's end sees the duplex end at once.
        return ours;
    };
    let closer = Arc::new(Closer(closer));
    let up_closer = Arc::clone(&closer);
    // Socket -> circuit.
    scope().spawn_named("session socket to circuit", async move {
        let _closer = up_closer;
        let mut reader = Some(reader);
        let mut buf = vec![0u8; SPLICE_BYTES];
        while let Some(mut socket) = reader.take() {
            let read = tokio::task::spawn_blocking(move || {
                let n = socket.read(&mut buf);
                (socket, buf, n)
            })
            .await;
            let Ok((socket, back, Ok(n @ 1..))) = read else { break };
            buf = back;
            let Some(chunk) = buf.get(..n) else { break };
            if to_circuit.write_all(chunk).await.is_err() {
                break;
            }
            reader = Some(socket);
        }
        let _ = to_circuit.shutdown().await;
    });
    // Circuit -> socket.
    scope().spawn_named("session circuit to socket", async move {
        let _closer = closer;
        let mut writer = Some(socket);
        let mut buf = vec![0u8; SPLICE_BYTES];
        while let Some(mut socket) = writer.take() {
            let n = match from_circuit.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let Some(chunk) = buf.get(..n).map(<[u8]>::to_vec) else { break };
            let wrote = tokio::task::spawn_blocking(move || {
                let wrote = socket.write_all(&chunk);
                (socket, wrote)
            })
            .await;
            let Ok((socket, Ok(()))) = wrote else { break };
            writer = Some(socket);
        }
    });
    ours
}

#[cfg(test)]
#[path = "hub_carrier_session_windows_tests.rs"]
mod tests;
