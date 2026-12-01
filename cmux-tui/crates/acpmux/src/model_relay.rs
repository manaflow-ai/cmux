//! The home machine's end of the model relay: one of a person's Cloud machines (their "home")
//! holds their own sign-in for a harness, and their other Cloud machines send that harness's
//! model calls through it, so the provider sees one account from one address. Leo, 2026-12-01:
//! "can't we do that for vms we host for the user?" and "each person with their sub logs into
//! their own assigned machine/account and it's only them who are allowed to send requests".
//!
//! Only Gemini is wired (Leo, 2026-12-01: "maybe we can only chagne it for gemini?"); Claude and
//! Codex keep their own paths (`agent_credentials.rs`, `claude_cloud_auth.rs`,
//! `codex_cloud_auth.rs`). [`Provider`] is the one place another harness would be added.
//!
//! The other machine's harness speaks plain HTTP/1.1 to a loopback forward there
//! (`model_relay_forward.rs`), base URL `http://127.0.0.1:PORT/<provider>`, and each connection is
//! one carrier stream to this machine (`hub_carrier_model_relay.rs`, which admits only the same
//! person's machines). [`serve`] reads one request from that stream, drops whatever credential
//! the caller sent (it holds none: the forward's key is a placeholder), adds the sign-in that
//! lives on this machine ([`credential`]), sends it to the provider this machine's own harness
//! would use (its `GOOGLE_GEMINI_BASE_URL`, else Google's), and writes the answer back as it
//! arrives, chunk by chunk, so a streamed turn stays streamed. One request per stream
//! (`Connection: close`): a stream on the kept circuit costs one round trip, and nothing here
//! holds a provider connection for a caller that went away.
//!
//! No credential value is ever logged, put in an error, or sent back to the caller.

use std::path::Path;
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// The placeholder key the forward's harness sends; never a credential of anyone's.
pub const PLACEHOLDER_KEY: &str = "cmux-home-machine-relay";

/// The most bytes of a request head read before it is refused.
const HEAD_MAX: usize = 64 * 1024;
/// The most bytes of a request body carried (a turn with attachments is a few MiB).
const BODY_MAX: usize = 64 * 1024 * 1024;
// timeout: a caller that opened a relay stream has this long to send its whole request
const REQUEST_WAIT: Duration = Duration::from_secs(120);
// timeout: the longest silence between two chunks of a provider's answer before the stream ends
const CHUNK_WAIT: Duration = Duration::from_secs(600);

/// A harness whose model calls a home machine relays.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Provider {
    Gemini,
}

impl Provider {
    /// The first path segment of the forward's base URL for this provider.
    pub fn segment(self) -> &'static str {
        match self {
            Provider::Gemini => "gemini",
        }
    }

    pub fn from_segment(segment: &str) -> Option<Self> {
        match segment {
            "gemini" => Some(Provider::Gemini),
            _ => None,
        }
    }

    /// The provider of harness family `family` (`config::derive_family`), when it is relayed.
    pub fn for_family(family: &str) -> Option<Self> {
        match family {
            "gemini" => Some(Provider::Gemini),
            _ => None,
        }
    }

    /// The env name the harness reads its base URL from.
    pub fn base_env(self) -> &'static str {
        match self {
            Provider::Gemini => "GOOGLE_GEMINI_BASE_URL",
        }
    }

    /// The env name the harness reads its key from.
    pub fn key_env(self) -> &'static str {
        match self {
            Provider::Gemini => "GEMINI_API_KEY",
        }
    }

    fn default_upstream(self) -> &'static str {
        match self {
            Provider::Gemini => "https://generativelanguage.googleapis.com",
        }
    }
}

/// Why a relayed call got no provider answer: an HTTP status, a reason code, a line for the
/// person. Never holds a credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub status: u16,
    pub reason: &'static str,
    pub message: String,
}

impl Failure {
    pub fn new(status: u16, reason: &'static str, message: impl Into<String>) -> Self {
        Self { status, reason, message: message.into() }
    }

    /// The whole HTTP/1.1 answer for this failure, in the error shape the harness prints
    /// (`error.message`), with the reason under `error.details`.
    pub fn response(&self) -> Vec<u8> {
        let body = serde_json::json!({
            "error": {
                "code": self.status,
                "message": self.message,
                "status": "UNAVAILABLE",
                "details": [{"reason": self.reason, "domain": "cmux.home-machine-relay"}],
            }
        })
        .to_string();
        format!(
            "HTTP/1.1 {} Relay\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\
             connection: close\r\n\r\n{}",
            self.status,
            body.len(),
            body
        )
        .into_bytes()
    }
}

/// One request a harness sent the forward.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    pub provider: Provider,
    pub method: String,
    /// The path and query after the provider segment, starting with `/`, with no `key=` pair.
    pub target: String,
    /// The headers kept for the provider: no hop-by-hop header and no credential.
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

/// Headers never passed on: hop-by-hop ones, the ones this end sets itself, and every header a
/// credential rides in (the caller's is a placeholder; the home machine's own goes in instead).
fn dropped_header(name: &str) -> bool {
    matches!(
        name,
        "host"
            | "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "proxy-connection"
            | "te"
            | "trailer"
            | "transfer-encoding"
            | "upgrade"
            | "content-length"
            | "expect"
            | "authorization"
            | "x-api-key"
            | "x-goog-api-key"
            | "cookie"
    )
}

/// `target` (`/gemini/v1beta/...?alt=sse&key=x`) as its provider and the provider's own path,
/// less any `key` query pair.
fn split_target(target: &str) -> Option<(Provider, String)> {
    let rest = target.strip_prefix('/')?;
    let (segment, rest) = match rest.split_once('/') {
        Some((segment, rest)) => (segment, rest),
        None => (rest.split('?').next().unwrap_or(rest), ""),
    };
    let provider = Provider::from_segment(segment)?;
    let (path, query) = match rest.split_once('?') {
        Some((path, query)) => (path, Some(query)),
        None => (rest, None),
    };
    let kept = query
        .map(|q| q.split('&').filter(|pair| !pair.is_empty() && !is_key_pair(pair)).collect::<Vec<_>>())
        .unwrap_or_default();
    let mut out = format!("/{path}");
    if !kept.is_empty() {
        out.push('?');
        out.push_str(&kept.join("&"));
    }
    Some((provider, out))
}

fn is_key_pair(pair: &str) -> bool {
    let name = pair.split('=').next().unwrap_or(pair);
    name.eq_ignore_ascii_case("key") || name.eq_ignore_ascii_case("access_token")
}

/// Read one HTTP/1.1 request from `io`: its head (at most [`HEAD_MAX`]) and a `Content-Length`
/// body (at most [`BODY_MAX`]).
pub async fn read_request<R: AsyncRead + Unpin>(io: &mut R) -> Result<Request, Failure> {
    let bad = |what: &str| Failure::new(400, "relay.bad_request", format!("the relay could not read the request: {what}"));
    let mut buf = Vec::with_capacity(8 * 1024);
    let head_end = loop {
        if let Some(at) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break at;
        }
        if buf.len() > HEAD_MAX {
            return Err(bad("its head is too long"));
        }
        let mut chunk = [0u8; 8 * 1024];
        let n = io.read(&mut chunk).await.map_err(|_| bad("the stream closed"))?;
        if n == 0 {
            return Err(bad("the stream closed before a request"));
        }
        buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
    };
    let mut body = buf.split_off(head_end + 4);
    let head = std::str::from_utf8(&buf).map_err(|_| bad("its head is not text"))?;
    let mut lines = head.split("\r\n");
    let mut first = lines.next().unwrap_or_default().split_whitespace();
    let (Some(method), Some(target)) = (first.next(), first.next()) else {
        return Err(bad("no request line"));
    };
    let (provider, target) = split_target(target).ok_or_else(|| {
        Failure::new(404, "relay.unknown_provider", "the home machine relays no such provider")
    })?;
    let mut headers = Vec::new();
    let mut length = 0usize;
    for line in lines {
        let Some((name, value)) = line.split_once(':') else { continue };
        let (name, value) = (name.trim().to_ascii_lowercase(), value.trim());
        if name == "content-length" {
            length = value.parse().map_err(|_| bad("its content-length is not a number"))?;
        }
        if name == "transfer-encoding" {
            return Err(Failure::new(411, "relay.length_required", "the relay needs a Content-Length body"));
        }
        if !dropped_header(&name) {
            headers.push((name, value.to_owned()));
        }
    }
    if length > BODY_MAX {
        return Err(Failure::new(413, "relay.too_large", "the request is larger than the relay carries"));
    }
    body.truncate(length);
    if body.len() < length {
        let have = body.len();
        body.resize(length, 0);
        let rest = body.get_mut(have..).unwrap_or_default();
        io.read_exact(rest).await.map_err(|_| bad("the stream closed inside the body"))?;
    }
    Ok(Request { provider, method: method.to_owned(), target, headers, body })
}

/// The sign-in a home machine adds to a relayed call: one header. Its value never leaves this
/// type except into that header ([`Credential::apply`]).
#[derive(Clone, PartialEq, Eq)]
pub struct Credential {
    header: &'static str,
    value: String,
    /// Where it was found, for a log line: a name, never a value.
    pub source: &'static str,
}

impl std::fmt::Debug for Credential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Credential").field("header", &self.header).field("source", &self.source).finish_non_exhaustive()
    }
}

impl Credential {
    fn apply(&self, request: reqwest::RequestBuilder) -> reqwest::RequestBuilder {
        request.header(self.header, &self.value)
    }
}

/// A key of the person's own: set, not a placeholder a guest sends, not a vault reference.
fn own_key(value: &str) -> bool {
    let v = value.trim();
    !v.is_empty()
        && v != PLACEHOLDER_KEY
        && v != crate::codex_cloud_auth::PLACEHOLDER_KEY
        && !v.starts_with("cmux-secret://")
}

/// `NAME`'s value in a dotenv `text` (`NAME=value`, optional `export`, optional quotes).
fn dotenv_value(text: &str, name: &str) -> Option<String> {
    text.lines().find_map(|line| {
        let line = line.trim();
        let line = line.strip_prefix("export ").unwrap_or(line);
        let (key, value) = line.split_once('=')?;
        (key.trim() == name).then(|| value.trim().trim_matches(|c| c == '"' || c == '\'').to_owned())
    })
}

/// The sign-in `provider`'s harness has on this machine, whose home folder is `home` and whose
/// daemon env is `var`: a key of the person's own (the env, then the harness's own dotenv), else
/// the harness's saved sign-in. A saved sign-in past its expiry is a [`Failure`] that says so.
pub async fn credential(
    provider: Provider,
    home: &Path,
    var: &(dyn Fn(&str) -> Option<String> + Send + Sync),
    now_ms: u64,
) -> Result<Credential, Failure> {
    match provider {
        Provider::Gemini => {
            if let Some(key) = var("GEMINI_API_KEY").filter(|k| own_key(k)) {
                return Ok(Credential { header: "x-goog-api-key", value: key.trim().to_owned(), source: "env" });
            }
            let dotenv = tokio::fs::read_to_string(home.join(".gemini/.env")).await.unwrap_or_default();
            if let Some(key) = dotenv_value(&dotenv, "GEMINI_API_KEY").filter(|k| own_key(k)) {
                return Ok(Credential { header: "x-goog-api-key", value: key, source: "dotenv" });
            }
            let saved = tokio::fs::read(home.join(".gemini/oauth_creds.json")).await.ok();
            let saved: Option<serde_json::Value> = saved.and_then(|bytes| serde_json::from_slice(&bytes).ok());
            let token = saved
                .as_ref()
                .and_then(|v| v.get("access_token"))
                .and_then(serde_json::Value::as_str)
                .filter(|t| !t.trim().is_empty());
            let Some(token) = token else {
                return Err(Failure::new(
                    401,
                    "relay.home_not_signed_in",
                    "your home machine has no Gemini sign-in: sign Gemini in there, or add a Gemini API key on this machine",
                ));
            };
            let expiry = saved.as_ref().and_then(|v| v.get("expiry_date")).and_then(serde_json::Value::as_u64);
            if expiry.is_some_and(|at| at <= now_ms) {
                return Err(Failure::new(
                    401,
                    "relay.home_sign_in_expired",
                    "your home machine's Gemini sign-in has expired: open Gemini there once to renew it",
                ));
            }
            Ok(Credential { header: "authorization", value: format!("Bearer {}", token.trim()), source: "sign-in" })
        }
    }
}

/// The provider origin this machine's own harness would call: its base-URL env when that is an
/// http(s) URL, else the provider's public API.
pub fn upstream(provider: Provider, var: &(dyn Fn(&str) -> Option<String> + Send + Sync)) -> String {
    var(provider.base_env())
        .map(|v| v.trim().trim_end_matches('/').to_owned())
        .filter(|v| v.starts_with("https://") || v.starts_with("http://"))
        .unwrap_or_else(|| provider.default_upstream().to_owned())
}

/// What one relayed call did, for the log: never a credential, a path or a body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub provider: Option<Provider>,
    pub status: u16,
    pub reason: Option<&'static str>,
    pub bytes: u64,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// Serve one relayed call on `io`: read it, make it as this machine (`home`, `var`) with
/// `client`, and write the provider's answer back as it arrives.
pub async fn serve<S>(
    mut io: S,
    home: &Path,
    var: &(dyn Fn(&str) -> Option<String> + Send + Sync),
    client: &reqwest::Client,
) -> Outcome
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut provider = None;
    let answered = async {
        let request = tokio::time::timeout(REQUEST_WAIT, read_request(&mut io))
            .await
            .map_err(|_| Failure::new(408, "relay.request_timeout", "the request did not arrive in time"))??;
        provider = Some(request.provider);
        let credential = credential(request.provider, home, var, now_ms()).await?;
        let method = reqwest::Method::from_bytes(request.method.as_bytes())
            .map_err(|_| Failure::new(400, "relay.bad_request", "the relay does not know that method"))?;
        let url = format!("{}{}", upstream(request.provider, var), request.target);
        let mut call = client.request(method, url);
        for (name, value) in &request.headers {
            call = call.header(name.as_str(), value.as_str());
        }
        let call = credential.apply(call).body(request.body);
        // `without_url`: an error never carries the call's URL into a message.
        call.send().await.map_err(|e| {
            let e = e.without_url();
            Failure::new(502, "relay.provider_unreachable", format!("your home machine could not reach the provider: {e}"))
        })
    }
    .await;
    let mut response = match answered {
        Ok(response) => response,
        Err(failure) => {
            let _ = io.write_all(&failure.response()).await;
            let _ = io.shutdown().await;
            return Outcome { provider, status: failure.status, reason: Some(failure.reason), bytes: 0 };
        }
    };
    let status = response.status().as_u16();
    let mut head = format!("HTTP/1.1 {status} Relayed\r\n");
    for (name, value) in response.headers() {
        let name = name.as_str();
        if matches!(name, "connection" | "keep-alive" | "transfer-encoding" | "content-length" | "set-cookie" | "upgrade" | "trailer") {
            continue;
        }
        let Ok(value) = value.to_str() else { continue };
        head.push_str(&format!("{name}: {value}\r\n"));
    }
    head.push_str("transfer-encoding: chunked\r\nconnection: close\r\n\r\n");
    let mut bytes = 0u64;
    let carried = async {
        io.write_all(head.as_bytes()).await?;
        io.flush().await?;
        loop {
            let chunk = match tokio::time::timeout(CHUNK_WAIT, response.chunk()).await {
                Ok(Ok(Some(chunk))) => chunk,
                Ok(Ok(None)) => break,
                // The provider's answer broke off: end the stream without a final chunk, so
                // the harness sees a cut answer, never a short one that looks whole.
                Ok(Err(_)) | Err(_) => return Err(std::io::Error::other("the provider's answer ended early")),
            };
            if chunk.is_empty() {
                continue;
            }
            bytes += chunk.len() as u64;
            io.write_all(format!("{:x}\r\n", chunk.len()).as_bytes()).await?;
            io.write_all(&chunk).await?;
            io.write_all(b"\r\n").await?;
            io.flush().await?;
        }
        io.write_all(b"0\r\n\r\n").await?;
        io.flush().await
    }
    .await;
    let _ = io.shutdown().await;
    Outcome { provider, status, reason: carried.is_err().then_some("relay.cut"), bytes }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "model_relay_tests.rs"]
mod tests;
