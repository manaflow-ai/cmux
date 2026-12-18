//! The iPhone's "does the Mac still have this chat?" through this host (cmux#82437).
//!
//! These tests keep the real signaling, link and `services::acpmux` splice in the loop. The
//! acpmux endpoint is a WebSocket stand-in that answers `_acpmux/info` exactly as
//! `cmux-tui/crates/acpmux/tests/fixtures/phone-chat-presence.json` says acpmux does (acpmux's
//! own test `the_phones_presence_check_hears_here_and_gone_from_this_daemon` holds the daemon
//! to that file): its row for a chat it has, its not-found for one that is gone, the rows-by-key
//! refusal, and no answer at all for a chat it is slow to name.
//!
//! What the phone must get: the live chat's answer; for the chat that is gone the unresolved
//! error with `data.reason: "session.unknown"` (it stops asking and closes the empty tab); for
//! the slow one the same error with no reason (it asks again). The phone's first check passed
//! its own tests and failed on a real pair twice because nothing ran this path.

use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::control::SessionExposure;
use cmux_mobile_host::host::{AnswerContext, IceSource, serve_signaling};
use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{Channel, ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::sync::watch;
use tokio::time::timeout;
use tokio_tungstenite::tungstenite::Message;

const LIVE: &str = "00000000-0000-7000-8000-0000000000a1";
const GONE: &str = "00000000-0000-7000-8000-0000000000a2";
const SLOW: &str = "00000000-0000-7000-8000-0000000000a3";

fn written() -> Value {
    serde_json::from_str(include_str!(
        "../../../../../cmux-tui/crates/acpmux/tests/fixtures/phone-chat-presence.json"
    ))
    .expect("the presence fixture is JSON")
}

/// acpmux as the fixture says it answers `_acpmux/info`; any other request gets `{}`.
#[allow(clippy::result_large_err)] // tungstenite requires an unboxed HTTP response in its handshake callback
async fn stand_in_acpmux() -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/", listener.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let check = |request: &tokio_tungstenite::tungstenite::handshake::server::Request,
                             response: tokio_tungstenite::tungstenite::handshake::server::Response| {
                    if request.headers().get("authorization").is_some_and(|value| value == "Bearer acp-token") {
                        Ok(response)
                    } else {
                        Err(tokio_tungstenite::tungstenite::handshake::server::ErrorResponse::new(None))
                    }
                };
                let Ok(socket) = tokio_tungstenite::accept_hdr_async(stream, check).await else { return };
                let (mut sink, mut source) = socket.split();
                let acpmux = written()["acpmux"].clone();
                while let Some(Ok(Message::Text(text))) = source.next().await {
                    let Ok(request) = serde_json::from_str::<Value>(&text) else { continue };
                    let id = request["id"].clone();
                    let error = |error: Value| json!({"jsonrpc":"2.0","id":id,"error":error});
                    let answer = if request["method"] != "_acpmux/info" {
                        json!({"jsonrpc":"2.0","id":id,"result":{}})
                    } else if request["params"].get("sessionIds").is_some() {
                        error(
                            json!({"code": acpmux["rowsByKey"]["code"], "message": acpmux["rowsByKey"]["message"]}),
                        )
                    } else {
                        match request["params"]["sessionId"].as_str() {
                            Some(LIVE) => {
                                json!({"jsonrpc":"2.0","id":id,"result":{"sessionId":LIVE,"status":"idle"}})
                            }
                            // Never answered: the host's own 5 s bound ends the wait.
                            Some(SLOW) => continue,
                            Some(other) => {
                                let prefix = acpmux["gone"]["messagePrefix"].as_str().unwrap();
                                error(
                                    json!({"code": acpmux["gone"]["code"], "message": format!("{prefix} {other:?}")}),
                                )
                            }
                            None => error(json!({"code":-32602,"message":"missing sessionId"})),
                        }
                    };
                    let _ = sink.send(Message::Text(answer.to_string().into())).await;
                }
            });
        }
    });
    url
}

struct Fixture {
    _server: FakeSignaling,
    phone: SignalingClient,
    mac_id: String,
    _exposure: watch::Sender<SessionExposure>,
    _dirs: Vec<tempfile::TempDir>,
}

async fn fixture() -> Fixture {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let sockets = tempfile::tempdir().unwrap();
    let uploads = tempfile::tempdir().unwrap();
    let services = ServiceConfig {
        chief_socket: None,
        tui_socket_dir: sockets.path().to_path_buf(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: Vec::new(),
        acpmux: AcpmuxTarget::Fixed { url: stand_in_acpmux().await, token: Some("acp-token".into()) },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: uploads.path().to_path_buf(),
        browser: cmux_mobile_host::browser::BrowserConfig::default(),
        surface: cmux_mobile_host::surface::SurfaceConfig::default(),
    };
    // Every chat shown, as a Mac is by default.
    let (exposure, session_exposure) = watch::channel(SessionExposure {
        available: true,
        configured: false,
        allowed: Default::default(),
        blocked: Default::default(),
    });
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
    Fixture { _server: server, phone, mac_id, _exposure: exposure, _dirs: vec![sockets, uploads] }
}

/// The phone's request for chat `key`, as the fixture writes it, under request id `id`.
fn ask(id: &str, key: &str) -> Bytes {
    let params: Value =
        serde_json::from_str(&written()["ask"]["params"].to_string().replace("$KEY", key)).unwrap();
    Bytes::from(
        json!({"jsonrpc":"2.0","id":id,"method":written()["ask"]["method"],"params":params}).to_string(),
    )
}

/// The reply to request `id` on the phone's channel.
async fn reply(channel: &mut Channel, id: &str) -> Value {
    loop {
        match timeout(Duration::from_secs(20), channel.recv()).await.expect("in time") {
            Some(ChannelEvent::Data(data)) => {
                let Ok(value) = serde_json::from_slice::<Value>(&data) else { continue };
                if value["id"] == id {
                    return value;
                }
            }
            other => panic!("unexpected channel event: {other:?}"),
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn through_the_phone_host_a_live_chat_is_here_a_deleted_one_unknown_and_a_slow_one_neither() {
    let fixture = fixture().await;
    let connected = cmux_mobile_link::dial::connect(
        &fixture.phone,
        &fixture.mac_id,
        TransportKind::WireGuard,
        &DialOptions { include_loopback: true, timeout: Duration::from_secs(20), ..DialOptions::default() },
        LinkConfig::default(),
    )
    .await
    .expect("dial");
    let mut channel = connected.link.open("acpmux", json!({})).await.unwrap();
    let phone = written()["phone"].clone();

    channel.send(ask("live", LIVE)).await.unwrap();
    let live = reply(&mut channel, "live").await;
    assert_eq!(live["result"]["sessionId"], LIVE, "{live}");

    channel.send(ask("gone", GONE)).await.unwrap();
    let gone = reply(&mut channel, "gone").await;
    assert_eq!(gone["error"], phone["gone"], "{gone}");

    // Again, live after gone: one chat's answer never colours the next.
    channel.send(ask("live-2", LIVE)).await.unwrap();
    assert_eq!(reply(&mut channel, "live-2").await["result"]["sessionId"], LIVE);

    channel.send(ask("slow", SLOW)).await.unwrap();
    let slow = reply(&mut channel, "slow").await;
    assert_eq!(slow["error"], phone["unresolved"], "{slow}");
    assert!(slow["error"].get("data").is_none(), "a slow agent service was called an unknown chat: {slow}");

    // Rows by key reach acpmux as they are, and its refusal comes back: no row, no `missing`.
    let rows = json!({"jsonrpc":"2.0","id":"rows","method":"_acpmux/info","params":{"sessionIds":[LIVE],"row":true}});
    channel.send(Bytes::from(rows.to_string())).await.unwrap();
    let rows = reply(&mut channel, "rows").await;
    assert_eq!(rows["error"]["message"], written()["acpmux"]["rowsByKey"]["message"], "{rows}");
}
