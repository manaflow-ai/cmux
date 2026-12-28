//! A session circuit on a Windows machine (Leo, 2026-11-29: "oh and we should be able to just
//! send commands to the remote machine by default, mac or linux or windows"): the cmux-tui
//! session daemon listens on an AF_UNIX socket there too (`cmux::local_socket`, uds_windows), but
//! tokio has no AF_UNIX stream on Windows. The circuit gets a `tokio::io::duplex` whose far end
//! two blocking threads splice to the socket, one per direction, so the carrier's `pump` serves it
//! exactly as it serves a unix socket on a Mac or Linux box.
//!
//! The socket is reached only through `connect_same_user`: a socket file another user owns is
//! refused, the same rule as the unix gate's `owned_socket` (`session_service.rs`).

use cmux_scope::ThreadBuilderExt as _;
use std::io::{Read, Write};
use std::path::Path;

use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

/// The duplex's buffer, and each blocking read's.
const SPLICE_BYTES: usize = 64 * 1024;

/// The session socket at `path`, owned by this user, as a duplex the circuit carries.
pub(crate) async fn connect_session(path: &Path) -> std::io::Result<DuplexStream> {
    let path = path.to_path_buf();
    let socket = tokio::task::spawn_blocking(move || cmux::local_socket::connect_same_user(&path))
        .await
        .map_err(std::io::Error::other)??;
    Ok(splice(socket))
}

/// The circuit's end of a duplex whose other end is spliced to `socket`. Either side's end ends
/// both directions: a socket EOF or error drops the duplex writer, and the circuit's close ends
/// the duplex reader, which shuts the socket down.
fn splice(socket: cmux::local_socket::Stream) -> DuplexStream {
    let (ours, theirs) = tokio::io::duplex(SPLICE_BYTES);
    let (mut from_circuit, mut to_circuit) = tokio::io::split(theirs);
    let runtime = tokio::runtime::Handle::current();
    let Ok(mut reader) = socket.try_clone() else {
        // No second handle: the circuit's end sees the duplex end at once.
        return ours;
    };
    let mut writer = socket;
    // Socket -> circuit.
    // task-owner: the session circuit; ends on a socket EOF or error, or when the circuit closes.
    // A thread that cannot start drops its ends, which closes both directions.
    let up = runtime.clone();
    let _ = std::thread::Builder::new().name("hub-session-up".into()).spawn_erased(move || {
        let mut buf = vec![0u8; SPLICE_BYTES];
        loop {
            let n = match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let Some(chunk) = buf.get(..n) else { break };
            if up.block_on(to_circuit.write_all(chunk)).is_err() {
                break;
            }
        }
        let _ = up.block_on(to_circuit.shutdown());
        let _ = reader.shutdown(std::net::Shutdown::Both);
    });
    // Circuit -> socket.
    // task-owner: the session circuit; ends when the circuit closes or the socket write fails.
    let _ = std::thread::Builder::new().name("hub-session-down".into()).spawn_erased(move || {
        let mut buf = vec![0u8; SPLICE_BYTES];
        loop {
            let n = match runtime.block_on(from_circuit.read(&mut buf)) {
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

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_session_windows_tests.rs"]
mod tests;
