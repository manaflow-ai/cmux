//! The far side of a held pipe (RFD 0127 cut 4): a kept circuit's stream that names
//! [`CircuitService::CmuxTuiResume`] reaches this machine's cmux-tui remote daemon (its sshd,
//! for `carrier-pipe`) through a `ResumablePipe` this process keeps in [`PARKING`]. When the
//! stream ends before the pipe does (the dialer's acpmux restarted, its circuit dropped), the
//! daemon's connection stays open for [`RESUME_GRACE`]. The dialer's next stream names the
//! pipe's token, and the bytes go on from what each end received (`cmux_remote::resume_hold`).
//!
//! Only the machine that opened a pipe resumes it: its owner is the stream's Noise-proven
//! `daemonId`. The gate admits each stream again, as it admits a plain
//! [`CircuitService::CmuxTui`] one.
//!
//! [`CircuitService::CmuxTuiResume`]: super::super::CircuitService::CmuxTuiResume
//! [`CircuitService::CmuxTui`]: super::super::CircuitService::CmuxTui

use std::future::Future;
use std::sync::{Arc, LazyLock};

use cmux_remote::resume_hold::{Parking, RESUME_GRACE};
use tokio::io::DuplexStream;
use tokio::net::TcpStream;

use super::super::{DUPLEX_BYTES, Incoming, ServiceRefusal};

/// This process's held pipes to its cmux-tui remote daemon, by token.
static PARKING: LazyLock<Arc<Parking<TcpStream>>> = LazyLock::new(|| Parking::new(RESUME_GRACE));

/// This machine's end of a held-pipe stream from `from` to the daemon on `port`, and the
/// serving of its other end (the caller runs it beside the stream), or why it may not have one.
pub(super) async fn open(
    incoming: &Incoming,
    from: Option<String>,
    port: u16,
) -> Result<(DuplexStream, impl Future<Output = ()> + Send + use<>), ServiceRefusal> {
    let gate = incoming.carrier.cmux_tui_gate().ok_or_else(|| {
        ServiceRefusal::new(
            "service.off",
            "this machine does not serve its cmux-tui remote daemon to its other machines",
        )
    })?;
    let Some(from) = from else {
        return Err(ServiceRefusal::new(
            "service.unknown_machine",
            "the circuit's machine key is not one this machine admitted",
        ));
    };
    let target = gate.admit(port).await?;
    let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
    let serving = async move {
        // The pipe's far end lives in the pipe host, so it outlives this daemon
        // (`hub_carrier_pipe_host.rs`); without one, in this process as before.
        #[cfg(unix)]
        if crate::hub_carrier_pipe_host::enabled() {
            use crate::hub_carrier_pipe_host as host;
            let socket = host::socket_path(&crate::config::home());
            match host::connect(&socket, &host::header(&from, target)).await {
                Ok(conn) => {
                    host::bridge(theirs, conn).await;
                    tracing::debug!(
                        port,
                        "hub carrier: a held pipe's stream to the pipe host ended"
                    );
                    return;
                }
                Err(e) => {
                    tracing::warn!(
                        port,
                        "hub carrier: no pipe host, this daemon holds the pipe: {e}"
                    );
                }
            }
        }
        let connect = || async move {
            let daemon = TcpStream::connect(target).await?;
            let _ = daemon.set_nodelay(true);
            Ok::<_, std::io::Error>(daemon)
        };
        let ran = PARKING.serve(theirs, &from, connect).await;
        tracing::debug!(port, "hub carrier: a held pipe's stream ended: {ran:?}");
    };
    Ok((ours, serving))
}

/// This machine's end of a held broker pipe from `from` ([`CircuitService::LaneGhBrokerResume`]):
/// the same broker socket and budget a plain broker stream gets (`hub_carrier_broker.rs`), with
/// the call's far end kept in the pipe host so it lives through this daemon updating to a new
/// build. Without a pipe host, this daemon holds it, as a plain held pipe.
///
/// [`CircuitService::LaneGhBrokerResume`]: super::super::CircuitService::LaneGhBrokerResume
pub(super) async fn open_broker(
    gate: Option<Arc<dyn super::super::broker::LaneGhBrokerGate>>,
    from: Option<String>,
) -> Result<(DuplexStream, impl Future<Output = ()> + Send + use<>), ServiceRefusal> {
    let (socket, from) = super::super::broker::admit_from(gate, from).await?;
    let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
    let serving = async move {
        #[cfg(unix)]
        {
            if crate::hub_carrier_pipe_host::enabled() {
                use crate::hub_carrier_pipe_host as host;
                let host_socket = host::broker_socket_path(&crate::config::home());
                match host::connect(&host_socket, &host::broker_header(&from, &socket)).await {
                    Ok(conn) => {
                        host::bridge(theirs, conn).await;
                        tracing::debug!(
                            "hub carrier: a held broker pipe's stream to the pipe host ended"
                        );
                        return;
                    }
                    Err(e) => {
                        tracing::warn!(
                            "hub carrier: no pipe host, this daemon holds the broker pipe: {e}"
                        );
                    }
                }
            }
            let connect = || {
                let (socket, from) = (socket.clone(), from.clone());
                async move { Ok::<_, std::io::Error>(super::super::broker::relay(socket, from)) }
            };
            let ran = BROKER_PARKING.serve(theirs, &from, connect).await;
            tracing::debug!("hub carrier: a held broker pipe's stream ended: {ran:?}");
        }
        #[cfg(not(unix))]
        drop((theirs, socket, from));
    };
    Ok((ours, serving))
}

/// This process's held broker pipes, by token, when no pipe host holds them.
#[cfg(unix)]
static BROKER_PARKING: LazyLock<Arc<Parking<DuplexStream>>> =
    LazyLock::new(|| Parking::new(RESUME_GRACE));
