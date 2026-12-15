//! `cmux cloud pair-invite-watch`: the watch socket of one "Pair Another
//! Machine…" invite (`GET /v1/pair/invite/wait?invite=CODE`, subprotocols
//! `cmux.pair-invite.v1, watch.<secret>`), for the app's invite card. The app
//! runs this with the invite on stdin (the watch secret never goes in argv):
//!
//! ```json
//! {"api": "https://api.cmux.dev", "invite": "7KQ4MX2D9P", "secret": "…"}
//! ```
//!
//! Each frame the Worker pushes comes out as one JSON line, as it was sent;
//! the last line says why the socket closed: `{"closed": 4408}` (the close
//! code), or `{"closed": null}` when it closed with none, failed or never
//! opened (`"error"` says why). The socket pushes every change; nothing polls.
//! The build space header is `cmux-build-space`'s, as on every Rust cloud call:
//! a misconfigured dev build opens no socket.

use serde_json::Value;
use tokio_tungstenite::tungstenite::client::IntoClientRequest as _;
use tokio_tungstenite::tungstenite::http::HeaderValue;

use super::cloud_client_session::secure_origin;
use super::cloud_watch::{self, closed};

/// The invite socket's protocol.
pub(crate) const SUBPROTOCOL: &str = "cmux.pair-invite.v1";

/// One watch request from stdin.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Watch {
    /// `wss://…/v1/pair/invite/wait?invite=CODE` (`ws://` for a local http API).
    pub url: String,
    pub secret: String,
}

/// Reads `{api, invite, secret}`: a https (or loopback http) bare origin, a
/// letters-and-digits invite code and a non-empty secret that fits a header.
pub(crate) fn parse(input: &[u8]) -> Result<Watch, String> {
    let request: Value =
        serde_json::from_slice(input).map_err(|_| "the invite is not a JSON object".to_owned())?;
    let field = |name: &str| request.get(name).and_then(Value::as_str).map(str::trim).unwrap_or("");
    let origin = secure_origin(field("api"))?;
    let invite = field("invite");
    if invite.is_empty() || !invite.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err("the invite code is not letters and digits".into());
    }
    let secret = field("secret");
    if secret.is_empty() || !secret.bytes().all(|b| b.is_ascii_graphic() && b != b',') {
        return Err("the watch secret is empty or not a protocol token".into());
    }
    let socket = match origin.split_once("://") {
        Some(("http", host)) => format!("ws://{host}"),
        Some((_, host)) => format!("wss://{host}"),
        None => return Err("the cmux API is not a URL".into()),
    };
    Ok(Watch {
        url: format!("{socket}/v1/pair/invite/wait?invite={invite}"),
        secret: secret.to_owned(),
    })
}

/// Runs the watch until the socket closes: each frame to `emit`, then the
/// closing line (returned).
pub(crate) async fn watch(input: &[u8], emit: &mut impl FnMut(&Value)) -> Value {
    let watch = match parse(input) {
        Ok(watch) => watch,
        Err(error) => return closed(None, Some(&error)),
    };
    let mut request = match watch.url.as_str().into_client_request() {
        Ok(request) => request,
        Err(error) => return closed(None, Some(&error.to_string())),
    };
    let headers = request.headers_mut();
    let Ok(mut protocols) =
        HeaderValue::from_str(&format!("{SUBPROTOCOL}, watch.{}", watch.secret))
    else {
        return closed(None, Some("the watch secret is not a header value"));
    };
    protocols.set_sensitive(true);
    headers.insert("sec-websocket-protocol", protocols);
    let mut stream = match cloud_watch::connect(request, cloud_watch::Kind::PairInvite).await {
        Ok(stream) => stream,
        Err(last) => return last,
    };
    loop {
        match cloud_watch::next_frame(&mut stream).await {
            Ok(frame) => emit(&frame),
            Err(last) => return last,
        }
    }
}

#[cfg(test)]
#[path = "cloud_pair_invite_watch_tests.rs"]
mod tests;
