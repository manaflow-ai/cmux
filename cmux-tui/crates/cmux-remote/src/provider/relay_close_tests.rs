//! A closed relay circuit ends its TCP connection, however long its owner keeps the link (cmux#77188).

use tokio::net::TcpListener;

use super::*;

/// A link over a loopback WebSocket, and whether its far end saw the connection end.
async fn circuit(
    framing: RelayCircuitFraming,
    far_closes: bool,
) -> (Arc<RelayCircuitLink>, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let far = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
        if far_closes {
            socket.close(None).await.unwrap();
        }
        while let Some(Ok(_)) = socket.next().await {}
        // The WebSocket is closed; the connection under it ends only when the near end lets go.
        let mut rest = [0u8; 16];
        while !matches!(
            tokio::io::AsyncReadExt::read(socket.get_mut(), &mut rest).await,
            Ok(0) | Err(_)
        ) {}
    });
    let Ok(socket) =
        connect_relay_socket_once(&endpoint, None, 1 << 16, &RelayTls::default()).await
    else {
        panic!("the relay WebSocket did not open");
    };
    (Arc::new(RelayCircuitLink::new_with_framing("test", 1 << 16, framing, socket)), far)
}

async fn let_go(far: tokio::task::JoinHandle<()>, what: &str) {
    let gone = tokio::time::timeout(Duration::from_secs(5), far).await;
    gone.unwrap_or_else(|_| panic!("{what}: the connection stays open behind the closed link"))
        .unwrap();
}

#[tokio::test]
async fn a_closed_circuit_ends_its_connection_while_its_link_is_held() {
    for framing in [RelayCircuitFraming::Single, RelayCircuitFraming::Batch] {
        for reading in [true, false] {
            let (link, far) = circuit(framing, false).await;
            let reader = reading.then(|| {
                let link = link.clone();
                tokio::spawn(async move { link.receive().await })
            });
            tokio::task::yield_now().await;
            link.close().await.unwrap();
            if let Some(reader) = reader {
                assert!(reader.await.unwrap().unwrap().is_none(), "the reader ends cleanly");
            }
            let_go(far, &format!("{framing:?}, reading {reading}")).await;
            assert!(link.receive().await.unwrap().is_none());
            assert!(link.send(Bytes::from_static(b"late")).await.is_err());
        }
    }
}

#[tokio::test]
async fn a_circuit_the_far_end_closed_ends_its_connection_once_closed_here() {
    for framing in [RelayCircuitFraming::Single, RelayCircuitFraming::Batch] {
        let (link, far) = circuit(framing, true).await;
        assert!(link.receive().await.unwrap().is_none());
        let _ = link.close().await;
        let_go(far, &format!("{framing:?}")).await;
        drop(link);
    }
}
