//! HTTPS begin and one deadline-bound pushed wait; no credential in a URL.

use std::io::Read;
use std::time::Duration;

use cmux_server_core::pairing::enrollment::{
    Begun, MAX_CLOCK_SKEW_MS, MAX_FRAME_BYTES, MAX_WAIT_MS, Waited, read_frame,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest};

use crate::error::{Error, Result};

pub struct Network {
    http: reqwest::blocking::Client,
    client_version: String,
    /// This build's space: a dev build's joining machine pairs in its own space (its own
    /// PairingDO), never in nightly's.
    space: Option<cmux_build_space::BuildSpace>,
}

impl Network {
    pub fn new() -> Result<Self> {
        Self::with_client_version(cmux_server_core::manifest::CMUX_VERSION)
    }

    pub fn with_client_version(version: &str) -> Result<Self> {
        Self::in_space(version, cmux_build_space::process().map(|space| space.cloned()))
    }

    /// [`Self::with_client_version`] in `space`; an unusable space pairs nothing.
    pub fn in_space(version: &str, space: cmux_build_space::Resolved) -> Result<Self> {
        let space = space.map_err(|error| Error::rejected(error.to_string()))?;
        version.parse::<reqwest::header::HeaderValue>().map_err(|_| invalid())?;
        let _ = rustls::crypto::ring::default_provider().install_default();
        let http = cmux_egress::blocking_client_builder("cmux_server::pairing::network")
            .https_only(true)
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(20))
            .user_agent(concat!("cmux-server/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|_| unavailable())?;
        Ok(Self { http, client_version: version.into(), space })
    }

    /// A request to the selected backend, with this build's space.
    fn backend(&self, method: reqwest::Method, url: String) -> reqwest::blocking::RequestBuilder {
        self.http.request(method, url).headers(cmux_build_space::headers_for(self.space.as_ref()))
    }

    fn json(&self, request: reqwest::blocking::RequestBuilder) -> Result<Value> {
        self.json_refusing(request, |_, _| "server.pair.api_refused")
    }

    /// [`Self::json`], naming each 4xx refusal from its status and (bounded) JSON body: the begin
    /// route's invite answers, the challenge route's unknown-or-revoked answer.
    fn json_refusing(
        &self,
        request: reqwest::blocking::RequestBuilder,
        refusal: impl Fn(reqwest::StatusCode, Option<&Value>) -> &'static str,
    ) -> Result<Value> {
        let response = request
            .send()
            .map_err(|error| if error.is_connect() { unsent() } else { unavailable() })?;
        if !response.status().is_success() {
            return Err(if response.status().is_client_error() {
                let status = response.status();
                let mut bytes = Vec::new();
                let body = match response
                    .take((MAX_FRAME_BYTES as u64).saturating_add(1))
                    .read_to_end(&mut bytes)
                {
                    Ok(_) if bytes.len() <= MAX_FRAME_BYTES => {
                        serde_json::from_slice::<Value>(&bytes).ok()
                    }
                    _ => None,
                };
                Error::rejected(refusal(status, body.as_ref()))
            } else if response.status() == reqwest::StatusCode::SERVICE_UNAVAILABLE {
                // The begin route's 503 means no free code: nothing was issued.
                unsent()
            } else {
                unavailable()
            });
        }
        let mut bytes = Vec::new();
        response
            .take((MAX_FRAME_BYTES as u64).saturating_add(1))
            .read_to_end(&mut bytes)
            .map_err(|_| unavailable())?;
        if bytes.len() > MAX_FRAME_BYTES {
            return Err(invalid());
        }
        serde_json::from_slice(&bytes).map_err(|_| invalid())
    }
}

fn unavailable() -> Error {
    Error::unreachable("server.pair.unreachable")
}
/// The request never reached the API, or the API issued nothing: a begin can be retried at once.
pub(super) fn unsent() -> Error {
    Error::unreachable(UNSENT)
}
pub(super) const UNSENT: &str = "server.pair.unsent";
fn invalid() -> Error {
    Error::verification("server.pair.invalid_frame")
}

impl super::Transport for Network {
    fn machine_join(
        &self,
        join: &cmux_server_core::pairing::enrollment::MachineJoin,
        api: &str,
        name: &str,
    ) -> Value {
        super::machine_join::redeem(join, api, name)
    }
    fn backend_post(
        &self,
        api: &str,
        path: &str,
        body: &Value,
        bearer: Option<&str>,
    ) -> Result<Value> {
        let mut request = self
            .backend(reqwest::Method::POST, format!("{api}{path}"))
            .header("x-cmux-client-version", &self.client_version)
            .json(body);
        if let Some(token) = bearer {
            request = request.bearer_auth(token);
        }
        if path == "/v1/auth/challenge" {
            return self.json_refusing(request, challenge_refusal);
        }
        self.json(request)
    }
    fn native_post(&self, origin: &str, path: &str, body: &Value) -> Result<Option<Value>> {
        let response = self
            .http
            .post(format!("{origin}{path}"))
            .json(body)
            .send()
            .map_err(|_| unavailable())?;
        if response.status() == reqwest::StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if !response.status().is_success() {
            return Err(if response.status().is_client_error() {
                Error::rejected("server.pair.network_refused")
            } else {
                unavailable()
            });
        }
        // Policy may contain the full bounded peer map. Enrollment frames keep
        // their smaller independent limit; no account header is attached here.
        let mut bytes = Vec::new();
        response.take(65_537).read_to_end(&mut bytes).map_err(|_| unavailable())?;
        if bytes.len() > 65_536 {
            return Err(invalid());
        }
        serde_json::from_slice(&bytes).map(Some).map_err(|_| invalid())
    }
    fn health(&self, api: &str) -> Result<Value> {
        self.json(self.backend(reqwest::Method::GET, format!("{api}/v1/health")))
    }

    fn begin(&self, api: &str, body: &Value) -> Result<Value> {
        let request =
            self.backend(reqwest::Method::POST, format!("{api}/v1/pair/begin")).json(body);
        if body.get("invite").is_none() {
            return self.json(request);
        }
        self.json_refusing(request, |status, _| invite_refusal(status))
    }

    fn wait(&self, api: &str, begun: &Begun) -> Result<Waited> {
        let left = wait_budget(begun.expires_at, crate::host::now_ms());
        if left == 0 {
            return Ok(Waited::Expired);
        }
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| unavailable())?;
        let result =
            runtime.block_on(wait(api, begun, self.space.as_ref(), Duration::from_millis(left)));
        runtime.shutdown_timeout(Duration::from_secs(1));
        result
    }
}

/// How long to wait for a code expiring at `expires_at` (the backend's clock): until the backend
/// must have expired it too, so a code is never given up while someone can still approve it.
/// The backend normally ends the wait itself (close 4408) when the code expires.
fn wait_budget(expires_at: u64, now_ms: u64) -> u64 {
    expires_at
        .saturating_add(MAX_CLOCK_SKEW_MS)
        .saturating_sub(now_ms)
        .min(MAX_WAIT_MS + MAX_CLOCK_SKEW_MS)
}

async fn wait(
    api: &str,
    begun: &Begun,
    space: Option<&cmux_build_space::BuildSpace>,
    remaining: Duration,
) -> Result<Waited> {
    let request = request(api, begun, space)?;
    let config = socket_config();
    let deadline = tokio::time::Instant::now().checked_add(remaining).ok_or_else(unavailable)?;
    let (socket, response) = match tokio::time::timeout_at(
        deadline,
        cmux_egress::ws::connect_async_with_config(
            request,
            Some(config),
            false,
            "cmux_server::pairing::network",
        ),
    )
    .await
    {
        Ok(Ok(value)) => value,
        Ok(Err(error)) => return handshake_refused(error),
        Err(_) => return Ok(Waited::Expired),
    };
    if response.headers().get("Sec-WebSocket-Protocol").and_then(|v| v.to_str().ok())
        != Some("cmux.pair.v1")
    {
        return Err(invalid());
    }
    read_wait(socket, deadline).await
}

/// A failed wait upgrade. The backend deletes a code when it expires and answers its upgrade 404;
/// the code and collect secret are ours and well formed, so a 404 only means the code is gone.
/// That ends the attempt like close 4408, including inside the clock-skew window, where a rerun
/// would otherwise report the API unreachable until the window closed.
fn handshake_refused(error: tokio_tungstenite::tungstenite::Error) -> Result<Waited> {
    match error {
        tokio_tungstenite::tungstenite::Error::Http(response)
            if response.status() == tokio_tungstenite::tungstenite::http::StatusCode::NOT_FOUND =>
        {
            Ok(Waited::Expired)
        }
        _ => Err(unavailable()),
    }
}

fn request(
    api: &str,
    begun: &Begun,
    space: Option<&cmux_build_space::BuildSpace>,
) -> Result<tokio_tungstenite::tungstenite::handshake::client::Request> {
    let mut url = url::Url::parse(api).map_err(|_| invalid())?;
    url.set_scheme("wss").map_err(|_| invalid())?;
    url.set_path("/v1/pair/wait");
    url.query_pairs_mut().append_pair("code", begun.code.as_str());
    let mut request = url.as_str().into_client_request().map_err(|_| invalid())?;
    let mut protocol: tokio_tungstenite::tungstenite::http::HeaderValue =
        format!("cmux.pair.v1, collect.{}", begun.collect_secret())
            .parse()
            .map_err(|_| invalid())?;
    protocol.set_sensitive(true);
    request.headers_mut().insert("Sec-WebSocket-Protocol", protocol);
    cmux_build_space::insert_space(request.headers_mut(), space);
    Ok(request)
}

fn socket_config() -> tokio_tungstenite::tungstenite::protocol::WebSocketConfig {
    tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
        .max_message_size(Some(MAX_FRAME_BYTES))
        .max_frame_size(Some(MAX_FRAME_BYTES))
}

async fn read_wait<S>(
    mut socket: tokio_tungstenite::WebSocketStream<S>,
    deadline: tokio::time::Instant,
) -> Result<Waited>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    loop {
        let message = match tokio::time::timeout_at(deadline, socket.next()).await {
            Ok(Some(Ok(message))) => message,
            Ok(_) => return Err(unavailable()),
            Err(_) => return Ok(Waited::Expired),
        };
        match message {
            Message::Text(text) => {
                if let Some(done) = read_frame(&text).map_err(|_| invalid())? {
                    return Ok(done);
                }
            }
            Message::Close(Some(frame)) if u16::from(frame.code) == 4403 => {
                return Ok(Waited::Refused);
            }
            Message::Close(Some(frame)) if u16::from(frame.code) == 4408 => {
                return Ok(Waited::Expired);
            }
            Message::Close(_) => return Err(unavailable()),
            Message::Ping(bytes) => {
                if tokio::time::timeout_at(deadline, socket.send(Message::Pong(bytes)))
                    .await
                    .map_err(|_| unavailable())?
                    .is_err()
                {
                    return Err(unavailable());
                }
            }
            Message::Pong(_) => {}
            _ => return Err(invalid()),
        }
    }
}

#[cfg(test)]
#[path = "network_tests.rs"]
mod tests;

/// The begin route's answers to an invite: 404 unknown or expired, 409 used
/// or voided; any other 4xx stays the generic refusal.
pub(super) fn invite_refusal(status: reqwest::StatusCode) -> &'static str {
    match status {
        reqwest::StatusCode::NOT_FOUND => super::invite::UNKNOWN,
        reqwest::StatusCode::CONFLICT => super::invite::USED,
        _ => "server.pair.api_refused",
    }
}

/// The challenge route's one answer for an unknown or revoked install (user-do.ts `challenge`):
/// 403 `auth.forbidden` "challenge refused". Every other 4xx (a failed lookup, validation, a rate
/// limit, a policy gate) says nothing about the install and stays the generic refusal.
pub(super) fn challenge_refusal(status: reqwest::StatusCode, body: Option<&Value>) -> &'static str {
    let field = |name: &str| body.and_then(|b| b.get(name)).and_then(Value::as_str);
    if status == reqwest::StatusCode::FORBIDDEN
        && field("code") == Some("auth.forbidden")
        && field("message") == Some("challenge refused")
    {
        super::unpair::CHALLENGE_REFUSED
    } else {
        "server.pair.api_refused"
    }
}
