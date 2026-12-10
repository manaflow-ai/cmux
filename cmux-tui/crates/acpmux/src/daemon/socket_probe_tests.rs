//! The socket probe tells a socket that drops slow senders from one that answers them, and from
//! a daemon that is only slow.

use super::socket_probe::{Probe, SLOW_SENDER, probe};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;

fn socket(name: &str) -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(name);
    (dir, path)
}

/// A server that answers each line it reads.
#[tokio::test]
async fn a_socket_that_answers_a_slow_sender_answers() {
    let (_dir, path) = socket("a.sock");
    let listener = UnixListener::bind(&path).unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (rd, mut wr) = stream.into_split();
                let mut line = String::new();
                if BufReader::new(rd).read_line(&mut line).await.unwrap_or(0) > 0 {
                    let _ = wr.write_all(b"{\"id\":1,\"result\":{}}\n").await;
                }
            });
        }
    });
    assert_eq!(probe(&path, SLOW_SENDER).await, Probe::Answered);
}

/// The broken socket: every connection is closed unless its bytes were already there when
/// accepted, as the handed-over socket did.
#[tokio::test]
async fn a_socket_that_drops_a_slow_sender_is_a_drop() {
    let (_dir, path) = socket("d.sock");
    let listener = UnixListener::bind(&path).unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let mut first = [0u8; 1];
            if stream.try_read(&mut first).is_err() {
                drop(stream);
            }
        }
    });
    assert!(matches!(probe(&path, SLOW_SENDER).await, Probe::Dropped(_)));
}

/// A socket nobody serves is no verdict, never a drop: the home watch owns a missing socket.
#[tokio::test]
async fn a_socket_nobody_serves_is_no_verdict() {
    let (_dir, path) = socket("none.sock");
    assert!(matches!(probe(&path, Duration::from_millis(1)).await, Probe::Unknown(_)));
}
