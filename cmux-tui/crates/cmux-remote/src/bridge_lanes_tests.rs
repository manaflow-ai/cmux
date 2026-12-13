//! A control request leaves while another lane's send is held, and every stream open the bridge
//! makes for a local socket ends within its bound. The clock is paused: a wait that can never end
//! fails the test at once (the runtime moves the clock only when every task waits), so no test
//! sleeps or races a timer.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use cmux_remote_protocol::{FrameFlags, Lane};
use tokio::io::AsyncWriteExt;
use tokio::sync::{Semaphore, mpsc, watch};

use super::*;
use crate::service::{EndpointRole, SessionEndpoint};
use crate::session::ReceivedFrame;

/// Far longer than any bound under test; with the paused clock it costs nothing.
const STEP: Duration = Duration::from_secs(600);

/// A session that records what the client sends and never answers. A send on `held` (not the
/// open) reports that it started, then waits for [`HeldLaneEndpoint::release`]: the injected
/// ordering point that stands for a lane whose delivery window is full.
struct HeldLaneEndpoint {
    held: Option<Lane>,
    sent: mpsc::UnboundedSender<ReceivedFrame>,
    entered: mpsc::UnboundedSender<Lane>,
    gate: Semaphore,
    sequence: AtomicU64,
    generation: watch::Sender<u64>,
}

struct Session {
    endpoint: Arc<HeldLaneEndpoint>,
    sent: mpsc::UnboundedReceiver<ReceivedFrame>,
    entered: mpsc::UnboundedReceiver<Lane>,
}

impl Session {
    fn holding(held: Option<Lane>) -> Self {
        let (sent, sent_rx) = mpsc::unbounded_channel();
        let (entered, entered_rx) = mpsc::unbounded_channel();
        let (generation, _) = watch::channel(0);
        let endpoint = Arc::new(HeldLaneEndpoint {
            held,
            sent,
            entered,
            gate: Semaphore::new(0),
            sequence: AtomicU64::new(0),
            generation,
        });
        Self { endpoint, sent: sent_rx, entered: entered_rx }
    }

    /// The next line the client sent on `lane`, decoded.
    async fn next_line_on(&mut self, lane: Lane) -> String {
        let mut assembler =
            crate::mux_codec::MuxLineAssembler::<()>::with_maximum(MAX_MUX_LINE_BYTES);
        loop {
            let frame = self.sent.recv().await.expect("the session endpoint is gone");
            if frame.lane != lane
                || frame.flags.contains(FrameFlags::OPEN)
                || frame.payload.is_empty()
            {
                continue;
            }
            if let Some(line) = assembler.push_retaining(frame.lane, frame.payload, ()).unwrap() {
                return String::from_utf8(line.payload().to_vec()).unwrap();
            }
        }
    }
}

impl HeldLaneEndpoint {
    fn release(&self) {
        self.gate.add_permits(1);
    }
}

#[async_trait]
impl SessionEndpoint for HeldLaneEndpoint {
    async fn send_frame(
        &self,
        _expected_generation: Option<u64>,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, ServiceError> {
        if self.held == Some(lane) && !flags.contains(FrameFlags::OPEN) {
            let _ = self.entered.send(lane);
            // The permit goes back on drop: once released, every later send passes.
            let _permit = self
                .gate
                .acquire()
                .await
                .map_err(|_| ServiceError::Transport("test gate closed".into()))?;
        }
        let sequence = self.sequence.fetch_add(1, Ordering::Relaxed) + 1;
        let generation = *self.generation.borrow();
        let frame = ReceivedFrame { generation, lane, stream, sequence, flags, payload };
        self.sent
            .send(frame)
            .map_err(|_| ServiceError::Transport("test endpoint closed".into()))?;
        Ok(sequence)
    }

    async fn receive_frame(&self) -> Result<Option<ReceivedFrame>, ServiceError> {
        std::future::pending().await
    }

    fn subscribe_generation(&self) -> watch::Receiver<u64> {
        self.generation.subscribe()
    }

    async fn close_session(&self) -> Result<(), ServiceError> {
        Ok(())
    }
}

/// One local socket's lines: `held_line` rides `held`, whose send waits; then a control
/// request. The control request must reach the session while the held send still waits, and
/// the held line must follow once its lane moves.
async fn control_request_leaves_while_held(held: Lane, held_line: &str, held_cmd: &str) {
    let mut session = Session::holding(Some(held));
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    let stream = client.open(Service::MuxControl, mux_control_open_metadata()).await.unwrap();
    let (mut app, bridge_side) = tokio::io::duplex(64 * 1024);
    let (reader, writer) = tokio::io::split(bridge_side);
    let bridge = tokio::spawn(pump_mux_client_buffered(
        Arc::new(stream),
        reader,
        writer,
        ServiceOpenFeatures::default(),
        VecDeque::new(),
        None,
    ));

    app.write_all(format!("{held_line}\n").as_bytes()).await.unwrap();
    app.write_all(b"{\"id\":2,\"cmd\":\"create-terminal\"}\n").await.unwrap();
    assert_eq!(session.entered.recv().await, Some(held), "the held lane never started its send");

    let control =
        tokio::time::timeout(STEP, session.next_line_on(Lane::Control)).await.unwrap_or_else(
            |_| panic!("a control request waited behind a held {held:?} send and never left"),
        );
    assert!(control.contains("\"create-terminal\""), "{control}");

    session.endpoint.release();
    let released = tokio::time::timeout(STEP, session.next_line_on(held))
        .await
        .unwrap_or_else(|_| panic!("the held {held:?} line never left after its lane moved"));
    assert!(released.contains(held_cmd), "{released}");

    drop(app);
    bridge.abort();
}

#[tokio::test(start_paused = true)]
async fn control_request_leaves_while_a_bulk_send_is_held() {
    control_request_leaves_while_held(
        Lane::Bulk,
        r#"{"id":1,"cmd":"read-scrollback","surface":"s"}"#,
        "\"read-scrollback\"",
    )
    .await;
}

#[tokio::test(start_paused = true)]
async fn control_request_leaves_while_an_interactive_send_is_held() {
    control_request_leaves_while_held(
        Lane::Interactive,
        r#"{"id":1,"cmd":"paste-image","op":"commit"}"#,
        "\"paste-image\"",
    )
    .await;
}

/// Lines of one lane keep their order, and a local end sends every queued line before the close.
#[tokio::test(start_paused = true)]
async fn lines_of_one_lane_keep_their_order_and_leave_before_the_close() {
    let mut session = Session::holding(None);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    let stream = client.open(Service::MuxControl, mux_control_open_metadata()).await.unwrap();
    let (mut app, bridge_side) = tokio::io::duplex(64 * 1024);
    let (reader, writer) = tokio::io::split(bridge_side);
    let bridge = tokio::spawn(pump_mux_client_buffered(
        Arc::new(stream),
        reader,
        writer,
        ServiceOpenFeatures::default(),
        VecDeque::new(),
        None,
    ));
    for id in 1..=20 {
        app.write_all(format!("{{\"id\":{id},\"cmd\":\"create-terminal\"}}\n").as_bytes())
            .await
            .unwrap();
    }
    app.shutdown().await.unwrap();
    tokio::time::timeout(STEP, bridge).await.expect("the bridge did not end").unwrap().unwrap();
    // Every frame is in by now: the lines in order, then the close.
    let mut assembler = crate::mux_codec::MuxLineAssembler::<()>::with_maximum(MAX_MUX_LINE_BYTES);
    let (mut lines, mut closed) = (Vec::new(), false);
    while let Ok(frame) = session.sent.try_recv() {
        if frame.lane != Lane::Control || frame.flags.contains(FrameFlags::OPEN) {
            continue;
        }
        if frame.flags.contains(FrameFlags::FIN) {
            closed = true;
            continue;
        }
        assert!(!closed, "a line left after the close");
        if let Some(line) = assembler.push_retaining(frame.lane, frame.payload, ()).unwrap() {
            lines.push(String::from_utf8(line.payload().to_vec()).unwrap());
        }
    }
    assert!(closed, "the stream was not closed");
    assert_eq!(lines.len(), 20, "{lines:?}");
    for (index, line) in lines.iter().enumerate() {
        let id = index + 1;
        assert!(line.starts_with(&format!("{{\"id\":{id},")), "line {id} came as {line}");
    }
}

/// The bridge's mux control open ends at its bound with a clear error when the daemon never
/// answers.
#[tokio::test(start_paused = true)]
async fn a_mux_control_open_the_daemon_never_answers_ends_at_its_bound() {
    let session = Session::holding(None);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    let started = tokio::time::Instant::now();
    let error =
        match tokio::time::timeout(STEP, open_mux_control_within(&client, STREAM_OPEN_WITHIN))
            .await
            .expect("the mux control open had no bound")
        {
            Ok(_) => panic!("a daemon that never answered opened the stream"),
            Err(error) => error,
        };
    assert!(matches!(error, BridgeError::OpenTimedOut { .. }), "{error}");
    assert!(error.to_string().contains("did not answer"), "{error}");
    let waited = started.elapsed();
    assert!(waited >= STREAM_OPEN_WITHIN && waited < STREAM_OPEN_WITHIN * 2, "{waited:?}");
}

/// A loopback tunnel open ends at its bound as `loopback.timeout`, so the client's
/// `loopback-open` gets an answer.
#[tokio::test(start_paused = true)]
async fn a_tunnel_open_the_daemon_never_answers_ends_as_loopback_timeout() {
    let session = Session::holding(None);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    let started = tokio::time::Instant::now();
    let refusal =
        match tokio::time::timeout(STEP, bridge_loopback::open_tunnel(&client, "127.0.0.1", 8080))
            .await
            .expect("the tunnel open had no bound")
        {
            Ok(_) => panic!("a daemon that never answered opened the tunnel"),
            Err(refusal) => refusal,
        };
    match refusal {
        bridge_loopback::Refusal::Refused(code, message) => {
            assert_eq!(code, "loopback.timeout", "{message}");
        }
        other => panic!("expected loopback.timeout, got {other:?}"),
    }
    let (waited, within) = (started.elapsed(), bridge_loopback::TUNNEL_OPEN_WITHIN);
    assert!(waited >= within && waited < within * 2, "{waited:?}");
}
