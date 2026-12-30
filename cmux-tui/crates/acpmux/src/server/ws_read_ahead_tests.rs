use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message as Frame;
use tokio_tungstenite::tungstenite::protocol::Role;

use super::{READ_AHEAD_FRAMES, idle_bound, read_ahead};

/// A dialer and the listener's side of one WebSocket.
async fn pair()
-> (WebSocketStream<tokio::io::DuplexStream>, WebSocketStream<tokio::io::DuplexStream>) {
    let (ours, theirs) = tokio::io::duplex(4 * 1024 * 1024);
    let client = WebSocketStream::from_raw_socket(ours, Role::Client, None).await;
    let server = WebSocketStream::from_raw_socket(theirs, Role::Server, None).await;
    (client, server)
}

/// RFD 0050 rule 3: a ping sent behind bulk frames the connection has not taken yet is answered
/// while they wait, and the frames still arrive whole and in order.
#[tokio::test]
async fn a_ping_behind_queued_bulk_frames_is_answered_while_they_wait() {
    let (mut client, server) = pair().await;
    let (_sink, source) = server.split();
    // The connection takes nothing until told to: every frame's hand-off waits.
    let (open_tx, open_rx) = tokio::sync::watch::channel(false);
    let (got_tx, mut got_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let reader = tokio::spawn(async move {
        read_ahead(source, |frame| {
            let (mut open, got_tx) = (open_rx.clone(), got_tx.clone());
            async move {
                let _ = open.wait_for(|open| *open).await;
                if let Frame::Text(t) = frame {
                    let _ = got_tx.send(t.to_string());
                }
                true
            }
        })
        .await
    });
    let bulk = "x".repeat(16 * 1024);
    for n in 0..20 {
        client.send(Frame::Text(format!("{n}:{bulk}").into())).await.unwrap();
    }
    client.send(Frame::Ping(b"alive?".to_vec().into())).await.unwrap();
    let pong = tokio::time::timeout(Duration::from_secs(5), client.next())
        .await
        .expect("the ping behind 20 queued bulk frames went unanswered")
        .unwrap()
        .unwrap();
    assert_eq!(pong, Frame::Pong(b"alive?".to_vec().into()));
    assert!(got_rx.try_recv().is_err(), "no bulk frame was taken yet");

    open_tx.send(true).unwrap();
    for n in 0..20 {
        let line =
            tokio::time::timeout(Duration::from_secs(5), got_rx.recv()).await.unwrap().unwrap();
        assert_eq!(line, format!("{n}:{bulk}"), "in order, whole");
    }
    // A dialer gone without a close ends the read with its error.
    drop(client);
    let ended = tokio::time::timeout(Duration::from_secs(5), reader).await.unwrap().unwrap();
    assert!(ended.is_some(), "a reset is an error the caller logs");
}

/// Past its bound the reader stops, so a connection that takes nothing holds a bounded backlog
/// and the sender meets backpressure, as before.
#[tokio::test]
async fn the_read_ahead_stops_at_its_bound() {
    let (mut client, server) = pair().await;
    let (_sink, source) = server.split();
    let (read_tx, mut read_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
    let counted = source.inspect(move |_| {
        let _ = read_tx.send(());
    });
    tokio::spawn(read_ahead(counted, |_| std::future::pending::<bool>()));
    for n in 0..READ_AHEAD_FRAMES + 50 {
        client.send(Frame::Text(n.to_string().into())).await.unwrap();
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    let mut read = 0;
    while read_rx.try_recv().is_ok() {
        read += 1;
    }
    // The one being handed off, plus the held frames.
    assert_eq!(read, READ_AHEAD_FRAMES + 1);
}

/// A connection that takes no more ends the read at once.
#[tokio::test]
async fn a_refused_frame_ends_the_read() {
    let (mut client, server) = pair().await;
    let (_sink, source) = server.split();
    client.send(Frame::Text("first".into())).await.unwrap();
    let ended =
        tokio::time::timeout(Duration::from_secs(5), read_ahead(source, |_| async { false }))
            .await
            .expect("the read did not end when the connection refused a frame");
    assert!(ended.is_none());
}

/// Repro: acpmux daemons grew 580 to 790 MB an hour, each peer reconnect leaving a connection
/// whose client had vanished; nothing ever ended it. N connections that go silent all end at the
/// bound, so the live count returns to zero however many came and went; one that keeps sending
/// frames (a pong counts) is not cut.
#[tokio::test(start_paused = true)]
async fn n_silent_connections_all_end_at_the_idle_bound_and_a_live_one_does_not() {
    const N: usize = 200;
    let bound = Duration::from_secs(10);
    let live = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let mut silent = Vec::new();
    for _ in 0..N {
        let (client, server) = pair().await;
        let (_sink, source) = server.split();
        let live = live.clone();
        live.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        silent.push((
            client,
            tokio::spawn(async move {
                read_ahead(idle_bound(source, bound), |_| async { true }).await;
                live.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
            }),
        ));
    }
    let (mut talker, server) = pair().await;
    let (_sink, source) = server.split();
    let alive = tokio::spawn(async move {
        read_ahead(idle_bound(source, bound), |_| async { true }).await;
    });
    for _ in 0..5 {
        tokio::time::sleep(Duration::from_secs(6)).await;
        talker.send(Frame::Pong(Default::default())).await.unwrap();
    }
    for (_, task) in silent {
        task.await.unwrap();
    }
    assert_eq!(live.load(std::sync::atomic::Ordering::SeqCst), 0);
    assert!(!alive.is_finished(), "a client that keeps sending is not cut");
    alive.abort();
}

#[test]
fn abrupt_disconnects_are_classified_separately_from_protocol_and_capacity_errors() {
    use std::io;
    use tokio_tungstenite::tungstenite::Error as WsError;
    use tokio_tungstenite::tungstenite::error::{CapacityError, ProtocolError};

    for abrupt in [
        WsError::ConnectionClosed,
        WsError::Protocol(ProtocolError::ResetWithoutClosingHandshake),
        WsError::Io(io::Error::from(io::ErrorKind::ConnectionReset)),
        WsError::Io(io::Error::from(io::ErrorKind::ConnectionAborted)),
        WsError::Io(io::Error::from(io::ErrorKind::BrokenPipe)),
        WsError::Io(io::Error::from(io::ErrorKind::UnexpectedEof)),
    ] {
        assert!(super::is_abrupt_disconnect(&abrupt), "expected abrupt: {abrupt:?}");
    }

    for real_fault in [
        WsError::AlreadyClosed,
        WsError::Protocol(ProtocolError::InvalidOpcode(0x0f)),
        WsError::Protocol(ProtocolError::UnmaskedFrameFromClient),
        WsError::Capacity(CapacityError::MessageTooLong { size: 99, max_size: 10 }),
        WsError::Utf8("invalid utf-8".to_owned()),
        WsError::Io(io::Error::other("unexpected socket failure")),
    ] {
        assert!(!super::is_abrupt_disconnect(&real_fault), "expected warn fault: {real_fault:?}");
    }
}

#[test]
fn log_read_end_downgrades_abrupt_disconnects_to_debug_and_keeps_faults_at_warn() {
    use std::io;
    use std::net::SocketAddr;
    use std::sync::{Arc, Mutex};
    use tokio_tungstenite::tungstenite::Error as WsError;
    use tokio_tungstenite::tungstenite::error::{CapacityError, ProtocolError};

    #[derive(Clone, Default)]
    struct LogLines(Arc<Mutex<Vec<u8>>>);
    impl io::Write for LogLines {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.0.lock().unwrap_or_else(|e| e.into_inner()).extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    let capture = |filter: &str, f: &dyn Fn()| -> String {
        let lines = LogLines::default();
        let writer = lines.clone();
        let subscriber = tracing_subscriber::fmt()
            .with_env_filter(tracing_subscriber::EnvFilter::new(filter))
            .with_ansi(false)
            .without_time()
            .with_target(false)
            .with_writer(move || writer.clone())
            .finish();
        tracing::subscriber::with_default(subscriber, f);
        String::from_utf8_lossy(&lines.0.lock().unwrap()).into_owned()
    };

    let peer: SocketAddr = "127.0.0.1:41234".parse().unwrap();
    let abrupt = WsError::Protocol(ProtocolError::ResetWithoutClosingHandshake);
    let broken_pipe = WsError::Io(io::Error::from(io::ErrorKind::BrokenPipe));
    let oversize = WsError::Capacity(CapacityError::MessageTooLong { size: 99, max_size: 10 });

    let info_log = capture("info", &|| {
        super::log_read_end(crate::conn_origin::Origin::Peer, peer, &abrupt);
        super::log_read_end(crate::conn_origin::Origin::LocalApp, peer, &broken_pipe);
        super::log_read_end(crate::conn_origin::Origin::Web, peer, &oversize);
    });
    let info_lines: Vec<&str> = info_log.lines().collect();
    assert_eq!(info_lines.len(), 1, "only real faults should log at WARN:\n{info_log}");
    assert!(
        info_lines[0].contains("WARN") && info_lines[0].contains("Message too long"),
        "{info_log}"
    );

    let debug_log = capture("debug", &|| {
        super::log_read_end(crate::conn_origin::Origin::Peer, peer, &abrupt);
    });
    assert!(
        debug_log.contains("DEBUG")
            && debug_log.contains("Connection reset without closing handshake"),
        "abrupt disconnect should still be visible at DEBUG:\n{debug_log}"
    );
}
