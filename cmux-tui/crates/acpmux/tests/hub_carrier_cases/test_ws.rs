use std::net::SocketAddr;
use std::sync::Arc;

use cmux_remote::daemon::{InboundLink, NetworkPeer, RemoteDaemon};
use cmux_remote::provider::TungsteniteWebSocketLink;

/// Loopback WebSocket listener backed by `tokio-tungstenite` so `acpmux`'s
/// `hub_carrier` integration test does not require `cmux-remote/direct-ws-server` (`axum`).
pub(super) async fn serve_loopback_ws(
    daemon: Arc<RemoteDaemon>,
    maximum_frame_bytes: usize,
) -> SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let daemon = daemon.clone();
            tokio::spawn(async move {
                if let Ok(socket) = tokio_tungstenite::accept_async(stream).await {
                    let link = TungsteniteWebSocketLink::new(
                        "direct-websocket",
                        maximum_frame_bytes,
                        socket,
                    );
                    let inbound = InboundLink::network(Box::new(link), NetworkPeer::Tcp);
                    let _ = daemon.accept(inbound).await;
                }
            });
        }
    });
    address
}
