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
use std::convert::Infallible;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, SystemTime};

use anyhow::{Context as _, anyhow};
use async_trait::async_trait;
use axum::Json;
use axum::Router;
use axum::extract::{Path as AxPath, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::get;
use bytes::Bytes;
use http::header::{self, HeaderName, HeaderValue};
use http::{HeaderMap, Request, Response};
use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt as _, Empty, Full};
use hyper::body::Incoming;
use hyper_util::rt::{TokioIo, TokioTimer};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::net::{TcpListener, TcpStream};

use crate::server::{ApiError, ApiResult};

type BoxError = Box<dyn std::error::Error + Send + Sync>;
type Body = BoxBody<Bytes, BoxError>;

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
        tokio::spawn(async move {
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

// ---- TLS ----

/// The listener's certificate, read again from its files when they change.
#[derive(Debug)]
pub struct ReloadingCert {
    cert: PathBuf,
    key: PathBuf,
    current: RwLock<Arc<rustls::sign::CertifiedKey>>,
    stamp: Mutex<(Option<SystemTime>, Option<SystemTime>)>,
}

fn mtime(p: &Path) -> Option<SystemTime> {
    std::fs::metadata(p).and_then(|m| m.modified()).ok()
}

fn load_certified(cert: &Path, key: &Path) -> anyhow::Result<rustls::sign::CertifiedKey> {
    use rustls::pki_types::pem::PemObject as _;
    use rustls::pki_types::{CertificateDer, PrivateKeyDer};
    let certs = CertificateDer::pem_file_iter(cert)
        .with_context(|| format!("read {}", cert.display()))?
        .collect::<Result<Vec<_>, _>>()
        .with_context(|| format!("parse {}", cert.display()))?;
    if certs.is_empty() {
        anyhow::bail!("no certificate in {}", cert.display());
    }
    let key =
        PrivateKeyDer::from_pem_file(key).with_context(|| format!("read {}", key.display()))?;
    let signer = rustls::crypto::ring::sign::any_supported_type(&key)
        .map_err(|e| anyhow!("unsupported key: {e}"))?;
    Ok(rustls::sign::CertifiedKey::new(certs, signer))
}

impl ReloadingCert {
    pub fn open(cert: &Path, key: &Path) -> anyhow::Result<Arc<Self>> {
        let ck = load_certified(cert, key)?;
        Ok(Arc::new(Self {
            cert: cert.to_owned(),
            key: key.to_owned(),
            current: RwLock::new(Arc::new(ck)),
            stamp: Mutex::new((mtime(cert), mtime(key))),
        }))
    }

    /// Read the files again if either changed; true when the certificate was replaced. A file
    /// that does not load leaves the one in use.
    pub fn reload_if_changed(&self) -> bool {
        let now = (mtime(&self.cert), mtime(&self.key));
        let mut stamp = self.stamp.lock().unwrap_or_else(|p| p.into_inner());
        if *stamp == now {
            return false;
        }
        match load_certified(&self.cert, &self.key) {
            Ok(ck) => {
                *self.current.write().unwrap_or_else(|p| p.into_inner()) = Arc::new(ck);
                *stamp = now;
                eprintln!("cmux-vmd: ingress: certificate reloaded from {}", self.cert.display());
                true
            }
            Err(e) => {
                eprintln!(
                    "cmux-vmd: ingress: certificate reload failed, keeping the old one: {e:#}"
                );
                false
            }
        }
    }

    pub fn spawn_watcher(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(CERT_CHECK_EVERY).await;
                let Some(c) = weak.upgrade() else { return };
                c.reload_if_changed();
            }
        });
    }

    pub fn server_config(self: &Arc<Self>) -> anyhow::Result<Arc<rustls::ServerConfig>> {
        let mut cfg = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_cert_resolver(Arc::clone(self) as Arc<dyn rustls::server::ResolvesServerCert>);
        cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(Arc::new(cfg))
    }
}

impl rustls::server::ResolvesServerCert for ReloadingCert {
    fn resolve(
        &self,
        _hello: rustls::server::ClientHello<'_>,
    ) -> Option<Arc<rustls::sign::CertifiedKey>> {
        Some(Arc::clone(&self.current.read().unwrap_or_else(|p| p.into_inner())))
    }
}

// ---- The proxy ----

/// Serve plain HTTP on `listener` until it fails.
pub async fn serve_plain(listener: TcpListener, ing: Arc<Ingress>) -> io::Result<()> {
    ing.listening.store(true, Ordering::Relaxed);
    loop {
        let (sock, peer) = listener.accept().await?;
        let ing = Arc::clone(&ing);
        tokio::spawn(async move {
            let _ = sock.set_nodelay(true);
            serve_conn(TokioIo::new(sock), ing, peer, None).await;
        });
    }
}

/// Serve HTTPS on `listener` with `cert` until it fails.
pub async fn serve_tls(
    listener: TcpListener,
    ing: Arc<Ingress>,
    cert: Arc<ReloadingCert>,
) -> anyhow::Result<()> {
    let acceptor = tokio_rustls::TlsAcceptor::from(cert.server_config()?);
    ing.listening.store(true, Ordering::Relaxed);
    loop {
        let (sock, peer) = listener.accept().await?;
        let (ing, acceptor) = (Arc::clone(&ing), acceptor.clone());
        tokio::spawn(async move {
            let _ = sock.set_nodelay(true);
            let Ok(Ok(tls)) =
                tokio::time::timeout(HEADER_READ_TIMEOUT, acceptor.accept(sock)).await
            else {
                return;
            };
            let sni = tls.get_ref().1.server_name().map(|s| s.to_ascii_lowercase());
            serve_conn(TokioIo::new(tls), ing, peer, Some(sni.unwrap_or_default())).await;
        });
    }
}

async fn serve_conn<I>(io: TokioIo<I>, ing: Arc<Ingress>, peer: SocketAddr, sni: Option<String>)
where
    I: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let svc = hyper::service::service_fn(move |req| {
        let (ing, sni) = (Arc::clone(&ing), sni.clone());
        async move { Ok::<_, Infallible>(handle(ing, peer, sni, req).await) }
    });
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_READ_TIMEOUT)
        .serve_connection(io, svc)
        .with_upgrades()
        .await;
}

fn plain(status: StatusCode, text: &'static str) -> Response<Body> {
    let mut r = Response::new(full(Bytes::from_static(text.as_bytes())));
    *r.status_mut() = status;
    r.headers_mut()
        .insert(header::CONTENT_TYPE, HeaderValue::from_static("text/plain; charset=utf-8"));
    r.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

fn full(b: Bytes) -> Body {
    Full::new(b).map_err(|never| match never {}).boxed()
}

fn empty() -> Body {
    Empty::<Bytes>::new().map_err(|never| match never {}).boxed()
}

/// The request's host: `Host` (or the URI's authority), lowercased, port and final dot cut.
fn request_host(req: &Request<Incoming>) -> Option<String> {
    let raw = req
        .headers()
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned)
        .or_else(|| req.uri().authority().map(|a| a.as_str().to_owned()))?;
    let host = match raw.rsplit_once(':') {
        Some((h, p)) if p.bytes().all(|c| c.is_ascii_digit()) => h,
        _ => raw.as_str(),
    };
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    valid_hostname(&host).then_some(host)
}

const HOP_BY_HOP: &[&str] = &[
    "connection",
    "keep-alive",
    "proxy-connection",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
];

fn strip_hop_by_hop(h: &mut HeaderMap, keep_upgrade: bool) {
    let listed: Vec<HeaderName> = h
        .get_all(header::CONNECTION)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .filter_map(|t| HeaderName::try_from(t.trim()).ok())
        .collect();
    for name in listed {
        if !(keep_upgrade && name == header::UPGRADE) {
            h.remove(name);
        }
    }
    for name in HOP_BY_HOP {
        if keep_upgrade && (*name == "upgrade" || *name == "connection") {
            continue;
        }
        h.remove(*name);
    }
}

fn spoofable(name: &str, secret: &HeaderName) -> bool {
    name.starts_with("x-forwarded-")
        || name == "forwarded"
        || name == "x-real-ip"
        || name.starts_with("x-freestyle-")
        || name.starts_with("x-cmux-ingress-")
        || (*secret != header::AUTHORIZATION && name == secret.as_str())
}

fn is_upgrade(h: &HeaderMap) -> bool {
    h.contains_key(header::UPGRADE)
        && h.get_all(header::CONNECTION)
            .iter()
            .filter_map(|v| v.to_str().ok())
            .flat_map(|v| v.split(','))
            .any(|t| t.trim().eq_ignore_ascii_case("upgrade"))
}

/// Header names passed back from a refusing auth answer.
const AUTH_PASS_BACK: &[HeaderName] = &[
    header::LOCATION,
    header::SET_COOKIE,
    header::CONTENT_TYPE,
    header::CACHE_CONTROL,
    header::RETRY_AFTER,
    header::WWW_AUTHENTICATE,
];

async fn handle(
    ing: Arc<Ingress>,
    peer: SocketAddr,
    sni: Option<String>,
    mut req: Request<Incoming>,
) -> Response<Body> {
    let Some(host) = request_host(&req) else {
        return plain(StatusCode::BAD_REQUEST, "bad host\n");
    };
    if let Some(sni) = &sni
        && *sni != host
    {
        return plain(StatusCode::MISDIRECTED_REQUEST, "the TLS name is not this host\n");
    }
    let Some(rule) = ing.get(&host) else {
        return plain(StatusCode::NOT_FOUND, "no app at this address\n");
    };
    let Some(auth) = ing.auths.get(&rule.forward_auth_id).cloned() else {
        return plain(StatusCode::SERVICE_UNAVAILABLE, "this address has no sign-in check\n");
    };
    let Some(vm) = ing.vms.lookup(&rule.vm_id) else {
        ing.sweep();
        return plain(StatusCode::NOT_FOUND, "no app at this address\n");
    };
    let uri =
        req.uri().path_and_query().map(|p| p.as_str().to_owned()).unwrap_or_else(|| "/".into());
    let answer = match ing.ask(&auth, &rule, req.method(), &uri, req.headers()).await {
        Ok(a) => a,
        Err(_) => {
            return plain(StatusCode::SERVICE_UNAVAILABLE, "the sign-in check did not answer\n");
        }
    };
    if !answer.status.is_success() {
        let mut r = Response::new(full(answer.body));
        *r.status_mut() = answer.status;
        for name in AUTH_PASS_BACK {
            for v in answer.headers.get_all(name) {
                r.headers_mut().append(name.clone(), v.clone());
            }
        }
        return r;
    }
    if !vm.running {
        return plain(StatusCode::SERVICE_UNAVAILABLE, "this machine is not running\n");
    }

    // The request as the VM gets it.
    let upgrade = is_upgrade(req.headers());
    let client_upgrade = upgrade.then(|| hyper::upgrade::on(&mut req));
    let (mut parts, body) = req.into_parts();
    let secret = auth.header.clone();
    let names: Vec<HeaderName> = parts.headers.keys().cloned().collect();
    for name in names {
        if spoofable(name.as_str(), &secret) {
            parts.headers.remove(&name);
        }
    }
    strip_hop_by_hop(&mut parts.headers, upgrade);
    for name in &auth.copy {
        parts.headers.remove(name);
        for v in answer.headers.get_all(name) {
            parts.headers.append(name.clone(), v.clone());
        }
    }
    parts.headers.insert("x-forwarded-proto", HeaderValue::from_static(PUBLIC_PROTO));
    parts.headers.insert("x-forwarded-host", hv(&host));
    parts.headers.insert("x-forwarded-for", hv(&peer.ip().to_string()));
    parts.uri = match uri.parse() {
        Ok(u) => u,
        Err(_) => return plain(StatusCode::BAD_REQUEST, "bad path\n"),
    };
    parts.version = http::Version::HTTP_11;
    let out = Request::from_parts(parts, body);

    let stream = match ing.dial.dial(&vm, rule.port).await {
        Ok(s) => s,
        Err(_) => return plain(StatusCode::BAD_GATEWAY, "the app is not answering on its port\n"),
    };
    let Ok((mut sender, conn)) = hyper::client::conn::http1::handshake(TokioIo::new(stream)).await
    else {
        return plain(StatusCode::BAD_GATEWAY, "the app is not answering on its port\n");
    };
    tokio::spawn(async move {
        let _ = conn.with_upgrades().await;
    });
    let mut resp = match sender.send_request(out).await {
        Ok(r) => r,
        Err(_) => return plain(StatusCode::BAD_GATEWAY, "the app closed the connection\n"),
    };
    if resp.status() == StatusCode::SWITCHING_PROTOCOLS
        && let Some(client_upgrade) = client_upgrade
    {
        let vm_upgrade = hyper::upgrade::on(&mut resp);
        tokio::spawn(async move {
            if let (Ok(c), Ok(v)) = tokio::join!(client_upgrade, vm_upgrade) {
                let (mut c, mut v) = (TokioIo::new(c), TokioIo::new(v));
                let _ = tokio::io::copy_bidirectional(&mut c, &mut v).await;
            }
        });
        let (parts, _) = resp.into_parts();
        return Response::from_parts(parts, empty());
    }
    let (mut parts, body) = resp.into_parts();
    strip_hop_by_hop(&mut parts.headers, false);
    Response::from_parts(parts, body.map_err(|e| Box::new(e) as BoxError).boxed())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn body(vm: &str, port: u32, auth: &str, if_id: Option<&str>) -> PutBody {
        PutBody {
            vm_id: vm.into(),
            port,
            forward_auth_id: auth.into(),
            if_rule_id: if_id.map(str::to_owned),
        }
    }

    fn ids() -> impl FnMut() -> String {
        let mut n = 0;
        move || {
            n += 1;
            format!("ing_{n}")
        }
    }

    #[test]
    fn put_is_idempotent_conflicts_and_retargets() {
        let mut t = BTreeMap::new();
        let mut next = ids();
        let (a, changed) = put_rule(
            &mut t,
            "app.example.dev",
            &body("vm1", 3000, "p", None),
            true,
            true,
            &mut next,
        )
        .unwrap();
        assert!(changed);
        assert_eq!(a.id, "ing_1");
        // Same body: same rule, no write.
        let (again, changed) = put_rule(
            &mut t,
            "app.example.dev",
            &body("vm1", 3000, "p", None),
            true,
            true,
            &mut next,
        )
        .unwrap();
        assert_eq!((again, changed), (a.clone(), false));
        // Another target without the rule's id: conflict.
        assert_eq!(
            put_rule(
                &mut t,
                "app.example.dev",
                &body("vm2", 3000, "p", None),
                true,
                true,
                &mut next
            ),
            Err(PutError::Conflict)
        );
        assert_eq!(
            put_rule(
                &mut t,
                "app.example.dev",
                &body("vm2", 3000, "p", Some("ing_other")),
                true,
                true,
                &mut next
            ),
            Err(PutError::Conflict)
        );
        // A retarget naming the rule's id: a new id.
        let (b, changed) = put_rule(
            &mut t,
            "app.example.dev",
            &body("vm2", 8080, "p", Some("ing_1")),
            true,
            true,
            &mut next,
        )
        .unwrap();
        assert!(changed);
        assert_eq!((b.id.as_str(), b.vm_id.as_str(), b.port), ("ing_2", "vm2", 8080));
        assert_eq!(t.len(), 1);
    }

    #[test]
    fn put_refuses_unknown_and_invalid() {
        let mut t = BTreeMap::new();
        let mut next = ids();
        let b = body("vm1", 3000, "p", None);
        assert_eq!(put_rule(&mut t, "a.dev", &b, false, true, &mut next), Err(PutError::UnknownVm));
        assert_eq!(
            put_rule(&mut t, "a.dev", &b, true, false, &mut next),
            Err(PutError::UnknownAuth)
        );
        for host in ["nodot", "UPPER.dev", "-a.dev", "a..dev", "a.dev-", "a_b.dev"] {
            assert!(
                matches!(
                    put_rule(&mut t, host, &b, true, true, &mut next),
                    Err(PutError::Invalid(_))
                ),
                "{host}"
            );
        }
        for port in [0, 65536] {
            assert!(matches!(
                put_rule(&mut t, "a.dev", &body("vm1", port, "p", None), true, true, &mut next),
                Err(PutError::Invalid(_))
            ));
        }
        assert!(matches!(
            put_rule(&mut t, "a.dev", &body("bad id", 1, "p", None), true, true, &mut next),
            Err(PutError::Invalid(_))
        ));
        assert!(t.is_empty());
    }

    #[test]
    fn spoofed_headers_are_named() {
        let secret = HeaderName::from_static("x-preview-secret");
        for n in [
            "x-forwarded-for",
            "x-forwarded-host",
            "forwarded",
            "x-real-ip",
            "x-freestyle-tls-rule-id",
            "x-cmux-ingress-rule-id",
            "x-preview-secret",
        ] {
            assert!(spoofable(n, &secret), "{n}");
        }
        assert!(!spoofable("authorization", &header::AUTHORIZATION));
        assert!(!spoofable("cookie", &secret));
    }

    #[test]
    fn hop_by_hop_keeps_upgrade_only_for_upgrades() {
        let mut h = HeaderMap::new();
        h.insert(header::CONNECTION, HeaderValue::from_static("upgrade, x-drop"));
        h.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
        h.insert("x-drop", HeaderValue::from_static("1"));
        h.insert("keep-alive", HeaderValue::from_static("timeout=5"));
        assert!(is_upgrade(&h));
        let mut up = h.clone();
        strip_hop_by_hop(&mut up, true);
        assert!(up.contains_key(header::UPGRADE) && up.contains_key(header::CONNECTION));
        assert!(!up.contains_key("x-drop") && !up.contains_key("keep-alive"));
        strip_hop_by_hop(&mut h, false);
        assert!(!h.contains_key(header::UPGRADE) && !h.contains_key(header::CONNECTION));
    }
}
