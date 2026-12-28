//! Stdio and WebSocket framing for the cloud watch commands.

use crate::block_on::BlockOnErased as _;
use std::io::{Read as _, Write as _};
use std::time::Duration;

use futures_util::{SinkExt as _, StreamExt as _};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::client::Request;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;

use super::{cloud_pair_invite_watch, cloud_wire_watch};

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20); // timeout: cloud watch must yield when the peer never completes its handshake

pub(super) type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

pub(super) enum Kind {
    PairInvite,
    Wire,
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (_global, command_args) = super::parse_globals(args).ok()?;
    let [cloud, noun, rest @ ..] = command_args.as_slice() else { return None };
    if cloud != "cloud" {
        return None;
    }
    let (kind, unexpected_args, input_error) = match noun.as_str() {
        "pair-invite-watch" => (
            Kind::PairInvite,
            "cmux cloud pair-invite-watch takes the invite as JSON on stdin",
            "the invite could not be read",
        ),
        "wire-watch" => (
            Kind::Wire,
            "cmux cloud wire-watch takes its request as JSON on stdin",
            "the request could not be read",
        ),
        _ => return None,
    };
    let mut stdout = std::io::stdout().lock();
    let mut emit = |line: &Value| {
        let _ = writeln!(stdout, "{line}").and_then(|()| stdout.flush());
    };
    if !rest.is_empty() {
        emit(&closed(None, Some(unexpected_args)));
        return Some(1);
    }
    let mut input = Vec::new();
    if std::io::stdin().read_to_end(&mut input).is_err() {
        emit(&closed(None, Some(input_error)));
        return Some(1);
    }
    let _ = rustls::crypto::ring::default_provider().install_default();
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => {
            emit(&closed(None, Some(&error.to_string())));
            return Some(1);
        }
    };
    let last = runtime.block_on_erased(async {
        match kind {
            Kind::PairInvite => cloud_pair_invite_watch::watch(&input, &mut emit).await,
            Kind::Wire => cloud_wire_watch::watch(&input, &mut emit).await,
        }
    });
    emit(&last);
    Some(0)
}

/// The last line: why the socket closed.
pub(super) fn closed(code: Option<u16>, error: Option<&str>) -> Value {
    match error {
        Some(error) => json!({"closed": code, "error": error}),
        None => json!({"closed": code}),
    }
}

pub(super) async fn connect(mut request: Request, kind: Kind) -> Result<Socket, Value> {
    if let Err(error) = cmux_build_space::insert(request.headers_mut()) {
        return Err(closed(None, Some(&error.to_string())));
    }
    let config = |limit| {
        Some(WebSocketConfig::default().max_message_size(Some(limit)).max_frame_size(Some(limit)))
    };
    let connect = match kind {
        Kind::PairInvite => cmux_egress::ws::connect_async_with_config(
            request,
            config(64 << 10),
            false,
            "cmux_tui::cli::cloud_pair_invite_watch",
        ),
        Kind::Wire => cmux_egress::ws::connect_async_with_config(
            request,
            config(8 << 20),
            false,
            "cmux_tui::cli::cloud_wire_watch",
        ),
    };
    match tokio::time::timeout(HANDSHAKE_TIMEOUT, connect).await {
        Err(_) => Err(closed(None, Some("handshake timed out"))),
        Ok(Err(error)) => Err(closed(None, Some(&error.to_string()))),
        Ok(Ok((stream, _))) => Ok(stream),
    }
}

/// Skips non-object frames and returns a closing line when the stream ends.
pub(super) async fn next_frame(stream: &mut Socket) -> Result<Value, Value> {
    while let Some(message) = stream.next().await {
        let parsed = match message {
            Ok(Message::Text(text)) => serde_json::from_slice(text.as_str().as_bytes()),
            Ok(Message::Binary(bytes)) => serde_json::from_slice(&bytes),
            Ok(Message::Ping(_)) => {
                // Tungstenite queues the pong for a ping, then flush sends it.
                let _ = stream.flush().await;
                continue;
            }
            Ok(Message::Close(frame)) => {
                return Err(closed(frame.map(|f| u16::from(f.code)), None));
            }
            Ok(_) => continue,
            Err(error) => return Err(closed(None, Some(&error.to_string()))),
        };
        if let Ok(frame @ Value::Object(_)) = parsed {
            return Ok(frame);
        }
    }
    Err(closed(None, None))
}
