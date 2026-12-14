//! A loopback forward's tunnel stream ends cleanly only when the splice ended cleanly. A
//! session daemon that stops in the middle of a body, or a target that resets, must reach
//! the client as an error, never as the clean end of the connection with bytes missing.
//!
//! The session is two in-memory endpoints that resume tunnels; the session daemon is a
//! unix socket in a private folder that answers the splice line, then sends what the case
//! needs.

use std::sync::atomic::{AtomicU64, Ordering};

use async_trait::async_trait;
use cmux_remote_protocol::FrameFlags;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc, watch};

use super::*;
use crate::service::{EndpointRole, ServiceError, ServiceMultiplexer, SessionEndpoint};
use crate::session::ReceivedFrame;

const WAIT: Duration = Duration::from_secs(30);
/// The frame headers of the framed splice (cmux-tui-core `loopback_splice_frames.rs`).
const FRAME_END: u32 = 0;
const FRAME_RESET: u32 = u32::MAX;

struct Endpoint {
    outgoing: mpsc::Sender<ReceivedFrame>,
    incoming: Mutex<mpsc::Receiver<ReceivedFrame>>,
    sequence: AtomicU64,
    generation: watch::Sender<u64>,
}

#[async_trait]
impl SessionEndpoint for Endpoint {
    async fn send_frame(
        &self,
        _expected_generation: Option<u64>,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, ServiceError> {
        let sequence = self.sequence.fetch_add(1, Ordering::Relaxed) + 1;
        self.outgoing
            .send(ReceivedFrame { generation: 0, lane, stream, sequence, flags, payload })
            .await
            .map_err(|_| ServiceError::Closed)?;
        Ok(sequence)
    }

    async fn receive_frame(&self) -> Result<Option<ReceivedFrame>, ServiceError> {
        Ok(self.incoming.lock().await.recv().await)
    }

    fn subscribe_generation(&self) -> watch::Receiver<u64> {
        self.generation.subscribe()
    }

    async fn close_session(&self) -> Result<(), ServiceError> {
        Ok(())
    }

    fn tunnel_resumes(&self) -> bool {
        true
    }
}

fn session() -> (Arc<ServiceMultiplexer>, Arc<ServiceMultiplexer>) {
    let (to_daemon, from_client) = mpsc::channel(1024);
    let (to_client, from_daemon) = mpsc::channel(1024);
    let endpoint = |outgoing, incoming| {
        Arc::new(Endpoint {
            outgoing,
            incoming: Mutex::new(incoming),
            sequence: AtomicU64::new(0),
            generation: watch::channel(0).0,
        })
    };
    (
        ServiceMultiplexer::new(endpoint(to_daemon, from_daemon), EndpointRole::Client),
        ServiceMultiplexer::new(endpoint(to_client, from_client), EndpointRole::Daemon),
    )
}

/// How the client's tunnel stream ended, and the bytes before it.
#[derive(Debug, PartialEq, Eq)]
enum Ending {
    Clean,
    Error,
}

/// One forward through a session daemon that answers the splice line `ok`, then writes
/// `sends` and closes the splice. Returns the splice line, the client's bytes (the `opened`
/// answer, then the target's) and its end.
async fn forward(sends: Vec<u8>) -> (Value, Vec<u8>, Ending) {
    let answer = b"{\"id\":1,\"ok\":true,\"data\":{\"address\":\"127.0.0.1:8080\"}}\n";
    forward_after(answer.to_vec(), sends).await
}

/// [`forward`] with the session daemon's own answer line.
async fn forward_after(answer: Vec<u8>, sends: Vec<u8>) -> (Value, Vec<u8>, Ending) {
    let folder = tempfile::tempdir().unwrap();
    let path = folder.path().join("mux.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let daemon_side = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut socket = BufReader::new(socket);
        let mut line = String::new();
        socket.read_line(&mut line).await.unwrap();
        // A refused splice may close before it reads all of this.
        let _ = socket.get_mut().write_all(&answer).await;
        let _ = socket.get_mut().write_all(&sends).await;
        // The session daemon stops here: the splice socket closes.
        serde_json::from_str::<Value>(&line).unwrap()
    });
    let (client, daemon) = session();
    let metadata = BTreeMap::from([
        (TCP_TUNNEL_LOOPBACK_HOST.to_owned(), "127.0.0.1".to_owned()),
        (TCP_TUNNEL_LOOPBACK_PORT.to_owned(), "8080".to_owned()),
    ]);
    let opening = tokio::spawn({
        let client = client.clone();
        async move { client.open(Service::TcpTunnel, metadata).await }
    });
    let incoming = daemon.accept().await.unwrap().unwrap();
    let serving = tokio::spawn(serve(Some(path), None, incoming.stream, incoming.metadata));
    let stream = opening.await.unwrap().unwrap();
    // The `opened` answer first, then the target's bytes. A reset may drop chunks the client
    // had not read yet, so only a clean end shows all of them.
    let mut received = Vec::new();
    let ending = loop {
        match tokio::time::timeout(WAIT, stream.receive()).await.expect("the forward hung") {
            Ok(Some(chunk)) => {
                received.extend_from_slice(&chunk.payload);
                if chunk.reset {
                    break Ending::Error;
                }
                if chunk.finished {
                    break Ending::Clean;
                }
            }
            Ok(None) => break Ending::Clean,
            Err(_) => break Ending::Error,
        }
    };
    let line = daemon_side.await.unwrap();
    serving.abort();
    (line, received, ending)
}

fn frame(header: u32, body: &[u8]) -> Vec<u8> {
    let mut frame = header.to_be_bytes().to_vec();
    frame.extend_from_slice(body);
    frame
}

#[tokio::test]
async fn a_session_daemon_that_stops_in_the_middle_of_a_body_ends_the_forward_with_an_error() {
    let (line, received, ending) = forward(frame(5, b"hello")).await;
    // Bytes before a reset may be dropped with it; only the end is the claim.
    assert_eq!(
        ending,
        Ending::Error,
        "the forward ended cleanly after the session daemon stopped mid-body (got {received:?})"
    );
    assert_eq!(line["cmd"], "loopback-splice-v2");
}

#[tokio::test]
async fn a_target_reset_ends_the_forward_with_an_error() {
    let mut sends = frame(5, b"hello");
    sends.extend(frame(FRAME_RESET, &[]));
    let (_, received, ending) = forward(sends).await;
    assert_eq!(
        ending,
        Ending::Error,
        "a target reset reached the client as a clean end ({received:?})"
    );
}

#[tokio::test]
async fn a_target_that_finishes_ends_the_forward_cleanly_after_its_last_byte() {
    let mut sends = frame(5, b"hello");
    sends.extend(frame(6, b" world"));
    sends.extend(frame(FRAME_END, &[]));
    let (_, received, ending) = forward(sends).await;
    assert_eq!(ending, Ending::Clean);
    let received = String::from_utf8_lossy(&received);
    assert!(received.contains("\"opened\"") && received.ends_with("hello world"), "{received}");
}

#[tokio::test]
async fn a_session_daemon_without_the_framed_splice_makes_the_client_fall_back() {
    // A daemon from before the framed splice answers an unknown command with a bad-request
    // error that lists every command it knows: longer than any answer of the splice.
    let known = (0..1000).map(|index| format!("`command-{index}`")).collect::<Vec<_>>();
    let error = format!(
        "bad request: unknown variant `loopback-splice-v2`, expected one of {}",
        known.join(", ")
    );
    let mut answer = serde_json::to_vec(&serde_json::json!({
        "id": 1, "ok": false, "error": error,
    }))
    .unwrap();
    assert!(answer.len() > 8192, "the old daemon's answer is long ({} bytes)", answer.len());
    answer.push(b'\n');
    let (_, received, _) = forward_after(answer, Vec::new()).await;
    let received = String::from_utf8_lossy(&received);
    assert!(
        received.contains("\"rejected\"") && received.contains("\"code\":\"unsupported\""),
        "the client did not get the refusal it falls back on: {received}"
    );
}
