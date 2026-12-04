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
        signed_out: None,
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

async fn recovery_sample(wake: bool) -> Duration {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let backend_url = backend.base_url.clone();
    let (connected, mut connections) = mpsc::unbounded_channel();
    let mut tasks = Tasks(Vec::new());
    tasks.0.push(tokio::spawn(async move {
        let mut children = tokio::task::JoinSet::new();
        let mut first_socket = true;
        while let Ok((mut stream, _)) = listener.accept().await {
            // Read just the HTTP headers. All requests in this rig are bounded.
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(stream.read_u8().await.unwrap());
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
    let dir = tempfile::tempdir().unwrap();
    let config = rig_config(base_url, dir.path());
    let (changes, receiver) = watch::channel(0);
    tasks.0.push(tokio::spawn(async move {
        run_with_changes(config, receiver).await.unwrap();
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
    let elapsed = tokio::time::timeout(Duration::from_secs(15), recovery_sample(true)).await.unwrap();
    println!("wake_to_phone_echo_after_ms={:.3}", elapsed.as_secs_f64() * 1000.0);
}

/// Fleet benchmark: one baseline and one fixed sample through the exact same rig.
#[tokio::test]
#[ignore = "45 second baseline; run explicitly for the PR Performance table"]
async fn wake_recovery_performance() {
    let before = tokio::time::timeout(Duration::from_secs(65), recovery_sample(false)).await.unwrap();
    let after = tokio::time::timeout(Duration::from_secs(15), recovery_sample(true)).await.unwrap();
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
        run_with_changes(rig_config(backend.base_url.clone(), dir.path()), receiver),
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

/// I29: the app's account was signed out without the person asking (a revoked session). hostd says
/// `signed_out` on the socket it holds, so phones show the Mac signed out instead of "Last seen", and
/// stops for good (exit 80): connecting again with a token minted before the sign-out would clear it.
#[tokio::test]
async fn a_signed_out_app_tells_the_service_and_stops() {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    let dir = tempfile::tempdir().unwrap();
    let (_changes, receiver) = watch::channel(0);
    let (signed_out_tx, signed_out) = watch::channel(false);
    let mut config = rig_config(backend.base_url.clone(), dir.path());
    config.signed_out = Some(signed_out);
    let host = tokio::spawn(run_with_changes(config, receiver));
    // Online: the fake routes a frame to the Mac only once its socket is up.
    tokio::time::timeout(Duration::from_secs(10), async {
        while !backend.send_to_device("mac", &serde_json::json!({"type":"noop"})) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("hostd connects");
    signed_out_tx.send_replace(true);
    let stopped = tokio::time::timeout(Duration::from_secs(5), host)
        .await
        .expect("hostd stops after signed_out")
        .unwrap()
        .unwrap();
    assert_eq!(stopped, Stopped::SignedOut);
    assert_eq!(stopped.exit_status(), EXIT_SIGNED_OUT);
    // hostd stopped once the frame left its socket; the fake reads it on its own task, so it may record it a
    // moment later (the frame precedes the close on the same socket, so it always arrives).
    tokio::time::timeout(Duration::from_secs(5), async {
        while backend.signed_out().is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the frame reached the service");
    assert_eq!(backend.signed_out(), vec!["mac".to_owned()]);
}

/// Signed out before any socket was up (say, while it backed off): hostd stops without connecting,
/// so a token from before the sign-out never registers the Mac again.
#[tokio::test]
async fn a_signed_out_app_before_any_socket_stops_without_connecting() {
    let backend = FakeSignaling::start(FakeOptions::default()).await;
    let dir = tempfile::tempdir().unwrap();
    let (_changes, receiver) = watch::channel(0);
    let (_signed_out_tx, signed_out) = watch::channel(true);
    let mut config = rig_config(backend.base_url.clone(), dir.path());
    config.signed_out = Some(signed_out);
    let stopped = tokio::time::timeout(Duration::from_secs(5), run_with_changes(config, receiver))
        .await
        .expect("hostd stops at once")
        .unwrap();
    assert_eq!(stopped, Stopped::SignedOut);
    assert!(!backend.send_to_device("mac", &serde_json::json!({"type":"noop"})), "never connected");
    assert!(backend.signed_out().is_empty());
}
