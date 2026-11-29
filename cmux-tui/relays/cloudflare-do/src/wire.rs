use cmux_remote_protocol::{ProtocolRange, RelayControl};
use worker::{Response, WebSocket, WebSocketIncomingMessage};

pub(crate) const MAX_CONTROL_MESSAGE_BYTES: usize = 4 * 1024;

pub(crate) fn decode_control(
    message: WebSocketIncomingMessage,
) -> Result<RelayControl, &'static str> {
    let WebSocketIncomingMessage::String(text) = message else {
        return Err("expected a text control message");
    };
    if text.len() > MAX_CONTROL_MESSAGE_BYTES {
        return Err("control message is too large");
    }
    serde_json::from_str(&text).map_err(|_| "control message is invalid")
}

pub(crate) fn send_control(socket: &WebSocket, message: &RelayControl) -> worker::Result<()> {
    let encoded = serde_json::to_string(message)?;
    if encoded.len() > MAX_CONTROL_MESSAGE_BYTES {
        return Err(worker::Error::RustError("outbound relay control message is too large".into()));
    }
    socket.send_with_str(encoded)
}

pub(crate) fn close(socket: &WebSocket, code: u16, reason: &str) {
    let _ = socket.close(Some(code), Some(reason));
}

/// Sends a non-retryable error and closes the socket with `close_code`.
pub(crate) fn fail(socket: &WebSocket, code: &str, message: &str, close_code: u16) {
    let _ = send_control(
        socket,
        &RelayControl::Error { code: code.into(), message: message.into(), retryable: false },
    );
    close(socket, close_code, message);
}

/// Sends a retryable capacity error and keeps the socket open.
pub(crate) fn capacity(socket: &WebSocket, code: &str, message: &str) {
    let _ = send_control(
        socket,
        &RelayControl::Error { code: code.into(), message: message.into(), retryable: true },
    );
}

/// Whether `protocol` is inside this relay's range (hq RFD 0224). A peer outside it gets the
/// typed `version.incompatible`, naming the side to update, and its socket is closed (policy).
pub(crate) fn admits_protocol(socket: &WebSocket, protocol: u8) -> bool {
    let Err(refusal) = ProtocolRange::ours().negotiate(ProtocolRange::exactly(protocol)) else {
        return true;
    };
    fail(socket, refusal.code(), &refusal.message("the peer", "the relay"), CLOSE_POLICY);
    false
}

/// The WebSocket close code for a peer that broke the relay's policy.
pub(crate) const CLOSE_POLICY: u16 = 1008;

pub(crate) fn websocket_upgrade(request: &worker::Request) -> worker::Result<bool> {
    Ok(request
        .headers()
        .get("Upgrade")?
        .is_some_and(|value| value.eq_ignore_ascii_case("websocket")))
}

pub(crate) fn upgrade_required() -> worker::Result<Response> {
    Response::error("WebSocket upgrade required", 426)
}

pub(crate) fn valid_opaque_identifier(value: &str, maximum: usize) -> bool {
    !value.is_empty()
        && value.len() <= maximum
        && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
}

pub(crate) fn valid_circuit_id(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

#[cfg(test)]
#[path = "wire_tests.rs"]
mod tests;
