use std::collections::BTreeMap;
use std::sync::Mutex as StdMutex;
use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

use bytes::Bytes;
use cmux_remote_protocol::{Lane, LanePolicy, SessionId};
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tokio_tungstenite::accept_hdr_async;
use tokio_tungstenite::tungstenite::handshake::server::Request;
use tokio_tungstenite::tungstenite::protocol::frame::Frame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::{Data, OpCode};

use super::liveness::RETRY_AFTER_MAX;
use super::*;

/// The wall clock of [`a_pause_longer_than_the_backoff_resets_the_counters_whichever_wakeup_fires`]:
/// seconds added to a fixed start.
static WALL_AHEAD_S: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn test_wall() -> std::time::SystemTime {
    std::time::SystemTime::UNIX_EPOCH
        + Duration::from_secs(1_800_000_000 + WALL_AHEAD_S.load(AtomicOrdering::SeqCst))
}

/// A pause longer than the backoff: at the wakeup the sleep and the clock
/// check are both ready. Whichever `select!` picks, the jump is seen, the
/// counters start over and the next failure waits the first backoff (1 s),
/// not the 60 s from before the pause.
#[tokio::test(start_paused = true)]
async fn a_pause_longer_than_the_backoff_resets_the_counters_whichever_wakeup_fires() {
    use super::liveness::{FIRST_CREDENTIAL_BACKOFF, MAX_CREDENTIAL_BACKOFF};
    // `select!` picks among ready branches at random: many rounds make
    // the sleep branch win at least once.
    for round in 0..32 {
        let mut retry = Retry::new();
        let mut wait = Duration::ZERO;
        while wait < MAX_CREDENTIAL_BACKOFF {
            wait = retry.wait(Ended::Credential, 1.0);
        }
        let (_shutdown_tx, mut shutdown) = watch::channel(false);
        let task = tokio::spawn(async move {
            let waited = back_off(&mut retry, wait, &mut shutdown, test_wall).await;
            (waited, retry)
        });
        // The wait starts and takes its first (immediate) clock check.
        for _ in 0..8 {
            tokio::task::yield_now().await;
        }
        // The machine pauses for ten minutes; its monotonic clock moves
        // past the whole backoff at once, the wall clock ten minutes.
        WALL_AHEAD_S.fetch_add(600, AtomicOrdering::SeqCst);
        tokio::time::advance(wait + CHECK_INTERVAL).await;
        let (waited, mut retry) = task.await.unwrap();
        assert_eq!(waited, Waited::Resumed, "round {round}");
        assert_eq!(
            retry.wait(Ended::Credential, 1.0),
            FIRST_CREDENTIAL_BACKOFF,
            "round {round}: the next failure waits the first backoff"
        );
    }
}

/// The wall clock of [`a_pause_whose_clocks_all_kept_running_resets_the_counters`]: its own, so the test above
/// moving its clock never makes this one pass.
static STEADY_WALL_AHEAD_S: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn steady_test_wall() -> std::time::SystemTime {
    std::time::SystemTime::UNIX_EPOCH
        + Duration::from_secs(1_800_000_000 + STEADY_WALL_AHEAD_S.load(AtomicOrdering::SeqCst))
}

/// A pause longer than the backoff on a VM provider that keeps every guest
/// clock running: the wall clock moves exactly as far as the monotonic one, so
/// it never steps past it. The wait still sees the pause (the monotonic clock
/// moved past the relay's retirement between two looks a second apart), the
/// counters start over and the next failure waits the first backoff.
#[tokio::test(start_paused = true)]
async fn a_pause_whose_clocks_all_kept_running_resets_the_counters() {
    use super::liveness::{FIRST_CREDENTIAL_BACKOFF, MAX_CREDENTIAL_BACKOFF};
    for round in 0..32 {
        let mut retry = Retry::new();
        let mut wait = Duration::ZERO;
        while wait < MAX_CREDENTIAL_BACKOFF {
            wait = retry.wait(Ended::Credential, 1.0);
        }
        let (_shutdown_tx, mut shutdown) = watch::channel(false);
        let task = tokio::spawn(async move {
            let waited = back_off(&mut retry, wait, &mut shutdown, steady_test_wall).await;
            (waited, retry)
        });
        for _ in 0..8 {
            tokio::task::yield_now().await;
        }
        // Ten minutes paused: both clocks move ten minutes.
        let paused = Duration::from_secs(600);
        STEADY_WALL_AHEAD_S.fetch_add(paused.as_secs(), AtomicOrdering::SeqCst);
        tokio::time::advance(paused).await;
        let (waited, mut retry) = task.await.unwrap();
        assert_eq!(waited, Waited::Resumed, "round {round}");
        assert_eq!(
            retry.wait(Ended::Credential, 1.0),
            FIRST_CREDENTIAL_BACKOFF,
            "round {round}: the next failure waits the first backoff"
        );
    }
}

/// The wall clock of [`a_wall_clock_step_alone_ends_the_wait_as_a_resume`]: its own, as above.
static FROZEN_WALL_AHEAD_S: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn frozen_test_wall() -> std::time::SystemTime {
    std::time::SystemTime::UNIX_EPOCH
        + Duration::from_secs(1_800_000_000 + FROZEN_WALL_AHEAD_S.load(AtomicOrdering::SeqCst))
}

/// The wall-clock path on its own: the monotonic clock moves 10 s (well
/// inside the relay's 45 s and the 60 s backoff) while the wall clock moves
/// ten minutes, so only the wall step can end the wait as a resume.
#[tokio::test(start_paused = true)]
async fn a_wall_clock_step_alone_ends_the_wait_as_a_resume() {
    use super::liveness::MAX_CREDENTIAL_BACKOFF;
    let mut retry = Retry::new();
    let mut wait = Duration::ZERO;
    while wait < MAX_CREDENTIAL_BACKOFF {
        wait = retry.wait(Ended::Credential, 1.0);
    }
    let (_shutdown_tx, mut shutdown) = watch::channel(false);
    let task =
        tokio::spawn(
            async move { back_off(&mut retry, wait, &mut shutdown, frozen_test_wall).await },
        );
    for _ in 0..8 {
        tokio::task::yield_now().await;
    }
    FROZEN_WALL_AHEAD_S.fetch_add(600, AtomicOrdering::SeqCst);
    tokio::time::advance(Duration::from_secs(10)).await;
    assert_eq!(task.await.unwrap(), Waited::Resumed);
}

pub async fn receive_test_control(socket: &mut WebSocketStream<TcpStream>) -> RelayControl {
    let message = socket.next().await.unwrap().unwrap();
    let Message::Text(text) = message else {
        panic!("expected relay control text, got {message:?}");
    };
    serde_json::from_str(&text).unwrap()
}

pub async fn send_test_control(ws: &mut WebSocketStream<TcpStream>, control: &RelayControl) {
    ws.send(Message::Text(serde_json::to_string(control).unwrap().into())).await.unwrap();
}

#[allow(clippy::result_large_err)] // Required by tungstenite's handshake callback signature.
pub async fn accept_with_authorization(stream: TcpStream) -> (WebSocketStream<TcpStream>, String) {
    let authorization = Arc::new(StdMutex::new(None));
    let observed = authorization.clone();
    let socket = accept_hdr_async(stream, move |request: &Request, response| {
        let value = request
            .headers()
            .get(AUTHORIZATION)
            .and_then(|value| value.to_str().ok())
            .map(str::to_owned);
        *observed.lock().unwrap() = value;
        Ok(response)
    })
    .await
    .unwrap();
    let authorization = authorization.lock().unwrap().take().unwrap();
    (socket, authorization)
}

/// What a relay that predates Standby answers one: `unexpected-control`, not retryable, which the
/// daemon reads as `StandbyEnd::Unsupported`.
async fn refuse_standby(socket: &mut WebSocketStream<TcpStream>) {
    send_test_control(
        socket,
        &RelayControl::Error {
            code: "unexpected-control".into(),
            message: "relay control message is not valid here".into(),
            retryable: false,
        },
    )
    .await;
}

/// The next socket that is not a Standby: upgraded, with its authorization and first control. A
/// registered daemon also opens `STANDBY_SOCKETS` Standby sockets on every relay route; each is
/// refused as a relay older than Standby would ([`refuse_standby`]), so a mock relay that is not
/// about Standby behaves like one that predates it.
async fn accept_skipping_standbys(
    listener: &TcpListener,
) -> (WebSocketStream<TcpStream>, String, RelayControl) {
    loop {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, authorization) = accept_with_authorization(stream).await;
        let control = receive_test_control(&mut socket).await;
        if matches!(control, RelayControl::Standby { .. }) {
            refuse_standby(&mut socket).await;
            continue;
        }
        return (socket, authorization, control);
    }
}

/// Accept and refuse the `STANDBY_SOCKETS` Standbys a daemon opens once it is registered, as a
/// relay that predates Standby would: the daemon asks again only after 600 s, so every later
/// socket is the test's own.
async fn refuse_standbys(listener: &TcpListener) {
    for _ in 0..standby::STANDBY_SOCKETS {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, _) = accept_with_authorization(stream).await;
        assert!(matches!(receive_test_control(&mut socket).await, RelayControl::Standby { .. }));
        refuse_standby(&mut socket).await;
    }
}

/// A relay that takes the TCP connection and never answers the upgrade (a
/// socket that died silently mid-open): the open fails within
/// [`RELAY_CONNECT_TIMEOUT`] as a retryable carrier failure, so a daemon's
/// registration logs it and registers again instead of waiting forever.
#[tokio::test(start_paused = true)]
async fn a_relay_open_with_no_answer_fails_retryably_within_the_connect_timeout() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let (held_tx, held_rx) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        // Hold the stream open, unanswered, until the test ends.
        let _ = held_rx.await;
        drop(stream);
    });

    let started = Instant::now();
    let error = match connect_relay_socket_once(
        &endpoint,
        None,
        MAX_RELAY_CONTROL_MESSAGE_BYTES,
        &RelayTls::default(),
    )
    .await
    {
        Ok(_) => panic!("an unanswered relay upgrade opened"),
        Err(error) => error.into_provider_error(),
    };
    assert!(started.elapsed() <= RELAY_CONNECT_TIMEOUT + Duration::from_millis(100));
    assert!(error.to_string().contains("no answer within 10000 ms"), "{error}");
    assert!(error.is_retryable_carrier_failure(), "{error}");
    let _ = held_tx.send(());
    server.await.unwrap();
}

#[tokio::test]
async fn relay_dial_bounds_fragmented_messages_and_disables_nagle() {
    const MAXIMUM: usize = 8;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
        socket
            .send(Message::Frame(Frame::message(
                Bytes::from_static(b"12345"),
                OpCode::Data(Data::Binary),
                false,
            )))
            .await
            .unwrap();
        socket
            .send(Message::Frame(Frame::message(
                Bytes::from_static(b"67890"),
                OpCode::Data(Data::Continue),
                true,
            )))
            .await
            .unwrap();
    });

    let mut socket =
        match connect_relay_socket_once(&endpoint, None, MAXIMUM, &RelayTls::default()).await {
            Ok(socket) => socket,
            Err(_) => panic!("bounded relay WebSocket dial failed"),
        };
    let MaybeTlsStream::Plain(stream) = socket.get_ref() else {
        panic!("test relay did not use a plain TCP stream");
    };
    assert!(stream.nodelay().unwrap(), "relay dial left Nagle enabled");
    let error = socket
        .next()
        .await
        .expect("relay WebSocket closed before the oversize message")
        .expect_err("relay WebSocket accepted an oversize fragmented message");
    assert!(
        error.to_string().contains("Message too long: 10 > 8"),
        "relay limit was not enforced by the WebSocket codec: {error}"
    );
    server.await.unwrap();
}

#[tokio::test]
async fn established_relay_circuit_treats_retryable_error_as_carrier_loss() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let circuit = CircuitId("retryable-error-circuit".into());
    let lane = LaneToken("retryable-error-lane".into());
    let server_circuit = circuit.clone();
    let server_lane = lane.clone();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer join-ticket");
        assert_eq!(
            receive_test_control(&mut socket).await,
            RelayControl::Join {
                protocol: REMOTE_PROTOCOL_VERSION,
                slot: "test-slot".into(),
                circuit: server_circuit.clone(),
                lane: server_lane.clone(),
                generation: 4,
                ticket: "join-ticket".into(),
                role: RelayRole::Client,
            }
        );
        send_test_control(
            &mut socket,
            &RelayControl::Ready { circuit: server_circuit, lane: server_lane, generation: 4 },
        )
        .await;
        send_test_control(
            &mut socket,
            &RelayControl::Error {
                code: "peer-disconnected".into(),
                message: "peer disconnected".into(),
                retryable: true,
            },
        )
        .await;
    });

    let link = join_circuit(
        &endpoint,
        "test-slot",
        RelayRole::Client,
        RelayCircuitFraming::Single,
        circuit,
        lane,
        4,
        "join-ticket".into(),
        64,
        Duration::from_secs(1),
        &RelayTls::default(),
    )
    .await
    .unwrap();
    assert!(matches!(link.receive().await, Err(LinkError::Transport(_))));
    server.await.unwrap();
}

#[tokio::test]
async fn relay_circuit_join_timeout_is_retryable_carrier_failure() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let circuit = CircuitId("join-timeout-circuit".into());
    let lane = LaneToken("join-timeout-lane".into());
    let server_circuit = circuit.clone();
    let server_lane = lane.clone();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer join-ticket");
        assert_eq!(
            receive_test_control(&mut socket).await,
            RelayControl::Join {
                protocol: REMOTE_PROTOCOL_VERSION,
                slot: "test-slot".into(),
                circuit: server_circuit,
                lane: server_lane,
                generation: 5,
                ticket: "join-ticket".into(),
                role: RelayRole::Client,
            }
        );
        let _ = socket.next().await;
    });

    let result = join_circuit(
        &endpoint,
        "test-slot",
        RelayRole::Client,
        RelayCircuitFraming::Single,
        circuit,
        lane,
        5,
        "join-ticket".into(),
        64,
        Duration::from_millis(20),
        &RelayTls::default(),
    )
    .await;
    let error = match result {
        Ok(_) => panic!("relay circuit unexpectedly became ready"),
        Err(error) => error,
    };
    assert!(error.is_retryable_carrier_failure(), "{error}");
    server.await.unwrap();
}

#[tokio::test]
async fn retryable_relay_circuit_rejection_is_retryable_carrier_failure() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let circuit = CircuitId("join-rejection-circuit".into());
    let lane = LaneToken("join-rejection-lane".into());
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, _) = accept_with_authorization(stream).await;
        assert!(matches!(
            receive_test_control(&mut socket).await,
            RelayControl::Join { generation: 6, .. }
        ));
        send_test_control(
            &mut socket,
            &RelayControl::Error {
                code: "peer-unavailable".into(),
                message: "peer is not ready".into(),
                retryable: true,
            },
        )
        .await;
    });

    let result = join_circuit(
        &endpoint,
        "test-slot",
        RelayRole::Client,
        RelayCircuitFraming::Single,
        circuit,
        lane,
        6,
        "join-ticket".into(),
        64,
        Duration::from_secs(1),
        &RelayTls::default(),
    )
    .await;
    let error = match result {
        Ok(_) => panic!("relay circuit unexpectedly became ready"),
        Err(error) => error,
    };
    assert!(error.is_retryable_carrier_failure(), "{error}");
    server.await.unwrap();
}

#[tokio::test]
async fn retryable_allocation_rejection_is_retryable_carrier_failure() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
        send_test_control(
            &mut socket,
            &RelayControl::Error {
                code: "edge-unavailable".into(),
                message: "try another edge".into(),
                retryable: true,
            },
        )
        .await;
    });

    let mut socket = connect_relay_socket(
        &endpoint,
        None,
        MAX_RELAY_CONTROL_MESSAGE_BYTES,
        &RelayTls::default(),
    )
    .await
    .unwrap();
    let lane = LaneToken("allocation-rejection-lane".into());
    let error = match read_until_allocation(&mut socket, &lane, 7).await {
        Ok(_) => panic!("relay allocation unexpectedly succeeded"),
        Err(error) => error.into_provider_error(),
    };
    assert!(error.is_retryable_carrier_failure(), "{error}");
    server.await.unwrap();
}

#[tokio::test]
async fn relay_registration_timeout_is_retryable_carrier_failure() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer registration-ticket");
        assert!(matches!(receive_test_control(&mut socket).await, RelayControl::Register { .. }));
        let _ = socket.next().await;
    });
    let config = RelayDaemonConfig {
        endpoint: Url::parse(&format!("ws://{address}/v1/relay")).unwrap(),
        slot: "test-slot".into(),
        ticket: String::new(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_millis(20),
    };
    let credentials = RelayCredentialSource::static_ticket("registration-ticket").unwrap();

    let result = authenticate_daemon_control(&config, &credentials, &RelayTls::default()).await;
    let error = match result {
        Ok(_) => panic!("relay registration unexpectedly succeeded"),
        Err(error) => error,
    };
    assert!(error.is_retryable_carrier_failure(), "{error}");
    server.await.unwrap();
}

#[tokio::test]
async fn closed_relay_control_socket_is_retryable_carrier_failure() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
        socket.close(None).await.unwrap();
    });

    let mut socket = connect_relay_socket(
        &endpoint,
        None,
        MAX_RELAY_CONTROL_MESSAGE_BYTES,
        &RelayTls::default(),
    )
    .await
    .unwrap();
    let error = read_control(&mut socket).await.unwrap_err();
    assert!(error.is_retryable_carrier_failure(), "{error}");
    server.await.unwrap();
}

#[tokio::test]
async fn cancelling_registration_startup_closes_its_spawned_control_loop() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("relay+ws://{}", listener.local_addr().unwrap())).unwrap();
    let (registered_tx, registered_rx) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, _) = accept_with_authorization(stream).await;
        assert!(matches!(receive_test_control(&mut socket).await, RelayControl::Register { .. }));
        let _ = registered_tx.send(());
        let closed = tokio::time::timeout(Duration::from_secs(1), socket.next())
            .await
            .expect("cancelled registration left its control socket open");
        matches!(closed, None | Some(Err(_)))
    });

    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-cancel", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = tokio::spawn(register_relay_daemon(
        daemon,
        RelayDaemonConfig {
            endpoint,
            slot: "cancelled-slot".into(),
            ticket: "registration-ticket".into(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(5),
        },
    ));
    registered_rx.await.unwrap();
    registration.abort();
    assert!(registration.await.unwrap_err().is_cancelled());
    assert!(server.await.unwrap());
}

#[cfg(unix)]
#[tokio::test]
async fn failed_credential_command_reports_its_status_and_stderr_codes_only() {
    // What `cmux host cloud carrier-ticket` prints for a platform 404.
    let line = "cmux host cloud carrier-ticket: carrier.unavailable: cmux has no carrier \
                    route here yet.";
    let source = RelayCredentialSource::command(
        "/bin/sh",
        ["-c".to_owned(), format!("echo '{line}' >&2; exit 3")],
    );
    let error = source.fetch().await.unwrap_err();
    assert!(is_credential_source_error(&error), "{error}");
    assert_eq!(
        error.to_string(),
        format!(
            "transport provider failed: relay credential source command was unsuccessful (exit status: 3); \
                 stderr: {} bytes, codes carrier.unavailable",
            line.len() + 1
        )
    );
}

#[cfg(unix)]
#[tokio::test]
async fn failed_credential_command_keeps_only_a_bounded_tail() {
    let source = RelayCredentialSource::command(
        "/bin/sh",
        [
            "-c",
            "echo 'auth.refused: early' >&2; head -c 5000 /dev/zero | tr '\\0' x >&2; \
                 echo ' carrier.unreachable: late' >&2; exit 1",
        ],
    );
    let message = source.fetch().await.unwrap_err().to_string();
    assert!(
        message.ends_with(&format!(
            "; stderr: {CREDENTIAL_COMMAND_STDERR_TAIL_BYTES} bytes, codes carrier.unreachable"
        )),
        "{message}"
    );
    assert!(!message.contains("auth.refused"), "the tail is unbounded: {message}");
}

#[cfg(unix)]
#[tokio::test]
async fn oversized_credential_answer_reports_its_stderr_code() {
    // #37670 review 4 F3: a bad answer on stdout keeps stderr's code.
    let script = format!(
        "echo carrier.bad_answer: too long >&2; head -c {} /dev/zero | tr '\\0' a",
        MAX_RELAY_CREDENTIAL_BYTES + 10
    );
    let source = RelayCredentialSource::command_with_timeout(
        "/bin/sh",
        ["-c".to_owned(), script],
        Duration::from_secs(10),
    );
    let message = source.fetch().await.unwrap_err().to_string();
    assert!(message.contains("was too large"), "{message}");
    assert!(message.ends_with("codes carrier.bad_answer"), "{message}");
}

#[cfg(unix)]
#[tokio::test]
async fn timed_out_credential_command_reports_its_stderr_length() {
    let source = RelayCredentialSource::command_with_timeout(
        "/bin/sh",
        ["-c", "echo stuck on the agent >&2; exec sleep 30"],
        Duration::from_millis(200),
    );
    let started = Instant::now();
    let message = source.fetch().await.unwrap_err().to_string();
    assert!(started.elapsed() < Duration::from_secs(5), "the command was not stopped");
    assert!(message.ends_with("timed out after 200 ms; stderr: 19 bytes"), "{message}");
}

/// A client ticket command whose answer comes only when the test writes it:
/// `cat` of a FIFO, a slow peer on tokio's paused clock. The writer is a
/// blocking task, which keeps the clock from moving on its own (tokio holds
/// auto-advance while one runs) until `done` is sent: only `advance` moves it.
#[cfg(unix)]
fn fifo_ticket_command() -> (
    tempfile::TempDir,
    RelayCredentialSource,
    std::sync::mpsc::Sender<Option<&'static str>>,
    std::sync::mpsc::Sender<()>,
    tokio::task::JoinHandle<()>,
) {
    let dir = tempfile::tempdir().unwrap();
    let fifo = dir.path().join("ticket");
    assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
    let source = RelayCredentialSource::command("/bin/cat", [fifo.as_os_str().to_owned()]);
    let (answer_tx, answer_rx) = std::sync::mpsc::channel::<Option<&'static str>>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let writer = tokio::task::spawn_blocking(move || {
        if let Ok(Some(answer)) = answer_rx.recv() {
            std::fs::write(&fifo, answer).unwrap();
        }
        let _ = done_rx.recv();
    });
    (dir, source, answer_tx, done_tx, writer)
}

/// A client's ticket command that answers 12 s in (a busy machine, a slow
/// service) is used: it was killed at a fixed 10 s and asked again from
/// scratch, so a slow answer never came. No real time passes.
#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn a_client_ticket_command_answering_after_10_s_is_used() {
    let (_dir, source, answer, done, writer) = fifo_ticket_command();
    let started = Instant::now();
    let fetch = tokio::spawn(async move { source.fetch().await });
    // The fetch starts its command and its timeout before the clock moves.
    for _ in 0..8 {
        tokio::task::yield_now().await;
    }
    tokio::time::advance(Duration::from_secs(12)).await;
    answer.send(Some("slow-ticket\n")).unwrap();
    let credential = fetch.await.unwrap().unwrap();
    assert_eq!(credential.expose(), "slow-ticket");
    assert!(started.elapsed() >= Duration::from_secs(12), "{:?}", started.elapsed());
    done.send(()).unwrap();
    writer.await.unwrap();
}

/// A client's ticket command that never answers still ends, at its bound.
#[cfg(unix)]
#[tokio::test(start_paused = true)]
async fn a_hung_client_ticket_command_still_ends() {
    let (_dir, source, answer, done, writer) = fifo_ticket_command();
    let fetch = tokio::spawn(async move { source.fetch().await });
    for _ in 0..8 {
        tokio::task::yield_now().await;
    }
    tokio::time::advance(DAEMON_TICKET_COMMAND_TIMEOUT).await;
    let message = fetch.await.unwrap().unwrap_err().to_string();
    assert!(message.contains("timed out after 35000 ms"), "{message}");
    drop(answer);
    done.send(()).unwrap();
    writer.await.unwrap();
}
#[cfg(unix)]
#[tokio::test]
async fn background_registration_retries_a_failing_ticket_command_until_shutdown() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let directory = tempfile::tempdir().unwrap();
    let attempts = directory.path().join("attempts");
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-ticket-retry", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = spawn_relay_daemon_registration(
        daemon,
        RelayDaemonConfig {
            endpoint: Url::parse("relay+ws://127.0.0.1:9").unwrap(),
            slot: "ticket-retry-slot".into(),
            ticket: String::new(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(1),
        },
        RelayCredentialSource::command(
            "/bin/sh",
            [
                "-c".to_owned(),
                format!("echo attempt >> '{}'; echo refused >&2; exit 1", attempts.display()),
            ],
        ),
        "test",
    )
    .expect("a failing ticket command is not a configuration error");
    let count = || std::fs::read_to_string(&attempts).map(|text| text.lines().count()).unwrap_or(0);
    tokio::time::timeout(Duration::from_secs(10), async {
        while count() < 2 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the registration did not retry the ticket command");
    tokio::time::timeout(Duration::from_secs(1), registration.shutdown())
        .await
        .expect("the registration did not stop at shutdown");
    let stopped = count();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(count(), stopped, "the registration kept running after shutdown");
}

#[test]
fn a_register_is_logged_with_its_slot_and_time_first_and_after_a_drop() {
    let started = Instant::now();
    let at = |ms| started + Duration::from_millis(ms);
    let mut log =
        RegisterLog::new(Some("cmux-tui: relay registration on relay+wss://r".into()), started);
    assert_eq!(
        log.registered_line("slot-a", at(812)).as_deref(),
        Some(
            "cmux-tui: relay registration on relay+wss://r: registered on slot slot-a after 812 ms"
        )
    );
    log.dropped(at(5_000));
    log.failures = 2;
    assert_eq!(
        log.registered_line("slot-a", at(7_250)).as_deref(),
        Some(
            "cmux-tui: relay registration on relay+wss://r: registered again, 2250 ms after \
                 the drop, on slot slot-a after 7250 ms and 2 failed attempts"
        )
    );
    // A registration with no label (the foreground one) writes nothing.
    assert_eq!(RegisterLog::new(None, started).registered_line("slot-a", at(1)), None);
}

#[test]
fn stderr_summary_names_only_known_codes() {
    // #37670 review 4 F1: a code-shaped secret is not a code.
    let stderr = b"carrier.unavailable: no route; dead.beef password.secret v1.abc.def\n";
    assert_eq!(
        stderr_summary(stderr),
        format!("; stderr: {} bytes, codes carrier.unavailable", stderr.len())
    );
    let stderr = b"dead.beef\n";
    assert_eq!(stderr_summary(stderr), format!("; stderr: {} bytes", stderr.len()));
}

#[test]
fn stderr_summary_keeps_our_ticket_error_codes() {
    // carrier_ticket.rs (cmux-host): every refusal `host cloud
    // carrier-ticket` prints leads with its code.
    for (line, code) in [
        ("carrier.unavailable: cmux has no carrier route here yet.", "carrier.unavailable"),
        ("auth.refused: cmux refused this machine's carrier ticket.", "auth.refused"),
        ("carrier.rate_limited: cmux is rate limited.", "carrier.rate_limited"),
        ("carrier.unreachable: Check this machine's connection.", "carrier.unreachable"),
        ("carrier.bad_answer: cmux did not return a carrier ticket.", "carrier.bad_answer"),
        ("vm.unbound: this machine is not bound to cmux Cloud yet", "vm.unbound"),
        ("vm.agent_unreachable: /run/cmux-vm-agent/agent.sock (refused)", "vm.agent_unreachable"),
        ("carrier.busy: too many asks are waiting; retry", "carrier.busy"),
        // #37670 review F1 (98b5502a): the agent socket's own refusals.
        ("vm.agent_stopping: the Cloud agent is stopping", "vm.agent_stopping"),
        ("vm.agent_bad_answer: the Cloud agent's answer was not JSON", "vm.agent_bad_answer"),
    ] {
        let stderr = format!("cmux host cloud carrier-ticket: {line}\n");
        assert_eq!(
            stderr_summary(stderr.as_bytes()),
            format!("; stderr: {} bytes, codes {code}", stderr.len())
        );
    }
    assert_eq!(
        stderr_summary(b"carrier.unavailable: owner.unreachable carrier.unavailable HTTP/1.1 503"),
        "; stderr: 71 bytes, codes carrier.unavailable, owner.unreachable, HTTP 503"
    );
    let five =
        b"auth.refused carrier.busy vm.unbound carrier.unreachable carrier.bad_answer HTTP 500";
    assert_eq!(
        stderr_summary(five),
        format!(
            "; stderr: {} bytes, codes auth.refused, carrier.busy, vm.unbound, \
                 carrier.unreachable, HTTP 500",
            five.len()
        )
    );
    assert_eq!(stderr_summary(b""), "");
}

#[test]
fn stderr_summary_never_carries_a_secret() {
    let secrets = [
        ("ticket: abcdefgh", "abcdefgh"),
        ("password: abc", "abc"),
        ("Authorization: Bearer abc", "abc"),
        ("token /9j4AAQSkZJRgABAQ1Ab3c+x/YZ answered", "9j4AAQ"),
        ("/abcdefghijklmnopqrst/1234567890", "abcdefghijklmnopqrst"),
        ("/abcdefghijklmnopqrst/1234567890", "1234567890"),
        (r#"{"password": "hunter2"}"#, "hunter2"),
        ("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOjF9.c2lnbmF0dXJl", "eyJ"),
        ("ticket v1.0af3.9c2e", "0af3"),
        ("ticket v1.abc.def", "abc"),
    ];
    for (stderr, secret) in secrets {
        let summary = stderr_summary(stderr.as_bytes());
        assert_eq!(summary, format!("; stderr: {} bytes", stderr.len()), "{stderr}");
        assert!(!summary.contains(secret), "{secret} leaked: {summary}");
    }
}

#[tokio::test]
async fn daemon_registration_retries_transient_initial_carrier_failure() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("relay+ws://{}", listener.local_addr().unwrap())).unwrap();
    let server = tokio::spawn(async move {
        let (mut failed, _) = listener.accept().await.unwrap();
        failed
            .write_all(
                b"HTTP/1.1 500 Internal Server Error\r\n\
                      Content-Length: 0\r\n\
                      Connection: close\r\n\r\n",
            )
            .await
            .unwrap();
        failed.shutdown().await.unwrap();

        let (stream, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept())
            .await
            .expect("relay daemon did not retry its initial carrier failure")
            .unwrap();
        let (mut socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer registration-ticket");
        assert!(matches!(receive_test_control(&mut socket).await, RelayControl::Register { .. }));
        send_test_control(
            &mut socket,
            &RelayControl::Registered { lease_seconds: 30, reoffers: false },
        )
        .await;
        while socket.next().await.is_some() {}
    });

    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-startup-retry", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = tokio::time::timeout(
        Duration::from_secs(2),
        register_relay_daemon(
            daemon,
            RelayDaemonConfig {
                endpoint,
                slot: "startup-retry-slot".into(),
                ticket: "registration-ticket".into(),
                maximum_frame_bytes: 65_535,
                control_timeout: Duration::from_secs(1),
            },
        ),
    )
    .await
    .expect("relay registration did not become ready")
    .expect("transient initial carrier failure stopped relay registration");

    tokio::time::timeout(Duration::from_secs(1), registration.shutdown())
        .await
        .expect("relay registration shutdown did not complete");
    server.await.unwrap();
}

/// A relay that stops answering (a machine resumed after the relay retired
/// its control) is registered with again within seconds, with a fresh
/// ticket from the credential source.
#[tokio::test]
async fn daemon_registers_again_when_the_relay_stops_answering_pings() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut silent, authorization, register) = accept_skipping_standbys(&listener).await;
        assert_eq!(authorization, "Bearer ticket-1");
        assert!(matches!(register, RelayControl::Register { .. }));
        // A 3 s lease pings every second; this relay never answers.
        send_test_control(
            &mut silent,
            &RelayControl::Registered { lease_seconds: 3, reoffers: false },
        )
        .await;
        // The registration's Standbys are refused on the way (this relay predates them).
        let (mut second, authorization, register) =
            tokio::time::timeout(Duration::from_secs(8), accept_skipping_standbys(&listener))
                .await
                .expect("the daemon did not register again after its pings went unanswered");
        assert_eq!(authorization, "Bearer ticket-2");
        assert!(matches!(register, RelayControl::Register { .. }));
        send_test_control(
            &mut second,
            &RelayControl::Registered { lease_seconds: 30, reoffers: false },
        )
        .await;
        drop(silent);
        while second.next().await.is_some() {}
    });
    let calls = Arc::new(AtomicUsize::new(0));
    let credentials = RelayCredentialSource::callback({
        let calls = calls.clone();
        move || {
            let value = calls.fetch_add(1, AtomicOrdering::SeqCst) + 1;
            async move { Ok::<_, ()>(format!("ticket-{value}")) }
        }
    });
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-silent", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = register_relay_daemon_with_credentials(
        daemon,
        RelayDaemonConfig {
            endpoint: Url::parse(&format!("relay+ws://{address}")).unwrap(),
            slot: "silent-relay-slot".into(),
            ticket: String::new(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(2),
        },
        credentials,
    )
    .await
    .unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        while calls.load(AtomicOrdering::SeqCst) < 2 {
            tokio::task::yield_now().await;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("no second ticket was asked for");
    tokio::time::timeout(Duration::from_secs(1), registration.shutdown())
        .await
        .expect("relay registration shutdown did not complete");
    server.await.unwrap();
}

#[tokio::test]
async fn provider_description_redacts_relay_capabilities_and_slot() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer provider-ticket");
        let _ = socket.next().await;
    });
    let endpoint =
        Url::parse(&format!("relay+ws://{address}/capability-path?ticket=query-secret#fragment"))
            .unwrap();
    let provider = RelayProvider::new(RelayClientConfig {
        slot: "secret-slot".into(),
        ticket: "provider-ticket".into(),
        maximum_frame_bytes: 65_535,
        control_timeout: Duration::from_secs(1),
    })
    .unwrap();

    let group = provider
        .connect(ConnectRequest {
            endpoint: endpoint.clone(),
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Single,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();

    assert_eq!(group.description(), sanitized_route(&endpoint));
    group.close().await.unwrap();
    server.await.unwrap();
}

#[tokio::test]
async fn daemon_registration_refreshes_after_authentication_rejection() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut first, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer register-ticket-1");
        assert!(matches!(
            receive_test_control(&mut first).await,
            RelayControl::Register { ticket, .. } if ticket == "register-ticket-1"
        ));
        send_test_control(
            &mut first,
            &RelayControl::Error {
                code: "invalid-ticket".into(),
                message: "rejected".into(),
                retryable: false,
            },
        )
        .await;

        let (stream, _) = listener.accept().await.unwrap();
        let (mut second, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer register-ticket-2");
        assert!(matches!(
            receive_test_control(&mut second).await,
            RelayControl::Register { ticket, .. } if ticket == "register-ticket-2"
        ));
        send_test_control(
            &mut second,
            &RelayControl::Registered { lease_seconds: 30, reoffers: false },
        )
        .await;
    });
    let calls = Arc::new(AtomicUsize::new(0));
    let credentials = RelayCredentialSource::callback({
        let calls = calls.clone();
        move || {
            let value = calls.fetch_add(1, AtomicOrdering::SeqCst) + 1;
            async move { Ok::<_, ()>(format!("register-ticket-{value}")) }
        }
    });
    let config = RelayDaemonConfig {
        endpoint: Url::parse(&format!("ws://{address}/v1/relay")).unwrap(),
        slot: "test-slot".into(),
        ticket: String::new(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_secs(2),
    };
    let DaemonControl { mut socket, lease_seconds: lease, .. } =
        authenticate_daemon_control(&config, &credentials, &RelayTls::default()).await.unwrap();
    assert_eq!(lease, 30);
    assert_eq!(calls.load(AtomicOrdering::SeqCst), 2);
    let _ = socket.close(None).await;
    server.await.unwrap();
}

#[tokio::test]
async fn cancelled_allocation_discards_the_shared_control_socket() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (first_seen_tx, first_seen_rx) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut abandoned_control, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer client-ticket");
        assert!(matches!(
            receive_test_control(&mut abandoned_control).await,
            RelayControl::Connect { generation: 1, .. }
        ));
        first_seen_tx.send(()).unwrap();

        let (stream, _) = tokio::time::timeout(Duration::from_secs(10), listener.accept())
            .await
            .expect("retry reused the cancellation-contaminated control socket")
            .unwrap();
        let (mut replacement_control, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer client-ticket");
        let RelayControl::Connect { lane, generation, .. } =
            receive_test_control(&mut replacement_control).await
        else {
            panic!("expected retried relay allocation");
        };
        assert_eq!(generation, 2);
        let circuit = CircuitId("after-cancellation".into());
        send_test_control(
            &mut replacement_control,
            &RelayControl::Allocated {
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation,
                join_ticket: "replacement-join-ticket".into(),
            },
        )
        .await;

        let (stream, _) = listener.accept().await.unwrap();
        let (mut circuit_socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer replacement-join-ticket");
        assert_eq!(
            receive_test_control(&mut circuit_socket).await,
            RelayControl::Join {
                protocol: REMOTE_PROTOCOL_VERSION,
                slot: "test-slot".into(),
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation,
                ticket: "replacement-join-ticket".into(),
                role: RelayRole::Client,
            }
        );
        send_test_control(&mut circuit_socket, &RelayControl::Ready { circuit, lane, generation })
            .await;
        let message = circuit_socket.next().await.unwrap().unwrap();
        let Message::Binary(payload) = message else {
            panic!("expected circuit payload, got {message:?}");
        };
        circuit_socket.send(Message::Binary(payload)).await.unwrap();
    });

    let provider = RelayProvider::new(RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_secs(5),
    })
    .unwrap();
    let group = provider
        .connect(ConnectRequest {
            endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Single,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();
    let abandoned = tokio::spawn({
        let group = group.clone();
        async move { group.open(LinkRequest { lane: Lane::Interactive, generation: 1 }).await }
    });
    first_seen_rx.await.unwrap();
    abandoned.abort();
    assert!(matches!(abandoned.await, Err(error) if error.is_cancelled()));

    let link = tokio::time::timeout(
        Duration::from_secs(10),
        group.open(LinkRequest { lane: Lane::Interactive, generation: 2 }),
    )
    .await
    .expect("relay allocation did not recover after cancellation")
    .unwrap();
    assert_eq!(link.maximum_frame_bytes(), 64);
    assert!(matches!(
        link.send(Bytes::from(vec![0_u8; 65])).await,
        Err(LinkError::FrameTooLarge { actual: 65, maximum: 64 })
    ));
    link.send(Bytes::from_static(b"after cancellation")).await.unwrap();
    assert_eq!(link.receive().await.unwrap().unwrap(), b"after cancellation".as_slice());
    link.close().await.unwrap();
    group.close().await.unwrap();
    server.await.unwrap();
}

#[tokio::test]
async fn rotating_credentials_refresh_on_connect_authentication_retry() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut failed_control, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer client-ticket-1");
        assert!(matches!(
            receive_test_control(&mut failed_control).await,
            RelayControl::Connect { generation: 7, ticket, .. }
                if ticket == "client-ticket-2"
        ));
        send_test_control(
            &mut failed_control,
            &RelayControl::Error {
                code: "unauthorized".into(),
                message: "expired".into(),
                retryable: false,
            },
        )
        .await;

        let (stream, _) = listener.accept().await.unwrap();
        let (mut replacement_control, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer client-ticket-3");
        let RelayControl::Connect { lane, generation, ticket, .. } =
            receive_test_control(&mut replacement_control).await
        else {
            panic!("expected client connect on replacement control socket");
        };
        assert_eq!(ticket, "client-ticket-4");
        let circuit = CircuitId("reconnected-circuit".into());
        send_test_control(
            &mut replacement_control,
            &RelayControl::Allocated {
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation,
                join_ticket: "replacement-join-ticket".into(),
            },
        )
        .await;

        let (stream, _) = listener.accept().await.unwrap();
        let (mut circuit_socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer replacement-join-ticket");
        assert_eq!(
            receive_test_control(&mut circuit_socket).await,
            RelayControl::Join {
                protocol: REMOTE_PROTOCOL_VERSION,
                slot: "test-slot".into(),
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation,
                ticket: "replacement-join-ticket".into(),
                role: RelayRole::Client,
            }
        );
        send_test_control(&mut circuit_socket, &RelayControl::Ready { circuit, lane, generation })
            .await;
        let message = circuit_socket.next().await.unwrap().unwrap();
        let Message::Binary(payload) = message else {
            panic!("expected circuit payload, got {message:?}");
        };
        circuit_socket.send(Message::Binary(payload)).await.unwrap();
        let _ = circuit_socket.next().await;
        let _ = replacement_control.next().await;
    });

    let calls = Arc::new(AtomicUsize::new(0));
    let credentials = RelayCredentialSource::callback({
        let calls = calls.clone();
        move || {
            let value = calls.fetch_add(1, AtomicOrdering::SeqCst) + 1;
            async move { Ok::<_, ()>(format!("client-ticket-{value}")) }
        }
    });
    let provider = RelayProvider::with_credentials(
        RelayClientConfig {
            slot: "test-slot".into(),
            ticket: "legacy-ticket-must-not-be-used".into(),
            maximum_frame_bytes: 64,
            control_timeout: Duration::from_secs(10),
        },
        credentials,
    )
    .unwrap();
    let group = provider
        .connect(ConnectRequest {
            endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Isolated,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();
    let link = tokio::time::timeout(
        Duration::from_secs(10),
        group.open(LinkRequest { lane: Lane::Interactive, generation: 7 }),
    )
    .await
    .unwrap()
    .unwrap();
    link.send(Bytes::from_static(b"after-reconnect")).await.unwrap();
    assert_eq!(link.receive().await.unwrap().unwrap(), &b"after-reconnect"[..]);
    assert_eq!(calls.load(AtomicOrdering::SeqCst), 4);
    link.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();
}

#[tokio::test]
async fn parked_connect_is_answered_on_the_same_request() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { lane, generation, accepts_parked, .. } =
            receive_test_control(&mut control).await
        else {
            panic!("expected client connect");
        };
        assert!(accepts_parked, "the client must ask for Parked before a relay sends it");
        send_test_control(&mut control, &RelayControl::Parked { lane: lane.clone(), generation })
            .await;
        let circuit = CircuitId("parked-circuit".into());
        send_test_control(
            &mut control,
            &RelayControl::Allocated {
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation,
                join_ticket: "parked-join-ticket".into(),
            },
        )
        .await;

        let (stream, _) = tokio::time::timeout(Duration::from_secs(10), listener.accept())
            .await
            .expect("the client opened no circuit after Parked")
            .unwrap();
        let (mut circuit_socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer parked-join-ticket");
        assert!(matches!(
            receive_test_control(&mut circuit_socket).await,
            RelayControl::Join { .. }
        ));
        send_test_control(&mut circuit_socket, &RelayControl::Ready { circuit, lane, generation })
            .await;
        let message = circuit_socket.next().await.unwrap().unwrap();
        let Message::Binary(payload) = message else {
            panic!("expected circuit payload, got {message:?}");
        };
        circuit_socket.send(Message::Binary(payload)).await.unwrap();
        let _ = circuit_socket.next().await;
        let _ = control.next().await;
    });

    let provider = RelayProvider::new(RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_secs(5),
    })
    .unwrap();
    let group = provider
        .connect(ConnectRequest {
            endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Isolated,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();
    let link = tokio::time::timeout(
        Duration::from_secs(10),
        group.open(LinkRequest { lane: Lane::Interactive, generation: 3 }),
    )
    .await
    .unwrap()
    .unwrap();
    link.send(Bytes::from_static(b"after-park")).await.unwrap();
    assert_eq!(link.receive().await.unwrap().unwrap(), &b"after-park"[..]);
    link.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();
}

/// A relay that answers one Connect after `delay`, then serves its circuit.
async fn answer_connect_after(
    delay: Duration,
) -> (std::net::SocketAddr, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { lane, generation, .. } =
            receive_test_control(&mut control).await
        else {
            panic!("expected client connect");
        };
        tokio::time::sleep(delay).await;
        let circuit = CircuitId("late-circuit".into());
        send_test_control(
            &mut control,
            &RelayControl::Allocated {
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation,
                join_ticket: "late-join-ticket".into(),
            },
        )
        .await;
        let (stream, _) = listener.accept().await.unwrap();
        let (mut circuit_socket, _) = accept_with_authorization(stream).await;
        assert!(matches!(
            receive_test_control(&mut circuit_socket).await,
            RelayControl::Join { .. }
        ));
        send_test_control(&mut circuit_socket, &RelayControl::Ready { circuit, lane, generation })
            .await;
        let _ = circuit_socket.next().await;
        let _ = control.next().await;
    });
    (address, server)
}

/// A relay that holds the first Connect past `control_timeout` (as it
/// parks one until the daemon registers) still answers it inside the
/// provider's allocation deadline, and a hold that outlives the deadline
/// fails as an allocation timeout. A resume (a later generation) keeps
/// `control_timeout`, even once the first connect's deadline has passed.
#[tokio::test]
async fn a_parked_allocation_waits_until_the_allocation_deadline() {
    let config = RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_millis(100),
    };
    let request = |address: std::net::SocketAddr| ConnectRequest {
        endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
        session: SessionId::ZERO,
        lane_policy: LanePolicy::Isolated,
        routing: BTreeMap::new(),
    };
    // Past the 100 ms control timeout, inside the 5 s deadline.
    let (address, server) = answer_connect_after(Duration::from_millis(400)).await;
    let provider = RelayProvider::new(config.clone())
        .unwrap()
        .with_allocation_deadline(Instant::now() + Duration::from_secs(5));
    let group = provider.connect(request(address)).await.unwrap();
    let link = group
        .open(LinkRequest { lane: Lane::Interactive, generation: 0 })
        .await
        .expect("a park inside the deadline is answered");
    link.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();

    // A resume after the deadline passed waits control_timeout, not zero.
    let (address, server) = answer_connect_after(Duration::from_millis(20)).await;
    let provider =
        RelayProvider::new(config.clone()).unwrap().with_allocation_deadline(Instant::now());
    let group = provider.connect(request(address)).await.unwrap();
    let link = group
        .open(LinkRequest { lane: Lane::Interactive, generation: 1 })
        .await
        .expect("a resume keeps control_timeout after the dial's deadline");
    link.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();

    // A park that never ends fails at the deadline, not at control_timeout.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        // The client's reconnect after the timeout is refused at once.
        drop(listener);
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { .. } = receive_test_control(&mut control).await else {
            panic!("expected client connect");
        };
        while control.next().await.is_some() {}
    });
    let started = Instant::now();
    let provider = RelayProvider::new(config)
        .unwrap()
        .with_allocation_deadline(started + Duration::from_millis(600));
    let group = provider.connect(request(address)).await.unwrap();
    let error = group
        .open(LinkRequest { lane: Lane::Interactive, generation: 0 })
        .await
        .err()
        .expect("a park past the deadline fails");
    let waited = started.elapsed();
    assert!(error.to_string().contains("allocation timed out"), "{error}");
    assert!(waited >= Duration::from_millis(500), "gave up after {waited:?}, before the deadline");
    assert!(waited < Duration::from_secs(5), "waited {waited:?}, past the deadline");
    let _ = group.close().await;
    server.abort();
}

/// A relay that allocates a Connect at once and accepts its circuit's Join
/// but never answers Ready: the daemon never joins (a fresh machine's daemon
/// paired the moment it registered, as production saw).
async fn allocate_but_never_join() -> (std::net::SocketAddr, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { lane, generation, .. } =
            receive_test_control(&mut control).await
        else {
            panic!("expected client connect");
        };
        send_test_control(
            &mut control,
            &RelayControl::Allocated {
                circuit: CircuitId("unjoined-circuit".into()),
                lane,
                generation,
                join_ticket: "join-ticket".into(),
            },
        )
        .await;
        let (stream, _) = listener.accept().await.unwrap();
        let (mut circuit_socket, _) = accept_with_authorization(stream).await;
        assert!(matches!(
            receive_test_control(&mut circuit_socket).await,
            RelayControl::Join { .. }
        ));
        while circuit_socket.next().await.is_some() {}
    });
    (address, server)
}

/// A first connect's lane whose daemon never joins the allocated circuit is
/// given up after the provider's peer join wait, not held to
/// `control_timeout`, so the dial redials a new circuit in seconds. Without a
/// wait, and for a resume (a later generation), `control_timeout` holds.
#[tokio::test]
async fn a_circuit_the_daemon_never_joins_is_given_up_after_the_peer_join_wait() {
    let config = RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_secs(3),
    };
    let open = |generation: u64, wait: Option<Duration>| {
        let config = config.clone();
        async move {
            let (address, server) = allocate_but_never_join().await;
            let mut provider = RelayProvider::new(config).unwrap();
            if let Some(wait) = wait {
                provider = provider.with_peer_join_wait(wait);
            }
            let group = provider
                .connect(ConnectRequest {
                    endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
                    session: SessionId::ZERO,
                    lane_policy: LanePolicy::Isolated,
                    routing: BTreeMap::new(),
                })
                .await
                .unwrap();
            let started = Instant::now();
            let error = group
                .open(LinkRequest { lane: Lane::Interactive, generation })
                .await
                .err()
                .expect("a circuit nobody joins never connects");
            let waited = started.elapsed();
            let _ = group.close().await;
            server.abort();
            (error.to_string(), waited)
        }
    };

    let (error, waited) = open(0, Some(Duration::from_millis(300))).await;
    eprintln!("first connect, 300 ms peer join wait: gave up after {waited:?}");
    assert!(error.contains("join timed out"), "{error}");
    assert!(waited >= Duration::from_millis(250), "gave up after {waited:?}, before the wait");
    assert!(waited < Duration::from_millis(2_000), "held {waited:?}, toward control_timeout");

    let (error, waited) = open(0, None).await;
    eprintln!("first connect, no peer join wait: gave up after {waited:?}");
    assert!(error.contains("join timed out"), "{error}");
    assert!(waited >= Duration::from_millis(2_900), "no wait keeps control_timeout: {waited:?}");

    let (error, waited) = open(1, Some(Duration::from_millis(300))).await;
    eprintln!("resume, 300 ms peer join wait: gave up after {waited:?}");
    assert!(error.contains("join timed out"), "{error}");
    assert!(waited >= Duration::from_millis(2_900), "a resume keeps control_timeout: {waited:?}");
}

/// A relay that answers each Connect on its one control socket after the
/// next of `delays`, then serves that Connect's circuit.
async fn answer_connects_after(
    delays: Vec<Duration>,
) -> (std::net::SocketAddr, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let mut circuits = Vec::new();
        for (index, delay) in delays.into_iter().enumerate() {
            let RelayControl::Connect { lane, generation, .. } =
                receive_test_control(&mut control).await
            else {
                panic!("expected client connect");
            };
            tokio::time::sleep(delay).await;
            let circuit = CircuitId(format!("circuit-{index}"));
            send_test_control(
                &mut control,
                &RelayControl::Allocated {
                    circuit: circuit.clone(),
                    lane: lane.clone(),
                    generation,
                    join_ticket: format!("join-ticket-{index}"),
                },
            )
            .await;
            let (stream, _) = listener.accept().await.unwrap();
            let (mut circuit_socket, _) = accept_with_authorization(stream).await;
            assert!(matches!(
                receive_test_control(&mut circuit_socket).await,
                RelayControl::Join { .. }
            ));
            send_test_control(
                &mut circuit_socket,
                &RelayControl::Ready { circuit, lane, generation },
            )
            .await;
            circuits.push(circuit_socket);
        }
        for mut circuit_socket in circuits {
            let _ = circuit_socket.next().await;
        }
        let _ = control.next().await;
    });
    (address, server)
}

fn first_allocation_test_config() -> RelayClientConfig {
    RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_millis(100),
    }
}

fn first_allocation_test_request(address: std::net::SocketAddr) -> ConnectRequest {
    ConnectRequest {
        endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
        session: SessionId::ZERO,
        lane_policy: LanePolicy::Isolated,
        routing: BTreeMap::new(),
    }
}

/// The carrier's park redial at a tenth of its scale (a 1 s first-lane
/// deadline for its 10 s, a 5 s dial deadline): a first lane allocated just
/// inside the first-lane deadline (0.95 s) leaves a later lane, opened after
/// it, the dial's deadline to be allocated in (0.6 s more), not the 50 ms left
/// of the first lane's.
#[tokio::test]
async fn a_later_lane_waits_the_dial_deadline_after_a_slow_first_allocation() {
    let (address, server) =
        answer_connects_after(vec![Duration::from_millis(950), Duration::from_millis(600)]).await;
    let started = Instant::now();
    let provider = RelayProvider::new(first_allocation_test_config())
        .unwrap()
        .with_allocation_deadline(started + Duration::from_secs(5))
        .with_first_allocation_deadline(started + Duration::from_secs(1));
    let group = provider.connect(first_allocation_test_request(address)).await.unwrap();
    let first = group
        .open(LinkRequest { lane: Lane::Interactive, generation: 0 })
        .await
        .expect("the first lane is allocated inside its deadline");
    let second = group
        .open(LinkRequest { lane: Lane::Bulk, generation: 0 })
        .await
        .expect("a later lane waits the dial's deadline, not what is left of the first lane's");
    let waited = started.elapsed();
    assert!(waited >= Duration::from_millis(1500), "both allocations took {waited:?}");
    assert!(waited < Duration::from_secs(5), "waited {waited:?}, past the dial's deadline");
    first.close().await.unwrap();
    second.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();
}

/// A first lane the relay parks for good still gives up at the first-lane
/// deadline (the carrier's park redial), well before the dial's deadline.
#[tokio::test]
async fn a_first_lane_parked_past_its_deadline_times_out_at_it() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        // The client's reconnect after the timeout is refused at once.
        drop(listener);
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { .. } = receive_test_control(&mut control).await else {
            panic!("expected client connect");
        };
        while control.next().await.is_some() {}
    });
    let started = Instant::now();
    let provider = RelayProvider::new(first_allocation_test_config())
        .unwrap()
        .with_allocation_deadline(started + Duration::from_secs(5))
        .with_first_allocation_deadline(started + Duration::from_secs(1));
    let group = provider.connect(first_allocation_test_request(address)).await.unwrap();
    let error = group
        .open(LinkRequest { lane: Lane::Interactive, generation: 0 })
        .await
        .err()
        .expect("a first lane parked past its deadline fails");
    let waited = started.elapsed();
    assert!(error.to_string().contains("allocation timed out"), "{error}");
    assert!(waited >= Duration::from_millis(900), "gave up after {waited:?}, before the deadline");
    assert!(waited < Duration::from_secs(3), "waited {waited:?}, toward the dial's deadline");
    let _ = group.close().await;
    server.abort();
}

/// A WebSocket sink that hands each message, with the (virtual) instant it was
/// sent, to the test: the batched sender's socket with no host in the way.
struct RecordingSink {
    sent: mpsc::UnboundedSender<(Instant, Message)>,
}

impl Sink<Message> for RecordingSink {
    type Error = WebSocketError;

    fn poll_ready(
        self: Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<(), Self::Error>> {
        std::task::Poll::Ready(Ok(()))
    }

    fn start_send(self: Pin<&mut Self>, message: Message) -> Result<(), Self::Error> {
        let _ = self.sent.send((Instant::now(), message));
        Ok(())
    }

    fn poll_flush(
        self: Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<(), Self::Error>> {
        std::task::Poll::Ready(Ok(()))
    }

    fn poll_close(
        self: Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Result<(), Self::Error>> {
        std::task::Poll::Ready(Ok(()))
    }
}

fn spawn_batched_sender(
    commands: mpsc::Receiver<RelayCircuitCommand>,
) -> (mpsc::UnboundedReceiver<(Instant, Message)>, tokio::task::JoinHandle<()>) {
    let (sent, messages) = mpsc::unbounded_channel();
    let (terminal, _) = watch::channel(None);
    let task = tokio::spawn(run_batched_relay_sender(RecordingSink { sent }, commands, terminal));
    (messages, task)
}

fn numbered_frame(index: usize) -> Bytes {
    Bytes::copy_from_slice(&(index as u64).to_be_bytes())
}

fn batch_frames(message: &Message) -> VecDeque<Bytes> {
    match message {
        Message::Binary(batch) => decode_relay_batch(batch.clone(), 1024).unwrap(),
        other => panic!("the batched sender sent a non-batch message: {other:?}"),
    }
}

const TYPING_INTERVAL: Duration = Duration::from_millis(10);

/// Types `2 * RELAY_BURST_SENDS` keystrokes at a typist's pace and checks each
/// leaves alone, at the virtual instant it was queued.
async fn type_keystrokes(
    commands: &mpsc::Sender<RelayCircuitCommand>,
    sent: &mut mpsc::UnboundedReceiver<(Instant, Message)>,
    phase: &str,
    next: &mut usize,
) {
    for _ in 0..2 * RELAY_BURST_SENDS {
        tokio::time::sleep(TYPING_INTERVAL).await;
        let queued = Instant::now();
        commands.send(RelayCircuitCommand::Frame(numbered_frame(*next))).await.unwrap();
        let (sent_at, message) = sent.recv().await.unwrap();
        assert_eq!(
            sent_at - queued,
            Duration::ZERO,
            "{phase}: keystroke {next} waited {:?} on the burst timer",
            sent_at - queued
        );
        assert_eq!(batch_frames(&message), [numbered_frame(*next)]);
        *next += 1;
    }
}

/// Typed input leaves the batched sender at once: no keystroke waits on the
/// burst timer, before a flood or after one. The clock is tokio's paused one,
/// so any wait on `RELAY_BURST_LINGER` shows up as virtual time between the
/// keystroke's queueing and its send, however fast or loaded the host is.
#[tokio::test(start_paused = true)]
async fn a_lone_keystroke_leaves_the_batched_sender_without_waiting_on_the_burst_timer() {
    let (commands, receiver) = mpsc::channel(RELAY_BATCH_QUEUE_FRAMES);
    let (mut sent, sender) = spawn_batched_sender(receiver);
    let mut next = 0;
    type_keystrokes(&commands, &mut sent, "before a flood", &mut next).await;

    // A flood builds the burst streak and lingers to fill its batches...
    const FLOOD_FRAMES: usize = 1024;
    let flood = tokio::spawn({
        let commands = commands.clone();
        let first = next;
        async move {
            for index in first..first + FLOOD_FRAMES {
                commands.send(RelayCircuitCommand::Frame(numbered_frame(index))).await.unwrap();
            }
        }
    });
    let mut received = 0;
    while received < FLOOD_FRAMES {
        let (_, message) = sent.recv().await.unwrap();
        for frame in batch_frames(&message) {
            assert_eq!(frame, numbered_frame(next));
            next += 1;
            received += 1;
        }
    }
    flood.await.unwrap();

    // ...and once typing resumes, the keystrokes leave at once again.
    type_keystrokes(&commands, &mut sent, "after a flood", &mut next).await;
    drop(commands);
    sender.await.unwrap();
}

/// Frames queued behind the sender share relay messages: a full queue leaves
/// in batches of `MAX_RELAY_BATCH_FRAMES`, in order. Nothing here depends on
/// timing; the frames are queued before the sender runs.
#[tokio::test(start_paused = true)]
async fn queued_frames_leave_the_batched_sender_in_shared_messages() {
    let (commands, receiver) = mpsc::channel(RELAY_BATCH_QUEUE_FRAMES);
    for index in 0..RELAY_BATCH_QUEUE_FRAMES {
        commands.try_send(RelayCircuitCommand::Frame(numbered_frame(index))).unwrap();
    }
    drop(commands);
    let (mut sent, sender) = spawn_batched_sender(receiver);
    sender.await.unwrap();
    let mut messages = 0;
    let mut frames = Vec::new();
    while let Ok((_, message)) = sent.try_recv() {
        messages += 1;
        frames.extend(batch_frames(&message));
    }
    assert_eq!(frames, (0..RELAY_BATCH_QUEUE_FRAMES).map(numbered_frame).collect::<Vec<_>>());
    assert_eq!(
        messages,
        RELAY_BATCH_QUEUE_FRAMES.div_ceil(MAX_RELAY_BATCH_FRAMES),
        "{RELAY_BATCH_QUEUE_FRAMES} queued frames left in {messages} messages"
    );
}

/// A flood written while the sender runs shares relay messages too: the burst
/// detector lingers on the paused clock, so the count is the code's, not the
/// scheduler's.
#[tokio::test(start_paused = true)]
async fn a_flood_leaves_the_batched_sender_in_shared_messages() {
    const FLOOD_FRAMES: usize = 4096;
    let (commands, receiver) = mpsc::channel(RELAY_BATCH_QUEUE_FRAMES);
    let (mut sent, sender) = spawn_batched_sender(receiver);
    for index in 0..FLOOD_FRAMES {
        commands.send(RelayCircuitCommand::Frame(numbered_frame(index))).await.unwrap();
    }
    drop(commands);
    sender.await.unwrap();
    let mut messages = 0;
    let mut frames = Vec::new();
    while let Ok((_, message)) = sent.try_recv() {
        messages += 1;
        frames.extend(batch_frames(&message));
    }
    assert_eq!(frames, (0..FLOOD_FRAMES).map(numbered_frame).collect::<Vec<_>>());
    eprintln!("flood: {FLOOD_FRAMES} frames in {messages} messages");
    assert!(
        messages * (MAX_RELAY_BATCH_FRAMES / 2) <= FLOOD_FRAMES,
        "a flood of {FLOOD_FRAMES} frames left in {messages} messages"
    );
}

/// A signed ticket's lifetime is read from its claims, and only a source that
/// can give a new ticket schedules a renewal: at two thirds of the lifetime.
#[test]
fn a_signed_ticket_renews_at_two_thirds_of_its_lifetime_and_an_opaque_one_never() {
    use base64::Engine as _;
    let claims = serde_json::json!({
        "version": 2,
        "issuer": "relay.test",
        "permission": "register",
        "role": "daemon",
        "slot": "slot-a",
        "circuit": null,
        "lane": null,
        "generation": null,
        "issued_at_unix": 1_000,
        "expires_at_unix": 1_300,
    });
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(serde_json::to_vec(&claims).unwrap());
    let signed = RelayCredential::parse(format!("v2.{payload}.signature")).unwrap();
    assert_eq!(signed.lifetime(), Some(Duration::from_secs(300)));
    let callback = RelayCredentialSource::callback(|| async { Ok::<_, ()>(String::new()) });
    let now = Instant::now();
    assert_eq!(renewal_time(&callback, &signed, now), Some(now + Duration::from_secs(200)));
    // The same ticket from a static source cannot be renewed.
    let fixed = RelayCredentialSource::static_ticket(format!("v2.{payload}.signature")).unwrap();
    assert_eq!(renewal_time(&fixed, &signed, now), None);
    // Opaque or malformed tickets keep a registration as before.
    for opaque in ["o2.abc.def", "registration-ticket", "v2.not-base64!.sig", "v2.e30.sig"] {
        let credential = RelayCredential::parse(opaque.to_owned()).unwrap();
        assert_eq!(renewal_time(&callback, &credential, now), None, "{opaque}");
    }
}

/// RFD 0039 cut 5: a Connect asks for an inline circuit, and a relay that pairs it with a daemon
/// Standby answers `Ready` on the client's own control socket. The client serves that socket as
/// the circuit: no Allocated, no second socket.
#[tokio::test]
async fn an_inline_ready_makes_the_control_socket_the_circuit() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { lane, generation, inline, .. } =
            receive_test_control(&mut control).await
        else {
            panic!("expected client connect");
        };
        assert!(inline, "the client must ask for an inline circuit");
        let circuit = CircuitId("inline-circuit".into());
        send_test_control(&mut control, &RelayControl::Ready { circuit, lane, generation }).await;
        let message = control.next().await.unwrap().unwrap();
        let Message::Binary(payload) = message else {
            panic!("expected circuit payload on the control socket, got {message:?}");
        };
        control.send(Message::Binary(payload)).await.unwrap();
        // No second socket: the next accept would be a circuit-DO join.
        assert!(
            tokio::time::timeout(Duration::from_millis(300), listener.accept()).await.is_err(),
            "an inline circuit opened a second socket"
        );
        let _ = control.next().await;
    });

    let provider = RelayProvider::new(RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_secs(5),
    })
    .unwrap();
    let group = provider
        .connect(ConnectRequest {
            endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Isolated,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();
    let link = tokio::time::timeout(
        Duration::from_secs(10),
        group.open(LinkRequest { lane: Lane::Interactive, generation: 1 }),
    )
    .await
    .unwrap()
    .unwrap();
    link.send(Bytes::from_static(b"one-hop")).await.unwrap();
    assert_eq!(link.receive().await.unwrap().unwrap(), &b"one-hop"[..]);
    link.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();
}

/// An early Connect (`with_early_connect`): `open` hands the control socket back before the
/// relay answers, so the first frame reaches the relay *before* its `Ready`, one round trip
/// sooner; the link's first receive reads that `Ready`, then the frames.
#[tokio::test]
async fn an_early_connect_sends_the_first_frame_before_the_ready() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { lane, generation, inline, .. } =
            receive_test_control(&mut control).await
        else {
            panic!("expected client connect");
        };
        assert!(inline, "an early Connect is an inline one");
        // Nothing answered yet, and the first frame is already here.
        let message = control.next().await.unwrap().unwrap();
        let Message::Binary(payload) = message else {
            panic!("expected the first frame behind the Connect, got {message:?}");
        };
        let circuit = CircuitId("early-circuit".into());
        send_test_control(&mut control, &RelayControl::Ready { circuit, lane, generation }).await;
        control.send(Message::Binary(payload)).await.unwrap();
        let _ = control.next().await;
    });

    let group = early_provider().connect(early_request(address)).await.unwrap();
    let link = tokio::time::timeout(
        Duration::from_secs(10),
        group.open(LinkRequest { lane: Lane::Control, generation: 0 }),
    )
    .await
    .unwrap()
    .unwrap();
    link.send(Bytes::from_static(b"msg1")).await.unwrap();
    assert_eq!(link.receive().await.unwrap().unwrap(), &b"msg1"[..]);
    link.close().await.unwrap();
    group.close().await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();
}

/// An early Connect the relay answers with `Allocated` (no Standby free) or an error: the link
/// fails with `EARLY_CONNECT_NOT_INLINE`, the caller's cue to dial again with it off.
#[tokio::test]
async fn an_early_connect_answered_without_a_circuit_fails_for_the_redial() {
    for answer in ["allocated", "error"] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (mut control, _) = accept_with_authorization(stream).await;
            let RelayControl::Connect { lane, generation, .. } =
                receive_test_control(&mut control).await
            else {
                panic!("expected client connect");
            };
            let reply = if answer == "allocated" {
                RelayControl::Allocated {
                    circuit: CircuitId("two-hop".into()),
                    lane,
                    generation,
                    join_ticket: "join".into(),
                }
            } else {
                RelayControl::Error {
                    code: "slot-offline".into(),
                    message: "no daemon".into(),
                    retryable: true,
                }
            };
            send_test_control(&mut control, &reply).await;
            let _ = control.next().await;
        });

        let group = early_provider().connect(early_request(address)).await.unwrap();
        let link = group.open(LinkRequest { lane: Lane::Control, generation: 0 }).await.unwrap();
        let error = link.receive().await.unwrap_err().to_string();
        assert!(error.contains(EARLY_CONNECT_NOT_INLINE), "{answer}: {error}");
        let _ = link.close().await;
        group.close().await.unwrap();
        tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap();
    }
}

fn early_provider() -> RelayProvider {
    RelayProvider::new(RelayClientConfig {
        slot: "test-slot".into(),
        ticket: "client-ticket".into(),
        maximum_frame_bytes: 64,
        control_timeout: Duration::from_secs(5),
    })
    .unwrap()
    .with_early_connect(true)
}

fn early_request(address: std::net::SocketAddr) -> ConnectRequest {
    ConnectRequest {
        endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
        session: SessionId::ZERO,
        lane_policy: LanePolicy::Isolated,
        routing: BTreeMap::new(),
    }
}

/// A registration's config as its loop holds it: the endpoint already the WebSocket URL.
pub(super) fn standby_config(address: std::net::SocketAddr) -> RelayDaemonConfig {
    RelayDaemonConfig {
        endpoint: Url::parse(&format!("ws://{address}/v1/relay")).unwrap(),
        slot: "standby-slot".into(),
        ticket: "registration-ticket".into(),
        maximum_frame_bytes: 65_535,
        control_timeout: Duration::from_secs(2),
    }
}

fn standby_ticket() -> standby::StandbyTicket {
    standby::StandbyTicket {
        credential: RelayCredential::parse("registration-ticket".to_owned()).unwrap(),
        expires: None,
    }
}

/// A registration keeps `STANDBY_SOCKETS` Standbys on every relay route, the single-framed one
/// included (`cmux-relay` pairs them too). Each sends `Standby` with the registration's ticket,
/// answers pings while it waits, and becomes the daemon's end of a circuit when the relay pairs it
/// (`Ready`).
#[tokio::test]
async fn a_standby_waits_registered_and_becomes_the_circuit_the_relay_pairs() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let mut waiting = Vec::new();
        for _ in 0..standby::STANDBY_SOCKETS {
            let (stream, _) = listener.accept().await.unwrap();
            let (mut socket, authorization) = accept_with_authorization(stream).await;
            assert_eq!(authorization, "Bearer registration-ticket");
            let RelayControl::Standby { slot, ticket, .. } =
                receive_test_control(&mut socket).await
            else {
                panic!("expected standby");
            };
            assert_eq!((slot.as_str(), ticket.as_str()), ("standby-slot", "registration-ticket"));
            send_test_control(
                &mut socket,
                &RelayControl::Registered { lease_seconds: 30, reoffers: false },
            )
            .await;
            waiting.push(socket);
        }
        assert!(
            tokio::time::timeout(Duration::from_millis(300), listener.accept()).await.is_err(),
            "more than STANDBY_SOCKETS Standbys were opened"
        );
        // Pair one; the others stay registered and unpaired.
        let mut socket = waiting.remove(0);
        send_test_control(&mut socket, &RelayControl::Ping { nonce: 9, pausing: false }).await;
        assert!(matches!(receive_test_control(&mut socket).await, RelayControl::Pong { nonce: 9 }));
        send_test_control(
            &mut socket,
            &RelayControl::Ready {
                circuit: CircuitId("paired".into()),
                lane: LaneToken("standby-lane".into()),
                generation: 1,
            },
        )
        .await;
        socket.send(Message::Binary(Bytes::from_static(b"from-client"))).await.unwrap();
        let message = socket.next().await.unwrap().unwrap();
        assert_eq!(message, Message::Binary(Bytes::from_static(b"from-daemon")));
    });
    let config = standby_config(address);
    let tls = RelayTls::default();
    let mut standbys =
        standby::Standbys::new(&config, RelayCircuitFraming::Single, &tls, &standby_ticket());
    assert!(!standbys.is_empty(), "a single-framed relay route keeps Standbys too");
    let end = tokio::time::timeout(Duration::from_secs(5), standbys.next()).await.unwrap();
    let Some(standby::StandbyEnd::Paired(circuit, link)) = end else {
        panic!("the standby was not paired");
    };
    assert_eq!(circuit, CircuitId("paired".into()));
    assert_eq!(link.receive().await.unwrap().unwrap(), &b"from-client"[..]);
    link.send(Bytes::from_static(b"from-daemon")).await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
}

/// A relay older than Standby refuses it (`unexpected-control`, not retryable): each of the
/// registration's `STANDBY_SOCKETS` ends `Unsupported`, the daemon keeps the circuit-DO route, and
/// it does not ask again soon (`STANDBY_UNSUPPORTED_WAIT`).
#[tokio::test]
async fn a_relay_that_refuses_standby_leaves_the_circuit_route() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        refuse_standbys(&listener).await;
        // Not asked again within the test.
        assert!(
            tokio::time::timeout(Duration::from_millis(500), listener.accept()).await.is_err(),
            "a refused Standby was asked again"
        );
    });
    let config = standby_config(address);
    let tls = RelayTls::default();
    let mut standbys =
        standby::Standbys::new(&config, RelayCircuitFraming::Single, &tls, &standby_ticket());
    for _ in 0..standby::STANDBY_SOCKETS {
        let end = tokio::time::timeout(Duration::from_secs(5), standbys.next()).await.unwrap();
        assert!(matches!(end, Some(standby::StandbyEnd::Unsupported)));
        standbys.replace(&standby::StandbyEnd::Unsupported, standby_ticket());
    }
    assert!(tokio::time::timeout(Duration::from_millis(600), standbys.next()).await.is_err());
    server.await.unwrap();
}

async fn connect_grant_for(credentials: RelayCredentialSource) -> Option<String> {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Connect { grant, .. } = receive_test_control(&mut control).await else {
            panic!("expected client connect");
        };
        send_test_control(
            &mut control,
            &RelayControl::Error {
                code: "slot-offline".into(),
                message: "test ends here".into(),
                retryable: false,
            },
        )
        .await;
        grant
    });
    let provider = RelayProvider::with_credentials(
        RelayClientConfig {
            slot: "grant-slot".into(),
            ticket: String::new(),
            maximum_frame_bytes: 64,
            control_timeout: Duration::from_secs(5),
        },
        credentials,
    )
    .unwrap();
    let group = provider
        .connect(ConnectRequest {
            endpoint: Url::parse(&format!("relay+ws://{address}/v1/relay")).unwrap(),
            session: SessionId::ZERO,
            lane_policy: LanePolicy::Isolated,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();
    let _ = tokio::time::timeout(
        Duration::from_secs(10),
        group.open(LinkRequest { lane: Lane::Interactive, generation: 1 }),
    )
    .await
    .expect("open did not finish after the relay refused it");
    let _ = group.close().await;
    tokio::time::timeout(Duration::from_secs(10), server).await.unwrap().unwrap()
}

#[tokio::test]
async fn bound_credentials_carry_their_grant_on_connect() {
    let credentials = RelayCredentialSource::bound_callback(|| async {
        Ok::<_, ()>(BoundCredential {
            ticket: Zeroizing::new("bound-ticket".into()),
            grant: Some(Zeroizing::new("carrier-grant-jws".into())),
        })
    });
    assert_eq!(connect_grant_for(credentials).await.as_deref(), Some("carrier-grant-jws"));
}

#[tokio::test]
async fn plain_credentials_send_no_grant_on_connect() {
    let credentials =
        RelayCredentialSource::callback(|| async { Ok::<_, ()>("plain-ticket".to_owned()) });
    assert_eq!(connect_grant_for(credentials).await, None);
}

/// The daemon's Join of an `Incoming` is hedged: an attempt that never answers
/// gets a second beside it after the stagger, and the first Ok wins.
#[tokio::test(start_paused = true)]
async fn a_hung_daemon_join_gets_a_second_attempt_after_the_stagger() {
    let started = Instant::now();
    let launched = Arc::new(AtomicUsize::new(0));
    let joined = hedged_join(
        {
            let launched = launched.clone();
            move || {
                let n = launched.fetch_add(1, AtomicOrdering::SeqCst);
                async move {
                    if n == 0 {
                        std::future::pending::<()>().await;
                    }
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    Ok::<_, ProviderError>(n)
                }
            }
        },
        Duration::from_secs(1),
        4,
        Duration::from_secs(15),
    )
    .await
    .unwrap();
    assert_eq!(joined, 1, "the second attempt joined");
    assert_eq!(launched.load(AtomicOrdering::SeqCst), 2, "no third attempt once one joined");
    assert_eq!(started.elapsed(), Duration::from_millis(1_300));
}

/// A healthy Join is the only one; attempts that all fail end with the last
/// error once they ran out; attempts that never answer end at the budget.
#[tokio::test(start_paused = true)]
async fn a_daemon_join_is_one_attempt_when_it_answers_and_bounded_when_none_does() {
    let launched = Arc::new(AtomicUsize::new(0));
    let fast = hedged_join(
        {
            let launched = launched.clone();
            move || {
                launched.fetch_add(1, AtomicOrdering::SeqCst);
                async { Ok::<_, ProviderError>(()) }
            }
        },
        Duration::from_secs(1),
        4,
        Duration::from_secs(15),
    )
    .await;
    assert!(fast.is_ok());
    assert_eq!(launched.load(AtomicOrdering::SeqCst), 1);

    let started = Instant::now();
    let launched = Arc::new(AtomicUsize::new(0));
    let failing = hedged_join(
        {
            let launched = launched.clone();
            move || {
                let n = launched.fetch_add(1, AtomicOrdering::SeqCst);
                async move { Err::<(), _>(relay_carrier_error(format!("refused {n}"))) }
            }
        },
        Duration::from_secs(1),
        4,
        Duration::from_secs(15),
    )
    .await;
    assert_eq!(launched.load(AtomicOrdering::SeqCst), 4);
    assert!(failing.unwrap_err().to_string().contains("refused 3"));
    assert_eq!(started.elapsed(), Duration::from_secs(3));

    let started = Instant::now();
    let hung = hedged_join(
        std::future::pending::<Result<(), ProviderError>>,
        Duration::from_secs(1),
        4,
        Duration::from_secs(15),
    )
    .await;
    assert!(hung.unwrap_err().to_string().contains("join timed out"));
    assert_eq!(started.elapsed(), Duration::from_secs(15));
}

/// A registered daemon whose first circuit WebSocket hangs before its upgrade
/// (the relay never answers it) joins the circuit on a second WebSocket within
/// the client's 4 s peer-join wait, instead of giving the circuit up at the
/// relay's 10 s connect bound with nothing logged.
#[tokio::test]
async fn a_daemon_joins_an_incoming_circuit_on_a_second_socket_when_the_first_hangs() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("relay+ws://{}", listener.local_addr().unwrap())).unwrap();
    let (joined_tx, joined_rx) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        assert!(matches!(receive_test_control(&mut control).await, RelayControl::Register { .. }));
        send_test_control(
            &mut control,
            &RelayControl::Registered { lease_seconds: 30, reoffers: false },
        )
        .await;
        // This relay predates Standby: the registration's Standbys are refused before the
        // Incoming, so the next sockets are the circuit's.
        refuse_standbys(&listener).await;
        let circuit = CircuitId("first-circuit".into());
        let lane = LaneToken("lane-0".into());
        send_test_control(
            &mut control,
            &RelayControl::Incoming {
                circuit: circuit.clone(),
                lane: lane.clone(),
                generation: 0,
                join_ticket: "daemon-join".into(),
            },
        )
        .await;
        let accepted = Instant::now();
        // The first circuit socket connects and is never answered.
        let (_hung, _) = listener.accept().await.unwrap();
        let (stream, _) = listener.accept().await.unwrap();
        let second_after = accepted.elapsed();
        let (mut circuit_socket, authorization) = accept_with_authorization(stream).await;
        assert_eq!(authorization, "Bearer daemon-join");
        assert!(matches!(
            receive_test_control(&mut circuit_socket).await,
            RelayControl::Join { role: RelayRole::Daemon, .. }
        ));
        send_test_control(
            &mut circuit_socket,
            &RelayControl::Ready { circuit, lane, generation: 0 },
        )
        .await;
        let _ = joined_tx.send(second_after);
        tokio::select! {
            _ = async { while control.next().await.is_some() {} } => {}
            _ = async { while circuit_socket.next().await.is_some() {} } => {}
        }
    });

    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-hedged-join", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = register_relay_daemon(
        daemon,
        RelayDaemonConfig {
            endpoint,
            slot: "hedged-join-slot".into(),
            ticket: "registration-ticket".into(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(15),
        },
    )
    .await
    .unwrap();
    let second_after = tokio::time::timeout(Duration::from_secs(4), joined_rx)
        .await
        .expect("the daemon did not join on a second socket inside the client's 4 s wait")
        .unwrap();
    eprintln!("second circuit socket {second_after:?} after the Incoming");
    assert!(second_after < Duration::from_secs(3), "{second_after:?}");
    tokio::time::timeout(Duration::from_secs(2), registration.shutdown())
        .await
        .expect("relay registration shutdown did not complete");
    server.abort();
}

/// A daemon's registration open is hedged like its circuit Join: an open that never answers gets a
/// second beside it after the stagger, and the first Ok wins.
#[tokio::test(start_paused = true)]
async fn a_hung_registration_open_gets_a_second_attempt_after_the_stagger() {
    let started = Instant::now();
    let launched = Arc::new(AtomicUsize::new(0));
    let opened = hedged_open(
        {
            let launched = launched.clone();
            move || {
                let n = launched.fetch_add(1, AtomicOrdering::SeqCst);
                async move {
                    if n == 0 {
                        std::future::pending::<()>().await;
                    }
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    Ok::<_, &str>(n)
                }
            }
        },
        Duration::from_secs(1),
        3,
        |_| false,
    )
    .await;
    assert_eq!(opened, Ok(1), "the second open won");
    assert_eq!(launched.load(AtomicOrdering::SeqCst), 2, "no third open once one opened");
    assert_eq!(started.elapsed(), Duration::from_millis(1_300));
}

/// A healthy open is the only one, a refused authentication or a failure with nothing else in
/// flight ends it at once (the caller's retry decides), and a fatal error does not wait for a
/// hung open beside it.
#[tokio::test(start_paused = true)]
async fn a_registration_open_that_answers_or_fails_fast_is_never_hedged() {
    let launched = Arc::new(AtomicUsize::new(0));
    let fast = hedged_open(
        {
            let launched = launched.clone();
            move || {
                launched.fetch_add(1, AtomicOrdering::SeqCst);
                async { Ok::<_, &str>(()) }
            }
        },
        Duration::from_secs(1),
        3,
        |_| false,
    )
    .await;
    assert!(fast.is_ok());
    assert_eq!(launched.load(AtomicOrdering::SeqCst), 1);

    let started = Instant::now();
    let refused =
        hedged_open(|| async { Err::<(), _>("refused") }, Duration::from_secs(1), 3, |_| false)
            .await;
    assert_eq!(refused, Err("refused"));
    assert_eq!(started.elapsed(), Duration::ZERO, "a fast failure is the caller's retry");

    let started = Instant::now();
    let launched = Arc::new(AtomicUsize::new(0));
    let fatal = hedged_open(
        {
            let launched = launched.clone();
            move || {
                let n = launched.fetch_add(1, AtomicOrdering::SeqCst);
                async move {
                    if n == 0 {
                        std::future::pending::<()>().await;
                    }
                    Err::<(), _>("unauthorized")
                }
            }
        },
        Duration::from_secs(1),
        3,
        |error| *error == "unauthorized",
    )
    .await;
    assert_eq!(fatal, Err("unauthorized"));
    assert_eq!(started.elapsed(), Duration::from_secs(1));
}

/// A fresh machine's first registration WebSocket hangs before its upgrade (its network is still
/// settling): the daemon registers on a second one in about the stagger, instead of after the
/// 10 s open bound. The registration's own time is the harness's create-to-registered number.
#[tokio::test]
async fn a_daemon_registers_on_a_second_socket_when_the_first_open_hangs() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("relay+ws://{}", listener.local_addr().unwrap())).unwrap();
    let server = tokio::spawn(async move {
        // The first open connects and is never answered.
        let (_hung, _) = listener.accept().await.unwrap();
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        assert!(matches!(receive_test_control(&mut control).await, RelayControl::Register { .. }));
        send_test_control(
            &mut control,
            &RelayControl::Registered { lease_seconds: 30, reoffers: false },
        )
        .await;
        while control.next().await.is_some() {}
    });

    let directory = tempfile::tempdir().unwrap();
    let auth =
        AuthDatabase::load_or_create(directory.path(), "relay-hedged-register", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let started = Instant::now();
    let registration = register_relay_daemon(
        daemon,
        RelayDaemonConfig {
            endpoint,
            slot: "hedged-register-slot".into(),
            ticket: "registration-ticket".into(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(15),
        },
    )
    .await
    .unwrap();
    let registered_after = started.elapsed();
    eprintln!("registered {registered_after:?} after the first open hung");
    assert!(registered_after < Duration::from_secs(3), "{registered_after:?}");
    tokio::time::timeout(Duration::from_secs(2), registration.shutdown())
        .await
        .expect("relay registration shutdown did not complete");
    server.abort();
}

#[test]
fn retryable_allocation_error_carries_the_relays_reason() {
    let error = relay_unavailable_detail(
        "relay allocation is temporarily unavailable",
        "slot-circuit-capacity",
        "slot live circuit limit reached: 30 leased (2 unjoined, 28 active) + 2 inline of 32",
    );
    assert_eq!(
        error.to_string(),
        relay_unavailable("relay allocation is temporarily unavailable", "slot-circuit-capacity")
            .to_string()
            + ": slot live circuit limit reached: 30 leased (2 unjoined, 28 active) + 2 inline of 32"
    );
    assert!(error.to_string().contains("(relay code slot-circuit-capacity): slot live"));
    for hostile in ["", "line\nbreak", &"x".repeat(201)] {
        assert_eq!(
            relay_unavailable_detail("prefix", "slot-busy", hostile).to_string(),
            relay_unavailable("prefix", "slot-busy").to_string(),
            "{hostile:?} is not shown"
        );
    }
}

#[test]
fn retry_after_is_read_in_seconds_and_capped() {
    let mut headers = http::HeaderMap::new();
    assert_eq!(retry_after_of(&headers), None);
    headers.insert(http::header::RETRY_AFTER, "1".parse().unwrap());
    assert_eq!(retry_after_of(&headers), Some(Duration::from_secs(1)));
    headers.insert(http::header::RETRY_AFTER, " 7 ".parse().unwrap());
    assert_eq!(retry_after_of(&headers), Some(Duration::from_secs(7)));
    headers.insert(http::header::RETRY_AFTER, "86400".parse().unwrap());
    assert_eq!(retry_after_of(&headers), Some(RETRY_AFTER_MAX));
    headers.insert(http::header::RETRY_AFTER, "Wed, 21 Oct 2026 07:28:00 GMT".parse().unwrap());
    assert_eq!(retry_after_of(&headers), None);
}

/// A Connect refused for its ticket or its CarrierGrant is retryable and names the relay's code,
/// so the dial's next attempt fetches a fresh pair (cloud-link-connect-production, 2026-11-30
/// 09:55Z: one refusal ended dial 19 of both runners as "relay rejected the authenticated
/// operation", with no code). A refusal no fresh credential cures stays terminal, with its code.
#[test]
fn a_refused_ticket_or_grant_is_retryable_and_names_its_code() {
    for code in [
        "unauthorized",
        "ticket-expired",
        "grant-replayed",
        "grant-expired",
        "grant-rejected",
        "grant-required",
    ] {
        assert!(relay_credential_refusal(code), "{code}");
        let error = relay_credential_rejection(code);
        assert!(error.is_retryable_carrier_failure(), "{code}: {error}");
        assert!(error.to_string().contains(&format!("(relay code {code})")), "{error}");
    }
    for code in ["grant-unverifiable", "invalid-connect", "slot-busy"] {
        assert!(!relay_credential_refusal(code), "{code}");
    }
    let terminal = relay_rejection("invalid-connect");
    assert!(!terminal.is_retryable_carrier_failure());
    assert!(terminal.to_string().contains("(relay code invalid-connect)"), "{terminal}");
}

#[test]
fn relay_close_words_name_the_code_and_a_clean_reason() {
    use tokio_tungstenite::tungstenite::protocol::CloseFrame;
    use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

    assert_eq!(relay_close_words(None), "the relay closed the circuit with no close code");
    let empty = CloseFrame { code: CloseCode::Away, reason: "".into() };
    assert_eq!(relay_close_words(Some(&empty)), "the relay closed the circuit (close 1001)");
    let noisy = CloseFrame {
        code: CloseCode::Error,
        reason: format!("peer\n\u{7}gone{}", "x".repeat(400)).into(),
    };
    let words = relay_close_words(Some(&noisy));
    assert!(words.starts_with("the relay closed the circuit (close 1011: peergone"), "{words}");
    assert!(!words.contains('\n') && !words.contains('\u{7}'), "{words}");
    assert!(words.len() < 200, "reason was not bounded: {words}");
}

// Every session-move page dial that failed since 19:09Z said only
// "link closed during handshake": the relay's close code and reason were dropped, so nobody
// could tell a relay-side close from the source dropping the link. The link keeps them now,
// and the handshake error carries them (keeping the prefix the carrier contract matches).
#[tokio::test]
async fn relay_circuit_close_frame_reaches_the_handshake_error() {
    use tokio_tungstenite::tungstenite::protocol::CloseFrame;
    use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("ws://{}", listener.local_addr().unwrap())).unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
        socket
            .close(Some(CloseFrame {
                code: CloseCode::Error,
                reason: "circuit peer disconnected".into(),
            }))
            .await
            .unwrap();
        while socket.next().await.is_some() {}
    });
    let socket =
        match connect_relay_socket_once(&endpoint, None, 1 << 16, &RelayTls::default()).await {
            Ok(socket) => socket,
            Err(_) => panic!("relay WebSocket dial failed"),
        };
    let link =
        RelayCircuitLink::new_with_framing("test", 1 << 16, RelayCircuitFraming::Single, socket);
    assert_eq!(link.closed_by(), None);
    assert!(link.receive().await.unwrap().is_none(), "a Close frame ends the link");
    let who = link.closed_by().expect("the relay's close was not kept");
    assert!(who.contains("close 1011: circuit peer disconnected"), "{who}");

    let error = crate::crypto::CryptoError::UnexpectedEof { closed_by: Some(who) };
    let text = error.to_string();
    assert!(
        text.starts_with("link closed during handshake: the relay closed the circuit"),
        "{text}"
    );
    server.await.unwrap();
}
