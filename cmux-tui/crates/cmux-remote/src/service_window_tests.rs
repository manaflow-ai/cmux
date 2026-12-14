//! A resumable tunnel stream whose reader stopped never resets or holds a stream of another
//! lane: its bytes wait within its own window, outside the shared receive budget of the
//! terminal's lanes, and small frames hold no more than the window's bytes. It goes on without
//! loss once its reader reads again, and a grant the carrier holds does not hold the bytes the
//! reader already took.
//!
//! The session is a client and a daemon multiplexer on two in-memory endpoints that resume
//! tunnels; the far end sends through its own stream, so it keeps to the window as a real peer
//! does. The clock is paused: a wait that can never end fails at once.

use std::time::Duration;

use super::*;
use crate::tunnel_resume::STREAM_WINDOW;

/// Far longer than any wait under test; with the paused clock it costs nothing.
const STEP: Duration = Duration::from_secs(600);
const WINDOW: usize = STREAM_WINDOW as usize;

struct Endpoint {
    outgoing: mpsc::Sender<ReceivedFrame>,
    incoming: Mutex<mpsc::Receiver<ReceivedFrame>>,
    next_sequence: AtomicU64,
    generation: watch::Sender<u64>,
    /// While true, a WINDOW grant this end sends waits (a carrier that holds it).
    grants_held: watch::Sender<bool>,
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
        if flags.contains(FrameFlags::WINDOW) {
            let mut held = self.grants_held.subscribe();
            let _ = held.wait_for(|held| !held).await;
        }
        let sequence = self.next_sequence.fetch_add(1, Ordering::Relaxed) + 1;
        self.outgoing
            .send(ReceivedFrame { generation: 0, lane, stream, sequence, flags, payload })
            .await
            .map_err(|_| ServiceError::Transport("test peer closed".into()))?;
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

struct Session {
    client_endpoint: Arc<Endpoint>,
    client: Arc<ServiceMultiplexer>,
    daemon: Arc<ServiceMultiplexer>,
}

fn session() -> Session {
    let (to_daemon, from_client) = mpsc::channel(32);
    let (to_client, from_daemon) = mpsc::channel(32);
    let endpoint = |outgoing, incoming| {
        Arc::new(Endpoint {
            outgoing,
            incoming: Mutex::new(incoming),
            next_sequence: AtomicU64::new(0),
            generation: watch::channel(0).0,
            grants_held: watch::channel(false).0,
        })
    };
    let client_endpoint = endpoint(to_daemon, from_daemon);
    let daemon_endpoint = endpoint(to_client, from_client);
    Session {
        client: ServiceMultiplexer::new(client_endpoint.clone(), EndpointRole::Client),
        daemon: ServiceMultiplexer::new(daemon_endpoint, EndpointRole::Daemon),
        client_endpoint,
    }
}

impl Session {
    /// A stream of `service`: the client's end, then the daemon's.
    async fn open(&self, service: Service) -> (ServiceStream, ServiceStream) {
        let near = self.client.open(service, BTreeMap::new()).await.unwrap();
        let far = tokio::time::timeout(STEP, self.daemon.accept())
            .await
            .expect("the daemon never saw the open")
            .unwrap()
            .expect("the daemon's accept ended");
        (near, far.stream)
    }
}

/// The byte at `index` of a forwarded body: a lost, doubled or moved byte shows.
fn body_byte(index: usize) -> u8 {
    (index % 251) as u8
}

/// Sends bytes `from..to` of the body in frames of `frame` bytes.
async fn send_body(stream: &ServiceStream, from: usize, to: usize, frame: usize) {
    let body: Vec<u8> = (from..to).map(body_byte).collect();
    for piece in body.chunks(frame) {
        stream.send(Bytes::copy_from_slice(piece)).await.unwrap();
    }
}

/// Reads bytes `from..to` of the body and checks each one.
async fn receive_body(stream: &ServiceStream, from: usize, to: usize) {
    let mut at = from;
    while at < to {
        let chunk = tokio::time::timeout(STEP, stream.receive())
            .await
            .expect("the forward's bytes never came")
            .unwrap()
            .expect("the forward ended early");
        for byte in chunk.payload.iter() {
            assert_eq!(*byte, body_byte(at), "byte {at} of the body differs");
            at += 1;
        }
    }
    assert_eq!(at, to, "bytes past the end of the body");
}

/// The terminal's far end sends `bulk` frames of the largest size on the Bulk lane and one
/// Control frame; its near end must get all of them, and no stream in `quiet` may be reset.
async fn terminal_traffic_passes(
    terminal: &ServiceStream,
    far: &ServiceStream,
    bulk: usize,
    quiet: &[&ServiceStream],
) {
    for _ in 0..bulk {
        far.send_on(Lane::Bulk, Bytes::from(vec![b'b'; MAX_FRAME_PAYLOAD])).await.unwrap();
    }
    far.send_on(Lane::Control, Bytes::from_static(b"control")).await.unwrap();
    let (mut bulk_bytes, mut control) = (0, false);
    while bulk_bytes < bulk * MAX_FRAME_PAYLOAD || !control {
        let chunk = tokio::time::timeout(STEP, terminal.receive())
            .await
            .expect("the terminal's frames waited behind the stalled forward")
            .unwrap_or_else(|error| panic!("the stalled forward reset the terminal: {error:?}"))
            .expect("the terminal stream ended");
        match chunk.lane {
            Lane::Bulk => bulk_bytes += chunk.payload.len(),
            Lane::Control => control = chunk.payload == b"control".as_slice(),
            lane => panic!("a terminal frame on {lane:?}"),
        }
    }
    assert_eq!(terminal.failure.borrow().clone(), None, "the terminal was reset");
    for stream in quiet {
        assert_eq!(stream.failure.borrow().clone(), None, "a stalled forward was reset");
    }
}

/// One forwarded connection whose reader stopped, filled to its window in ~100-byte frames
/// (a stalled event stream): Bulk and Control frames of the terminal still pass, and nothing is
/// reset. Before, each small frame took 1 KiB of the 24 MiB the Bulk and Tunnel lanes shared,
/// and the terminal's next Bulk frame reset the terminal.
#[tokio::test(start_paused = true)]
async fn a_stalled_forward_of_small_frames_never_resets_or_holds_the_terminal() {
    let session = session();
    let (terminal, terminal_far) = session.open(Service::MuxControl).await;
    let (forward, forward_far) = session.open(Service::TcpTunnel).await;
    send_body(&forward_far, 0, WINDOW, 86).await;
    terminal_traffic_passes(&terminal, &terminal_far, 8, &[&forward]).await;
}

/// Twelve forwarded connections whose readers stopped, each with a full window: the terminal's
/// frames still pass, and none of the twelve is reset.
#[tokio::test(start_paused = true)]
async fn twelve_stalled_full_windows_never_reset_or_hold_the_terminal() {
    let session = session();
    let (terminal, terminal_far) = session.open(Service::MuxControl).await;
    let mut forwards = Vec::new();
    for _ in 0..12 {
        let (forward, far) = session.open(Service::TcpTunnel).await;
        send_body(&far, 0, WINDOW, MAX_FRAME_PAYLOAD).await;
        forwards.push((forward, far));
    }
    let quiet: Vec<&ServiceStream> = forwards.iter().map(|(forward, _)| forward).collect();
    terminal_traffic_passes(&terminal, &terminal_far, 8, &quiet).await;
}

/// A forward stalled at a full window of tiny frames goes on once its reader reads again: the
/// far end's next window follows, and every byte arrives once, in order. Before, the tiny
/// frames filled the budget (or the stream's queue) and the stream was reset.
#[tokio::test(start_paused = true)]
async fn a_stalled_forward_goes_on_without_loss_once_its_reader_reads_again() {
    let session = session();
    let (forward, far) = session.open(Service::TcpTunnel).await;
    send_body(&far, 0, WINDOW, 32).await;
    // The next window waits for the reader's grants.
    let sending = tokio::spawn(async move {
        send_body(&far, WINDOW, 2 * WINDOW, 32).await;
        far
    });
    receive_body(&forward, 0, 2 * WINDOW).await;
    let far =
        tokio::time::timeout(STEP, sending).await.expect("the sender stayed stalled").unwrap();
    assert_eq!(forward.failure.borrow().clone(), None);
    drop(far);
}

/// A grant the carrier holds does not hold the bytes the reader already took, and it goes out
/// once the carrier moves: the sender then fills the next window.
#[tokio::test(start_paused = true)]
async fn a_held_grant_does_not_hold_the_bytes_and_is_sent_once_the_carrier_moves() {
    let session = session();
    let (forward, far) = session.open(Service::TcpTunnel).await;
    session.client_endpoint.grants_held.send_replace(true);
    send_body(&far, 0, WINDOW / 2 + 1024, MAX_FRAME_PAYLOAD).await;
    // Past one grant step: a grant is due, and its send waits.
    receive_body(&forward, 0, WINDOW / 2 + 1024).await;
    session.client_endpoint.grants_held.send_replace(false);
    let sending = tokio::spawn(async move {
        send_body(&far, WINDOW / 2 + 1024, 2 * WINDOW, MAX_FRAME_PAYLOAD).await;
        far
    });
    receive_body(&forward, WINDOW / 2 + 1024, 2 * WINDOW).await;
    tokio::time::timeout(STEP, sending).await.expect("the grant never reached the sender").unwrap();
}
