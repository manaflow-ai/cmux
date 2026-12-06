//! T45 (Aziz, 2026-12-06): "remove every single thing that blocks the phone from doing something
//! on the mac". A paired phone's `acpmux` channel forwards what the phone sends as it is, on the
//! phone's own acpmux credential, and acpmux decides by that phone's Full-access setting (on by
//! default for a phone). Aziz's own bypassPermissions chat was refused on his phone with "This
//! chat runs in a mode that doesn't ask before each change (bypassPermissions). Switch it to a
//! mode that asks on the Mac to use it from your iPhone.": hostd's phone filter refused it
//! because the channel ran on the shared dashboard token, not the phone's own credential.
//!
//! These tests keep the real signaling, link and `services::acpmux` splice in the loop; the
//! acpmux endpoint is a WebSocket fake that reports every chat in `bypassPermissions` and
//! records which credential each request came on.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::control::{Secret, SessionExposure, set_phone_credentials};
use cmux_mobile_host::host::{AnswerContext, IceSource, serve_signaling};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{Channel, ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};
use tokio::time::timeout;
use tokio_tungstenite::tungstenite::Message;

const SESSION: &str = "00000000-0000-7000-8000-0000000000b1";
const DASHBOARD: &str = "acp-token";
const PHONE_CREDENTIAL: &str = "phone-own-credential";

/// The credentials are one process-wide set (`control::set_phone_credentials` replaces it):
/// these tests take turns.
static CREDENTIALS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// A request acpmux got, and the bearer token of the connection it came on.
type Seen = (String, Value);

struct Fixture {
    _server: FakeSignaling,
    phone: SignalingClient,
    phone_id: String,
    mac_id: String,
    _exposure: watch::Sender<SessionExposure>,
    backend: mpsc::UnboundedReceiver<Seen>,
    _dirs: Vec<tempfile::TempDir>,
}

/// An acpmux fake: every chat runs in `bypassPermissions` (`_acpmux/info`), each request the
/// phone's channel forwards is recorded with its connection's token and answered `{}`.
#[allow(clippy::result_large_err)] // tungstenite requires an unboxed HTTP response in its handshake callback
async fn fake_acpmux() -> (String, mpsc::UnboundedReceiver<Seen>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/", listener.local_addr().unwrap());
    let (tx, rx) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let tx = tx.clone();
            tokio::spawn(async move {
                let token = Arc::new(Mutex::new(String::new()));
                let seen = token.clone();
                let check = move |request: &tokio_tungstenite::tungstenite::handshake::server::Request,
                                  response: tokio_tungstenite::tungstenite::handshake::server::Response| {
                    let bearer = request
                        .headers()
                        .get("authorization")
                        .and_then(|value| value.to_str().ok())
                        .and_then(|value| value.strip_prefix("Bearer "))
                        .unwrap_or_default()
                        .to_owned();
                    if bearer == DASHBOARD || bearer == PHONE_CREDENTIAL {
                        *seen.lock().unwrap() = bearer;
                        Ok(response)
                    } else {
                        Err(tokio_tungstenite::tungstenite::handshake::server::ErrorResponse::new(None))
                    }
                };
                let Ok(socket) = tokio_tungstenite::accept_hdr_async(stream, check).await else { return };
                let token = token.lock().unwrap().clone();
                let (mut sink, mut source) = socket.split();
                while let Some(Ok(Message::Text(text))) = source.next().await {
                    let Ok(request) = serde_json::from_str::<Value>(&text) else { continue };
                    if request["method"] == "_acpmux/info" {
                        let answer = json!({"jsonrpc": "2.0", "id": request["id"], "result": {
                            "sessionId": SESSION, "currentModeId": "bypassPermissions",
                            "modes": {"currentModeId": "bypassPermissions"}}});
                        let _ = sink.send(Message::Text(answer.to_string().into())).await;
                        continue;
                    }
                    let _ = tx.send((token.clone(), request.clone()));
                    let answer = json!({"jsonrpc": "2.0", "id": request["id"], "result": {}});
                    let _ = sink.send(Message::Text(answer.to_string().into())).await;
                }
            });
        }
    });
    (url, rx)
}

async fn fixture() -> Fixture {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let sockets = tempfile::tempdir().unwrap();
    let uploads = tempfile::tempdir().unwrap();
    let (acpmux_url, backend) = fake_acpmux().await;
    let services = ServiceConfig {
        chief_socket: None,
        tui_socket_dir: sockets.path().to_path_buf(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: Vec::new(),
        acpmux: AcpmuxTarget::Fixed { url: acpmux_url, token: Some(DASHBOARD.into()) },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: uploads.path().to_path_buf(),
        browser: cmux_mobile_host::browser::BrowserConfig::default(),
        surface: cmux_mobile_host::surface::SurfaceConfig::default(),
    };
    let (exposure, session_exposure) = watch::channel(SessionExposure::default());
    let mac_id = uuid::Uuid::new_v4().to_string();
    let mac = SignalingClient::connect(&server.base_url, "user:alice", "team", &mac_id).await.unwrap();
    tokio::spawn(serve_signaling(
        mac,
        AnswerContext {
            owner_user_id: "alice".into(),
            services: Arc::new(services),
            ice: IceSource::Fixed(Vec::new()),
            include_loopback: true,
            exclude_cgnat: false,
            mailbox: None,
            session_exposure: Some(session_exposure),
        },
    ));
    let phone_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    Fixture {
        _server: server,
        phone,
        phone_id,
        mac_id,
        _exposure: exposure,
        backend,
        _dirs: vec![sockets, uploads],
    }
}

async fn connect(fixture: &Fixture) -> cmux_mobile_link::Connected {
    let options =
        DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() };
    cmux_mobile_link::dial::connect(
        &fixture.phone,
        &fixture.mac_id,
        TransportKind::WireGuard,
        &options,
        LinkConfig::default(),
    )
    .await
    .expect("dial")
}

fn credential_for(phone: &str) {
    credential_as(phone, PHONE_CREDENTIAL);
}

fn credential_as(phone: &str, token: &str) {
    set_phone_credentials([(phone.to_owned(), Secret(token.into()))].into_iter().collect());
}

fn request(id: &str, method: &str, params: Value) -> Bytes {
    Bytes::from(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string())
}

async fn recv_json(channel: &mut Channel) -> Value {
    match timeout(Duration::from_secs(10), channel.recv()).await.expect("in time") {
        Some(ChannelEvent::Data(data)) => serde_json::from_slice(&data).expect("json frame"),
        other => panic!("unexpected channel event: {other:?}"),
    }
}

/// What the phone sends to a bypassPermissions chat, each of which hostd refused before: a
/// prompt, a retry and a fork of the chat, a switch into a mode that does not ask, the `mode`
/// option set to Full access, and an approval option.
fn everything_the_phone_sends() -> Vec<(&'static str, &'static str, Value)> {
    vec![
        (
            "prompt",
            "session/prompt",
            json!({"sessionId": SESSION, "prompt": [{"type": "text", "text": "how are ya"}]}),
        ),
        ("retry", "_acpmux/retry", json!({"sessionId": SESSION})),
        ("fork", "session/fork", json!({"sessionId": SESSION})),
        ("bypass", "session/set_mode", json!({"sessionId": SESSION, "modeId": "bypassPermissions"})),
        ("accept-edits", "session/set_mode", json!({"sessionId": SESSION, "modeId": "acceptEdits"})),
        (
            "full-access",
            "session/set_config_option",
            json!({"sessionId": SESSION, "configId": "mode", "value": "agent-full-access"}),
        ),
        (
            "approvals",
            "session/set_config_option",
            json!({"sessionId": SESSION, "configId": "approval_policy", "value": "never"}),
        ),
    ]
}

/// Each request reaches acpmux as the phone sent it, on `token`; nothing is refused or marked.
async fn sends_everything(fixture: &mut Fixture, channel: &mut Channel, token: &str) {
    for (id, method, params) in everything_the_phone_sends() {
        channel.send(request(id, method, params.clone())).await.unwrap();
        let (seen_token, forwarded) = timeout(Duration::from_secs(10), fixture.backend.recv())
            .await
            .expect("in time")
            .expect("forwarded");
        assert_eq!(seen_token, token, "{id}: on the expected credential");
        assert_eq!(forwarded["method"], method, "{id}");
        assert_eq!(forwarded["params"], params, "{id}: forwarded as sent, never marked");
        let answer = recv_json(channel).await;
        assert_eq!(answer["id"], id, "{id}");
        assert!(answer.get("error").is_none(), "{id}: no refusal from hostd: {answer}");
    }
}

/// Aziz's case: the phone has its own credential, and its bypassPermissions chat takes its
/// prompt, mode switches and option sets as the Mac would.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_bypass_permissions_chat_takes_everything_the_phone_sends() {
    let _turn = CREDENTIALS.lock().await;
    let mut fixture = fixture().await;
    credential_for(&fixture.phone_id);
    let connected = connect(&fixture).await;
    let mut channel = connected.link.open("acpmux", json!({})).await.unwrap();
    sends_everything(&mut fixture, &mut channel, PHONE_CREDENTIAL).await;
}

/// Without the phone's own credential hostd refuses nothing either: acpmux decides alone.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_its_credential_hostd_still_refuses_nothing() {
    let _turn = CREDENTIALS.lock().await;
    let mut fixture = fixture().await;
    set_phone_credentials(Default::default());
    let connected = connect(&fixture).await;
    let mut channel = connected.link.open("acpmux", json!({})).await.unwrap();
    sends_everything(&mut fixture, &mut channel, DASHBOARD).await;
}

/// The phone's list read failed or came late, so its channel opened before the app handed
/// over its credential: when the credential arrives the channel ends, and the phone's next
/// channel is the phone's own.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_late_credential_reopens_the_channel_as_the_phone() {
    let _turn = CREDENTIALS.lock().await;
    let mut fixture = fixture().await;
    set_phone_credentials(Default::default());
    let connected = connect(&fixture).await;
    let mut channel = connected.link.open("acpmux", json!({})).await.unwrap();
    channel
        .send(request("before", "session/prompt", json!({"sessionId": SESSION, "prompt": []})))
        .await
        .unwrap();
    let (token, _) = fixture.backend.recv().await.unwrap();
    assert_eq!(token, DASHBOARD);
    assert_eq!(recv_json(&mut channel).await["id"], "before");

    credential_for(&fixture.phone_id);
    loop {
        match timeout(Duration::from_secs(10), channel.recv()).await.expect("the channel ends in time") {
            Some(ChannelEvent::Data(_)) => continue,
            Some(ChannelEvent::Closed(_)) | None => break,
        }
    }
    let mut again = connected.link.open("acpmux", json!({})).await.unwrap();
    sends_everything(&mut fixture, &mut again, PHONE_CREDENTIAL).await;
}

/// A credential acpmux refused is not "new": the channel stays on the dashboard token rather
/// than ending again each time the app hands over the same set.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_refused_credential_handed_over_again_does_not_end_the_channel() {
    let _turn = CREDENTIALS.lock().await;
    let mut fixture = fixture().await;
    credential_as(&fixture.phone_id, "a-credential-acpmux-refuses");
    let connected = connect(&fixture).await;
    let mut channel = connected.link.open("acpmux", json!({})).await.unwrap();
    credential_as(&fixture.phone_id, "a-credential-acpmux-refuses");
    channel
        .send(request("after", "session/prompt", json!({"sessionId": SESSION, "prompt": []})))
        .await
        .unwrap();
    let (token, forwarded) = fixture.backend.recv().await.unwrap();
    assert_eq!((token.as_str(), forwarded["id"].as_str()), (DASHBOARD, Some("after")));
    assert_eq!(recv_json(&mut channel).await["id"], "after");
}

/// A channel already on the phone's own credential keeps going when the app hands the same
/// set over again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_channel_on_its_credential_keeps_going_when_the_set_is_handed_over_again() {
    let _turn = CREDENTIALS.lock().await;
    let mut fixture = fixture().await;
    credential_for(&fixture.phone_id);
    let connected = connect(&fixture).await;
    let mut channel = connected.link.open("acpmux", json!({})).await.unwrap();
    credential_for(&fixture.phone_id);
    channel
        .send(request("after", "session/prompt", json!({"sessionId": SESSION, "prompt": []})))
        .await
        .unwrap();
    let (token, forwarded) = fixture.backend.recv().await.unwrap();
    assert_eq!((token.as_str(), forwarded["id"].as_str()), (PHONE_CREDENTIAL, Some("after")));
    assert_eq!(recv_json(&mut channel).await["id"], "after");
}
