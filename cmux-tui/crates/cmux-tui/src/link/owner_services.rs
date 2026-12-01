//! The services a paired server's link gives its OWNER beyond the owner session
//! (`inbound.rs`): its loopback cmux-tui remote daemon ([`Service::RemoteDaemon`]) and, in
//! `computer_use_service.rs`, Computer Use calls ([`Service::ComputerUse`]).
//!
//! Who: only the owner (user and team of `server.json`'s `owner_session`, checked against the
//! identity of the WireGuard key's pairing record, never against the stream), the same rule as
//! the owner session, which already gives that peer the server's trusted local socket. So
//! neither service lets anyone do more than the owner session does. Without an `owner_session`
//! block a link serves neither. Every refusal is one [`OwnerServiceAnswer`] line, then the
//! stream ends, and it is returned so the link logs it.
//!
//! [`Service::RemoteDaemon`]: cmux_link::dial::Service::RemoteDaemon
//! [`Service::ComputerUse`]: cmux_link::dial::Service::ComputerUse

use cmux_link::dial::{
    MAX_LINE_BYTES, NOT_OWNER, OWNER_UNSET, OwnerServiceAnswer, REMOTE_DAEMON_UNSET,
    RemoteDaemonRequest, SERVICE_PORT, SERVICE_UNREACHABLE, line, parse_line,
};
use cmux_link::owner_session::{OwnerRefused, OwnerSession};
use cmux_link::stamp::LinkPeer;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};

use super::inbound::InboundRefused;
use super::lines::read_line;

/// Write one answer line; false when the peer is gone.
pub(super) async fn answer<S: AsyncWrite + Unpin>(
    stream: &mut S,
    answer: &OwnerServiceAnswer,
) -> bool {
    stream.write_all(line(answer).as_bytes()).await.is_ok() && stream.flush().await.is_ok()
}

/// The owner check every owner service makes first. A refusal is answered, then returned.
pub(super) async fn authorize<'a, S: AsyncWrite + Unpin>(
    stream: &mut S,
    peer: &LinkPeer,
    owner: Option<&'a OwnerSession>,
) -> Result<&'a OwnerSession, InboundRefused> {
    let refused = match owner {
        None => OwnerRefused::NotConfigured,
        Some(owner) => match owner.authorize(peer) {
            Ok(()) => return Ok(owner),
            Err(why) => why,
        },
    };
    let refusal = match refused {
        OwnerRefused::NotConfigured => OwnerServiceAnswer::refused(
            OWNER_UNSET,
            "that machine's server.json has no owner_session block, so its link serves its \
             owner nothing beyond files",
        ),
        _ => OwnerServiceAnswer::refused(
            NOT_OWNER,
            "that machine serves this only to its owner (the user and team its pairing names)",
        ),
    };
    answer(stream, &refusal).await;
    Err(InboundRefused::Owner(refused))
}

/// [`cmux_link::dial::Service::RemoteDaemon`]: the owner's stream to this machine's loopback
/// remote daemon, at the port the dialer names, which must be the configured one.
pub(super) async fn serve_remote_daemon<S>(
    mut stream: S,
    peer: &LinkPeer,
    owner: Option<&OwnerSession>,
) -> Result<(), InboundRefused>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let text = read_line(&mut stream, MAX_LINE_BYTES).await.map_err(|_| InboundRefused::BadHello)?;
    let request = parse_line::<RemoteDaemonRequest>(&text).ok_or(InboundRefused::BadHello)?;
    let owner = authorize(&mut stream, peer, owner).await?;
    let refusal = match owner.remote_daemon {
        None => Some(OwnerServiceAnswer::refused(
            REMOTE_DAEMON_UNSET,
            "that machine's owner_session names no remote_daemon: on it, add \
             \"remote_daemon\": \"127.0.0.1:PORT\" (the address its `cmux-tui --remote-ws` listens \
             on) to the owner_session block of server.json and restart its link",
        )),
        Some(address) if !address.ip().is_loopback() => Some(OwnerServiceAnswer::refused(
            REMOTE_DAEMON_UNSET,
            "that machine's remote_daemon is not a loopback address",
        )),
        Some(address) if address.port() != request.port => {
            Some(OwnerServiceAnswer::refused(
                SERVICE_PORT,
                format!("that machine serves its remote daemon on port {}", address.port()),
            ))
        }
        Some(_) => None,
    };
    if let Some(refusal) = refusal {
        answer(&mut stream, &refusal).await;
        return Ok(());
    }
    let Some(address) = owner.remote_daemon else { return Ok(()) };
    let mut daemon = match tokio::net::TcpStream::connect(address).await {
        Ok(daemon) => daemon,
        Err(error) => {
            let refusal = OwnerServiceAnswer::refused(
                SERVICE_UNREACHABLE,
                format!("that machine's remote daemon is not listening on {address}: {error}"),
            );
            answer(&mut stream, &refusal).await;
            return Ok(());
        }
    };
    let _ = daemon.set_nodelay(true);
    if !answer(&mut stream, &OwnerServiceAnswer::ok()).await {
        return Ok(());
    }
    let _ = tokio::io::copy_bidirectional(&mut stream, &mut daemon).await;
    Ok(())
}
