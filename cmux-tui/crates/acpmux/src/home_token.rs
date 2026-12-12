//! The home-machine token broker: one of a person's Cloud machines (their "home") holds their
//! sign-in for a harness and is the only place that refreshes it; their other Cloud machines get
//! only the short-lived access token, re-issued before it expires, over the carrier link the
//! person's machines already keep. Leo, 2026-12-01: "ok, let's do broker for those latter two
//! then" (Codex and Gemini; Claude is untouched) and "each person with their sub logs into their
//! own assigned machine/account and it's only them who are allowed to send requests".
//!
//! It extends the access-token handoff a Cloud machine already takes from the person's Mac
//! (`codex_auth_file.rs`, `agent_credentials.rs`), so a machine nobody attends, or a chat whose
//! carried token lapsed, keeps working: the broker may now be the home machine as well.
//!
//! - **Home** ([`serve`], the carrier service `home-token`, `hub_carrier_home_token.rs`): one
//!   request line `{"harness":"codex"}`, one answer line with the access token, its expiry and,
//!   for Codex, the account it acts for. The token comes from a [`Source`]: Codex's from this
//!   daemon's own ChatGPT sign-in (`chatgpt::Service::token`, which refreshes under five minutes
//!   left, one refresh at a time), Gemini's from Gemini CLI's own sign-in on this machine
//!   ([`GeminiSource`], refreshed the same way). Every machine that asks inside one token's life
//!   gets that same token, so a second machine never disturbs the first.
//! - **The other machine** ([`Keeper`]): holds the current token in memory only, asks the home
//!   again once less than [`Bounds::margin`] of it is left, wakes a sleeping home once and retries
//!   for [`Bounds::wait`], and keeps a still-valid token when the home cannot be reached. Codex
//!   re-reads its token while it runs (`codex_app_server.rs` answers its refresh request from the
//!   access file), so the keeper only rewrites that file ([`write_codex_access`]). Gemini CLI reads
//!   `GOOGLE_CLOUD_ACCESS_TOKEN` once, so its calls go through this daemon's loopback endpoint
//!   (`token_swap.rs`), which puts the current token on each call; the calls still go straight to
//!   the provider from that machine.
//!
//! Nothing long-lived leaves the home: an answer never carries a refresh token, and no token is
//! logged, put in an error, or shown by `Debug`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt};

/// A harness whose sign-in a home machine brokers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Harness {
    Codex,
    Gemini,
}

impl Harness {
    pub const ALL: [Harness; 2] = [Harness::Codex, Harness::Gemini];

    pub fn name(self) -> &'static str {
        match self {
            Harness::Codex => "codex",
            Harness::Gemini => "gemini",
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|h| h.name() == name)
    }

    fn slot(self) -> usize {
        match self {
            Harness::Codex => 0,
            Harness::Gemini => 1,
        }
    }
}

/// A short-lived access token the home issued. Its value is in no `Debug` output.
#[derive(Clone, PartialEq, Eq)]
pub struct Issued {
    pub access_token: String,
    /// Unix seconds when it expires.
    pub expires_at: u64,
    /// The account it acts for (Codex's ChatGPT account id).
    pub account: Option<String>,
}

impl std::fmt::Debug for Issued {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Issued").field("expires_at", &self.expires_at).finish_non_exhaustive()
    }
}

impl Issued {
    /// Seconds of life left at `now` (unix seconds).
    pub fn left(&self, now: u64) -> u64 {
        self.expires_at.saturating_sub(now)
    }
}

/// Why no token was issued: a reason code and a line for the person. Never holds a token.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    pub reason: String,
    pub message: String,
}

impl Refusal {
    pub fn new(reason: &str, message: impl Into<String>) -> Self {
        Self { reason: reason.to_owned(), message: message.into() }
    }
}

pub fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

// ---------------------------------------------------------------------------------------------
// The wire: one line each way.
// ---------------------------------------------------------------------------------------------

/// The most bytes of a request or answer line read.
const LINE_MAX: usize = 16 * 1024;
// timeout: a machine that opened a token stream has this long to send its one request line
const REQUEST_WAIT: Duration = Duration::from_secs(30);

pub fn request_line(harness: Harness) -> String {
    format!("{}\n", serde_json::json!({"harness": harness.name()}))
}

pub fn parse_request(line: &str) -> Option<Harness> {
    let value: serde_json::Value = serde_json::from_str(line.trim()).ok()?;
    Harness::from_name(value.get("harness")?.as_str()?)
}

pub fn answer_line(answer: &Result<Issued, Refusal>) -> String {
    let value = match answer {
        Ok(issued) => serde_json::json!({
            "ok": true,
            "accessToken": issued.access_token,
            "expiresAt": issued.expires_at,
            "account": issued.account,
        }),
        Err(refusal) => {
            serde_json::json!({"ok": false, "reason": refusal.reason, "message": refusal.message})
        }
    };
    format!("{value}\n")
}

pub fn parse_answer(line: &str) -> Result<Issued, Refusal> {
    let bad = || Refusal::new("token.bad_answer", "the home machine's answer could not be read");
    let value: serde_json::Value = serde_json::from_str(line.trim()).map_err(|_| bad())?;
    let text = |key: &str| value.get(key).and_then(serde_json::Value::as_str).map(str::to_owned);
    if value.get("ok").and_then(serde_json::Value::as_bool) != Some(true) {
        return Err(Refusal {
            reason: text("reason").unwrap_or_else(|| "token.bad_answer".to_owned()),
            message: text("message").unwrap_or_else(|| bad().message),
        });
    }
    let access_token = text("accessToken").filter(|t| !t.is_empty()).ok_or_else(bad)?;
    let expires_at = value.get("expiresAt").and_then(serde_json::Value::as_u64).ok_or_else(bad)?;
    Ok(Issued { access_token, expires_at, account: text("account") })
}

async fn read_line<R: AsyncRead + Unpin>(io: R) -> Option<String> {
    let mut line = Vec::new();
    let mut reader = tokio::io::BufReader::new(tokio::io::AsyncReadExt::take(io, LINE_MAX as u64));
    reader.read_until(b'\n', &mut line).await.ok()?;
    String::from_utf8(line).ok().filter(|l| !l.trim().is_empty())
}

// ---------------------------------------------------------------------------------------------
// The home machine's end.
// ---------------------------------------------------------------------------------------------

/// Where a home machine's tokens come from.
#[async_trait]
pub trait Source: Send + Sync + 'static {
    /// The harness's current access token, refreshed here when it is close to its expiry.
    async fn issue(&self, harness: Harness) -> Result<Issued, Refusal>;
}

/// Serve one token request on `io`. Returns the harness asked for and whether a token went out.
pub async fn serve<S>(io: S, source: &dyn Source) -> (Option<Harness>, Result<(), String>)
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (read, mut write) = tokio::io::split(io);
    let asked = tokio::time::timeout(REQUEST_WAIT, read_line(read)).await.ok().flatten();
    let harness = asked.as_deref().and_then(parse_request);
    let answer = match harness {
        Some(harness) => source.issue(harness).await,
        None => Err(Refusal::new("token.bad_request", "the home machine brokers no such sign-in")),
    };
    let _ = write.write_all(answer_line(&answer).as_bytes()).await;
    let _ = write.shutdown().await;
    (harness, answer.map(drop).map_err(|refusal| refusal.reason))
}

/// How long before its expiry a home refreshes a token, so every token it hands out has at
/// least this left.
pub const REFRESH_MARGIN_SECS: u64 = 5 * 60;

/// The OAuth client a Gemini CLI sign-in was made with, and where it is refreshed.
#[derive(Clone)]
pub struct GoogleClient {
    pub token_endpoint: String,
    pub client_id: String,
    pub client_secret: String,
}

/// Gemini's token on a home machine: Gemini CLI's own saved sign-in under `home`
/// (`.gemini/oauth_creds.json`), refreshed here once less than [`REFRESH_MARGIN_SECS`] is left,
/// one refresh at a time, and saved back so Gemini CLI on the home machine reads the same token.
pub struct GeminiSource {
    pub home: PathBuf,
    /// The CLI's OAuth client; None when it could not be found on this machine, in which case a
    /// token is issued only while the saved one is fresh.
    pub client: Option<GoogleClient>,
    pub http: reqwest::Client,
    refreshing: tokio::sync::Mutex<()>,
}

impl GeminiSource {
    pub fn new(home: PathBuf, client: Option<GoogleClient>, http: reqwest::Client) -> Self {
        Self { home, client, http, refreshing: tokio::sync::Mutex::new(()) }
    }

    fn file(&self) -> PathBuf {
        self.home.join(".gemini/oauth_creds.json")
    }

    async fn saved(&self) -> Option<serde_json::Value> {
        serde_json::from_slice(&tokio::fs::read(self.file()).await.ok()?).ok()
    }

    fn fresh(saved: &serde_json::Value, now: u64) -> Option<Issued> {
        let token = saved.get("access_token")?.as_str().filter(|t| !t.trim().is_empty())?;
        // Gemini CLI saves the expiry in milliseconds.
        let expires_at = saved.get("expiry_date")?.as_u64()? / 1000;
        (expires_at > now + REFRESH_MARGIN_SECS).then(|| Issued {
            access_token: token.trim().to_owned(),
            expires_at,
            account: None,
        })
    }

    pub async fn issue(&self) -> Result<Issued, Refusal> {
        let signed_out = || {
            Refusal::new(
                "token.home_not_signed_in",
                "your home machine has no Gemini sign-in: sign Gemini in there, or add a Gemini API key on this machine",
            )
        };
        let _one = self.refreshing.lock().await;
        let mut saved = self.saved().await.ok_or_else(signed_out)?;
        if let Some(issued) = Self::fresh(&saved, now_secs()) {
            return Ok(issued);
        }
        let refresh = saved
            .get("refresh_token")
            .and_then(serde_json::Value::as_str)
            .filter(|t| !t.is_empty())
            .ok_or_else(signed_out)?
            .to_owned();
        let failed = |why: &str| {
            Refusal::new(
                "token.home_refresh_failed",
                format!("your home machine could not renew its Gemini sign-in ({why}): open Gemini there once"),
            )
        };
        let client = self.client.as_ref().ok_or_else(|| failed("Gemini CLI was not found there"))?;
        let form = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("grant_type", "refresh_token")
            .append_pair("refresh_token", &refresh)
            .append_pair("client_id", &client.client_id)
            .append_pair("client_secret", &client.client_secret)
            .finish();
        let response = self
            .http
            .post(&client.token_endpoint)
            .header("content-type", "application/x-www-form-urlencoded")
            .body(form)
            // timeout: the home machine's one refresh call to the sign-in provider
            .timeout(Duration::from_secs(20))
            .send()
            .await
            .map_err(|_| failed("the sign-in provider did not answer"))?;
        let status = response.status();
        let body: serde_json::Value = response.json().await.map_err(|_| failed("an unreadable answer"))?;
        if !status.is_success() {
            let code = body.get("error").and_then(serde_json::Value::as_str).unwrap_or("no error code");
            return Err(failed(&format!("{} {code}", status.as_u16())));
        }
        let token = body
            .get("access_token")
            .and_then(serde_json::Value::as_str)
            .filter(|t| !t.is_empty())
            .ok_or_else(|| failed("no access token in the answer"))?
            .to_owned();
        let life = body.get("expires_in").and_then(serde_json::Value::as_u64).unwrap_or(3600);
        let expires_at = now_secs() + life;
        if let Some(map) = saved.as_object_mut() {
            map.insert("access_token".into(), token.clone().into());
            map.insert("expiry_date".into(), (expires_at * 1000).into());
            for key in ["refresh_token", "id_token", "scope", "token_type"] {
                if let Some(value) = body.get(key).filter(|v| v.as_str().is_some_and(|s| !s.is_empty())) {
                    map.insert(key.into(), value.clone());
                }
            }
        }
        let (file, bytes) = (self.file(), serde_json::to_vec_pretty(&saved).unwrap_or_default());
        let written = tokio::task::spawn_blocking(move || crate::home_fs::write_durable(&file, &bytes)).await;
        if !matches!(written, Ok(Ok(()))) {
            tracing::warn!("home token: the renewed Gemini sign-in could not be saved on this machine");
        }
        Ok(Issued { access_token: token, expires_at, account: None })
    }
}

/// The ChatGPT account id an access token names (its `chatgpt_account_id` claim), unverified:
/// only a label Codex sends beside the token, which the provider checks.
pub fn chatgpt_account(access_token: &str) -> Option<String> {
    use base64::Engine;
    let payload = access_token.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload.trim_end_matches('=')).ok()?;
    let claims: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    claims
        .pointer("/https:~1~1api.openai.com~1auth/chatgpt_account_id")
        .and_then(serde_json::Value::as_str)
        .filter(|a| !a.is_empty())
        .map(str::to_owned)
}

// ---------------------------------------------------------------------------------------------
// The other machine's end.
// ---------------------------------------------------------------------------------------------

/// Why asking the home failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AskFailure {
    /// Whether no retry cures it (the home refused, is not this person's, or has no sign-in).
    pub last: bool,
    pub refusal: Refusal,
}

/// How a machine reaches its person's home machine.
#[async_trait]
pub trait Home: Send + Sync + 'static {
    /// The home machine's name, for messages.
    fn name(&self) -> String;
    /// One token request to the home machine.
    async fn ask(&self, harness: Harness) -> Result<Issued, AskFailure>;
    /// Wake the home machine, when it sleeps. Returns when asked, not when awake.
    async fn wake(&self);
}

/// Ask over `io`, a stream to the home's `home-token` service.
pub async fn ask_over<S>(io: S, harness: Harness) -> Result<Issued, Refusal>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (read, mut write) = tokio::io::split(io);
    let gone = || Refusal::new("machine.unreachable", "the home machine closed the stream");
    write.write_all(request_line(harness).as_bytes()).await.map_err(|_| gone())?;
    let _ = write.flush().await;
    parse_answer(&read_line(read).await.ok_or_else(gone)?)
}

/// A keeper's waits.
#[derive(Debug, Clone, Copy)]
pub struct Bounds {
    /// A token with less than this left is asked for again.
    pub margin: Duration,
    /// The longest one ask waits for a home machine that is waking.
    pub wait: Duration,
    /// The pause between two asks of a home that did not answer.
    pub step: Duration,
}

impl Default for Bounds {
    fn default() -> Self {
        Self {
            margin: Duration::from_secs(REFRESH_MARGIN_SECS / 2),
            // timeout: an ask waits this long for a sleeping home machine to wake, then fails
            wait: Duration::from_secs(60),
            step: Duration::from_millis(500),
        }
    }
}

/// A machine's copy of its home's tokens, in memory only.
pub struct Keeper {
    home: Arc<dyn Home>,
    bounds: Bounds,
    held: [tokio::sync::Mutex<Option<Issued>>; 2],
}

impl Keeper {
    pub fn new(home: Arc<dyn Home>, bounds: Bounds) -> Self {
        Self { home, bounds, held: [tokio::sync::Mutex::new(None), tokio::sync::Mutex::new(None)] }
    }

    pub fn home_name(&self) -> String {
        self.home.name()
    }

    /// `harness`'s current token: the held one while more than the margin of it is left, else a
    /// new one from the home (woken once if it sleeps). When the home cannot be reached, a held
    /// token that has not expired is still the answer. One ask per harness at a time.
    pub async fn current(&self, harness: Harness) -> Result<Issued, Refusal> {
        let Some(slot) = self.held.get(harness.slot()) else {
            return Err(Refusal::new("token.bad_request", "no such harness"));
        };
        let mut held = slot.lock().await;
        let now = now_secs();
        if let Some(issued) = held.as_ref().filter(|i| i.left(now) > self.bounds.margin.as_secs()) {
            return Ok(issued.clone());
        }
        let began = std::time::Instant::now();
        let mut woke = false;
        let failure = loop {
            match self.home.ask(harness).await {
                Ok(issued) => {
                    *held = Some(issued.clone());
                    return Ok(issued);
                }
                Err(failure) if failure.last || began.elapsed() >= self.bounds.wait => break failure,
                Err(_) => {
                    if !woke {
                        woke = true;
                        self.home.wake().await;
                    }
                    tokio::time::sleep(self.bounds.step).await;
                }
            }
        };
        if !failure.last
            && let Some(issued) = held.as_ref().filter(|i| i.left(now_secs()) > 0)
        {
            return Ok(issued.clone());
        }
        Err(unreachable(&self.home.name(), harness, &failure.refusal))
    }

    /// Keep `harness`'s token current for as long as this runs: ask, hand each new token to
    /// `on_new`, sleep until the margin before its expiry, ask again. A failed ask is tried
    /// again after `retry`.
    pub async fn keep(&self, harness: Harness, retry: Duration, on_new: impl Fn(&Issued) + Send) {
        let mut last: Option<Issued> = None;
        loop {
            match self.current(harness).await {
                Ok(issued) => {
                    if last.as_ref() != Some(&issued) {
                        on_new(&issued);
                        last = Some(issued.clone());
                    }
                    let left = issued.left(now_secs()).saturating_sub(self.bounds.margin.as_secs());
                    tokio::time::sleep(Duration::from_secs(left.max(1))).await;
                }
                Err(refusal) => {
                    tracing::info!(harness = harness.name(), reason = %refusal.reason, "home token: no token from the home machine");
                    tokio::time::sleep(retry).await;
                }
            }
        }
    }
}

/// Whether the machine whose hub `daemonId` is `from` (the key the carrier's handshake proved,
/// never anything the caller says) may be issued this machine's tokens: `serve` is whether this
/// machine is a home, and `machines` the hub address book's `(daemonId, host)` rows of this
/// person's own other machines. A machine reached for any other reason (a teammate's, one lent
/// from another team) is not in those rows and is refused.
pub fn admit(serve: bool, machines: &[(String, String)], from: &str) -> Result<(), Refusal> {
    if !serve {
        return Err(Refusal::new("token.off", "this machine is not a home machine: it shares no sign-in"));
    }
    if from.is_empty() || !machines.iter().any(|(key, _)| key == from) {
        return Err(Refusal::new(
            "token.not_same_person",
            "a home machine shares its sign-in only with its own person's machines",
        ));
    }
    Ok(())
}

/// What a harness is told when its home machine gave no token: what happened and what to do.
pub fn unreachable(home: &str, harness: Harness, refusal: &Refusal) -> Refusal {
    let (agent, own) = match harness {
        Harness::Codex => ("Codex", "sign Codex in on this machine"),
        Harness::Gemini => ("Gemini", "add a Gemini API key on this machine"),
    };
    let message = match refusal.reason.as_str() {
        "token.off" => format!(
            "{home} is not set as your home machine. Choose it in Settings, or {own}."
        ),
        "token.not_same_person" => format!(
            "{home} is not one of your own machines, so it cannot share its {agent} sign-in with this one."
        ),
        r if r.starts_with("token.home_") => refusal.message.clone(),
        r => format!(
            "Your home machine {home} could not be reached for its {agent} sign-in ({r}). Start it and try again, or {own}."
        ),
    };
    Refusal { reason: refusal.reason.clone(), message }
}

/// Write Codex's access-token handoff file (`codex_auth_file.rs`) at `path` from `issued`:
/// owner-only, whole, and only the short-lived token, its account and its expiry.
pub fn write_codex_access(path: &Path, issued: &Issued) -> std::io::Result<()> {
    let account = issued
        .account
        .clone()
        .or_else(|| chatgpt_account(&issued.access_token))
        .ok_or_else(|| std::io::Error::other("the token names no ChatGPT account"))?;
    let body = serde_json::json!({
        "schema": 1,
        "bridge": "codex-external-access-v1",
        "accessToken": issued.access_token,
        "chatgptAccountId": account,
        "expiresAt": issued.expires_at,
        "source": "home-machine",
    });
    if let Some(parent) = path.parent() {
        crate::home_fs::private_dir(parent)?;
    }
    crate::home_fs::write_durable(path, body.to_string().as_bytes())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "home_token_tests.rs"]
mod tests;
