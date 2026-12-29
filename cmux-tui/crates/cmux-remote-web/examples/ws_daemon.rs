//! A WebSocket front on the real daemon, for the browser test (browser/run.mjs): each binary
//! WebSocket message is one link message into `RemoteDaemon::accept`, so the wasm client in a real
//! Chromium completes the native handshake, link-ready and frames. The two services are the echoes of
//! `tests/support`.
//!
//!     cargo run -p cmux-remote-web --example ws_daemon -- [--refuse REASON]
//!
//! prints `listening ws://127.0.0.1:PORT/?key=HEX` once (the daemon's Noise public key), then serves
//! until killed.
#![cfg(not(target_arch = "wasm32"))]

#[path = "../tests/support/mod.rs"]
mod support;

use std::sync::Arc;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::crypto::NetworkPeer;
use cmux_remote::daemon::{InboundLink, RemoteDaemon};
use cmux_remote::link::{FrameLink, LinkError};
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

async fn serve(tcp: TcpStream, daemon: Arc<RemoteDaemon>) {
    let Ok(ws) = tokio_tungstenite::accept_async(tcp).await else { return };
    let (sink, stream) = ws.split();
    let link = WsLink { sink: Mutex::new(sink), stream: Mutex::new(stream) };
    if let Err(error) =
        daemon.accept(InboundLink::network(Box::new(link), NetworkPeer::Relay)).await
    {
        eprintln!("refused: {error}");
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
    let mut daemon = support::daemon(refuse);
    let key = daemon.key.iter().map(|byte| format!("{byte:02x}")).collect::<String>();
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    println!("listening ws://{}/?key={key}", listener.local_addr().expect("address"));
    use std::io::Write as _;
    std::io::stdout().flush().expect("stdout");
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let Ok((tcp, _)) = accepted else { continue };
                tokio::spawn(serve(tcp, daemon.daemon.clone()));
            }
            Some(client) = daemon.accepted.recv() => {
                tokio::spawn(support::serve(client));
            }
        }
    }
}
