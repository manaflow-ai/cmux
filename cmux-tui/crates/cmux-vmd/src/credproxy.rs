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
mod tests {
    use super::*;
    use crate::net::Slot;

    fn rule(name: &str, secret_file: PathBuf, slots: Option<Vec<u16>>) -> Rule {
        Rule {
            name: name.into(),
            upstream: "https://api.example.com/v1".into(),
            header: "authorization".into(),
            prefix: "Bearer ".into(),
            secret_file,
            slots,
            model_wait: true,
        }
    }

    fn secret(dir: &std::path::Path, value: &str) -> PathBuf {
        let p = dir.join("secret");
        std::fs::write(&p, value).unwrap();
        p
    }

    fn tmpdir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("credproxy-{tag}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn slot_of_inverts_the_slot_addresses() {
        for n in [0u16, 1, 63, 64, 255, 4096, crate::net::MAX_SLOT] {
            let s = Slot { n };
            assert_eq!(slot_of(s.ns_ip().parse().unwrap()), Some(n), "v4 slot {n}");
            assert_eq!(slot_of(s.ns_ip6().parse().unwrap()), Some(n), "v6 slot {n}");
            assert_eq!(slot_of(s.host_ip().parse().unwrap()), None, "host side {n}");
            assert_eq!(slot_of(s.host_ip6().parse().unwrap()), None, "host side v6 {n}");
        }
        for n in [0u16, 1, 255, crate::net::MAX_SLOT] {
            let s = Slot { n };
            let v4: std::net::Ipv4Addr = s.ns_ip().parse().unwrap();
            assert_eq!(slot_of(IpAddr::V6(v4.to_ipv6_mapped())), Some(n), "v4-mapped slot {n}");
            let h: std::net::Ipv4Addr = s.host_ip().parse().unwrap();
            assert_eq!(slot_of(IpAddr::V6(h.to_ipv6_mapped())), None, "v4-mapped host side {n}");
        }
        for ip in
            ["127.0.0.1", "172.16.0.2", "10.200.0.2", "fd00:cafe::2", "::1", "::ffff:127.0.0.1"]
        {
            assert_eq!(slot_of(ip.parse().unwrap()), None, "{ip}");
        }
    }

    #[test]
    fn rules_validate() {
        let ok = r#"{"rules":[{"name":"git","upstream":"https://git.example.com/api","header":"authorization","secret_file":"/x"}]}"#;
        assert_eq!(Rules::parse(ok).unwrap().rules.len(), 1);
        for (bad, why) in [
            (
                r#"{"rules":[{"name":"g","upstream":"http://git.example.com","header":"a","secret_file":"/x"}]}"#,
                "plain http",
            ),
            (
                r#"{"rules":[{"name":"g","upstream":"http://127.0.0.1:9","header":"a","secret_file":"/x"},{"name":"g","upstream":"https://a.example","header":"a","secret_file":"/x"}]}"#,
                "twice",
            ),
            (
                r#"{"rules":[{"name":"a/b","upstream":"https://a.example","header":"a","secret_file":"/x"}]}"#,
                "name",
            ),
            (
                r#"{"rules":[{"name":"g","upstream":"https://a.example","header":"host","secret_file":"/x"}]}"#,
                "host header",
            ),
            (
                r#"{"rules":[{"name":"g","upstream":"https://a.example","header":"bad header","secret_file":"/x"}]}"#,
                "header",
            ),
            (
                r#"{"rules":[{"name":"g","upstream":"https://a.example/?k=v","header":"a","secret_file":"/x"}]}"#,
                "query",
            ),
        ] {
            assert!(Rules::parse(bad).is_err(), "{why}");
        }
    }

    #[test]
    fn plan_adds_the_credential_and_drops_the_guests() {
        let dir = tmpdir("plan");
        let p = Proxy::with_peer_slot(
            Rules { rules: vec![rule("git", secret(&dir, "s3cret\n"), Some(vec![7]))] },
            |_| Some(7),
        )
        .unwrap();
        let mut guest = HeaderMap::new();
        guest.insert("authorization", "Bearer guest-own".parse().unwrap());
        guest.insert("proxy-authorization", "x".parse().unwrap());
        guest.insert("cookie", "c=1".parse().unwrap());
        guest.insert("host", "evil.example".parse().unwrap());
        guest.insert("accept", "application/json".parse().unwrap());
        let f = p.plan("10.201.0.30".parse().unwrap(), "/git/repos/a/b?page=2", &guest).unwrap();
        assert_eq!(f.url.as_str(), "https://api.example.com/v1/repos/a/b?page=2");
        assert_eq!(f.headers.get_all("authorization").iter().count(), 1);
        assert_eq!(f.headers["authorization"], "Bearer s3cret");
        assert!(f.headers["authorization"].is_sensitive());
        assert_eq!(f.headers["accept"], "application/json");
        for gone in ["proxy-authorization", "cookie", "host"] {
            assert!(f.headers.get(gone).is_none(), "{gone}");
        }
    }

    #[test]
    fn plan_refuses() {
        let dir = tmpdir("refuse");
        let s = secret(&dir, "s3cret");
        let p = Proxy::with_peer_slot(
            Rules {
                rules: vec![rule("git", s, Some(vec![7])), rule("gone", dir.join("missing"), None)],
            },
            |ip| slot_of(ip).or(if ip.is_loopback() { Some(9) } else { None }),
        )
        .unwrap();
        let h = HeaderMap::new();
        let guest7: IpAddr = Slot { n: 7 }.ns_ip().parse().unwrap();
        let cases: &[(IpAddr, &str, StatusCode)] = &[
            ("192.0.2.1".parse().unwrap(), "/git/x", StatusCode::FORBIDDEN),
            ("127.0.0.1".parse().unwrap(), "/git/x", StatusCode::FORBIDDEN),
            (guest7, "/nope/x", StatusCode::NOT_FOUND),
            (guest7, "/git/../../etc", StatusCode::BAD_REQUEST),
            (guest7, "/git/a/%2e%2e/b", StatusCode::BAD_REQUEST),
            (guest7, "/git/a%2fb", StatusCode::BAD_REQUEST),
            (guest7, "/gone/x", StatusCode::BAD_GATEWAY),
        ];
        for (ip, target, want) in cases {
            let r = p.plan(*ip, target, &h).unwrap_err();
            assert_eq!(r.status, *want, "{ip} {target}: {}", r.message);
            assert!(!r.message.contains("s3cret"), "{target} leaks the secret");
        }
        assert!(p.plan(guest7, "/git/x", &h).is_ok());
    }

    #[tokio::test]
    async fn forwards_end_to_end_without_following_redirects() {
        use axum::routing::get;
        let upstream = Router::new()
            .route(
                "/api/echo",
                get(|h: HeaderMap| async move {
                    let auth = h.get("authorization").map(|v| v.to_str().unwrap().to_owned());
                    let cookie = h.get("cookie").is_some();
                    axum::Json(serde_json::json!({"auth": auth, "cookie": cookie}))
                }),
            )
            .route(
                "/api/away",
                get(|| async {
                    (StatusCode::FOUND, [("location", "https://elsewhere.example/")], "")
                }),
            );
        let ul = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let uaddr = ul.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(ul, upstream).await.unwrap() });

        let dir = tmpdir("e2e");
        let mut r = rule("svc", secret(&dir, "tok-1"), None);
        r.upstream = format!("http://{uaddr}/api");
        let proxy = Proxy::with_peer_slot(Rules { rules: vec![r] }, |_| Some(3)).unwrap();
        let pl = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let paddr = pl.local_addr().unwrap();
        tokio::spawn(serve(pl, proxy));

        let c = cmux_egress::client_builder("cmux_vmd::credproxy::test")
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let got: serde_json::Value = c
            .get(format!("http://{paddr}/svc/echo"))
            .header("authorization", "Bearer guest")
            .header("cookie", "a=b")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(got, serde_json::json!({"auth": "Bearer tok-1", "cookie": false}));

        // A rotation takes effect on the next request.
        std::fs::write(dir.join("secret"), "tok-2").unwrap();
        let got: serde_json::Value =
            c.get(format!("http://{paddr}/svc/echo")).send().await.unwrap().json().await.unwrap();
        assert_eq!(got["auth"], "Bearer tok-2");

        let away = c.get(format!("http://{paddr}/svc/away")).send().await.unwrap();
        assert_eq!(away.status(), StatusCode::FOUND);
        assert_eq!(away.headers()["location"], "https://elsewhere.example/");

        let missing = c.get(format!("http://{paddr}/other/x")).send().await.unwrap();
        assert_eq!(missing.status(), StatusCode::NOT_FOUND);
    }

    /// Records begin/end per slot, and whether the upstream saw the request between them.
    struct Recorder {
        log: std::sync::Mutex<Vec<String>>,
    }

    #[async_trait::async_trait]
    impl WaitHook for Recorder {
        async fn begin(&self, slot: u16) {
            self.log.lock().unwrap().push(format!("begin {slot}"));
        }
        async fn end(&self, slot: u16) {
            self.log.lock().unwrap().push(format!("end {slot}"));
        }
    }

    /// A model rule's call is bracketed by begin and end around the upstream call, end before
    /// the reply reaches the guest; a rule marked `model_wait: false` and a refused call are not.
    #[tokio::test]
    async fn a_model_call_is_bracketed_by_the_wait_hook() {
        use axum::routing::post;
        let rec = Arc::new(Recorder { log: std::sync::Mutex::new(Vec::new()) });
        let seen = Arc::clone(&rec);
        let upstream = Router::new().route(
            "/api/turn",
            post(move || {
                let seen = Arc::clone(&seen);
                async move {
                    seen.log.lock().unwrap().push("upstream".into());
                    "reply"
                }
            }),
        );
        let ul = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let uaddr = ul.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(ul, upstream).await.unwrap() });

        let dir = tmpdir("hook");
        let mut model = rule("model", secret(&dir, "k"), None);
        model.upstream = format!("http://{uaddr}/api");
        let mut git = rule("git", secret(&dir, "k"), None);
        git.upstream = format!("http://{uaddr}/api");
        git.model_wait = false;
        let proxy = Proxy::with_peer_slot(Rules { rules: vec![model, git] }, |_| Some(5))
            .unwrap()
            .with_hook(Arc::clone(&rec) as Arc<dyn WaitHook>);
        let pl = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let paddr = pl.local_addr().unwrap();
        tokio::spawn(serve(pl, proxy));
        let c = cmux_egress::client_builder("cmux_vmd::credproxy::test").build().unwrap();

        let body = c.post(format!("http://{paddr}/model/turn")).send().await.unwrap();
        assert_eq!(rec.log.lock().unwrap().clone(), ["begin 5", "upstream", "end 5"]);
        assert_eq!(body.text().await.unwrap(), "reply");

        rec.log.lock().unwrap().clear();
        c.post(format!("http://{paddr}/git/turn")).send().await.unwrap();
        assert_eq!(rec.log.lock().unwrap().clone(), ["upstream"]);

        rec.log.lock().unwrap().clear();
        let missing = c.post(format!("http://{paddr}/nope/turn")).send().await.unwrap();
        assert_eq!(missing.status(), StatusCode::NOT_FOUND);
        assert!(rec.log.lock().unwrap().is_empty());
    }

    #[test]
    fn model_wait_defaults_on() {
        let r = Rules::parse(
            r#"{"rules":[{"name":"m","upstream":"https://x.example","header":"authorization","secret_file":"/s"}]}"#,
        )
        .unwrap();
        assert!(r.rules[0].model_wait);
    }
}
