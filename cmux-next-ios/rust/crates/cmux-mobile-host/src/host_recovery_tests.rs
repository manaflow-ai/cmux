//! Same harness, with and without the wake event: the first signaling socket
//! silently blackholes, the replacement reaches the fake backend, then a phone
//! must complete a real WireGuard dial and echo. No sleep or real account needed.
use super::*;
use crate::auth::TokenSource;
use crate::config::AcpmuxTarget;
use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use futures_util::{SinkExt, StreamExt};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, watch};
use tokio_tungstenite::tungstenite::{
    Message, client::IntoClientRequest, handshake::derive_accept_key, protocol::Role,
};

// Own every test task, including on an assertion failure.
struct Tasks(Vec<tokio::task::JoinHandle<()>>);
impl Drop for Tasks {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}

/// hostd's config for the rig: device `mac` of user `owner` in team `team`, state in `dir`.
fn rig_config(base_url: String, dir: &std::path::Path) -> HostConfig {
    HostConfig {
        base_url,
        build_space: None,
        team_id: "team".into(),
        device_id: "mac".into(),
        device_name: "Test Mac".into(),
        host_uuid: None,
        machine_id_override: None,
        app_support: dir.into(),
        state_dir: dir.into(),
        tokens: TokenSource::Access("user:owner".into()),
        owner_user_id: Some("owner".into()),
        include_loopback: true,
        exclude_cgnat: true,
        session_exposure: None,
        services: ServiceConfig {
            tui_socket_dir: dir.into(),
            default_session: "main".into(),
            default_socket: None,
            file_roots: vec![],
            acpmux: AcpmuxTarget::Home(dir.into()),
            pairing: None,
            agent_tab_host: None,
            uploads_dir: dir.into(),
            chief_socket: None,
            browser: crate::browser::BrowserConfig::new(None, 1),
            surface: crate::surface::SurfaceConfig::new(None, 1),
        },
    }
}

async fn recovery_sample(wake: bool, abandon_headers: bool) -> Duration {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let backend_url = backend.base_url.clone();
    let (connected, mut connections) = mpsc::unbounded_channel();
    let mut tasks = Tasks(Vec::new());
    tasks.0.push(tokio::spawn(async move {
        let mut children = tokio::task::JoinSet::new();
        let mut first_socket = true;
        'accept: while let Ok((mut stream, _)) = listener.accept().await {
            // Read just the HTTP headers. All requests in this rig are bounded.
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                match stream.read_u8().await {
                    Ok(byte) => head.push(byte),
                    // Wake cancels in-flight requests. An abandoned connection must not
                    // kill the proxy or consume its first complete WebSocket handshake.
                    Err(error) if matches!(error.kind(), std::io::ErrorKind::UnexpectedEof | std::io::ErrorKind::ConnectionReset) => continue 'accept,
                    Err(error) => panic!("read recovery proxy headers: {error}"),
                }
                assert!(head.len() < 16384);
            }
            let head_text = String::from_utf8(head.clone()).unwrap();
            if !head_text.to_ascii_lowercase().contains("upgrade: websocket") {
                let backend_url = backend_url.clone();
                children.spawn(async move {
                    let mut upstream = TcpStream::connect(backend_url.trim_start_matches("http://")).await.unwrap();
                    upstream.write_all(&head).await.unwrap();
                    let _ = tokio::io::copy_bidirectional(&mut stream, &mut upstream).await;
                });
                continue;
            }
            let dead = first_socket;
            first_socket = false;
            let connected = connected.clone();
            let backend_url = backend_url.clone();
            children.spawn(async move {
                let key = head_text.lines().find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("sec-websocket-key").then(|| value.trim())
                }).unwrap();
                let reply = format!("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {}\r\n\r\n", derive_accept_key(key.as_bytes()));
                stream.write_all(reply.as_bytes()).await.unwrap();
                let mut socket = tokio_tungstenite::WebSocketStream::from_raw_socket(stream, Role::Server, None).await;
                if dead {
                    socket.send(Message::Text(r#"{"type":"hello","you":"mac","macs":[]}"#.into())).await.unwrap();
                    connected.send(()).unwrap();
                    // Hold TCP open but never read or answer a ping, like a stale NAT mapping.
                    std::future::pending::<()>().await;
                    return;
                }
                let url = cmux_mobile_link::signaling::signal_url(&backend_url, "team", "mac").unwrap();
                let mut request = url.into_client_request().unwrap();
                request.headers_mut().insert("authorization", "Bearer user:owner".parse().unwrap());
                let (mut upstream, _) = tokio_tungstenite::connect_async(request).await.unwrap();
                connected.send(()).unwrap();
                loop {
                    tokio::select! {
                        Some(Ok(message)) = socket.next() => { if upstream.send(message).await.is_err() { break; } },
                        Some(Ok(message)) = upstream.next() => { if socket.send(message).await.is_err() { break; } },
                        else => break,
                    }
                }
            });
        }
    }));
    if abandon_headers {
        // Queue both empty and partial requests before hostd's first WebSocket.
        // No scheduling delay: TCP accepts them before the later valid connection.
        for header in [b"".as_slice(), b"GET /signal HTTP/1.1\r\nUpgrade: websocket\r\n".as_slice()] {
            let mut abandoned = TcpStream::connect(base_url.trim_start_matches("http://")).await.unwrap();
            abandoned.write_all(header).await.unwrap();
            abandoned.shutdown().await.unwrap();
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let config = rig_config(base_url, dir.path());
    let (changes, receiver) = watch::channel(0);
    tasks.0.push(tokio::spawn(async move {
        run_with_changes(config, receiver, tokio::sync::broadcast::channel(1).1).await.unwrap();
    }));
    let phone = SignalingClient::connect(&backend.base_url, "user:owner", "team", "phone").await.unwrap();
    connections.recv().await.unwrap();
    let started = std::time::Instant::now();
    if wake {
        changes.send_modify(|generation| *generation += 1);
    }
    // The backend records the replacement before this event; the phone can now dial it.
    connections.recv().await.unwrap();
    let connected = dial::connect(
        &phone,
        "mac",
        TransportKind::WireGuard,
        &DialOptions { include_loopback: true, timeout: Duration::from_secs(10), ..DialOptions::default() },
        LinkConfig::default(),
    )
    .await
    .unwrap();
    let mut echo = connected.link.open("echo", serde_json::json!({})).await.unwrap();
    echo.send(Bytes::from_static(b"awake")).await.unwrap();
    assert_eq!(echo.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"awake"))));
    let elapsed = started.elapsed();
    connected.link.close("test complete");
    phone.close();
    elapsed
}

#[tokio::test]
async fn wake_recovers_signaling_and_phone_dial() {
    let elapsed = tokio::time::timeout(Duration::from_secs(15), recovery_sample(true, false)).await.unwrap();
    println!("wake_to_phone_echo_after_ms={:.3}", elapsed.as_secs_f64() * 1000.0);
}

#[tokio::test]
async fn wake_recovers_after_abandoned_http_headers() {
    tokio::time::timeout(Duration::from_secs(15), recovery_sample(true, true)).await.unwrap();
}

/// Fleet benchmark: one baseline and one fixed sample through the exact same rig.
#[tokio::test]
#[ignore = "45 second baseline; run explicitly for the PR Performance table"]
async fn wake_recovery_performance() {
    let before = tokio::time::timeout(Duration::from_secs(65), recovery_sample(false, false)).await.unwrap();
    let after = tokio::time::timeout(Duration::from_secs(15), recovery_sample(true, false)).await.unwrap();
    assert!(before >= cmux_mobile_link::signaling::KEEPALIVE_TIMEOUT);
    assert!(after < before / 2);
    println!(
        "wake_to_phone_echo before_ms={:.3} after_ms={:.3} delta_ms={:.3}",
        before.as_secs_f64() * 1000.0,
        after.as_secs_f64() * 1000.0,
        after.as_secs_f64() * 1000.0 - before.as_secs_f64() * 1000.0
    );
}

/// A device id another account registered first (an id an older build kept for whoever signed in
/// first): the service refuses it every time, so hostd stops with `DeviceNotOwned` (exit 79) instead
/// of retrying forever, and the app registers a new id for this account.
#[tokio::test]
async fn a_device_id_another_account_registered_stops_hostd() {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    cmux_mobile_link::api::ApiClient::new(&backend.base_url, "user:someone-else")
        .register_device(&cmux_mobile_link::api::DeviceRegistration {
            device_id: "mac".into(),
            kind: "mac".into(),
            name: "Their Mac".into(),
            team_id: "team".into(),
            wg_public_key: None,
            machine_id: None,
            sibling_device_ids: Vec::new(),
        })
        .await
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let (_changes, receiver) = watch::channel(0);
    let stopped = tokio::time::timeout(
        Duration::from_secs(10),
        run_with_changes(
            rig_config(backend.base_url.clone(), dir.path()),
            receiver,
            tokio::sync::broadcast::channel(1).1,
        ),
    )
    .await
    .expect("hostd stops instead of retrying the refused id")
    .unwrap();
    assert_eq!(stopped, Stopped::DeviceNotOwned);
}

/// The same id registered by its own account again is accepted (a relaunch, a sign-in again).
#[tokio::test]
async fn the_owner_registering_its_id_again_is_accepted() {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    let api = cmux_mobile_link::api::ApiClient::new(&backend.base_url, "user:owner");
    let registration = cmux_mobile_link::api::DeviceRegistration {
        device_id: "mac".into(),
        kind: "mac".into(),
        name: "Test Mac".into(),
        team_id: "team".into(),
        wg_public_key: None,
        machine_id: None,
        sibling_device_ids: Vec::new(),
    };
    api.register_device(&registration).await.unwrap();
    api.register_device(&registration).await.unwrap();
}

/// The app's `going_offline` reaches the service on hostd's open signaling socket before hostd
/// answers it (PROTOCOL.md "Why a Mac is offline"), so the phone can say why this Mac is gone.
#[tokio::test]
async fn going_offline_is_said_on_the_open_socket_before_hostd_answers() {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    let dir = tempfile::tempdir().unwrap();
    let (_changes, receiver) = watch::channel(0);
    let (offline, requests) = tokio::sync::broadcast::channel(8);
    let mut tasks = Tasks(Vec::new());
    let config = rig_config(backend.base_url.clone(), dir.path());
    tasks.0.push(tokio::spawn(async move {
        run_with_changes(config, receiver, requests).await.unwrap();
    }));
    // A phone of the same owner can dial the Mac once hostd's socket is up.
    let phone = SignalingClient::connect(&backend.base_url, "user:owner", "team", "phone").await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if dial::connect(
                &phone,
                "mac",
                TransportKind::WireGuard,
                &DialOptions {
                    include_loopback: true,
                    timeout: Duration::from_secs(3),
                    ..DialOptions::default()
                },
                LinkConfig::default(),
            )
            .await
            .map(|connected| connected.link.close("up"))
            .is_ok()
            {
                return;
            }
        }
    })
    .await
    .expect("hostd came online");
    offline.send(control::OfflineReason::Sleep).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        while backend.offline_said("mac").is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("hostd said it on its socket");
    assert_eq!(backend.offline_said("mac"), ["sleep"]);
    phone.close();
}

/// No socket open (hostd not connected yet, or between reconnects): nothing to tell, answered at once.
#[tokio::test]
async fn going_offline_with_no_socket_answers_at_once() {
    let started = std::time::Instant::now();
    assert!(!said_offline(None, control::OfflineReason::Quit).await);
    assert!(started.elapsed() < Duration::from_millis(100));
}

/// With a socket, `noted` follows the service: kept, or an older Worker that refuses the frame.
#[tokio::test]
async fn going_offline_is_noted_only_when_the_service_kept_it() {
    let current = FakeSignaling::start(FakeOptions::default()).await;
    let socket = SignalingClient::connect(&current.base_url, "user:owner", "team", "mac").await.unwrap();
    assert!(said_offline(Some(socket), control::OfflineReason::ConnectionsOff).await);
    assert_eq!(current.offline_said("mac"), ["connections_off"]);
    let older =
        FakeSignaling::start(FakeOptions { refuse_going_offline: true, ..FakeOptions::default() }).await;
    let socket = SignalingClient::connect(&older.base_url, "user:owner", "team", "mac").await.unwrap();
    let started = std::time::Instant::now();
    assert!(!said_offline(Some(socket), control::OfflineReason::SignedOut).await);
    assert!(started.elapsed() < OFFLINE_WAIT, "an older Worker's refusal ends the wait at once");
}
