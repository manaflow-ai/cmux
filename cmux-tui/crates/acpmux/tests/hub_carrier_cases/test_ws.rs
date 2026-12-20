use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use cmux_remote::daemon::{InboundLink, NetworkPeer, RemoteDaemon};
use cmux_remote::provider::TungsteniteWebSocketLink;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::TcpStream;

struct PrefixedStream {
    prefix: [u8; 13],
    offset: usize,
    inner: TcpStream,
}

impl AsyncRead for PrefixedStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if let Some(rest) = self.prefix.get(self.offset..)
            && !rest.is_empty()
        {
            let take = rest.len().min(buf.remaining());
            if let Some(chunk) = rest.get(..take) {
                buf.put_slice(chunk);
                self.offset += take;
            }
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for PrefixedStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Loopback WebSocket listener backed by `tokio-tungstenite` so `acpmux`'s
/// `hub_carrier` integration test does not require `cmux-remote/direct-ws-server` (`axum`).
pub(super) async fn serve_loopback_ws(
    daemon: Arc<RemoteDaemon>,
    maximum_frame_bytes: usize,
) -> SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let daemon = daemon.clone();
            tokio::spawn(async move {
                let mut head = [0u8; 13];
                if stream.read_exact(&mut head).await.is_err() {
                    return;
                }
                if &head != b"GET /v1/link " && &head != b"GET /v1/link?" {
                    let _ = stream
                        .write_all(
                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        )
                        .await;
                    let _ = stream.shutdown().await;
                    return;
                }
                let prefixed = PrefixedStream { prefix: head, offset: 0, inner: stream };
                if let Ok(socket) = tokio_tungstenite::accept_async(prefixed).await {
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
