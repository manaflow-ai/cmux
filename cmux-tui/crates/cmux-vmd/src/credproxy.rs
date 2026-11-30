//! The host-side credential proxy: a guest calls an upstream API through the host, and the host
//! adds the credential, so the guest never holds the secret.
//!
//! A guest asks for `http://<proxy>/<rule>/<path>?<query>`. The proxy finds the rule by name, checks
//! that the asking slot may use it (the slot comes from the connection's source address, which the
//! guest's own namespace NATs to its slot's veth address, so a guest cannot claim another slot), and
//! forwards the request to `<upstream>/<path>?<query>` with the rule's header set from its secret
//! file. The guest's own copy of that header, its `Host`, `Proxy-Authorization`, `Cookie` and the
//! hop-by-hop headers are dropped. Redirects are passed back, never followed, so the credential
//! goes to the upstream the rule names and nowhere else.
//!
//! The secret file is read on every request: a rotation takes effect on the next call, with no
//! restart. Errors never carry the secret; they name the rule and the file.
//!
//! Rules (JSON, one file the operator writes, 0600):
//!
//! ```json
//! {"rules": [{"name": "git", "upstream": "https://git.example.com/api",
//!             "header": "authorization", "prefix": "Bearer ",
//!             "secret_file": "/etc/cmux-vmd/creds/git", "slots": [3, 4]}]}
//! ```
//!
//! `slots` absent lets every slot use the rule. `model_wait` (default true) marks a rule whose calls
//! are model turns: while one is in flight the proxy's [`WaitHook`] may pause the asking guest
//! (cmux-vmd pauses it in memory, P2) and resumes it before the reply goes back.
//!
//! `slots` absent lets every slot use the rule. An upstream must be `https`, except a loopback one
//! (tests, a sidecar on the host).

use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use axum::Router;
use axum::body::Body;
use axum::extract::{ConnectInfo, State};
use axum::http::{HeaderMap, HeaderName, HeaderValue, Request, Response, StatusCode};
use serde::Deserialize;

/// Largest request or response body the proxy carries (bytes).
pub const MAX_BODY: usize = 64 << 20;

/// Headers never forwarded: hop-by-hop ones (RFC 9110 7.6.1), the guest's idea of the host, and
/// the ways a guest could hand the upstream a credential of its own choosing.
const DROPPED: &[&str] = &[
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "host",
    "cookie",
    "content-length",
];

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Rule {
    pub name: String,
    pub upstream: String,
    pub header: String,
    #[serde(default)]
    pub prefix: String,
    pub secret_file: PathBuf,
    #[serde(default)]
    pub slots: Option<Vec<u16>>,
    /// Calls through this rule are model turns the guest blocks on ([`WaitHook`]).
    #[serde(default = "yes")]
    pub model_wait: bool,
}

fn yes() -> bool {
    true
}

/// Told when a guest starts and ends waiting on a model call, so the host can pause the guest
/// for the wait. `end` runs before the reply is written back, so a paused guest is running
/// again when its reply arrives.
#[async_trait::async_trait]
pub trait WaitHook: Send + Sync {
    async fn begin(&self, slot: u16);
    async fn end(&self, slot: u16);
}

#[async_trait::async_trait]
impl WaitHook for crate::host::Host {
    async fn begin(&self, slot: u16) {
        self.model_wait_begin(slot).await;
    }
    async fn end(&self, slot: u16) {
        self.model_wait_end(slot).await;
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Rules {
    pub rules: Vec<Rule>,
}

impl Rules {
    pub fn parse(json: &str) -> Result<Rules> {
        let rules: Rules = serde_json::from_str(json).context("credential proxy rules")?;
        rules.validate()?;
        Ok(rules)
    }

    pub fn load(path: &std::path::Path) -> Result<Rules> {
        let text =
            std::fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
        Rules::parse(&text)
    }

    pub fn validate(&self) -> Result<()> {
        let mut seen = std::collections::HashSet::new();
        for r in &self.rules {
            if r.name.is_empty()
                || !r.name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
            {
                bail!("rule name {:?}: use letters, digits, - and _", r.name);
            }
            if !seen.insert(r.name.as_str()) {
                bail!("rule {:?} is named twice", r.name);
            }
            let url = reqwest::Url::parse(&r.upstream)
                .with_context(|| format!("rule {:?}: upstream {:?}", r.name, r.upstream))?;
            let Some(host) = url.host_str() else {
                bail!("rule {:?}: upstream has no host", r.name);
            };
            let host = host.trim_start_matches('[').trim_end_matches(']');
            let loopback =
                host == "localhost" || host.parse::<IpAddr>().is_ok_and(|a| a.is_loopback());
            if url.scheme() != "https" && !(url.scheme() == "http" && loopback) {
                bail!("rule {:?}: upstream must be https (http only for loopback)", r.name);
            }
            if url.query().is_some() || url.fragment().is_some() {
                bail!("rule {:?}: upstream carries a query or fragment", r.name);
            }
            HeaderName::from_bytes(r.header.as_bytes())
                .with_context(|| format!("rule {:?}: header {:?}", r.name, r.header))?;
            if r.header.eq_ignore_ascii_case("host") {
                bail!("rule {:?}: the credential cannot go in Host", r.name);
            }
        }
        Ok(())
    }
}

/// The slot whose guest sent from `ip`: guests reach the host from their namespace's veth address
/// ([`crate::net::Slot::ns_ip`], `ns_ip6`), never from anything else. The listener is a dual-stack
/// `[::]` socket, so a v4 guest arrives as `::ffff:10.201.x.y`: that is its v4 address.
pub fn slot_of(ip: IpAddr) -> Option<u16> {
    let slot = match ip.to_canonical() {
        IpAddr::V4(a) => {
            let o = a.octets();
            if o[0] != 10 || o[1] != 201 {
                return None;
            }
            let base = u32::from(o[2]) << 8 | u32::from(o[3]);
            if base % 4 != 2 {
                return None;
            }
            u16::try_from(base / 4).ok()?
        }
        IpAddr::V6(a) => {
            let s = a.segments();
            if s[0] != 0xfd01 || s[1] != 0xcafe || s[3..7] != [0, 0, 0, 0] || s[7] != 2 {
                return None;
            }
            s[2]
        }
    };
    (slot <= crate::net::MAX_SLOT).then_some(slot)
}

/// Why a request was refused; the reply's status and a line without any secret in it.
#[derive(Debug, PartialEq, Eq)]
pub struct Refusal {
    pub status: StatusCode,
    pub message: String,
}

fn refuse(status: StatusCode, message: impl Into<String>) -> Refusal {
    Refusal { status, message: message.into() }
}

/// Where one guest request goes and with which headers (the credential added).
#[derive(Debug)]
pub struct Forward {
    pub url: reqwest::Url,
    pub headers: HeaderMap,
    /// The asking slot, and whether the rule's calls are model waits.
    pub slot: u16,
    pub model_wait: bool,
}

pub struct Proxy {
    rules: HashMap<String, Rule>,
    client: reqwest::Client,
    peer_slot: fn(IpAddr) -> Option<u16>,
    hook: std::sync::OnceLock<Arc<dyn WaitHook>>,
}

impl Proxy {
    pub fn new(rules: Rules) -> Result<Arc<Proxy>> {
        Proxy::with_peer_slot(rules, slot_of)
    }

    /// [`Proxy::new`] that maps a peer to a slot with `peer_slot` (tests, where the peer is loopback).
    pub fn with_peer_slot(
        rules: Rules,
        peer_slot: fn(IpAddr) -> Option<u16>,
    ) -> Result<Arc<Proxy>> {
        rules.validate()?;
        for r in &rules.rules {
            cmux_egress::allow_named(&r.upstream);
        }
        let client = cmux_egress::client_builder("cmux_vmd::credproxy")
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .context("credential proxy client")?;
        let rules = rules.rules.into_iter().map(|r| (r.name.clone(), r)).collect();
        Ok(Arc::new(Proxy { rules, client, peer_slot, hook: std::sync::OnceLock::new() }))
    }

    /// The proxy with `hook` told of every model wait (cmux-vmd passes its [`crate::host::Host`]).
    /// The first hook set wins; a later one is ignored.
    pub fn with_hook(self: Arc<Self>, hook: Arc<dyn WaitHook>) -> Arc<Proxy> {
        let _ = self.hook.set(hook);
        self
    }

    /// Resolve a guest's request target (`/<rule>/<path>?<query>`) from `peer` into the upstream
    /// URL and headers, the credential added. Pure but for reading the rule's secret file.
    pub fn plan(&self, peer: IpAddr, target: &str, guest: &HeaderMap) -> Result<Forward, Refusal> {
        let slot = (self.peer_slot)(peer)
            .ok_or_else(|| refuse(StatusCode::FORBIDDEN, "not a guest address"))?;
        let (path, query) = target.split_once('?').map_or((target, None), |(p, q)| (p, Some(q)));
        let path = path.strip_prefix('/').unwrap_or(path);
        let (name, rest) = path.split_once('/').unwrap_or((path, ""));
        let rule = self
            .rules
            .get(name)
            .ok_or_else(|| refuse(StatusCode::NOT_FOUND, format!("no credential rule {name:?}")))?;
        if let Some(slots) = &rule.slots
            && !slots.contains(&slot)
        {
            return Err(refuse(
                StatusCode::FORBIDDEN,
                format!("slot {slot} may not use rule {name:?}"),
            ));
        }
        if rest.split('/').any(|seg| seg == ".." || seg == "." || seg.contains('\\'))
            || rest.to_ascii_lowercase().contains("%2e")
            || rest.to_ascii_lowercase().contains("%2f")
        {
            return Err(refuse(StatusCode::BAD_REQUEST, "path leaves the rule's upstream"));
        }
        let base = rule.upstream.trim_end_matches('/');
        let mut url = reqwest::Url::parse(&format!("{base}/{rest}"))
            .map_err(|e| refuse(StatusCode::BAD_REQUEST, format!("bad path: {e}")))?;
        url.set_query(query);
        let secret = std::fs::read_to_string(&rule.secret_file).map_err(|e| {
            refuse(
                StatusCode::BAD_GATEWAY,
                format!(
                    "rule {name:?}: secret {} unreadable: {}",
                    rule.secret_file.display(),
                    e.kind()
                ),
            )
        })?;
        let secret = secret.trim();
        if secret.is_empty() {
            return Err(refuse(
                StatusCode::BAD_GATEWAY,
                format!("rule {name:?}: secret {} is empty", rule.secret_file.display()),
            ));
        }
        let header = HeaderName::from_bytes(rule.header.as_bytes())
            .map_err(|_| refuse(StatusCode::INTERNAL_SERVER_ERROR, "bad rule header"))?;
        let mut value =
            HeaderValue::from_str(&format!("{}{secret}", rule.prefix)).map_err(|_| {
                refuse(
                    StatusCode::BAD_GATEWAY,
                    format!("rule {name:?}: secret is not a header value"),
                )
            })?;
        value.set_sensitive(true);
        let mut headers = HeaderMap::new();
        for (k, v) in guest {
            if DROPPED.contains(&k.as_str())
                || *k == header
                || k.as_str().eq_ignore_ascii_case("authorization")
            {
                continue;
            }
            headers.append(k.clone(), v.clone());
        }
        headers.insert(header, value);
        Ok(Forward { url, headers, slot, model_wait: rule.model_wait })
    }

    async fn handle(&self, peer: SocketAddr, req: Request<Body>) -> Response<Body> {
        match self.forward(peer, req).await {
            Ok(resp) => resp,
            Err(r) => {
                eprintln!("cmux-vmd: credproxy refused {peer}: {}", r.message);
                let mut resp = Response::new(Body::from(format!("{}\n", r.message)));
                *resp.status_mut() = r.status;
                resp
            }
        }
    }

    async fn forward(
        &self,
        peer: SocketAddr,
        req: Request<Body>,
    ) -> Result<Response<Body>, Refusal> {
        let target = req.uri().path_and_query().map_or("/", |p| p.as_str()).to_owned();
        let plan = self.plan(peer.ip(), &target, req.headers())?;
        let method = req.method().clone();
        let body = axum::body::to_bytes(req.into_body(), MAX_BODY)
            .await
            .map_err(|_| refuse(StatusCode::PAYLOAD_TOO_LARGE, "request body over the limit"))?;
        // The guest has sent its whole request and now blocks on the reply: a model wait.
        let hook = self.hook.get().filter(|_| plan.model_wait);
        let slot = plan.slot;
        if let Some(h) = hook {
            h.begin(slot).await;
        }
        let res = self.upstream(method, plan, body).await;
        if let Some(h) = hook {
            h.end(slot).await;
        }
        res
    }

    /// Send one planned request upstream and read its whole reply.
    async fn upstream(
        &self,
        method: http::Method,
        plan: Forward,
        body: bytes::Bytes,
    ) -> Result<Response<Body>, Refusal> {
        let up = self
            .client
            .request(method, plan.url)
            .headers(plan.headers)
            .body(body)
            .send()
            .await
            .map_err(|e| {
                refuse(StatusCode::BAD_GATEWAY, format!("upstream: {}", e.without_url()))
            })?;
        let status = up.status();
        let mut headers = up.headers().clone();
        for h in DROPPED {
            headers.remove(*h);
        }
        headers.remove("set-cookie");
        let bytes = up.bytes().await.map_err(|e| {
            refuse(StatusCode::BAD_GATEWAY, format!("upstream body: {}", e.without_url()))
        })?;
        if bytes.len() > MAX_BODY {
            return Err(refuse(StatusCode::BAD_GATEWAY, "upstream body over the limit"));
        }
        let mut resp = Response::new(Body::from(bytes));
        *resp.status_mut() = status;
        *resp.headers_mut() = headers;
        Ok(resp)
    }
}

/// The proxy as a router; serve it with `into_make_service_with_connect_info::<SocketAddr>()`.
pub fn router(proxy: Arc<Proxy>) -> Router {
    Router::new()
        .fallback(
            |State(p): State<Arc<Proxy>>,
             ConnectInfo(peer): ConnectInfo<SocketAddr>,
             req: Request<Body>| async move { p.handle(peer, req).await },
        )
        .with_state(proxy)
}

/// Serve `proxy` on `listener` until the task is dropped.
pub async fn serve(listener: tokio::net::TcpListener, proxy: Arc<Proxy>) -> Result<()> {
    axum::serve(listener, router(proxy).into_make_service_with_connect_info::<SocketAddr>())
        .await?;
    Ok(())
}

#[cfg(test)]
#[path = "credproxy_tests.rs"]
mod tests;
