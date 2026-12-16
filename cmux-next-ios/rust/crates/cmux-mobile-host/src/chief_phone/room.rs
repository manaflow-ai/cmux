//! The Mac's side of a call room (DESIGN section 3.3): a WebSocket to `<roomUrl>?ticket=<ticket>`
//! that carries the carrier's frames both ways, as text.

use anyhow::{Context, Result};
use futures_util::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

const SITE: &str = "cmux_mobile_host::chief_phone::room";

/// `room_url` with the ticket as its `ticket` query parameter.
pub fn join_url(room_url: &str, ticket: &str) -> String {
    let encoded: String = ticket
        .bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect();
    let joiner = if room_url.contains('?') { '&' } else { '?' };
    format!("{room_url}{joiner}ticket={encoded}")
}

type Socket = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn connect(room_url: &str, ticket: &str) -> Result<Socket> {
    cmux_mobile_link::install_crypto_provider();
    let (socket, _) = cmux_egress::ws::connect_async(join_url(room_url, ticket), SITE)
        .await
        .context("joining the call room")?;
    Ok(socket)
}

/// A joined room: the carrier's frames in, ours out. Dropping `out` (all its senders) closes the
/// socket; `incoming` ends when the room closes.
pub struct Joined {
    pub incoming: mpsc::Receiver<String>,
    pub out: mpsc::Sender<String>,
    /// Ends once the socket is closed both ways.
    pub done: tokio::task::JoinHandle<()>,
}

/// Joins the room and pumps its frames.
pub async fn join(room_url: &str, ticket: &str) -> Result<Joined> {
    let socket = connect(room_url, ticket).await?;
    let (mut sink, mut source) = socket.split();
    let (in_tx, incoming) = mpsc::channel::<String>(512);
    let (out, mut out_rx) = mpsc::channel::<String>(512);
    let done = tokio::spawn(async move {
        loop {
            tokio::select! {
                frame = source.next() => match frame {
                    Some(Ok(Message::Text(text))) => {
                        // The call ended: nobody reads any more.
                        if in_tx.send(text.as_str().to_owned()).await.is_err() {
                            break;
                        }
                    }
                    Some(Ok(Message::Ping(data))) => {
                        let _ = sink.send(Message::Pong(data)).await;
                    }
                    // The room closed: dropping `in_tx` tells the call.
                    Some(Ok(Message::Close(_)) | Err(_)) | None => break,
                    Some(Ok(_)) => {}
                },
                frame = out_rx.recv() => match frame {
                    Some(text) => {
                        if sink.send(Message::text(text)).await.is_err() {
                            break;
                        }
                    }
                    None => break,
                },
            }
        }
        drop(in_tx);
        let _ =
            sink.send(Message::Close(Some(CloseFrame { code: CloseCode::Normal, reason: "".into() }))).await;
        let _ = sink.close().await;
    });
    Ok(Joined { incoming, out, done })
}

/// The Mac is on another call: joins and leaves at once, before any audio, so the backend counts
/// the call as not answered and sends it to voicemail (the busy line).
pub async fn decline(room_url: &str, ticket: &str) -> Result<()> {
    let mut socket = connect(room_url, ticket).await?;
    socket
        .close(Some(CloseFrame { code: CloseCode::Library(4486), reason: "busy".into() }))
        .await
        .context("leaving the call room")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_ticket_rides_in_the_query() {
        assert_eq!(
            super::join_url("wss://h/v1/chief-phone/calls/c1/mac", "a b+c"),
            "wss://h/v1/chief-phone/calls/c1/mac?ticket=a%20b%2Bc"
        );
        assert_eq!(super::join_url("ws://h/mac?x=1", "t"), "ws://h/mac?x=1&ticket=t");
    }
}
