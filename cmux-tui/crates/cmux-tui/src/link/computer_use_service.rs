//! [`cmux_link::dial::Service::ComputerUse`] on the receiving link: Computer Use calls the
//! owner's other machine runs here (`computer_use_bridge/relay.rs` says what a call may do).
//! The owner check is `owner_services.rs`'s; then one JSON request line in, one answer line
//! out, in order, until the stream ends or stays quiet for [`IDLE`].

use std::path::Path;
use std::time::Duration;

use cmux_link::dial::OwnerServiceAnswer;
use cmux_link::owner_session::OwnerSession;
use cmux_link::stamp::LinkPeer;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt as _, BufReader};

use super::inbound::InboundRefused;
use super::owner_services::{answer, authorize};
use crate::computer_use_bridge::relay;

/// How long the stream may wait for its next request.
const IDLE: Duration = Duration::from_secs(60);

pub(super) async fn serve_computer_use<S>(
    mut stream: S,
    peer: &LinkPeer,
    owner: Option<&OwnerSession>,
    session_socket: Option<&Path>,
) -> Result<(), InboundRefused>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    authorize(&mut stream, peer, owner).await?;
    if !answer(&mut stream, &OwnerServiceAnswer::ok()).await {
        return Ok(());
    }
    let mut reader = BufReader::new(stream);
    while let Some(request) = relay::read_request(&mut reader, IDLE).await {
        let id = request.get("id").cloned().unwrap_or(Value::Null);
        let params = request.get("params").cloned().unwrap_or(Value::Null);
        let machine = peer.install.clone();
        let socket = session_socket.map(Path::to_path_buf);
        let ran = match request.get("method").and_then(Value::as_str) {
            Some(relay::CALL) => tokio::task::spawn_blocking(move || {
                relay::run_for(&params, &machine, socket.as_deref())
            })
            .await
            .unwrap_or_else(|e| Err(("internal".to_owned(), format!("the call stopped: {e}")))),
            Some(relay::STATE) => {
                tokio::task::spawn_blocking(move || Ok(relay::state_here(socket.as_deref())))
                    .await
                    .unwrap_or_else(|e| Err(("internal".to_owned(), format!("{e}"))))
            }
            _ => Err(("unknown_method".to_owned(), "no such Computer Use method".to_owned())),
        };
        let reply = match ran {
            Ok(result) => json!({"id": id, "result": result}),
            Err((code, message)) => json!({"id": id, "error": {"code": code, "message": message}}),
        };
        let mut line = reply.to_string();
        line.push('\n');
        let writer = reader.get_mut();
        if writer.write_all(line.as_bytes()).await.is_err() || writer.flush().await.is_err() {
            break;
        }
    }
    Ok(())
}
