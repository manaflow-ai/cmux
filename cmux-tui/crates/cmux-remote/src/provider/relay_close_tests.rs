use super::*;
use tokio::net::TcpListener;

/// Closing a `RelayCircuitLink` must drop both halves of its split `WebSocketStream` so the
/// underlying TCP socket closes immediately even while the caller still holds
/// `Arc<RelayCircuitLink>` (for example a kept-circuit slot waiting to reopen after a VM pause,
/// cmux#77188).
#[tokio::test]
async fn relay_circuit_close_drops_tcp_socket_while_link_is_still_held() {
    for framing in [RelayCircuitFraming::Single, RelayCircuitFraming::Batch] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
        let (eof_tx, eof_rx) = oneshot::channel();
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
            while socket.next().await.is_some() {}
            let _ = eof_tx.send(());
        });
        let socket =
            match connect_relay_socket_once(&endpoint, None, 1 << 16, &RelayTls::default()).await {
                Ok(socket) => socket,
                Err(_) => panic!("relay WebSocket dial failed"),
            };
        let link = Arc::new(RelayCircuitLink::new_with_framing("test", 1 << 16, framing, socket));
        let reader = {
            let link = link.clone();
            tokio::spawn(async move { link.receive().await })
        };
        // Give the reader a moment to acquire `self.receiver` and park on `stream.next()`.
        tokio::time::sleep(Duration::from_millis(20)).await;

        link.close().await.expect("close should succeed");
        let received = tokio::time::timeout(Duration::from_secs(1), reader)
            .await
            .expect("reader did not wake on close")
            .unwrap()
            .expect("reader should observe clean close");
        assert!(received.is_none());

        // `link` is STILL held here: the server must still see TCP EOF promptly.
        tokio::time::timeout(Duration::from_secs(1), eof_rx)
            .await
            .expect("peer did not observe TCP EOF while RelayCircuitLink was still held")
            .unwrap();
        drop(link);
        server.await.unwrap();
    }
}
