//! A control request leaves while another lane's send is held, and every stream open the bridge
//! makes for a local socket ends within its bound of carrier time (a carrier outage does not count). The clock is paused: a wait
//! that can never end fails the test at once (the runtime moves the clock only when every task
//! waits), so no test sleeps or races a timer.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use cmux_remote_protocol::{FrameFlags, Lane};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
use tokio::sync::{Semaphore, mpsc, watch};

use super::*;
use crate::service::{EndpointRole, SessionEndpoint};
use crate::session::ReceivedFrame;

/// Far longer than any bound under test; with the paused clock it costs nothing.
const STEP: Duration = Duration::from_secs(600);

/// A session that records what the client sends and answers only with the frames a test
/// delivers. A send on `held` (not the open) reports that it started, then waits for
/// [`HeldLaneEndpoint::release`]: the injected ordering point that stands for a lane whose
/// delivery window is full. `recovering` stands for a carrier the endpoint redials.
struct HeldLaneEndpoint {
    held: Option<Lane>,
    sent: mpsc::UnboundedSender<ReceivedFrame>,
    entered: mpsc::UnboundedSender<Lane>,
    gate: Semaphore,
    sequence: AtomicU64,
    generation: watch::Sender<u64>,
    incoming: Mutex<mpsc::UnboundedReceiver<ReceivedFrame>>,
    recovering: AtomicBool,
    tunnels_resume: bool,
}

struct Session {
    endpoint: Arc<HeldLaneEndpoint>,
    sent: mpsc::UnboundedReceiver<ReceivedFrame>,
    entered: mpsc::UnboundedReceiver<Lane>,
    deliver: mpsc::UnboundedSender<ReceivedFrame>,
}

impl Session {
    fn holding(held: Option<Lane>) -> Self {
        Self::new(held, false)
    }

    fn new(held: Option<Lane>, tunnels_resume: bool) -> Self {
        let (sent, sent_rx) = mpsc::unbounded_channel();
        let (entered, entered_rx) = mpsc::unbounded_channel();
        let (deliver, incoming) = mpsc::unbounded_channel();
        let (generation, _) = watch::channel(0);
        let endpoint = Arc::new(HeldLaneEndpoint {
            held,
            sent,
            entered,
            gate: Semaphore::new(0),
            sequence: AtomicU64::new(0),
            generation,
            incoming: Mutex::new(incoming),
            recovering: AtomicBool::new(false),
            tunnels_resume,
        });
        Self { endpoint, sent: sent_rx, entered: entered_rx, deliver }
    }

    /// The carrier is lost: the endpoint redials it.
    fn lose_carrier(&self) {
        self.endpoint.recovering.store(true, Ordering::Release);
    }

    /// The session resumed on a new carrier.
    fn resume(&self) {
        self.endpoint.recovering.store(false, Ordering::Release);
        self.endpoint.generation.send_modify(|generation| *generation += 1);
    }

    /// Whether the client has sent a RESET since the last call.
    fn sent_a_reset(&mut self) -> bool {
        let mut reset = false;
        while let Ok(frame) = self.sent.try_recv() {
            reset |= frame.flags.contains(FrameFlags::RESET);
        }
        reset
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
        match self.incoming.lock().await.recv().await {
            Some(frame) => Ok(Some(frame)),
            None => std::future::pending().await,
        }
    }

    fn subscribe_generation(&self) -> watch::Receiver<u64> {
        self.generation.subscribe()
    }

    async fn close_session(&self) -> Result<(), ServiceError> {
        Ok(())
    }

    fn carrier_recovering(&self) -> bool {
        self.recovering.load(Ordering::Acquire)
    }

    fn tunnel_resumes(&self) -> bool {
        self.tunnels_resume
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

/// The lines the carrier's log took, as `LEVEL target: text`.
type Logged = Arc<std::sync::Mutex<Vec<String>>>;

/// The carrier's subscriber (`log_lines.rs`) at its default level, writing into a list.
fn carrier_log() -> (crate::log_lines::LogLines, Logged) {
    let logged = Logged::default();
    let write = logged.clone();
    let lines = crate::log_lines::LogLines::new(
        tracing::level_filters::LevelFilter::WARN,
        Arc::new(move |level, target, line| {
            write.lock().unwrap().push(format!("{level} {target}: {line}"));
        }),
    );
    (lines, logged)
}

/// The first logged line with `needle`, waiting for it on the paused clock.
async fn logged_line(logged: &Logged, needle: &str) -> String {
    tokio::time::timeout(STEP, async {
        loop {
            if let Some(line) = logged.lock().unwrap().iter().find(|line| line.contains(needle)) {
                return line.clone();
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("the carrier log never took {needle:?}: {logged:?}"))
}

/// A lane send that waits past its mark (2 s) writes a line to the carrier's log with its lane
/// and what waits behind it, and another when it ends.
#[tokio::test(start_paused = true)]
async fn a_held_lane_send_writes_its_lane_and_backlog_to_the_carrier_log() {
    let (lines, logged) = carrier_log();
    let _log = tracing::subscriber::set_default(lines);
    let mut session = Session::holding(Some(Lane::Bulk));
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
    for id in 1..=3 {
        let line = format!("{{\"id\":{id},\"cmd\":\"read-scrollback\",\"surface\":\"s\"}}\n");
        app.write_all(line.as_bytes()).await.unwrap();
    }
    assert_eq!(session.entered.recv().await, Some(Lane::Bulk), "the bulk send never started");

    let waited = logged_line(&logged, "a mux lane send has waited 2000 ms").await;
    assert!(waited.starts_with("WARN cmux_remote::bridge::bridge_lanes: "), "{waited}");
    // The held line's send, then two lines queued behind it, each charged 1 KiB.
    for field in ["lane=Bulk", "queued_lines=2", "queued_bytes=3072"] {
        assert!(waited.contains(field), "no {field} in {waited:?}");
    }
    session.endpoint.release();
    let ended = logged_line(&logged, "a slow mux lane send ended").await;
    for field in ["lane=Bulk", "ok=true", "waited_ms="] {
        assert!(ended.contains(field), "no {field} in {ended:?}");
    }
    drop(app);
    bridge.abort();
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
    // The lines in order, then the close.
    let mut assembler = crate::mux_codec::MuxLineAssembler::<()>::with_maximum(MAX_MUX_LINE_BYTES);
    let mut lines = Vec::new();
    loop {
        let frame = tokio::time::timeout(STEP, session.sent.recv())
            .await
            .expect("the stream was not closed")
            .expect("the session endpoint is gone");
        if frame.lane != Lane::Control || frame.flags.contains(FrameFlags::OPEN) {
            continue;
        }
        if frame.flags.contains(FrameFlags::FIN) {
            break;
        }
        if let Some(line) = assembler.push_retaining(frame.lane, frame.payload, ()).unwrap() {
            lines.push(String::from_utf8(line.payload().to_vec()).unwrap());
        }
    }
    bridge.abort();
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

/// The bridge's mux control open waits out a carrier outage of any length without giving up (a
/// cancelled open would reset its stream across the outage), and is bounded again once the session
/// resumes.
#[tokio::test(start_paused = true)]
async fn a_mux_control_open_waits_out_a_carrier_outage_and_is_bounded_after_the_resume() {
    let mut session = Session::holding(None);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    session.lose_carrier();
    let mut open = tokio::spawn({
        let client = client.clone();
        async move { open_mux_control_within(&client, STREAM_OPEN_WITHIN).await.map(|_| ()) }
    });
    let outage = tokio::time::timeout(STEP, &mut open).await;
    assert!(outage.is_err(), "the open gave up during the carrier outage: {outage:?}");
    assert!(!session.sent_a_reset(), "the open reset its stream during the carrier outage");
    session.resume();
    let resumed = tokio::time::Instant::now();
    let ended =
        tokio::time::timeout(STEP, open).await.expect("the open had no bound after the resume");
    assert!(matches!(ended, Ok(Err(BridgeError::OpenTimedOut { .. }))), "{ended:?}");
    let waited = resumed.elapsed();
    assert!(waited >= STREAM_OPEN_WITHIN && waited < STREAM_OPEN_WITHIN * 2, "{waited:?}");
}

/// The same for a loopback tunnel open on a session that resumes tunnels.
#[tokio::test(start_paused = true)]
async fn a_tunnel_open_waits_out_a_carrier_outage_and_is_bounded_after_the_resume() {
    let mut session = Session::new(None, true);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    session.lose_carrier();
    let mut open = tokio::spawn({
        let client = client.clone();
        async move {
            match bridge_loopback::open_tunnel(&client, "127.0.0.1", 8080).await {
                Ok(_) => None,
                Err(bridge_loopback::Refusal::Refused(code, _)) => Some(code),
                Err(bridge_loopback::Refusal::Fallback) => Some("fallback".into()),
            }
        }
    });
    let outage = tokio::time::timeout(STEP, &mut open).await;
    assert!(outage.is_err(), "the tunnel open gave up during the carrier outage: {outage:?}");
    assert!(!session.sent_a_reset(), "the tunnel open reset its stream during the carrier outage");
    session.resume();
    let resumed = tokio::time::Instant::now();
    let ended =
        tokio::time::timeout(STEP, open).await.expect("the open had no bound after the resume");
    assert_eq!(ended.unwrap().as_deref(), Some("loopback.timeout"));
    let (waited, within) = (resumed.elapsed(), bridge_loopback::TUNNEL_OPEN_WITHIN);
    assert!(waited >= within && waited < within * 2, "{waited:?}");
}

/// A forward whose client sent bytes before its open was answered, on a daemon without the
/// splice: the bytes are queued at the bridge, which the daemon's own open cannot take, so the
/// open fails with an error instead of reaching the daemon with the bytes lost.
#[tokio::test(start_paused = true)]
async fn data_sent_before_a_fallback_open_was_answered_fails_the_open_instead_of_vanishing() {
    let mut session = Session::new(None, true);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    let stream = client.open(Service::MuxControl, mux_control_open_metadata()).await.unwrap();
    let (app, bridge_side) = tokio::io::duplex(64 * 1024);
    let (reader, writer) = tokio::io::split(bridge_side);
    let bridge = tokio::spawn(pump_mux_client_buffered(
        Arc::new(stream),
        reader,
        writer,
        ServiceOpenFeatures::default(),
        VecDeque::new(),
        Some(client.clone()),
    ));
    let (app_reader, mut app_writer) = tokio::io::split(app);
    let mut app_reader = tokio::io::BufReader::new(app_reader);
    for line in [
        r#"{"id":1,"cmd":"set-client-info","capabilities":["loopback-forward-v1"]}"#,
        r#"{"id":2,"cmd":"loopback-open","stream":7,"host":"127.0.0.1","port":8080}"#,
        r#"{"id":3,"cmd":"loopback-data","stream":7,"data":"aGk="}"#,
    ] {
        app_writer.write_all(format!("{line}\n").as_bytes()).await.unwrap();
    }
    // The bridge took the data line (queued for the pending open) before the open is answered.
    loop {
        let mut line = String::new();
        let read = tokio::time::timeout(STEP, app_reader.read_line(&mut line))
            .await
            .expect("the data line was never answered")
            .unwrap();
        assert!(read > 0, "the bridge closed the local socket");
        if line.contains("\"id\":3") {
            assert!(line.contains("\"ok\":true"), "{line}");
            break;
        }
    }
    // The tunnel open, then the daemon's answer: it has no splice.
    let tunnel = loop {
        let frame = tokio::time::timeout(STEP, session.sent.recv())
            .await
            .expect("the bridge never opened a tunnel")
            .expect("the session endpoint is gone");
        if frame.lane == Lane::Tunnel && frame.flags.contains(FrameFlags::OPEN) {
            break frame.stream;
        }
    };
    let rejected = br#"{"type":"rejected","code":"unsupported","message":"no splice"}"#;
    for (sequence, flags, payload) in
        [(1, FrameFlags::empty(), Bytes::from_static(rejected)), (2, FrameFlags::FIN, Bytes::new())]
    {
        let frame = ReceivedFrame {
            generation: 0,
            lane: Lane::Tunnel,
            stream: tunnel,
            sequence,
            flags,
            payload,
        };
        session.deliver.send(frame).unwrap();
    }
    let open_reply = loop {
        let mut line = String::new();
        let read = tokio::time::timeout(STEP, app_reader.read_line(&mut line))
            .await
            .expect("the open was never answered")
            .unwrap();
        assert!(read > 0, "the bridge closed the local socket");
        if line.contains("\"id\":2") {
            break line;
        }
    };
    assert!(open_reply.contains("\"ok\":false"), "{open_reply}");
    assert!(open_reply.contains("loopback.refused"), "{open_reply}");
    let mut forwarded = Vec::new();
    while let Ok(frame) = session.sent.try_recv() {
        forwarded.push(String::from_utf8_lossy(&frame.payload).into_owned());
    }
    assert!(
        !forwarded.iter().any(|payload| payload.contains("loopback-open")),
        "the open went on to the daemon without its bytes: {forwarded:?}"
    );
    bridge.abort();
}

/// A `loopback-open` of a host the splice does not take (a remote egress host) goes to the daemon
/// on mux-control with every later line of its stream, as on a session that does not resume
/// tunnels: the daemon's splice refuses every host that is not loopback, while its
/// `loopback-open` opens an egress host.
#[tokio::test(start_paused = true)]
async fn a_remote_egress_open_goes_to_the_daemon_with_its_stream() {
    let mut session = Session::new(None, true);
    let client = ServiceMultiplexer::new(session.endpoint.clone(), EndpointRole::Client);
    let stream = client.open(Service::MuxControl, mux_control_open_metadata()).await.unwrap();
    let (app, bridge_side) = tokio::io::duplex(64 * 1024);
    let (reader, writer) = tokio::io::split(bridge_side);
    let bridge = tokio::spawn(pump_mux_client_buffered(
        Arc::new(stream),
        reader,
        writer,
        ServiceOpenFeatures::default(),
        VecDeque::new(),
        Some(client.clone()),
    ));
    let (_app_reader, mut app_writer) = tokio::io::split(app);
    for line in [
        r#"{"id":1,"cmd":"set-client-info","capabilities":["loopback-forward-v1","remote-egress-v1"]}"#,
        r#"{"id":2,"cmd":"loopback-open","stream":9,"host":"example.com","port":443}"#,
        r#"{"id":3,"cmd":"loopback-data","stream":9,"data":"aGk="}"#,
        r#"{"id":4,"cmd":"loopback-close","stream":9}"#,
    ] {
        app_writer.write_all(format!("{line}\n").as_bytes()).await.unwrap();
    }
    let mut forwarded = Vec::new();
    let mut tunnel_opened = false;
    while !forwarded.iter().any(|payload: &String| payload.contains("\"id\":4")) {
        let frame = tokio::time::timeout(STEP, session.sent.recv())
            .await
            .expect("the egress stream's lines never reached the daemon")
            .expect("the session endpoint is gone");
        tunnel_opened |= frame.lane == Lane::Tunnel && frame.flags.contains(FrameFlags::OPEN);
        forwarded.push(String::from_utf8_lossy(&frame.payload).into_owned());
    }
    assert!(!tunnel_opened, "the bridge opened a tunnel for a host the splice refuses");
    for id in ["\"id\":2", "\"id\":3", "\"id\":4"] {
        assert!(
            forwarded.iter().any(|payload| payload.contains(id)),
            "{id} did not reach the daemon: {forwarded:?}"
        );
    }
    bridge.abort();
}
