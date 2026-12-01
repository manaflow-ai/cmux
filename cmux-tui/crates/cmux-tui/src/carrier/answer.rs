//! The carrier answer from cmux-platform (`POST /v1/cloud/machines/{id}/carrier`,
//! cmux-platform#924 and #926): `{ok, value: {relay, slot, ticket,
//! expires_at, grant?, daemon_key?, ssh?}}`, and where it comes from. A dial needs
//! `daemon_key`; a ticket-only refresh does not read it.
//!
//! `ssh` is the ssh backup carrier's candidate (cmux-platform `CarrierRoute.ts`,
//! `SshEndpoint.ts` `sshCandidate`): `{host, port, user, hostKey}`, the
//! machine's sshd on the team mesh, sent only to the machine's owner while
//! the machine is a mesh member. A malformed one is dropped, never the
//! answer: the relay works without it. Its key comes from
//! `POST /v1/cloud/machines/{id}/ssh-endpoint` with `purpose: "carrier"`
//! ([`CarrierSource::ssh_endpoint`]).
//!
//! A body with `noise_key` (base64url of the device's 32-byte Noise key)
//! asks for a grant naming that key as well as the Connect ticket; an empty
//! body asks for a ticket only. A grant is single-use, so each
//! connect attempt asks again. Tickets and grants are never logged.
//!
//! The first connect can skip that ask: a create's (or spare claim's) answer
//! carries the same value as `carrier` (cmux-platform #946), handed to the
//! dial as [`Prefetched`].

use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use cmux_rd_link::dlink::TurnName;
use cmux_remote::provider::BoundCredential;
use serde_json::{Value, json};
use url::Url;
use zeroize::Zeroizing;

use super::contract::Vmk;

/// The longest ticket accepted (cmux-remote's relay credential bound).
const MAX_SECRET_BYTES: usize = 4096;
/// One fetch's HTTP deadline (also bounded by the dial's own deadline).
pub(super) const FETCH_TIMEOUT: Duration = Duration::from_secs(20);
/// A cached ticket is reused until this long before it expires.
const TICKET_MARGIN_SECS: u64 = 30;
/// The team selector cmux-platform reads (`TeamSelect.ts` `TEAM_HEADER`).
const TEAM_HEADER: &str = "x-cmux-team";

/// One checked carrier answer.
#[derive(Clone)]
pub(super) struct CarrierAnswer {
    /// `relay+do://<host>` (or `relay+ws://` to this machine, for a local relay).
    pub relay: Url,
    pub slot: String,
    pub ticket: Zeroizing<String>,
    /// Unix seconds.
    pub expires_at: u64,
    pub grant: Option<Zeroizing<String>>,
    /// The machine daemon's Noise static key: 32 canonical base64url bytes,
    /// else None (missing or malformed). A dial refuses to handshake without it.
    pub daemon_key: Option<[u8; 32]>,
    /// The grant's `vmk` claim, `None` when the grant has none (or none
    /// that is `owner` or `team`).
    pub vmk: Option<Vmk>,
    /// `rd_link`: the platform turns on the desktop's datagram link
    /// (cmuxterm-hq#7976) for this machine and names its STUN servers. `None`
    /// (absent, or not an object): the desktop keeps every datagram on the stream.
    pub rd_link: Option<RdLink>,
    /// `ssh`: the ssh backup carrier's candidate, when the platform sent a
    /// well-formed one.
    pub ssh: Option<SshCandidate>,
    /// The platform's own split of the ask, from its `server-timing` header
    /// (POST /carrier: auth, resume, scope, sign) as `name:ms,...`
    /// ([`ticket_split`]); `None` for a handed-over answer or a platform
    /// that sends none. Durations only.
    pub server_timing: Option<String>,
}

/// The longest `server-timing` split kept, in steps.
const SPLIT_MAX_STEPS: usize = 8;

/// A `server-timing` header (`auth;dur=3, scope;dur=1400`) as `auth:3,scope:1400`: each
/// entry whose name is 1 to 16 lowercase letters or `_` and whose `dur` is a number (its
/// whole ms), at most [`SPLIT_MAX_STEPS`]; `None` when none is. Nothing else of the header
/// is kept, so the phases line it goes on stays one token.
pub(super) fn ticket_split(header: &str) -> Option<String> {
    let steps: Vec<String> = header
        .split(',')
        .filter_map(|entry| {
            let mut parts = entry.trim().split(';');
            let name = parts.next()?.trim();
            if name.is_empty()
                || name.len() > 16
                || !name.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
            {
                return None;
            }
            let dur = parts.find_map(|p| p.trim().strip_prefix("dur="))?;
            let whole = dur.trim().split('.').next()?;
            let ms: u64 = whole.parse().ok()?;
            Some(format!("{name}:{ms}"))
        })
        .take(SPLIT_MAX_STEPS)
        .collect();
    (!steps.is_empty()).then(|| steps.join(","))
}

/// The answer's ssh candidate: the machine's sshd at its team mesh address.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct SshCandidate {
    /// An IP literal inside the team mesh (`cmux wg dial` dials literal IPs only).
    pub host: std::net::IpAddr,
    pub port: u16,
    /// The login the carrier key is written for (`cmux`).
    pub user: String,
    /// `ssh-ed25519 <base64>`, the host key an earlier prepare read, or None.
    /// The pin a dial writes is the ssh-endpoint answer's, which is fresh.
    pub host_key: Option<String>,
}

/// A short-lived carrier key's route: `ssh-endpoint`'s answer with
/// `purpose: "carrier"` (the key runs only the platform's `remote-link`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct SshEndpoint {
    pub host: std::net::IpAddr,
    pub port: u16,
    pub user: String,
    /// `ssh-ed25519 <base64>`: the pin.
    pub host_key: String,
    /// Unix seconds: sshd refuses the key after this.
    pub expires_at: u64,
}

/// A login name ssh and an authorized_keys line take as one word.
fn ssh_user(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= 32
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        && !text.starts_with('-')
}

/// `ssh-ed25519 <base64 of the 51-byte key blob>`, normalized (no comment).
pub(super) fn ed25519_host_key(text: &str) -> Option<String> {
    use base64::engine::general_purpose::STANDARD;
    let mut words = text.split_whitespace();
    let (Some("ssh-ed25519"), Some(blob)) = (words.next(), words.next()) else { return None };
    let bytes = STANDARD.decode(blob).ok()?;
    let key = bytes
        .strip_prefix(&[0, 0, 0, 11])
        .and_then(|rest| rest.strip_prefix(b"ssh-ed25519"))
        .and_then(|rest| rest.strip_prefix(&[0, 0, 0, 32]))?;
    (key.len() == 32).then(|| format!("ssh-ed25519 {blob}"))
}

/// `ssh: {host, port, user, hostKey}`; anything malformed is no candidate.
fn ssh_candidate(value: &Value) -> Option<SshCandidate> {
    let ssh = value.get("ssh")?.as_object()?;
    let host = ssh.get("host")?.as_str()?.parse().ok()?;
    let port = u16::try_from(ssh.get("port")?.as_u64()?).ok().filter(|p| *p > 0)?;
    let user = ssh.get("user")?.as_str().filter(|u| ssh_user(u))?.to_owned();
    let host_key = match ssh.get("hostKey") {
        None | Some(Value::Null) => None,
        Some(key) => Some(ed25519_host_key(key.as_str()?)?),
    };
    Some(SshCandidate { host, port, user, host_key })
}

/// A 2xx `ssh-endpoint` body that is a live carrier key's route.
fn carrier_key_route(body: &Value, now: u64) -> Option<SshEndpoint> {
    if body.get("purpose").and_then(Value::as_str) != Some("carrier") {
        return None;
    }
    let host = body.get("host")?.as_str()?.parse().ok()?;
    let port = u16::try_from(body.get("port")?.as_u64()?).ok().filter(|p| *p > 0)?;
    let user = body.get("username")?.as_str().filter(|u| ssh_user(u))?.to_owned();
    let host_key = ed25519_host_key(body.get("hostPublicKey")?.as_str()?)?;
    let expires_at = body.get("expiresAtUnix")?.as_u64().filter(|t| *t > now)?;
    Some(SshEndpoint { host, port, user, host_key, expires_at })
}

/// Reads `ssh-endpoint`'s answer: 2xx is the bare `{host, port, username,
/// hostPublicKey, expiresAtUnix, purpose}`, and it must say `purpose:
/// "carrier"` (a platform without the purpose wrote a login key, which the
/// carrier never uses) and not be expired at `now`. A refusal is `{ok:
/// false, error: {code}}`, retryable on 408, 409 (the machine is starting),
/// 429 and 5xx but 501 (sshd cannot take a short-lived key).
pub(super) fn read_ssh_endpoint(
    status: u16,
    body: &Value,
    now: u64,
) -> Result<SshEndpoint, SourceError> {
    if (200..300).contains(&status) {
        return carrier_key_route(body, now)
            .ok_or_else(|| SourceError::fatal("the ssh endpoint answer is not a carrier key's"));
    }
    let code =
        body.get("error").and_then(|e| e.get("code")).and_then(Value::as_str).unwrap_or("http");
    let retryable = matches!(status, 408 | 409 | 429 | 500 | 502..=599);
    Err(SourceError { retryable, detail: format!("cmux-platform answered {status} {code}") })
}

/// The desktop datagram link's settings from the carrier answer.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct RdLink {
    /// STUN servers, `host:port`.
    pub stun: Vec<String>,
    /// TURN relays over UDP with credentials minted for this answer: the link's
    /// last path before the stream (cmux-rd-link prefers any direct path).
    pub turn: Vec<TurnName>,
}

/// Most STUN servers read from an answer.
const MAX_RD_LINK_STUN: usize = 4;
/// Most TURN relays read from an answer.
const MAX_RD_LINK_TURN: usize = 4;
/// Longest TURN username or password taken.
const MAX_TURN_CREDENTIAL: usize = 512;

/// `host:port` with a nonzero port and only host-name characters.
fn is_server(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 255
        && s.rsplit_once(':').is_some_and(|(host, port)| {
            !host.is_empty() && port.parse::<u16>().is_ok_and(|p| p > 0)
        })
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b".-:[]".contains(&b))
}

/// `turn: [{addr, username, password}, ..]`; a malformed entry is skipped.
fn turn_relays(object: &serde_json::Map<String, Value>) -> Vec<TurnName> {
    fn credential<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
        v.get(key)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty() && s.len() <= MAX_TURN_CREDENTIAL)
    }
    object
        .get("turn")
        .and_then(Value::as_array)
        .map(|relays| {
            relays
                .iter()
                .filter_map(|r| {
                    let addr = r.get("addr").and_then(Value::as_str).filter(|a| is_server(a))?;
                    Some(TurnName {
                        addr: addr.to_owned(),
                        username: credential(r, "username")?.to_owned(),
                        password: credential(r, "password")?.to_owned(),
                    })
                })
                .take(MAX_RD_LINK_TURN)
                .collect()
        })
        .unwrap_or_default()
}

/// `rd_link: {stun: ["host:port", ..], turn: [..]}`; a malformed entry is
/// skipped, and anything but an object leaves the link off.
fn rd_link(value: &Value) -> Option<RdLink> {
    let object = value.get("rd_link")?.as_object()?;
    let stun = object
        .get("stun")
        .and_then(Value::as_array)
        .map(|servers| {
            servers
                .iter()
                .filter_map(Value::as_str)
                .filter(|s| is_server(s))
                .take(MAX_RD_LINK_STUN)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    Some(RdLink { stun, turn: turn_relays(object) })
}

impl std::fmt::Debug for CarrierAnswer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CarrierAnswer")
            .field("relay", &self.relay.as_str())
            .field("expires_at", &self.expires_at)
            .field("grant", &self.grant.is_some())
            .field("daemon_key", &self.daemon_key.is_some())
            .field("vmk", &self.vmk)
            .field("rd_link", &self.rd_link)
            .field("ssh", &self.ssh)
            .field("server_timing", &self.server_timing)
            .finish_non_exhaustive()
    }
}

/// Why a fetch failed. The detail never holds a credential.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct SourceError {
    pub retryable: bool,
    pub detail: String,
}

impl SourceError {
    pub(super) fn retry(detail: impl Into<String>) -> Self {
        Self { retryable: true, detail: detail.into() }
    }

    pub(super) fn fatal(detail: impl Into<String>) -> Self {
        Self { retryable: false, detail: detail.into() }
    }

    /// ssh-endpoint's 503 `cloud.machine.ssh_mesh_pending` (cmux-platform#2780):
    /// the VM's mesh access rules do not admit devices yet, so a key would
    /// time out at the ssh hop; asked again shortly, it is admitted.
    pub(super) fn is_mesh_pending(&self) -> bool {
        self.retryable && self.detail.contains(SSH_MESH_PENDING)
    }

    /// The platform's `retry-after` (whole seconds), kept in a 429's detail
    /// as `(retry after N s)` after its code, so the route line's code stays
    /// the same (`ssh_key_429_cloud_rate_limited`).
    pub(super) fn retry_after(mut self, seconds: Option<u64>) -> Self {
        if let Some(seconds) = seconds.filter(|_| self.detail.contains(ANSWERED_429)) {
            self.detail.push_str(&format!(" {RETRY_AFTER_MARK}{seconds} s)"));
        }
        self
    }

    /// How long a 429 holds every later ask of the same budget: the
    /// platform's `retry-after` when it named one, else
    /// [`RATE_LIMIT_HOLD`], never more than [`MAX_RATE_LIMIT_HOLD`]. Not a 429: none.
    pub(super) fn rate_limit_hold(&self) -> Option<Duration> {
        if !self.detail.contains(ANSWERED_429) {
            return None;
        }
        let named = self
            .detail
            .split_once(RETRY_AFTER_MARK)
            .and_then(|(_, rest)| rest.split(' ').next()?.parse::<u64>().ok());
        Some(named.map_or(RATE_LIMIT_HOLD, Duration::from_secs).min(MAX_RATE_LIMIT_HOLD))
    }
}

/// A platform 429 in a [`SourceError`]'s detail ([`read_ssh_endpoint`]).
const ANSWERED_429: &str = "cmux-platform answered 429 ";
/// Where [`SourceError::retry_after`] keeps the platform's wait.
const RETRY_AFTER_MARK: &str = "(retry after ";
/// A 429 that names no wait holds asks this long: ssh-endpoint's own words
/// are "retry in a minute" (cmux-platform `SshEndpointRoute.ts`
/// `rate_limited`, whose budget `CLOUD_MUTATION_LIMIT` refills 30 a minute
/// per person, key `cloud-ssh-endpoint:<user>`).
pub(super) const RATE_LIMIT_HOLD: Duration = Duration::from_secs(60);
/// The longest a named `retry-after` holds asks.
const MAX_RATE_LIMIT_HOLD: Duration = Duration::from_secs(300);

/// cmux-platform's fixed code for a carrier key refused until the mesh's
/// access rules cover the VM (`SshEndpointRoute.ts` `mesh_pending`).
pub(super) const SSH_MESH_PENDING: &str = "cloud.machine.ssh_mesh_pending";

/// base64url (no padding) of a 32-byte key, as the platform spells it.
pub(super) fn key_text(key: &[u8; 32]) -> String {
    URL_SAFE_NO_PAD.encode(key)
}

fn key_bytes(text: &str) -> Option<[u8; 32]> {
    let bytes = URL_SAFE_NO_PAD.decode(text).ok()?;
    let key: [u8; 32] = bytes.try_into().ok()?;
    (key_text(&key) == text).then_some(key)
}

fn secret(value: &Value, name: &str) -> Result<Zeroizing<String>, String> {
    secret_up_to(value, name, MAX_SECRET_BYTES)
}

/// [`secret`] up to `max` bytes: a grant may be as long as the session
/// daemon reads (`cmux_link::carrier_grant::MAX_GRANT_BYTES`).
fn secret_up_to(value: &Value, name: &str, max: usize) -> Result<Zeroizing<String>, String> {
    let text = value.get(name).and_then(Value::as_str).ok_or(format!("{name} is missing"))?;
    if text.is_empty() || text.len() > max || !text.bytes().all(|b| (0x21..=0x7e).contains(&b)) {
        return Err(format!("{name} is not 1 to {max} visible ASCII bytes"));
    }
    Ok(Zeroizing::new(text.to_owned()))
}

/// The relay route a carrier dials: `relay+do://<host>`, or `relay+ws://`
/// only to this machine (a local relay in development and tests).
fn relay_route(text: &str) -> Result<Url, String> {
    let url = Url::parse(text).map_err(|_| "relay is not a URL".to_owned())?;
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
    let bare = url.username().is_empty()
        && url.password().is_none()
        && url.query().is_none()
        && url.fragment().is_none()
        && matches!(url.path(), "" | "/");
    match url.scheme() {
        "relay+do" if bare && url.host_str().is_some() => Ok(url),
        "relay+ws" if bare && local => Ok(url),
        _ => Err("relay is not a relay+do:// origin".into()),
    }
}

/// The `vmk` claim of a compact grant (`header.claims.signature`, base64url
/// JSON claims). Unverified: it only reports what the platform signed.
pub(super) fn grant_vmk(grant: &str) -> Option<Vmk> {
    let mut parts = grant.split('.');
    let claims = match (parts.next(), parts.next(), parts.next(), parts.next()) {
        (Some(_), Some(claims), Some(_), None) => claims,
        _ => return None,
    };
    let claims: Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(claims).ok()?).ok()?;
    Vmk::parse(claims.get("vmk")?.as_str()?)
}

/// Checks the answer's `value`.
pub(super) fn parse_answer(value: &Value) -> Result<CarrierAnswer, String> {
    let relay = relay_route(value.get("relay").and_then(Value::as_str).ok_or("relay is missing")?)?;
    let slot = value.get("slot").and_then(Value::as_str).ok_or("slot is missing")?;
    if slot.is_empty()
        || slot.len() > 128
        || !slot.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return Err("slot is not 1 to 128 base64url characters".into());
    }
    let ticket = secret(value, "ticket")?;
    let expires_at =
        value.get("expires_at").and_then(Value::as_u64).ok_or("expires_at is missing")?;
    let grant = match value.get("grant") {
        None | Some(Value::Null) => None,
        Some(_) => Some(secret_up_to(value, "grant", cmux_link::carrier_grant::MAX_GRANT_BYTES)?),
    };
    let daemon_key = value.get("daemon_key").and_then(Value::as_str).and_then(key_bytes);
    let vmk = grant.as_deref().and_then(|g| grant_vmk(g));
    let rd_link = rd_link(value);
    let ssh = ssh_candidate(value);
    Ok(CarrierAnswer {
        relay,
        slot: slot.to_owned(),
        ticket,
        expires_at,
        grant,
        daemon_key,
        vmk,
        rd_link,
        ssh,
        server_timing: None,
    })
}

/// Reads one HTTP answer: `{ok: true, value}` is the carrier; anything else
/// is a refusal, retryable on 408, 429 and 5xx (and `owner.unreachable`).
pub(super) fn read_reply(status: u16, body: &Value) -> Result<CarrierAnswer, SourceError> {
    if (200..300).contains(&status) && body.get("ok").and_then(Value::as_bool) == Some(true) {
        return parse_answer(body.get("value").unwrap_or(&Value::Null))
            .map_err(|why| SourceError::fatal(format!("the carrier answer is not valid: {why}")));
    }
    let error = body.get("error");
    let code = error.and_then(|e| e.get("code")).and_then(Value::as_str).unwrap_or("http");
    let message = error.and_then(|e| e.get("message")).and_then(Value::as_str).unwrap_or("");
    let detail = format!("cmux-platform answered {status} {code}: {message}");
    let retryable = matches!(status, 408 | 429 | 500..=599) || code == "owner.unreachable";
    Err(SourceError { retryable, detail })
}

/// Where carrier answers come from.
#[async_trait]
pub(super) trait CarrierSource: Send + Sync {
    /// A Connect ticket for `machine`, and a grant naming `noise_key` when given.
    async fn fetch(
        &self,
        machine: &str,
        noise_key: Option<&[u8; 32]>,
    ) -> Result<CarrierAnswer, SourceError>;

    /// Authorizes `public_key` (`ssh-ed25519 <base64>`) as a carrier key on
    /// `machine` for a short while: `ssh-endpoint` with `purpose:
    /// "carrier"`. A source without it has no ssh carrier.
    async fn ssh_endpoint(
        &self,
        _machine: &str,
        _public_key: &str,
    ) -> Result<SshEndpoint, SourceError> {
        Err(SourceError::fatal("this source mints no carrier ssh key"))
    }

    /// Runs `command` (`bash -c`, as the image's work user) on `machine` through the
    /// Cloud exec route (`POST /v1/cloud/machines/{id}/exec`), within `timeout`: what
    /// [`super::adopt`] uses on a machine that never registers on the relay. A source
    /// without it adopts nothing.
    async fn exec(
        &self,
        _machine: &str,
        _command: &str,
        _timeout: Duration,
    ) -> Result<ExecReply, SourceError> {
        Err(SourceError::fatal("this source runs no command"))
    }

    /// `machine`'s status (`running`, `paused`, ...) from the platform's
    /// machine read (`POST /v1/read` `cloud.machine.get`), which wakes no
    /// machine: what `carrier serve`'s quiet socket reads before it dials
    /// ([`super::serve_quiet`]). A source without it reads nothing.
    async fn machine_status(&self, _machine: &str) -> Result<String, SourceError> {
        Err(SourceError::fatal("this source reads no machine"))
    }
}

/// The machine read's answer (`{op, value: {status, ...}, stream, revision}`):
/// its status, else why there is none.
pub(super) fn read_machine_status(status: u16, body: &Value) -> Result<String, SourceError> {
    if status == 200
        && let Some(text) = body.pointer("/value/status").and_then(Value::as_str)
    {
        return Ok(text.to_owned());
    }
    let detail = format!("the machine read answered HTTP {status}");
    if matches!(status, 408 | 429 | 500..=599) {
        Err(SourceError::retry(detail))
    } else {
        Err(SourceError::fatal(detail))
    }
}

/// What an exec answered: its exit code and output.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct ExecReply {
    pub exit_code: i64,
    pub stdout: String,
    pub stderr: String,
}

/// The exec route's answer: `{exitCode, stdout, stderr}`, else its refusal
/// (`{ok: false, error: {code, message}}`) as an error.
pub(super) fn read_exec(status: u16, body: &Value) -> Result<ExecReply, SourceError> {
    if (200..300).contains(&status)
        && let Some(exit_code) = body.get("exitCode").and_then(Value::as_i64)
    {
        let text = |key: &str| body.get(key).and_then(Value::as_str).unwrap_or_default().to_owned();
        return Ok(ExecReply { exit_code, stdout: text("stdout"), stderr: text("stderr") });
    }
    let code = body.pointer("/error/code").and_then(Value::as_str).unwrap_or_default();
    let detail = format!("exec answered HTTP {status} {code}");
    if matches!(status, 408 | 429 | 500..=599) {
        Err(SourceError::retry(detail))
    } else {
        Err(SourceError::fatal(detail))
    }
}

/// Asks for the person's credential afresh, off the async runtime (it may block, as asking
/// the signed-in app does); `Err` names why there is none (signed out, no app).
pub(crate) type AskCredential = Arc<dyn Fn() -> Result<Zeroizing<String>, String> + Send + Sync>;

/// The person's credential: re-read from the file on every fetch (it may be
/// renewed), one value from the environment, or asked for on every request
/// (the cmux link's tunnel asks the signed-in app, `tunnel_keeper.rs`).
#[derive(Clone)]
pub(super) enum Credential {
    File(PathBuf),
    Value(Zeroizing<String>),
    Ask(AskCredential),
}

impl Credential {
    fn current(&self) -> Result<Zeroizing<String>, SourceError> {
        let text = match self {
            Self::Value(value) => value.clone(),
            // Asked only for a request (`HttpSource::request_credential`), never by a
            // synchronous caller, which would block on the app.
            Self::Ask(_) => {
                return Err(SourceError::fatal("the cmux credential is asked per request"));
            }
            Self::File(path) => Zeroizing::new(std::fs::read_to_string(path).map_err(|e| {
                SourceError::fatal(format!(
                    "the credential file could not be read ({:?})",
                    e.kind()
                ))
            })?),
        };
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Err(SourceError::fatal("the cmux credential is empty"));
        }
        Ok(Zeroizing::new(trimmed.to_owned()))
    }
}

/// cmux-platform over HTTPS with the person's credential.
pub(crate) struct HttpSource {
    api: String,
    credential: Credential,
    /// A credential handed over later (`carrier serve`'s stdin), used in
    /// place of `credential` from then on.
    replaced: Mutex<Option<Zeroizing<String>>>,
    /// Sent as `x-cmux-team` when set (a machine of a shared team).
    team: Option<String>,
    clients: cmux_cloud_client::connect_retry::Clients,
}

impl HttpSource {
    /// `api` is an origin checked by `secure_origin`.
    pub(super) fn new(
        api: String,
        credential: Credential,
        team: Option<String>,
    ) -> Result<Self, String> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let space = cmux_build_space::headers().map_err(|e| e.to_string())?;
        // A black-holed SYN costs 1 s per address, then a new socket (`connect_retry`); the last
        // try connects with no connect timeout. Both clients carry the space, and go through the
        // system's proxy when it names one for the platform (macOS PAC included; `cmux-proxy`).
        let clients = cmux_cloud_client::connect_retry::Clients::build(|| {
            cmux_egress::client_builder("cmux_tui::carrier::answer")
                .proxy(reqwest::Proxy::custom(cmux_proxy::proxy::http_proxy_url))
                .default_headers(space.clone())
                .redirect(reqwest::redirect::Policy::none())
                .timeout(FETCH_TIMEOUT)
                .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
        })
        .map_err(|_| "the HTTP client is unavailable".to_owned())?;
        Ok(Self { api, credential, replaced: Mutex::new(None), team, clients })
    }

    /// Every later fetch uses `token`.
    pub(super) fn replace_credential(&self, token: Zeroizing<String>) {
        *self.replaced.lock().unwrap_or_else(PoisonError::into_inner) = Some(token);
    }

    fn current(&self) -> Result<Zeroizing<String>, SourceError> {
        let replaced = self.replaced.lock().unwrap_or_else(PoisonError::into_inner).clone();
        match replaced {
            Some(token) => Ok(token),
            None => self.credential.current(),
        }
    }

    /// The credential for one request: as [`Self::current`], except that an asked one
    /// ([`Credential::Ask`]) is asked afresh, on a blocking thread.
    async fn request_credential(&self) -> Result<Zeroizing<String>, SourceError> {
        let replaced = self.replaced.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Some(token) = replaced {
            return Ok(token);
        }
        let Credential::Ask(ask) = &self.credential else { return self.credential.current() };
        let ask = Arc::clone(ask);
        let asked = tokio::task::spawn_blocking(move || ask())
            .await
            .map_err(|_| SourceError::retry("the cmux credential could not be asked for"))?;
        let token = asked.map_err(|why| SourceError::fatal(format!("no cmux sign-in: {why}")))?;
        let trimmed = token.trim();
        if trimmed.is_empty() {
            return Err(SourceError::fatal("the cmux credential is empty"));
        }
        Ok(Zeroizing::new(trimmed.to_owned()))
    }

    /// POSTs `body` to `path` on the platform with the person's credential
    /// (and the team header): the status and the JSON body (`Null` when the
    /// body is not JSON). No answer at all is a retry.
    pub(super) async fn post(&self, path: &str, body: &Value) -> Result<(u16, Value), SourceError> {
        self.post_within(path, body, FETCH_TIMEOUT).await
    }

    /// [`Self::post`] with its own `timeout` (an exec runs longer than a fetch).
    async fn post_within(
        &self,
        path: &str,
        body: &Value,
        timeout: Duration,
    ) -> Result<(u16, Value), SourceError> {
        let (status, body, _, _) = self.post_timed(path, body, timeout).await?;
        Ok((status, body))
    }

    /// [`Self::post_within`], with the answer's `server-timing` header as [`ticket_split`] reads it,
    /// and its `retry-after` in whole seconds.
    async fn post_timed(
        &self,
        path: &str,
        body: &Value,
        timeout: Duration,
    ) -> Result<(u16, Value, Option<String>, Option<u64>), SourceError> {
        let credential = self.request_credential().await?;
        // The proxy answer, asked off this thread once; later requests read it cached.
        cmux_proxy::proxy::warm(&self.api).await;
        let mut request = self
            .clients
            .fast
            .post(format!("{}{path}", self.api))
            .timeout(timeout)
            .bearer_auth(credential.as_str())
            .json(body);
        if let Some(team) = &self.team {
            request = request.header(TEAM_HEADER, team);
        }
        // Sent again only when it did not connect: no byte of it reached the platform.
        let response = cmux_cloud_client::connect_retry::send(&self.clients, request)
            .await
            .map_err(|_| SourceError::retry("cmux-platform did not answer"))?;
        let status = response.status().as_u16();
        let split = response
            .headers()
            .get("server-timing")
            .and_then(|value| value.to_str().ok())
            .and_then(ticket_split);
        let retry_after = response
            .headers()
            .get("retry-after")
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.trim().parse::<u64>().ok());
        Ok((status, response.json().await.unwrap_or(Value::Null), split, retry_after))
    }

    /// Who the current credential names, read afresh (a stdin token, else
    /// the token file re-read now, else the environment's): `sub:<sub>` for
    /// a JWT with a `sub` ([`token_subject`]), else `token:<sha-256 hex>` of
    /// the whole credential, so two opaque credentials never count as one
    /// person. `None` when there is no readable credential.
    pub(super) fn identity(&self) -> Option<String> {
        let token = self.current().ok()?;
        Some(match token_subject(&token) {
            Some(sub) => format!("sub:{sub}"),
            None => {
                use sha2::Digest as _;
                let digest = sha2::Sha256::digest(token.as_bytes());
                let hex: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
                format!("token:{hex}")
            }
        })
    }
}

/// The `sub` claim of a JWT credential, read without checking its
/// signature (the platform checks the credential; this only tells whether a
/// refreshed credential is the same person's). `None` for anything that is
/// not a JWT with a string `sub`: a JWT has exactly three segments and its
/// first is a JSON header naming an `alg`, so an opaque dotted credential
/// whose middle segment happens to decode never borrows a `sub`.
pub(super) fn token_subject(token: &str) -> Option<String> {
    let mut segments = token.split('.');
    let (Some(header), Some(payload), Some(_), None) =
        (segments.next(), segments.next(), segments.next(), segments.next())
    else {
        return None;
    };
    let decode = |segment: &str| -> Option<Value> {
        let bytes = Zeroizing::new(URL_SAFE_NO_PAD.decode(segment.trim_end_matches('=')).ok()?);
        serde_json::from_slice(&bytes).ok()
    };
    decode(header)?.get("alg")?.as_str()?;
    let claims = decode(payload)?;
    claims.get("sub")?.as_str().filter(|sub| !sub.is_empty()).map(str::to_owned)
}

#[async_trait]
impl CarrierSource for HttpSource {
    async fn fetch(
        &self,
        machine: &str,
        noise_key: Option<&[u8; 32]>,
    ) -> Result<CarrierAnswer, SourceError> {
        let body = match noise_key {
            // `bind_grant`: the Connect ticket names this grant, so the relay
            // admits the Connect only with it (cmuxterm-hq#19075); a platform
            // that does not bind answers the same unbound ticket.
            Some(key) => json!({ "noise_key": key_text(key), "bind_grant": true }),
            None => json!({}),
        };
        let (status, body, split, _) = self
            .post_timed(&format!("/v1/cloud/machines/{machine}/carrier"), &body, FETCH_TIMEOUT)
            .await?;
        let mut answer = read_reply(status, &body)?;
        answer.server_timing = split;
        Ok(answer)
    }

    async fn ssh_endpoint(
        &self,
        machine: &str,
        public_key: &str,
    ) -> Result<SshEndpoint, SourceError> {
        let body = json!({ "publicKey": public_key, "purpose": "carrier" });
        let (status, body, _, retry_after) = self
            .post_timed(&format!("/v1/cloud/machines/{machine}/ssh-endpoint"), &body, FETCH_TIMEOUT)
            .await?;
        read_ssh_endpoint(status, &body, now_unix()).map_err(|error| error.retry_after(retry_after))
    }

    async fn exec(
        &self,
        machine: &str,
        command: &str,
        timeout: Duration,
    ) -> Result<ExecReply, SourceError> {
        let ms = u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX);
        let body = json!({ "command": command, "timeoutMs": ms });
        // The request outlives the command by a little: the answer still has to come back.
        let (status, body) = self
            .post_within(
                &format!("/v1/cloud/machines/{machine}/exec"),
                &body,
                timeout + FETCH_TIMEOUT,
            )
            .await?;
        read_exec(status, &body)
    }

    async fn machine_status(&self, machine: &str) -> Result<String, SourceError> {
        let body = json!({ "op": "cloud.machine.get", "params": { "machine": machine } });
        let (status, body) = self.post("/v1/read", &body).await?;
        read_machine_status(status, &body)
    }
}

pub(super) fn now_unix() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// The relay credential for each control connect and allocation: one
/// ticket reused until [`TICKET_MARGIN_SECS`] before it expires, then a
/// fresh fetch. A ticket that names its grant (`bind_grant`, cmuxterm-hq#19075)
/// travels with that grant, which the relay spends once per lane, for at most
/// [`GRANT_LANES`] lanes: after that many allocations, or once it expires, the
/// pair is fetched afresh with the device key, which mints a new grant. An
/// unbound ticket is renewed by a ticket-only fetch, as before.
pub(super) struct TicketCache {
    source: Arc<dyn CarrierSource>,
    machine: String,
    key: [u8; 32],
    held: Mutex<Option<Held>>,
}

/// The lanes the relay admits on one grant (cmux-platform
/// workers/cmux-remote-relay/src/grant.rs `MAX_GRANT_LANES`).
pub(super) const GRANT_LANES: u32 = 4;

struct Held {
    ticket: Zeroizing<String>,
    grant: Option<Zeroizing<String>>,
    expires_at: u64,
    /// Allocations this pair was handed out for (counted only when bound).
    uses: u32,
}

impl Held {
    fn of(answer: CarrierAnswer) -> Self {
        let grant = answer.grant.filter(|_| ticket_names_grant(&answer.ticket));
        Self { ticket: answer.ticket, grant, expires_at: answer.expires_at, uses: 0 }
    }
}

/// Whether a `v2.<claims>.<mac>` relay ticket's claims name a grant. The
/// claims are not secret; the relay checks the MAC.
pub(super) fn ticket_names_grant(ticket: &str) -> bool {
    let mut parts = ticket.split('.');
    let (Some("v2"), Some(claims), Some(_), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    URL_SAFE_NO_PAD
        .decode(claims)
        .ok()
        .and_then(|claims| serde_json::from_slice::<Value>(&claims).ok())
        .is_some_and(|claims| claims.get("grant").is_some_and(Value::is_string))
}

impl TicketCache {
    pub(super) fn new(
        source: Arc<dyn CarrierSource>,
        machine: String,
        key: [u8; 32],
        first: &CarrierAnswer,
    ) -> Arc<Self> {
        Arc::new(Self { source, machine, key, held: Mutex::new(Some(Held::of(first.clone()))) })
    }

    /// A ticket that is good for at least the margin at `now` (Unix seconds).
    pub(super) fn usable(expires_at: u64, now: u64) -> bool {
        now.saturating_add(TICKET_MARGIN_SECS) < expires_at
    }

    /// The ticket alone, for a control socket's authentication: it spends no
    /// grant.
    #[cfg(test)]
    pub(super) async fn ticket(&self) -> Result<String, ()> {
        self.take(false).await.map(|credential| credential.ticket.to_string())
    }

    /// The ticket and its grant, for one lane's allocation.
    pub(super) async fn credential(&self) -> Result<BoundCredential, ()> {
        self.take(true).await
    }

    async fn take(&self, allocation: bool) -> Result<BoundCredential, ()> {
        {
            let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(pair) = held.as_mut()
                && Self::usable(pair.expires_at, now_unix())
                && (pair.grant.is_none() || !allocation || pair.uses < GRANT_LANES)
            {
                if allocation && pair.grant.is_some() {
                    pair.uses += 1;
                }
                return Ok(BoundCredential {
                    ticket: pair.ticket.clone(),
                    grant: pair.grant.clone(),
                });
            }
        }
        let bound = self
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .is_some_and(|pair| pair.grant.is_some());
        let key = bound.then_some(&self.key);
        let answer = self.source.fetch(&self.machine, key).await.map_err(|_| ())?;
        let mut pair = Held::of(answer);
        if allocation && pair.grant.is_some() {
            pair.uses = 1;
        }
        let credential = BoundCredential { ticket: pair.ticket.clone(), grant: pair.grant.clone() };
        *self.held.lock().unwrap_or_else(PoisonError::into_inner) = Some(pair);
        Ok(credential)
    }
}

/// A carrier answer handed over ahead of the first connect: the `carrier` of
/// a create's or spare claim's answer (`dial --answer-fd`, or serve's
/// `{"carrier_answer":…}` stdin line). One connect attempt takes it; every
/// later attempt asks the platform as before.
///
/// In `serve` ([`Self::for_identity`]) an answer is bound to whoever the
/// current credential named when it arrived, and only a take while that
/// credential is still current gets it: an answer handed over for one
/// person is never used for another's dial.
#[derive(Default)]
pub(super) struct Prefetched {
    held: Mutex<Option<(CarrierAnswer, Option<String>)>>,
    identity: Option<Arc<dyn Fn() -> Option<String> + Send + Sync>>,
}

impl Prefetched {
    pub(super) fn new(answer: Option<CarrierAnswer>) -> Self {
        Self { held: Mutex::new(answer.map(|answer| (answer, None))), identity: None }
    }

    /// Answers bound to the identity `identity` reads at each put and take.
    pub(super) fn for_identity(identity: Arc<dyn Fn() -> Option<String> + Send + Sync>) -> Self {
        Self { held: Mutex::new(None), identity: Some(identity) }
    }

    /// Holds `answer` for the next attempt, in place of any held one.
    pub(super) fn put(&self, answer: CarrierAnswer) {
        let owner = self.identity.as_ref().and_then(|identity| identity());
        *self.held.lock().unwrap_or_else(PoisonError::into_inner) = Some((answer, owner));
    }

    /// The held answer, once, while its ticket is good for at least the
    /// ticket margin at `now` (Unix seconds) and it has a grant. A stale or
    /// grantless one is dropped, and the attempt asks the platform. So is
    /// one bound to an identity that is not the current one (or to none).
    pub(super) fn take(&self, now: u64) -> Option<CarrierAnswer> {
        let (answer, owner) = self.held.lock().unwrap_or_else(PoisonError::into_inner).take()?;
        if let Some(identity) = &self.identity
            && (owner.is_none() || identity() != owner)
        {
            return None;
        }
        (answer.grant.is_some() && TicketCache::usable(answer.expires_at, now)).then_some(answer)
    }

    /// [`Self::take`] at the current time.
    pub(super) fn take_now(&self) -> Option<CarrierAnswer> {
        self.take(now_unix())
    }
}
