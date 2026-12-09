//! A WebSocket front on the daemon's own handshake, for the browser test (browser/run.mjs):
//! each binary WebSocket message is one link message into `cmux_remote::crypto::accept_secure_link`, the
//! same accept the daemon runs, so the wasm client in a real Chromium completes the native Noise XX,
//! hello and welcome. After it, every acpmux payload on the Tunnel lane is answered as a JSON-RPC
//! result with the request's id, which the test reads back through the client.
//!
//!     cargo run -p cmux-remote-web --example ws_daemon -- [--refuse REASON]
//!
//! prints `listening ws://127.0.0.1:PORT` once, then serves until killed.
#![cfg(not(target_arch = "wasm32"))]

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::crypto::{
    AuthGrant, AuthRequest, CryptoError, InboundAuthEvidence, NetworkPeer, ServerAuthenticator,
    ServiceAuthority, StaticIdentity, accept_secure_link,
};
use cmux_remote::link::{FrameLink, LinkError};
use cmux_remote_protocol::{FrameFlags, Lane, WireFrame};
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt, StreamExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Mutex;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;

type Ws = WebSocketStream<TcpStream>;

struct WsLink {
    sink: Mutex<SplitSink<Ws, Message>>,
    stream: Mutex<SplitStream<Ws>>,
}

#[async_trait]
impl FrameLink for WsLink {
    fn description(&self) -> &str {
        "browser websocket"
    }

    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        self.sink.lock().await.send(Message::Binary(frame)).await.map_err(|_| LinkError::Closed)
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        let mut stream = self.stream.lock().await;
        loop {
            match stream.next().await {
                Some(Ok(Message::Binary(data))) => return Ok(Some(data)),
                Some(Ok(Message::Close(_))) | None => return Ok(None),
                Some(Ok(_)) => continue,
                Some(Err(_)) => return Err(LinkError::Closed),
            }
        }
    }

    async fn close(&self) -> Result<(), LinkError> {
        let _ = self.sink.lock().await.close().await;
        Ok(())
    }
}

struct Authenticator {
    refuse: Option<String>,
}

#[async_trait]
impl ServerAuthenticator for Authenticator {
    async fn invitation_secret(&self, _id: &str) -> Result<Option<[u8; 32]>, CryptoError> {
        Ok(None)
    }

    async fn authorize(&self, request: AuthRequest) -> Result<AuthGrant, String> {
        eprintln!("authorize {} ({:?})", request.device_name, request.mode);
        match &self.refuse {
            Some(reason) => Err(reason.clone()),
            None => Ok(AuthGrant {
                device_id: "browser-device".into(),
                daemon_name: "ws-daemon".into(),
                revocation_generation: 0,
                authority: ServiceAuthority::default(),
            }),
        }
    }
}

async fn serve(tcp: TcpStream, identity: StaticIdentity, refuse: Option<String>) {
    let Ok(ws) = tokio_tungstenite::accept_async(tcp).await else { return };
    let (sink, stream) = ws.split();
    let link = WsLink { sink: Mutex::new(sink), stream: Mutex::new(stream) };
    let authenticator = Authenticator { refuse };
    let accepted = match accept_secure_link(
        Box::new(link),
        &identity,
        &authenticator,
        InboundAuthEvidence::Network(NetworkPeer::Relay),
    )
    .await
    {
        Ok(accepted) => accepted,
        Err(error) => {
            eprintln!("refused: {error}");
            return;
        }
    };
    let session = accepted.session;
    let mut sequence = 0u64;
    while let Ok(Some(message)) = accepted.link.receive().await {
        let Ok(frame) = WireFrame::decode(&message) else { continue };
        if frame.lane != Lane::Tunnel || frame.flags.contains(FrameFlags::OPEN) {
            continue;
        }
        let id = serde_json::from_slice::<serde_json::Value>(&frame.payload)
            .ok()
            .and_then(|request| request.get("id").cloned())
            .unwrap_or(serde_json::Value::Null);
        let echoed = String::from_utf8_lossy(&frame.payload).into_owned();
        let answer = serde_json::json!({"jsonrpc": "2.0", "id": id, "result": {"echo": echoed}});
        let reply = WireFrame {
            session,
            generation: 0,
            lane: Lane::Tunnel,
            flags: FrameFlags::RELIABLE,
            sequence,
            acknowledgement: frame.sequence,
            stream: frame.stream,
            payload: serde_json::to_vec(&answer).expect("json"),
        };
        sequence += 1;
        let Ok(encoded) = reply.encode() else { break };
        if accepted.link.send(Bytes::from(encoded)).await.is_err() {
            break;
        }
    }
}

#[tokio::main]
async fn main() {
    let mut args = std::env::args().skip(1);
    let mut refuse = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--refuse" => refuse = args.next(),
            other => panic!("unknown argument {other}"),
        }
    }
    let identity = StaticIdentity::generate().expect("daemon identity");
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    println!("listening ws://{}", listener.local_addr().expect("address"));
    use std::io::Write as _;
    std::io::stdout().flush().expect("stdout");
    loop {
        let Ok((tcp, _)) = listener.accept().await else { continue };
        tokio::spawn(serve(tcp, identity.clone(), refuse.clone()));
    }
}
