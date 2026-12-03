//! The front door: public HTTP(S) to a port inside a VM, behind a forward-auth check.
//!
//! Off by default. Rules can always be written through the API, but nothing is served until the
//! daemon is started with `--ingress-listen ADDR` (plain HTTP, behind a TLS terminator or tunnel)
//! or `--ingress-tls-listen ADDR --ingress-tls-cert PEM --ingress-tls-key PEM` (rustls; the files
//! are read again when they change, so a renewed wildcard certificate needs no restart).
//!
//! # Contract (own-host API v1 addition; cmux-platform `src/server/cloud/ownhost/API.md`)
//!
//! ```text
//! PUT    /v1/ingress/{hostname}   {vm_id, port, forward_auth_id, if_rule_id?}
//!                                 -> 200 {id, hostname, vm_id, port, forward_auth_id}
//! GET    /v1/ingress/{hostname}   -> 200 rule, or 404
//! DELETE /v1/ingress/{hostname}   -> 200 {deleted: true, ...rule}, or 404
//! GET    /v1/ingress              -> 200 {listening, forward_auth_ids, rules}
//! GET    /v1/features             -> 200 {features: [..., "ingress"]}   (server.rs)
//! ```
//!
//! - Same bearer token as every other verb. `hostname` is lowercase DNS labels, at least two,
//!   each at most 63 bytes, at most 253 bytes in all; `port` is 1-65535; `vm_id` is the own-host
//!   contract's VM id; `forward_auth_id` names an entry of `--forward-auth-config`.
//! - A PUT whose `{vm_id, port, forward_auth_id}` equals the hostname's rule answers that rule
//!   (same `id`): retries are safe. A hostname holding a different rule is `409 ingress_conflict`
//!   unless `if_rule_id` is that rule's `id` (a retarget), which replaces it under a new `id`. An
//!   unknown `vm_id` or `forward_auth_id` is `422`.
//! - Rules are kept in `<root>/ingress/rules.json` (written before the reply), so they survive a
//!   daemon restart as VMs do. A deleted VM's rules are dropped (checked every 15 s and on every
//!   request that reaches them).
//!
//! # A request
//!
//! 1. The rule for the `Host` header (on TLS, the SNI name must be the same host, else `421`). No
//!    rule: `404`.
//! 2. `GET` the forward-auth `url` with the configured secret header, `x-forwarded-proto: https`,
//!    `x-forwarded-host`, `x-forwarded-uri` (path and query), `x-forwarded-method`,
//!    `x-freestyle-tls-rule-id` and `x-cmux-ingress-rule-id` (both the rule's `id`, the id a
//!    preview grant is minted for), and the request's `cookie`, `origin`, `accept`,
//!    `sec-fetch-mode`, `sec-fetch-dest`, `upgrade` and `user-agent` (and `authorization` when
//!    the secret header is not `authorization`). This is what cmux-platform's
//!    `handlePreviewAuth` (previews/Auth.ts) reads. Redirects are not followed.
//! 3. A 2xx: the request goes to the VM's port (its guest address inside the VM's network
//!    namespace; the guest app must listen on that address, not only on loopback), with the
//!    entry's `copy_headers` from the auth answer added, as Traefik's `authResponseHeaders` does.
//!    Bodies stream both ways; a WebSocket (any `Upgrade`) is joined once the VM answers `101`.
//! 4. Anything else (the 302 to sign in with its `Set-Cookie`, the waking page's 503, a 401) is
//!    answered as the auth answered it (status, `location`, every `set-cookie`, `content-type`,
//!    `cache-control`, `retry-after`, `www-authenticate`, body) and the VM is never reached.
//!
//! Before forwarding, every client-sent `x-forwarded-*`, `forwarded`, `x-real-ip`,
//! `x-freestyle-*` and `x-cmux-ingress-*` header is dropped (and the secret header's name, when it
//! is not `authorization`), then `x-forwarded-proto: https`, `x-forwarded-host` and
//! `x-forwarded-for` are set by the daemon.
//!
//! # `--forward-auth-config`
//!
//! ```json
//! {"preview": {"url": "https://platform.example/v1/cloud/previews/auth",
//!              "secret_header_name": "authorization", "secret_scheme": "Bearer",
//!              "secret_file": "/etc/cmux-vmd/preview-auth-secret", "copy_headers": []}}
//! ```

use std::collections::BTreeMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::Context as _;
use async_trait::async_trait;
use axum::Json;
use axum::Router;
use axum::extract::{Path as AxPath, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::get;
use bytes::Bytes;
use http::HeaderMap;
use http::header::{self, HeaderName, HeaderValue};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::net::TcpStream;

use crate::server::{ApiError, ApiResult};

mod proxy;
#[cfg(test)]
mod tests;
mod tls;

pub use proxy::{serve_plain, serve_tls};
pub use tls::ReloadingCert;

/// How often deleted VMs' rules are swept and certificate files are looked at.
const SWEEP_EVERY: Duration = Duration::from_secs(15);
const CERT_CHECK_EVERY: Duration = Duration::from_secs(30);
/// The platform holds a request for a waking machine before it answers; leave it room.
const AUTH_TIMEOUT: Duration = Duration::from_secs(60);
/// Largest auth answer body passed back (a sign-in or waking page).
const AUTH_BODY_MAX: usize = 1024 * 1024;
const DIAL_TIMEOUT: Duration = Duration::from_secs(5);
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(30);
/// The public scheme: the plain listener sits behind a TLS terminator.
const PUBLIC_PROTO: &str = "https";

/// One hostname's route.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rule {
    pub id: String,
    pub hostname: String,
    pub vm_id: String,
    pub port: u16,
    pub forward_auth_id: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct PutBody {
    pub vm_id: String,
    pub port: u32,
    pub forward_auth_id: String,
    #[serde(default)]
    pub if_rule_id: Option<String>,
}

/// Why a PUT was refused.
#[derive(Debug, PartialEq, Eq)]
pub enum PutError {
    Invalid(String),
    Conflict,
    UnknownVm,
    UnknownAuth,
    /// Saving the rules failed.
    Backend(String),
}

impl From<PutError> for ApiError {
    fn from(e: PutError) -> Self {
        match e {
            PutError::Invalid(m) => ApiError(StatusCode::BAD_REQUEST, "invalid_input", m),
            PutError::Conflict => ApiError(
                StatusCode::CONFLICT,
                "ingress_conflict",
                "the hostname has a different ingress rule".into(),
            ),
            PutError::UnknownVm => {
                ApiError(StatusCode::UNPROCESSABLE_ENTITY, "vm_not_found", "no such VM".into())
            }
            PutError::UnknownAuth => ApiError(
                StatusCode::UNPROCESSABLE_ENTITY,
                "forward_auth_not_found",
                "no such forward auth".into(),
            ),
            PutError::Backend(m) => ApiError(StatusCode::INTERNAL_SERVER_ERROR, "backend", m),
        }
    }
}

/// Lowercase DNS name of at least two labels (the platform's FreestyleIngress check).
pub fn valid_hostname(h: &str) -> bool {
    let b = h.as_bytes();
    (3..=253).contains(&b.len())
        && h.contains('.')
        && h.split('.').all(|l| {
            let lb = l.as_bytes();
            !lb.is_empty()
                && lb.len() <= 63
                && lb.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
                && lb.first() != Some(&b'-')
                && lb.last() != Some(&b'-')
        })
}

/// `[A-Za-z0-9_-]{1,200}`
fn valid_auth_id(s: &str) -> bool {
    (1..=200).contains(&s.len())
        && s.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
}

fn new_rule_id() -> String {
    let hex: String = uuid::Uuid::new_v4().simple().to_string().chars().take(20).collect();
    format!("ing_{hex}")
}

/// The PUT's semantics on a table. Returns the rule and whether the table changed.
pub fn put_rule(
    rules: &mut BTreeMap<String, Rule>,
    hostname: &str,
    body: &PutBody,
    vm_known: bool,
    auth_known: bool,
    new_id: impl FnOnce() -> String,
) -> Result<(Rule, bool), PutError> {
    if !valid_hostname(hostname) {
        return Err(PutError::Invalid("bad hostname".into()));
    }
    let port = u16::try_from(body.port)
        .ok()
        .filter(|p| *p != 0)
        .ok_or_else(|| PutError::Invalid("port must be 1-65535".into()))?;
    if !crate::ownhost::valid_vm_id(&body.vm_id) {
        return Err(PutError::Invalid("bad vm_id".into()));
    }
    if !valid_auth_id(&body.forward_auth_id) {
        return Err(PutError::Invalid("bad forward_auth_id".into()));
    }
    if let Some(existing) = rules.get(hostname)
        && existing.vm_id == body.vm_id
        && existing.port == port
        && existing.forward_auth_id == body.forward_auth_id
    {
        return Ok((existing.clone(), false));
    }
    if let Some(existing) = rules.get(hostname)
        && body.if_rule_id.as_deref() != Some(existing.id.as_str())
    {
        return Err(PutError::Conflict);
    }
    if !vm_known {
        return Err(PutError::UnknownVm);
    }
    if !auth_known {
        return Err(PutError::UnknownAuth);
    }
    let rule = Rule {
        id: new_id(),
        hostname: hostname.to_owned(),
        vm_id: body.vm_id.clone(),
        port,
        forward_auth_id: body.forward_auth_id.clone(),
    };
    rules.insert(hostname.to_owned(), rule.clone());
    Ok((rule, true))
}

/// Where a VM is, for the proxy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VmTarget {
    pub slot: u16,
    pub running: bool,
}

/// The daemon's VMs as the front door sees them.
pub trait Vms: Send + Sync {
    fn lookup(&self, vm_id: &str) -> Option<VmTarget>;
}

impl Vms for crate::host::Host {
    fn lookup(&self, vm_id: &str) -> Option<VmTarget> {
        self.get(vm_id)
            .ok()
            .map(|m| VmTarget { slot: m.slot, running: m.state == crate::host::RunState::Running })
    }
}

/// Opens a connection to a port of a VM.
#[async_trait]
pub trait Dial: Send + Sync {
    async fn dial(&self, vm: &VmTarget, port: u16) -> io::Result<TcpStream>;
}

/// Connects from inside the VM's network namespace to its guest address, so the host's
/// forward chain (which drops every inbound connection to a guest) stays as it is.
pub struct NetnsDial;

#[async_trait]
impl Dial for NetnsDial {
    async fn dial(&self, vm: &VmTarget, port: u16) -> io::Result<TcpStream> {
        let ns = Path::new("/run/netns").join(crate::net::Slot { n: vm.slot }.netns());
        let guest: Ipv4Addr = crate::net::GUEST_IP.parse().map_err(io::Error::other)?;
        let addr = SocketAddr::new(IpAddr::V4(guest), port);
        let (tx, rx) = tokio::sync::oneshot::channel();
        // A thread of its own: setns changes only the calling thread, and it ends after this.
        std::thread::Builder::new().name("vmd-ingress-dial".into()).spawn(move || {
            let _ = tx.send(dial_in_netns(&ns, addr));
        })?;
        let stream = rx.await.map_err(|_| io::Error::other("dial thread ended"))??;
        stream.set_nonblocking(true)?;
        TcpStream::from_std(stream)
    }
}

fn dial_in_netns(ns: &Path, addr: SocketAddr) -> io::Result<std::net::TcpStream> {
    use std::os::fd::AsRawFd as _;
    let f = std::fs::File::open(ns)?;
    // SAFETY: a valid namespace fd; this thread is ours and ends after the connect.
    if unsafe { libc::setns(f.as_raw_fd(), libc::CLONE_NEWNET) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let s = std::net::TcpStream::connect_timeout(&addr, DIAL_TIMEOUT)?;
    s.set_nodelay(true)?;
    Ok(s)
}

#[derive(Debug, Clone, Deserialize)]
struct AuthFileEntry {
    url: String,
    #[serde(default = "default_secret_header")]
    secret_header_name: String,
    #[serde(default)]
    secret_scheme: Option<String>,
    secret_file: PathBuf,
    #[serde(default)]
    copy_headers: Vec<String>,
}

fn default_secret_header() -> String {
    "authorization".into()
}

/// One forward-auth target.
#[derive(Clone)]
pub struct ForwardAuth {
    url: reqwest::Url,
    header: HeaderName,
    value: HeaderValue,
    copy: Vec<HeaderName>,
}

impl std::fmt::Debug for ForwardAuth {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ForwardAuth").field("url", &self.url.as_str()).finish_non_exhaustive()
    }
}

impl ForwardAuth {
    pub fn new(
        url: &str,
        header: &str,
        scheme: Option<&str>,
        secret: &str,
        copy: &[String],
    ) -> anyhow::Result<Self> {
        let url = reqwest::Url::parse(url).context("forward auth url")?;
        if url.scheme() != "https" && !url.host_str().is_some_and(is_loopback_host) {
            anyhow::bail!("forward auth url must be https (or loopback)");
        }
        let secret = secret.trim();
        if secret.is_empty() {
            anyhow::bail!("forward auth secret is empty");
        }
        let header = HeaderName::try_from(header).context("secret_header_name")?;
        let raw = match scheme {
            Some(s) => format!("{s} {secret}"),
            None => secret.to_owned(),
        };
        let mut value = HeaderValue::try_from(raw).context("secret value")?;
        value.set_sensitive(true);
        let copy = copy
            .iter()
            .map(|h| HeaderName::try_from(h.as_str()).with_context(|| format!("copy header {h}")))
            .collect::<anyhow::Result<_>>()?;
        cmux_egress::allow_named(url.as_str());
        Ok(Self { url, header, value, copy })
    }
}

fn is_loopback_host(h: &str) -> bool {
    h == "localhost"
        || h.trim_start_matches('[')
            .trim_end_matches(']')
            .parse::<IpAddr>()
            .is_ok_and(|a| a.is_loopback())
}

/// Reads `--forward-auth-config`.
pub fn load_forward_auth(path: &Path) -> anyhow::Result<BTreeMap<String, ForwardAuth>> {
    let text = std::fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    let entries: BTreeMap<String, AuthFileEntry> =
        serde_json::from_str(&text).with_context(|| format!("parse {}", path.display()))?;
    let mut out = BTreeMap::new();
    for (id, e) in entries {
        if !valid_auth_id(&id) {
            anyhow::bail!("forward auth id {id:?} is not [A-Za-z0-9_-]{{1,200}}");
        }
        let secret = std::fs::read_to_string(&e.secret_file)
            .with_context(|| format!("read {}", e.secret_file.display()))?;
        let auth = ForwardAuth::new(
            &e.url,
            &e.secret_header_name,
            e.secret_scheme.as_deref(),
            &secret,
            &e.copy_headers,
        )
        .with_context(|| format!("forward auth {id}"))?;
        out.insert(id, auth);
    }
    Ok(out)
}

/// The front door's state: rules, forward-auth targets, and how VMs are reached.
pub struct Ingress {
    file: Option<PathBuf>,
    rules: Mutex<BTreeMap<String, Rule>>,
    auths: BTreeMap<String, ForwardAuth>,
    vms: Arc<dyn Vms>,
    dial: Arc<dyn Dial>,
    client: reqwest::Client,
    listening: AtomicBool,
    /// Owns the sweeper and every connection the front door serves.
    scope: cmux_scope::Scope,
}

impl Ingress {
    /// Rules from `<root>/ingress/rules.json`.
    pub fn open(
        root: &Path,
        auths: BTreeMap<String, ForwardAuth>,
        vms: Arc<dyn Vms>,
        dial: Arc<dyn Dial>,
    ) -> anyhow::Result<Arc<Self>> {
        let dir = root.join("ingress");
        std::fs::create_dir_all(&dir).with_context(|| format!("create {}", dir.display()))?;
        let file = dir.join("rules.json");
        let rules: BTreeMap<String, Rule> = match std::fs::read(&file) {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .with_context(|| format!("parse {}", file.display()))?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => BTreeMap::new(),
            Err(e) => return Err(e).with_context(|| format!("read {}", file.display())),
        };
        Self::build(Some(file), rules, auths, vms, dial)
    }

    /// No file: rules live only in memory (tests).
    pub fn in_memory(
        auths: BTreeMap<String, ForwardAuth>,
        vms: Arc<dyn Vms>,
        dial: Arc<dyn Dial>,
    ) -> anyhow::Result<Arc<Self>> {
        Self::build(None, BTreeMap::new(), auths, vms, dial)
    }

    fn build(
        file: Option<PathBuf>,
        rules: BTreeMap<String, Rule>,
        auths: BTreeMap<String, ForwardAuth>,
        vms: Arc<dyn Vms>,
        dial: Arc<dyn Dial>,
    ) -> anyhow::Result<Arc<Self>> {
        let client = cmux_egress::client_builder("cmux_vmd::ingress_auth")
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .timeout(AUTH_TIMEOUT)
            .build()
            .context("forward auth client")?;
        let ing = Arc::new(Self {
            file,
            rules: Mutex::new(rules),
            auths,
            vms,
            dial,
            client,
            listening: AtomicBool::new(false),
            scope: cmux_scope::Scope::new("cmux-vmd ingress"),
        });
        ing.sweep();
        Ok(ing)
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, BTreeMap<String, Rule>> {
        self.rules.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn persist(&self, rules: &BTreeMap<String, Rule>) -> io::Result<()> {
        let Some(file) = &self.file else { return Ok(()) };
        let tmp = file.with_extension("json.tmp");
        let bytes = serde_json::to_vec_pretty(rules).map_err(io::Error::other)?;
        {
            use std::io::Write as _;
            let mut f = std::fs::File::create(&tmp)?;
            f.write_all(&bytes)?;
            f.sync_data()?;
        }
        std::fs::rename(tmp, file)
    }

    pub fn put(&self, hostname: &str, body: &PutBody) -> Result<Rule, PutError> {
        let vm_known = self.vms.lookup(&body.vm_id).is_some();
        let auth_known = self.auths.contains_key(&body.forward_auth_id);
        let mut rules = self.lock();
        let before = rules.clone();
        let (rule, changed) =
            put_rule(&mut rules, hostname, body, vm_known, auth_known, new_rule_id)?;
        if changed && let Err(e) = self.persist(&rules) {
            *rules = before;
            return Err(PutError::Backend(e.to_string()));
        }
        Ok(rule)
    }

    pub fn get(&self, hostname: &str) -> Option<Rule> {
        self.lock().get(hostname).cloned()
    }

    pub fn delete(&self, hostname: &str) -> io::Result<Option<Rule>> {
        let mut rules = self.lock();
        let Some(rule) = rules.remove(hostname) else { return Ok(None) };
        if let Err(e) = self.persist(&rules) {
            rules.insert(hostname.to_owned(), rule);
            return Err(e);
        }
        Ok(Some(rule))
    }

    /// Drop the rules of VMs that are gone; returns how many.
    pub fn sweep(&self) -> usize {
        let mut rules = self.lock();
        let before = rules.len();
        rules.retain(|_, r| self.vms.lookup(&r.vm_id).is_some());
        let dropped = before - rules.len();
        if dropped > 0
            && let Err(e) = self.persist(&rules)
        {
            eprintln!("cmux-vmd: ingress: saving rules after a sweep failed: {e}");
        }
        dropped
    }

    /// Sweep deleted VMs' rules every [`SWEEP_EVERY`] until the process ends.
    pub fn spawn_sweeper(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        self.scope.spawn_until_cancelled("ingress-sweep", async move {
            loop {
                tokio::time::sleep(SWEEP_EVERY).await;
                let Some(ing) = weak.upgrade() else { return };
                ing.sweep();
            }
        });
    }

    pub fn status(&self) -> serde_json::Value {
        json!({
            "listening": self.listening.load(Ordering::Relaxed),
            "forward_auth_ids": self.auths.keys().collect::<Vec<_>>(),
            "rules": self.lock().len(),
        })
    }

    /// Ask `auth` about a request; the answer's status, headers and (non-2xx) body.
    pub async fn ask(
        &self,
        auth: &ForwardAuth,
        rule: &Rule,
        method: &http::Method,
        uri: &str,
        client_headers: &HeaderMap,
    ) -> Result<AuthAnswer, reqwest::Error> {
        let mut req = self.client.get(auth.url.clone());
        let mut h = HeaderMap::new();
        for name in [
            header::COOKIE,
            header::ORIGIN,
            header::ACCEPT,
            header::UPGRADE,
            header::USER_AGENT,
            HeaderName::from_static("sec-fetch-mode"),
            HeaderName::from_static("sec-fetch-dest"),
        ] {
            for v in client_headers.get_all(&name) {
                h.append(name.clone(), v.clone());
            }
        }
        if auth.header != header::AUTHORIZATION
            && let Some(v) = client_headers.get(header::AUTHORIZATION)
        {
            h.insert(header::AUTHORIZATION, v.clone());
        }
        h.insert(auth.header.clone(), auth.value.clone());
        h.insert("x-forwarded-proto", HeaderValue::from_static(PUBLIC_PROTO));
        h.insert("x-forwarded-host", hv(&rule.hostname));
        h.insert("x-forwarded-uri", hv(uri));
        h.insert("x-forwarded-method", hv(method.as_str()));
        h.insert("x-freestyle-tls-rule-id", hv(&rule.id));
        h.insert("x-cmux-ingress-rule-id", hv(&rule.id));
        req = req.headers(h);
        let mut resp = req.send().await?;
        let status = resp.status();
        let headers = resp.headers().clone();
        let mut body = Vec::new();
        if !status.is_success() {
            while let Some(chunk) = resp.chunk().await? {
                if body.len() + chunk.len() > AUTH_BODY_MAX {
                    break;
                }
                body.extend_from_slice(&chunk);
            }
        }
        Ok(AuthAnswer { status, headers, body: Bytes::from(body) })
    }
}

fn hv(s: &str) -> HeaderValue {
    HeaderValue::try_from(s).unwrap_or_else(|_| HeaderValue::from_static(""))
}

/// A forward-auth answer.
#[derive(Debug)]
pub struct AuthAnswer {
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Bytes,
}

// ---- API ----

type St = State<Arc<Ingress>>;

pub fn routes<S: Clone + Send + Sync + 'static>(ing: Arc<Ingress>) -> Router<S> {
    Router::new()
        .route("/v1/ingress", get(status))
        .route("/v1/ingress/{hostname}", get(get_rule).put(put).delete(remove))
        .with_state(ing)
}

fn rule_not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "ingress_not_found", "no ingress rule for that hostname".into())
}

async fn status(State(ing): St) -> ApiResult {
    Ok(Json(ing.status()).into_response())
}

async fn get_rule(State(ing): St, AxPath(hostname): AxPath<String>) -> ApiResult {
    ing.get(&hostname).map(|r| Json(r).into_response()).ok_or_else(rule_not_found)
}

async fn put(
    State(ing): St,
    AxPath(hostname): AxPath<String>,
    Json(b): Json<PutBody>,
) -> ApiResult {
    Ok(Json(ing.put(&hostname, &b)?).into_response())
}

async fn remove(State(ing): St, AxPath(hostname): AxPath<String>) -> ApiResult {
    let rule = ing
        .delete(&hostname)
        .map_err(|e| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "backend", e.to_string()))?
        .ok_or_else(rule_not_found)?;
    let mut v = serde_json::to_value(rule).unwrap_or_default();
    crate::set_field(&mut v, "deleted", json!(true));
    Ok(Json(v).into_response())
}
