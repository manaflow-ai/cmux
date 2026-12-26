//! The mesh hub over HTTPS (cmux-platform `/v1/mesh`, `openapi.json` 1.3.0), and its config.
//!
//! `meshRelay` in config.json turns the relay on: `{"url": "https://...", "tokenCommand":
//! [...]}`. Unset (the default), the daemon starts no relay and a send to a name nobody here
//! resolves is refused as before. Read at daemon start; a change takes a restart.
//!
//! The hub takes a `Bearer` cmux access token of a team install (a paired daemon or device
//! install). acpmux mints none itself: `tokenCommand` is the program that does (the install's own
//! challenge and token flow), run with no arguments of ours and stdin closed. It prints the token
//! on stdout, bare or as `{"access_token", "expires_at"}` (ms). The token lives only in this
//! process's memory: never on disk, in a log, in argv or in the environment. It is used until a
//! minute before `expires_at` or until the hub answers 401, then the command runs again.

use crate::mesh::{
    Ack, Capacity, Heartbeat, HeartbeatReply, HubError, InMessage, Listen, Listens, MeshHub,
    OutMessage, Receipt, TeamPage,
};
use futures::future::BoxFuture;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use zeroize::Zeroizing;

pub use crate::mesh_relay_config::{MeshControlFrom, MeshRelayConfig};

/// Whether config.json names a hub, read on its own (a send loads no profiles): a waiting send to
/// a name nobody here resolves then asks the daemon's outbox, which posts it to the hub.
pub fn configured() -> bool {
    let path = crate::config::Config::path();
    let text = std::fs::read_to_string(path).unwrap_or_default();
    serde_json::from_str::<Value>(&text)
        .ok()
        .and_then(|v| v.get("meshRelay").cloned())
        .is_some_and(|v| !v.is_null())
}

/// The longest wait for the token command.
const TOKEN_COMMAND_WAIT: Duration = Duration::from_secs(30);
/// The most the token command may print; past it, it is stopped and its output dropped.
const MAX_TOKEN_OUTPUT: usize = 64 << 10;
/// The largest hub answer read.
const MAX_ANSWER_BYTES: usize = 4 << 20;

/// A token and when it expires (ms since the epoch; 0: unknown, used until a 401). One copy in
/// memory: callers share it (`Arc`), never clone the text.
type Token = (Arc<Zeroizing<String>>, u64);

/// The token on the command's stdout: bare, or `{"access_token"|"accessToken", "expires_at"|...}`.
fn parse_token(stdout: &str) -> Result<Token, String> {
    /// Read straight into its fields: the token is allocated once and moved, never copied, and
    /// any other field is skipped unread.
    #[derive(Deserialize)]
    struct Minted {
        #[serde(default, alias = "accessToken")]
        access_token: Option<String>,
        #[serde(default, alias = "expiresAt")]
        expires_at: Option<u64>,
    }
    let text = stdout.trim();
    let (token, expires) = if text.starts_with('{') {
        let minted: Minted =
            serde_json::from_str(text).map_err(|_| "the token command printed no token")?;
        (Zeroizing::new(minted.access_token.unwrap_or_default()), minted.expires_at.unwrap_or(0))
    } else {
        (Zeroizing::new(text.to_owned()), 0)
    };
    let token = Arc::new(token);
    if token.is_empty() || token.len() > 16_384 || !token.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("the token command printed no token".into());
    }
    Ok((token, expires))
}

/// A hub client whose pooled keep-alive connections close for a VM pause (`pause_quiet.rs`):
/// the hub closing an idle pooled connection, or answering one, from the far end mid-pause woke
/// the paused VM (cmuxterm-hq run 46233666118). The next call after the resume opens a new one.
pub(crate) struct QuietClient {
    make: Box<dyn Fn() -> Result<reqwest::Client, String> + Send + Sync>,
    now: std::sync::RwLock<reqwest::Client>,
}

impl QuietClient {
    fn new(
        make: impl Fn() -> Result<reqwest::Client, String> + Send + Sync + 'static,
    ) -> Result<Arc<Self>, String> {
        let client = Arc::new(Self { now: std::sync::RwLock::new(make()?), make: Box::new(make) });
        let weak: std::sync::Weak<dyn crate::pause_quiet::Quiets> = Arc::downgrade(&client) as _;
        crate::pause_quiet::register(weak);
        Ok(client)
    }

    fn now(&self) -> reqwest::Client {
        self.now.read().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }
}

impl crate::pause_quiet::Quiets for QuietClient {
    /// A fresh pool in place of the old one: the old pool's idle connections close once the
    /// calls still holding it end (the quiet loops drop theirs at once).
    fn quiet(&self) {
        if let Ok(fresh) = (self.make)() {
            *self.now.write().unwrap_or_else(std::sync::PoisonError::into_inner) = fresh;
        }
    }
}

pub struct HttpHub {
    origin: String,
    command: Vec<String>,
    credential: Option<String>,
    /// The hub's connections: closed for a VM pause (`pause_quiet.rs`), opened again on the next call.
    http: Arc<QuietClient>,
    token: tokio::sync::Mutex<Option<Token>>,
    /// A browser's own enrolled device credential (`server/web_device.rs`): the one token this
    /// client ever sends. It is never refreshed, and no command runs.
    device: bool,
    /// The hub answered 401 to the device credential, and no later call is sent: [`REVOKED`]
    /// (`machine.revoked`: revoked, or a `cmm_` credential it does not know) or [`UNAUTHORIZED`]
    /// (`mesh.unauthorized`: no credential of the hub's at all). 0 while it takes it.
    refused: std::sync::atomic::AtomicU8,
}

const REVOKED: u8 = 1;
const UNAUTHORIZED: u8 = 2;

/// The hub's calls a browser's device never makes: it registers nothing (no heartbeat, so no
/// session rows and no carrier slot) and takes no inbox (cmux-platform refuses each for a web
/// caller with 403 `mesh.forbidden`). Refused here before any request.
fn not_for_a_device() -> HubError {
    let mut error = HubError::refused("a web device only reads and prompts through the hub");
    error.code = Some("mesh.forbidden".into());
    error
}

impl HttpHub {
    /// A client that sends only `credential`, a browser's own enrolled device credential, to the
    /// hub at `origin` (a [`MeshRelayConfig::origin`]). It never runs a token command and never
    /// reads this machine's join credential. After the hub refuses the credential (401) it sends
    /// nothing more ([`HttpHub::refused`]).
    pub fn with_credential(origin: String, credential: Zeroizing<String>) -> Result<Self, String> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let http = QuietClient::new(|| {
            crate::happy_dial::http_client()
                .redirect(reqwest::redirect::Policy::none())
                .user_agent(concat!("acpmux/", env!("CARGO_PKG_VERSION")))
                .build()
                .map_err(|e| e.to_string())
        })?;
        Ok(Self {
            origin,
            command: Vec::new(),
            credential: None,
            http,
            token: tokio::sync::Mutex::new(Some((Arc::new(credential), 0))),
            device: true,
            refused: Default::default(),
        })
    }

    pub(crate) async fn browser_identity(&self, hub_origin: &str) -> Result<Value, HubError> {
        if !self.device || self.origin != hub_origin {
            return Err(HubError::refused("browser credential belongs to a different authority"));
        }
        self.call(reqwest::Method::GET, "/v1/machines/credentials/self", None, CALL_WAIT).await
    }

    /// A bound web device's challenge (RFD 0083, "Known gap: the device credential is a bearer";
    /// cmux-platform `POST /v1/machines/credentials/self/challenge`): a single-use nonce for the
    /// browser's key to sign, asked with the device's own credential. That credential reads
    /// nothing else on a hub that bound it.
    pub(crate) async fn device_challenge(&self) -> Result<Value, HubError> {
        if !self.device {
            return Err(HubError::refused("only a web device proves a key"));
        }
        self.call(
            reqwest::Method::POST,
            "/v1/machines/credentials/self/challenge",
            Some(&json!({})),
            CALL_WAIT,
        )
        .await
    }

    /// Trades the browser's signature of the challenge for a session credential
    /// (`POST /v1/machines/credentials/self/session`): `{credential, machineId, binding,
    /// expiresAt}`. The nonce is spent whatever the hub answers.
    pub(crate) async fn device_session(
        &self,
        nonce: &str,
        binding: &str,
        signature: &str,
    ) -> Result<Value, HubError> {
        if !self.device {
            return Err(HubError::refused("only a web device proves a key"));
        }
        let body = json!({"nonce": nonce, "binding": binding, "signature": signature});
        self.call(
            reqwest::Method::POST,
            "/v1/machines/credentials/self/session",
            Some(&body),
            CALL_WAIT,
        )
        .await
    }

    /// Why the hub refused this client's device credential, as the browser is told:
    /// `device.revoked` (`machine.revoked`) or `device.unauthorized` (`mesh.unauthorized`). None
    /// while the hub takes it.
    pub fn refused(&self) -> Option<&'static str> {
        match self.refused.load(std::sync::atomic::Ordering::SeqCst) {
            REVOKED => Some("device.revoked"),
            UNAUTHORIZED => Some("device.unauthorized"),
            _ => None,
        }
    }

    /// A device client refuses every call but a read or a prompt's (`not_for_a_device`).
    fn registers(&self) -> Result<(), HubError> {
        if self.device { Err(not_for_a_device()) } else { Ok(()) }
    }

    async fn team_receipt(&self, id: &str, action: &str) -> Result<Receipt, HubError> {
        if !crate::mesh::is_message_id(id) {
            return Err(HubError::refused("the message id is not valid"));
        }
        decode(
            self.call(
                reqwest::Method::POST,
                &format!("/v1/mesh/messages/{id}/{action}"),
                Some(&json!({})),
                CALL_WAIT,
            )
            .await?,
        )
    }

    pub fn new(config: &MeshRelayConfig) -> Result<Self, String> {
        let origin = config.origin()?;
        let _ = rustls::crypto::ring::default_provider().install_default();
        let http = QuietClient::new(|| {
            crate::happy_dial::http_client()
                .default_headers(cmux_build_space::headers().map_err(|e| e.to_string())?)
                .redirect(reqwest::redirect::Policy::none())
                .user_agent(concat!("acpmux/", env!("CARGO_PKG_VERSION")))
                .build()
                .map_err(|e| e.to_string())
        })?;
        Ok(Self {
            origin,
            command: config.token_command.clone(),
            credential: config.credential.clone(),
            http,
            token: Default::default(),
            device: false,
            refused: Default::default(),
        })
    }

    /// The hub carrier's relay ticket (`POST /v1/mesh/carrier`, `hub_carrier.rs`): a Register
    /// ticket for this machine's own slot, or a Connect ticket for `peer`'s. Only a joined
    /// machine's `cmm_` credential gets one.
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn carrier(
        &self,
        peer: Option<&str>,
    ) -> Result<crate::hub_carrier::CarrierAnswer, String> {
        self.registers().map_err(|e| e.to_string())?;
        let body = match peer {
            Some(peer) => json!({"peer": peer}),
            None => json!({}),
        };
        let value = self
            .call(reqwest::Method::POST, "/v1/mesh/carrier", Some(&body), CALL_WAIT)
            .await
            .map_err(|e| e.to_string())?;
        decode(value).map_err(|e| e.to_string())
    }

    /// [`Self::carrier`]'s Connect ticket for a person's act on `peer`'s machine, and whether the
    /// machine is starting: the platform first starts a Cloud machine that cmux paused by itself.
    /// A platform from before `use` refuses the field (400) and is asked the way it knows.
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn carrier_in_use(
        &self,
        peer: &str,
    ) -> Result<(crate::hub_carrier::CarrierAnswer, bool), String> {
        self.registers().map_err(|e| e.to_string())?;
        let body = json!({"peer": peer, "use": true});
        let value = match self
            .call(reqwest::Method::POST, "/v1/mesh/carrier", Some(&body), CALL_WAIT)
            .await
        {
            Ok(value) => value,
            Err(e) if e.status == Some(400) => {
                return self.carrier(Some(peer)).await.map(|answer| (answer, false));
            }
            Err(e) => return Err(e.to_string()),
        };
        let starting = value.get("starting").and_then(Value::as_bool) == Some(true);
        decode(value).map(|answer| (answer, starting)).map_err(|e| e.to_string())
    }

    /// Connect tickets the platform pre-minted for every machine this one's Register ticket lets
    /// in (`{"connects": true}`, RFD 0039 cut 5). `None` from a platform that mints none: an older
    /// one refuses the field (400) or answers without `connects`.
    #[cfg(feature = "hub-carrier")]
    pub(crate) async fn carrier_connects(
        &self,
    ) -> Result<Option<Vec<crate::hub_carrier::CarrierAnswer>>, String> {
        self.registers().map_err(|e| e.to_string())?;
        let body = json!({"connects": true});
        let value = match self
            .call(reqwest::Method::POST, "/v1/mesh/carrier", Some(&body), CALL_WAIT)
            .await
        {
            Ok(value) => value,
            // An older platform refuses the field ("unknown field connects").
            Err(e) if e.status == Some(400) => return Ok(None),
            Err(e) => return Err(e.to_string()),
        };
        match value.get("connects") {
            Some(connects) => {
                serde_json::from_value(connects.clone()).map(Some).map_err(|e| e.to_string())
            }
            None => Ok(None),
        }
    }

    /// A token: the one held while it is good, else a new one from the command.
    pub(crate) async fn token(&self, fresh: bool) -> Result<Arc<Zeroizing<String>>, HubError> {
        let mut held = self.token.lock().await;
        if self.device {
            // The device credential is the only token: never refreshed, never another's.
            return match held.as_ref() {
                Some((token, _)) if self.refused().is_none() => Ok(Arc::clone(token)),
                _ => Err(device_refused()),
            };
        }
        if self.credential.as_deref() == Some("join") {
            let value = crate::cloud_join::read_join_credential(&self.origin)
                .map_err(|_| HubError::refused("machine credential is unavailable"))?;
            let token = Arc::new(Zeroizing::new(value));
            *held = Some((Arc::clone(&token), 0));
            return Ok(token);
        }
        let now = crate::store::now_ms();
        if !fresh
            && let Some((token, expires)) = held.as_ref()
            && (*expires == 0 || expires.saturating_sub(60_000) > now)
        {
            return Ok(Arc::clone(token));
        }
        let (program, args) =
            self.command.split_first().ok_or_else(|| HubError::refused("no token command"))?;
        let mut child = tokio::process::Command::new(program)
            .args(args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| HubError::local(format!("cannot run the token command: {e}")))?;
        let mut pipe = child
            .stdout
            .take()
            .ok_or_else(|| HubError::local("the token command has no stdout"))?;
        // Read into one buffer that never grows (no copy left behind) and is wiped on drop; the
        // child is killed when this is dropped (a timeout, too much output).
        let run = async move {
            use tokio::io::AsyncReadExt;
            let mut out = Zeroizing::new(vec![0u8; MAX_TOKEN_OUTPUT + 1]);
            let mut len = 0;
            loop {
                let n = pipe.read(out.get_mut(len..).unwrap_or_default()).await?;
                if n == 0 {
                    break;
                }
                len += n;
                if len > MAX_TOKEN_OUTPUT {
                    return Ok((out, len, None));
                }
            }
            let status = child.wait().await?;
            Ok::<_, std::io::Error>((out, len, Some(status)))
        };
        let (out, len, status) = tokio::time::timeout(TOKEN_COMMAND_WAIT, run)
            .await
            .map_err(|_| HubError::local("the token command did not answer in 30 s"))?
            .map_err(|e| HubError::local(format!("the token command: {e}")))?;
        let Some(status) = status else {
            return Err(HubError::local("the token command printed too much"));
        };
        if !status.success() {
            return Err(HubError::local(format!("the token command failed ({status})")));
        }
        let stdout = std::str::from_utf8(out.get(..len).unwrap_or_default())
            .map_err(|_| HubError::local("the token command printed no text"))?;
        let token = parse_token(stdout).map_err(HubError::local)?;
        *held = Some((Arc::clone(&token.0), token.1));
        Ok(token.0)
    }

    /// One call, once more with a new token after a 401.
    async fn call(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<&Value>,
        wait: Duration,
    ) -> Result<Value, HubError> {
        for retry in [false, true] {
            let token = self.token(retry).await?;
            let mut request = self
                .http
                .now()
                .request(method.clone(), format!("{}{path}", self.origin))
                .bearer_auth(token.as_str())
                .timeout(wait);
            if let Some(body) = body {
                request = request.json(body);
            }
            let mut response = request.send().await.map_err(|e| {
                // No connection made: the request never left, so the hub holds none of it.
                let connect = e.is_connect();
                let message = format!("the hub: {}", e.without_url());
                if connect {
                    HubError::unconnected(message)
                } else {
                    HubError::unavailable(message)
                }
            })?;
            let status = response.status().as_u16();
            if self.credential.as_deref() == Some("join") {
                if status == 401 {
                    // A rotation since this request left: the retired credential's 401 says
                    // nothing about the one on disk now, which is tried once before the relay
                    // ends. Only a 401 on the current credential is a revoke.
                    let now = crate::cloud_join::read_join_credential(&self.origin).ok();
                    if !retry && rotated_since(token.as_str(), now.as_deref()) {
                        continue;
                    }
                    let _ = crate::cloud_join::record_auth_result(token.as_str(), true, false);
                    return Err(HubError::refused("revoked: run machine add again").from_hub());
                }
                if (200..300).contains(&status) && path == "/v1/mesh/heartbeat" {
                    let _ = crate::cloud_join::record_auth_result(token.as_str(), false, true);
                }
            }

            let bytes = body_of(&mut response).await?;
            if status == 401 && self.device {
                // No other token to try: the device is cut off, and nothing more is sent.
                let refusal = answer(status, &bytes);
                let why = match refusal.as_ref().err().and_then(|e| e.code.as_deref()) {
                    Some("mesh.unauthorized") => UNAUTHORIZED,
                    _ => REVOKED,
                };
                self.refused.store(why, std::sync::atomic::Ordering::SeqCst);
                return refusal;
            }
            if status == 401 && !retry {
                continue;
            }
            return answer(status, &bytes);
        }
        Err(HubError::unavailable("the hub refused two tokens").from_hub())
    }
}

/// An answer's body, at most [`MAX_ANSWER_BYTES`].
async fn body_of(response: &mut reqwest::Response) -> Result<Vec<u8>, HubError> {
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|e| HubError::unavailable(format!("the hub: {}", e.without_url())))?
    {
        if bytes.len() + chunk.len() > MAX_ANSWER_BYTES {
            return Err(HubError::unavailable("the hub's answer is too large").from_hub());
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

/// The refusal of a device credential the hub already refused: sent nowhere.
fn device_refused() -> HubError {
    let mut error = HubError::refused("the hub answered 401 machine.revoked");
    error.status = Some(401);
    error.code = Some("machine.revoked".into());
    error
}

/// Whether the joined credential on disk (`now`) replaced the one a refused request sent.
fn rotated_since(sent: &str, now: Option<&str>) -> bool {
    now.is_some_and(|now| now != sent)
}

/// Whether `code` is a hub error code this client may keep and name in a log (the contract leaves
/// `code` a free string): a known family (`mesh.`, `machine.`, `team.`, `carrier.`, `device.`: a web device's refused
/// proof, `server/web_device.rs`) and one short
/// snake_case word. That shape cannot carry a token or reflected request text, yet a code the hub
/// adds later (`mesh.queue_full`, a schema refusal) still reaches the person instead of a bare
/// status: a list of known codes hid both the 400 that refused every relay send with no session
/// (2026-11-24 04:58Z) and the `mesh.queue_full` 429 that made a busy host unreadable.
fn hub_code(code: &str) -> bool {
    let Some((family, word)) = code.split_once('.') else { return false };
    matches!(family, "mesh" | "machine" | "team" | "carrier" | "device")
        && (1..=48).contains(&word.len())
        && word.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
}

/// Only this part of a ticket callback's error may reach the journal. Other ticket sources
/// can return arbitrary strings, including credentials. Keep HTTP status and a code of the hub's shape (`hub_code`).
#[cfg(feature = "hub-carrier")]
pub(crate) fn ticket_failure_reason(reason: &str) -> &str {
    match reason {
        "the hub: error sending request"
        | "the hub: operation timed out"
        | "the hub: error decoding response body"
        | "machine credential is unavailable"
        | "revoked: run machine add again"
        | "the hub's answer is too large"
        | "the hub's answer is not the shape its contract gives" => return reason,
        _ => {}
    }
    const PREFIX: &str = "the hub answered ";
    if let Some(rest) = reason.strip_prefix(PREFIX) {
        let (status, code) = rest.split_once(' ').unwrap_or((rest, ""));
        if matches!(status.as_bytes(), [b'1'..=b'5', b'0'..=b'9', b'0'..=b'9']) {
            return if hub_code(code) { reason } else { &reason[..PREFIX.len() + status.len()] };
        }
    }
    "ticket source failed"
}

/// The hub's answer as a value, or the error it names.
fn answer(status: u16, bytes: &[u8]) -> Result<Value, HubError> {
    let body: Value = serde_json::from_slice(bytes).unwrap_or(Value::Null);
    if (200..300).contains(&status) {
        return Ok(body);
    }
    // Only the status, and a code of the hub's shape (`hub_code`): anything else the hub (or a proxy) says
    // could reflect the request, token included, and errors are logged.
    let code = body.get("code").and_then(Value::as_str).filter(|c| hub_code(c)).map(str::to_owned);
    let mut error = HubError::refused(
        format!("the hub answered {status} {}", code.as_deref().unwrap_or("")).trim().to_owned(),
    )
    .from_hub();
    error.refused = !(status == 408 || status == 429 || status >= 500);
    error.status = Some(status);
    error.retry_after =
        body.get("retryAfterSeconds").and_then(Value::as_u64).map(Duration::from_secs);
    error.candidates = body.get("candidates").cloned();
    error.code = code;
    Err(error)
}

fn decode<T: serde::de::DeserializeOwned>(value: Value) -> Result<T, HubError> {
    // Never serde's message: it quotes the value it refused, which could be anything the answer
    // carried.
    serde_json::from_value(value).map_err(|_| {
        HubError::unavailable("the hub's answer is not the shape its contract gives").from_hub()
    })
}

const CALL_WAIT: Duration = Duration::from_secs(30);

impl MeshHub for HttpHub {
    fn inbox(&self, wait: Duration, max: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        Box::pin(async move {
            self.registers()?;
            let path = format!(
                "/v1/mesh/inbox?waitSeconds={}&max={}",
                wait.as_secs().min(25),
                max.clamp(1, 50)
            );
            let inbox = self.call(reqwest::Method::GET, &path, None, wait + CALL_WAIT).await?;
            decode(inbox.get("messages").cloned().unwrap_or(json!([])))
        })
    }

    fn team_messages<'a>(
        &'a self,
        unread_only: bool,
        team_address: Option<&'a str>,
        before: Option<u64>,
    ) -> BoxFuture<'a, Result<TeamPage, HubError>> {
        Box::pin(async move {
            let mut path = format!("/v1/mesh/messages?unreadOnly={unread_only}&max=50");
            if let Some(address) = team_address {
                path.push_str("&teamAddress=");
                path.push_str(&query_component(address));
            }
            if let Some(before) = before {
                path.push_str(&format!("&before={before}"));
            }
            decode(self.call(reqwest::Method::GET, &path, None, CALL_WAIT).await?)
        })
    }

    fn read<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(self.team_receipt(id, "read"))
    }

    fn acknowledge<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(self.team_receipt(id, "acknowledge"))
    }

    fn listen_open<'a>(
        &'a self,
        team_address: &'a str,
        ttl_seconds: Option<u64>,
    ) -> BoxFuture<'a, Result<Listen, HubError>> {
        Box::pin(async move {
            let body = match ttl_seconds {
                Some(ttl) => json!({"teamAddress": team_address, "ttlSeconds": ttl}),
                None => json!({"teamAddress": team_address}),
            };
            decode(
                self.call(reqwest::Method::POST, "/v1/mesh/listens", Some(&body), CALL_WAIT)
                    .await?,
            )
        })
    }

    fn listens(&self) -> BoxFuture<'_, Result<Listens, HubError>> {
        Box::pin(async move {
            decode(self.call(reqwest::Method::GET, "/v1/mesh/listens", None, CALL_WAIT).await?)
        })
    }

    fn listen_close<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Listens, HubError>> {
        Box::pin(async move {
            if !crate::mesh::is_listen_id(id) {
                return Err(HubError::refused("the listen id is not valid"));
            }
            decode(
                self.call(
                    reqwest::Method::DELETE,
                    &format!("/v1/mesh/listens/{id}"),
                    None,
                    CALL_WAIT,
                )
                .await?,
            )
        })
    }

    fn ack<'a>(&'a self, id: &'a str, ack: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async move {
            self.registers()?;
            if !crate::mesh::is_message_id(id) {
                return Err(HubError::refused("the message id is not valid"));
            }
            let body = serde_json::to_value(ack).unwrap_or_default();
            self.call(
                reqwest::Method::POST,
                &format!("/v1/mesh/messages/{id}/ack"),
                Some(&body),
                CALL_WAIT,
            )
            .await
            .map(drop)
        })
    }

    fn heartbeat<'a>(
        &'a self,
        beat: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        Box::pin(async move {
            self.registers()?;
            let body = serde_json::to_value(beat).unwrap_or_default();
            decode(
                self.call(reqwest::Method::POST, "/v1/mesh/heartbeat", Some(&body), CALL_WAIT)
                    .await?,
            )
        })
    }

    fn send<'a>(&'a self, message: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move {
            message.validate().map_err(HubError::refused)?;
            let body = serde_json::to_value(message).unwrap_or_default();
            decode(
                self.call(reqwest::Method::POST, "/v1/mesh/messages", Some(&body), CALL_WAIT)
                    .await?,
            )
        })
    }

    fn receipt<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move {
            if !crate::mesh::is_message_id(id) {
                return Err(HubError::refused("the message id is not valid"));
            }
            decode(
                self.call(
                    reqwest::Method::GET,
                    &format!("/v1/mesh/messages/{id}"),
                    None,
                    CALL_WAIT,
                )
                .await?,
            )
        })
    }

    fn sessions(&self) -> BoxFuture<'_, Result<crate::mesh::AddressBook, HubError>> {
        Box::pin(async move {
            decode(self.call(reqwest::Method::GET, "/v1/mesh/sessions", None, CALL_WAIT).await?)
        })
    }

    fn answer<'a>(
        &'a self,
        id: &'a str,
        wait: Duration,
    ) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move {
            if !crate::mesh::is_message_id(id) {
                return Err(HubError::refused("the message id is not valid"));
            }
            let wait = wait.min(Duration::from_secs(25));
            let path = format!("/v1/mesh/messages/{id}?waitSeconds={}", wait.as_secs());
            decode(self.call(reqwest::Method::GET, &path, None, wait + CALL_WAIT).await?)
        })
    }

    /// One try, never through `call`: a 401 here is the capacity route refusing (an older hub, a
    /// registry that is off), not the join credential revoked, so it neither marks the record
    /// revoked nor runs a token command again. The relay's heartbeat decides that.
    fn capacity<'a>(&'a self, report: &'a Capacity) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async move {
            self.registers()?;
            let token = self.token(false).await?;
            let mut response = self
                .http
                .now()
                .post(format!("{}/v1/machines/joined/heartbeat", self.origin))
                .bearer_auth(token.as_str())
                .timeout(CALL_WAIT)
                .json(report)
                .send()
                .await
                .map_err(|e| HubError::unavailable(format!("the hub: {}", e.without_url())))?;
            let status = response.status().as_u16();
            answer(status, &body_of(&mut response).await?).map(|_| ())
        })
    }
}

fn query_component(value: &str) -> String {
    let mut encoded = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            encoded.push(byte as char);
        } else {
            encoded.push('%');
            encoded.push(char::from(b"0123456789ABCDEF"[(byte >> 4) as usize]));
            encoded.push(char::from(b"0123456789ABCDEF"[(byte & 0x0f) as usize]));
        }
    }
    encoded
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mesh_http_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mesh_http_team_tests.rs"]
mod team_tests;
