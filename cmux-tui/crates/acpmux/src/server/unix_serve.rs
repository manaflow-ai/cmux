//! The daemon socket's accept loop and each connection it serves: one the listener accepted, or
//! one a previous daemon handed over at a take-over (`conn_handover.rs`, `conn_capture.rs`).

use super::*;

#[cfg(unix)]
pub async fn serve_unix_with_v2(
    hub: Arc<Hub>,
    listener: UnixListener,
    v2: Option<Arc<acpmux_core::life::V2>>,
) -> Result<()> {
    // The daemon's beat (`daemon/hung_holder.rs`), written as this loop accepts: no timer on an
    // idle daemon; a loop not polled, or failing every accept (EMFILE), writes none.
    let mut beat = crate::daemon::hung_holder::AcceptBeat::start();
    loop {
        let (stream, _) = match listener.accept().await {
            Ok(s) => s,
            Err(e) => {
                tracing::warn!("accept failed: {e}");
                tokio::time::sleep(accept_retry_delay(&e)).await;
                continue;
            }
        };
        beat.accepted();
        serve_accepted(hub.clone(), stream, v2.clone());
    }
}

/// Serve one connection of the daemon socket: one the listener accepted, or one the previous
/// daemon accepted and handed over at a take-over (`conn_handover.rs`). Its peer is read from
/// the socket either way, so it is the client's, and either way it must be this user.
#[cfg(unix)]
pub(crate) fn serve_accepted(
    hub: Arc<Hub>,
    stream: tokio::net::UnixStream,
    v2: Option<Arc<acpmux_core::life::V2>>,
) {
    serve_accepted_restored(hub, stream, v2, None);
}

/// [`serve_accepted`] of a connection handed over with the state its initialized client had
/// (`conn_capture.rs`).
#[cfg(unix)]
pub(crate) fn serve_accepted_restored(
    hub: Arc<Hub>,
    stream: tokio::net::UnixStream,
    v2: Option<Arc<acpmux_core::life::V2>>,
    restored: Option<serde_json::Value>,
) {
    // The socket's mode admits this user only; the peer's uid says so again (one
    // getsockopt, its pid read from the same answer below).
    if restored.is_some() {
        use std::os::fd::AsRawFd;
        let mut b = [0u8; 8];
        let n = unsafe {
            libc::recv(
                stream.as_raw_fd(),
                b.as_mut_ptr().cast(),
                8,
                libc::MSG_PEEK | libc::MSG_DONTWAIT,
            )
        };
        let err = std::io::Error::last_os_error();
        crate::daemon::trace_mark(&format!("restored peek n={n} err={err}"));
    }
    let cred = stream.peer_cred();
    // On macOS tokio reads the pid (LOCAL_PEERPID) in the same call, so a pid it cannot read lost
    // the uid too and refused a peer that is this user (a Nightly's customize chat never started:
    // "refused a socket peer that is not this user uid=None"). The uid alone decides.
    let uid = match &cred {
        Ok(c) => Some(c.uid()),
        Err(_) => {
            use std::os::fd::AsRawFd;
            unix_bind::peer_uid(stream.as_raw_fd())
        }
    };
    let cred_err = cred.as_ref().err().map(|e| e.to_string());
    let cred = cred.ok();
    // SAFETY: geteuid has no preconditions and cannot fail.
    let own = unsafe { libc::geteuid() };
    if !peer_uid_allowed(uid, own) {
        tracing::warn!(uid = ?uid, cred_err = ?cred_err, "refused a socket peer that is not this user");
        return;
    }
    tokio::spawn(async move {
        // Named by its audit token, read once here, never by pid.
        let peer = {
            use std::os::fd::AsRawFd;
            cmux_link::app_caller::peer_token(stream.as_raw_fd())
        };
        // A root peer of a Cloud machine's daemon may carry the person key (`daemon/provision.rs`).
        let provisioner = crate::daemon::provision::accept_provisioner(&stream);
        let socket_peer = cred
            .and_then(|c| c.pid())
            .and_then(|p| u32::try_from(p).ok())
            .map_or(SocketPeer::Unknown, SocketPeer::Pid);
        stream::serve_stream_from(hub, stream, peer, provisioner, socket_peer, v2, restored).await;
    });
}
