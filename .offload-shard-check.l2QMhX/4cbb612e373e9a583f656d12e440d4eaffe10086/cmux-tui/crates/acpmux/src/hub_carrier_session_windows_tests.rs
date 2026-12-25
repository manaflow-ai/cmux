use std::io::{Read, Write};

use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// A session daemon's socket, owned by this user, carries a request and its reply both ways
/// through the duplex the circuit gets; closing the circuit's end ends the daemon's connection.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_session_circuit_carries_bytes_both_ways_and_ends_with_the_circuit() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("cmux.sock");
    let listener = cmux::local_socket::listen_explicit(&path).unwrap();
    let daemon = std::thread::spawn(move || {
        let mut stream = listener.accept().unwrap();
        let mut line = [0u8; 5];
        stream.read_exact(&mut line).unwrap();
        assert_eq!(&line, b"ping\n");
        stream.write_all(b"pong\n").unwrap();
        // The circuit's close reaches the daemon as the end of its reads.
        let mut rest = Vec::new();
        let _ = stream.read_to_end(&mut rest);
        rest
    });

    let mut circuit = super::connect_session(&path).await.unwrap();
    circuit.write_all(b"ping\n").await.unwrap();
    let mut reply = [0u8; 5];
    circuit.read_exact(&mut reply).await.unwrap();
    assert_eq!(&reply, b"pong\n");
    circuit.shutdown().await.unwrap();
    drop(circuit);

    let rest = tokio::task::spawn_blocking(move || daemon.join().unwrap()).await.unwrap();
    assert!(rest.is_empty(), "nothing after the reply: {rest:?}");
}

/// No socket at the path: the circuit is refused, never a duplex that hangs.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_missing_session_socket_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    assert!(super::connect_session(&dir.path().join("none.sock")).await.is_err());
}
