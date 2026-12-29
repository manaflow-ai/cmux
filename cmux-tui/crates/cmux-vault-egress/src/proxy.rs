//! The listener: `CONNECT` only. Intercepted hosts get the header rewrite;
//! every other host a blind tunnel (never the held hub, [`Hold`]).

use std::collections::HashMap;
use std::convert::Infallible;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use cmux_scope::Scope;
use http::{HeaderValue, Method, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Full, combinators::BoxBody};
use hyper::body::Incoming;
use hyper::client::conn::http1::SendRequest;
use hyper::service::service_fn;
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, Semaphore, oneshot};
use tokio::task::AbortHandle;
use tokio_rustls::{TlsAcceptor, TlsConnector};

use crate::ca::Authority;
use crate::hold::Hold;
use crate::substitute::{Policy, dns_name};

const HEADER_TIMEOUT: Duration = Duration::from_secs(30);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const TLS_TIMEOUT: Duration = Duration::from_secs(15);
/// Most client connections served at once; more wait for a slot.
const MAX_CONNECTIONS: usize = 512;

/// Where a `CONNECT` target resolves.
pub enum Resolver {
    /// DNS, then loopback, link-local, unspecified, multicast and broadcast
    /// addresses are refused.
    Dns,
    /// Fixed answers and nothing else (tests): no lookup, no address filter.
    Fixed(HashMap<(String, u16), SocketAddr>),
}

pub struct Config {
    /// The secrets now: called for every request.
    pub policy: Arc<dyn Fn() -> Arc<Policy> + Send + Sync>,
    pub authority: Arc<Authority>,
    /// The upstream TLS client: OS roots ([`upstream_tls_from_os`]).
    pub upstream_tls: Arc<rustls::ClientConfig>,
    pub resolver: Resolver,
    /// Model requests to these hosts are held through refusals ([`Hold`]).
    pub hold: Option<Hold>,
}

impl Config {
    fn holds(&self, host: &str, port: u16) -> bool {
        self.hold.as_ref().is_some_and(|h| (h.applies)(host, port))
    }
}

/// A TLS client verifying servers against the OS trust store, HTTP/1.1.
pub fn upstream_tls_from_os() -> io::Result<Arc<rustls::ClientConfig>> {
    let mut roots = rustls::RootCertStore::empty();
    let found = rustls_native_certs::load_native_certs();
    for cert in found.certs {
        let _ = roots.add(cert);
    }
    if roots.is_empty() {
        return Err(io::Error::other("no OS trust roots"));
    }
    upstream_tls_with_roots(roots)
}

/// A TLS client trusting `roots` only, HTTP/1.1.
pub fn upstream_tls_with_roots(
    roots: rustls::RootCertStore,
) -> io::Result<Arc<rustls::ClientConfig>> {
    let provider = crate::ca::crypto_provider();
    let mut config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(io::Error::other)?
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(Arc::new(config))
}

/// A loopback listener on a free port.
pub async fn bind() -> io::Result<TcpListener> {
    TcpListener::bind((IpAddr::from([127, 0, 0, 1]), 0)).await
}

/// Serve until the listener fails or the future is dropped (which drops
/// every connection task's handle; tasks end with their sockets).
pub async fn serve(listener: TcpListener, config: Arc<Config>) -> io::Result<()> {
    let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    loop {
        let permit = slots.clone().acquire_owned().await.map_err(io::Error::other)?;
        let (stream, _) = match listener.accept().await {
            Ok(pair) => pair,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::ConnectionAborted
                        | io::ErrorKind::ConnectionReset
                        | io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Err(e) if e.raw_os_error() == Some(24) || e.raw_os_error() == Some(23) => {
                // Out of descriptors: wait and accept again.
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
            Err(e) => return Err(e),
        };
        let config = config.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let _ = stream.set_nodelay(true);
            let service = service_fn(move |req| connect(req, config.clone()));
            let _ = hyper::server::conn::http1::Builder::new()
                .timer(TokioTimer::new())
                .header_read_timeout(HEADER_TIMEOUT)
                .serve_connection(TokioIo::new(stream), service)
                .with_upgrades()
                .await;
        });
    }
}

pub(crate) type Body = BoxBody<Bytes, hyper::Error>;

fn status(code: StatusCode, reason: &'static str) -> Response<Body> {
    let mut response = Response::new(
        Full::new(Bytes::from_static(reason.as_bytes())).map_err(|never| match never {}).boxed(),
    );
    *response.status_mut() = code;
    response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("text/plain"));
    response
}

/// `host:port` of a CONNECT target, host lowercased. Bracketed IPv6 is kept.
fn target(req: &Request<Incoming>) -> Option<(String, u16)> {
    let authority = req.uri().authority()?;
    if authority.as_str().contains('@') {
        return None;
    }
    let port = authority.port_u16()?;
    let host = authority.host().trim_start_matches('[').trim_end_matches(']');
    (!host.is_empty() && port != 0).then(|| (host.to_ascii_lowercase(), port))
}

async fn connect(
    req: Request<Incoming>,
    config: Arc<Config>,
) -> Result<Response<Body>, Infallible> {
    if req.method() != Method::CONNECT {
        return Ok(status(
            StatusCode::METHOD_NOT_ALLOWED,
            "this proxy serves HTTPS CONNECT only\n",
        ));
    }
    let Some((host, port)) = target(&req) else {
        return Ok(status(StatusCode::BAD_REQUEST, "invalid CONNECT target\n"));
    };
    // A held host (the joined hub) is always intercepted, even when the policy does not serve
    // its credential just now (a daemon restart before the flag is back, a credential that does
    // not read): its model requests then wait for the fill and are answered 503 with
    // `Retry-After` when it never comes (`vault.egress_unfilled`). A blind tunnel there carried
    // the placeholder on every request for the connection's life, each answered 503 "sent the
    // call without its machine credential" (fs-agent-lane-10, 2026-11-29: 23 503s in 4
    // sessions, retried every 5-6 min for 40 min, after one daemon restart).
    let is_dns = dns_name(&host);
    let held = is_dns && config.holds(&host, port);
    let served = is_dns && (config.policy)().intercepts(&host, port);
    if held && !served {
        tracing::warn!(host = %host, port, code = "vault.egress_hub_not_served", "vault egress: hub CONNECT intercepted before its credential is served");
    }
    let intercept = served || held;
    let upstream = match open(&config.resolver, &host, port, intercept).await {
        Ok(stream) => Some(stream),
        Err(Refused::Denied) => {
            return Ok(status(StatusCode::FORBIDDEN, "destination is not a public address\n"));
        }
        Err(Refused::Unreachable) if held => None,
        Err(Refused::Unreachable) => {
            return Ok(status(StatusCode::BAD_GATEWAY, "destination unreachable\n"));
        }
    };
    tokio::spawn(async move {
        let Ok(upgraded) = hyper::upgrade::on(req).await else { return };
        let client = TokioIo::new(upgraded);
        if intercept {
            let _ = intercepted(client, upstream, held, host, port, config).await;
        } else if let Some(mut upstream) = upstream {
            let mut client = client;
            let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
        }
    });
    Ok(Response::new(Full::new(Bytes::new()).map_err(|never| match never {}).boxed()))
}

enum Refused {
    Denied,
    Unreachable,
}

/// A destination this proxy connects to: never loopback, link-local (cloud
/// metadata), unspecified, multicast or broadcast, IPv4-mapped included.
/// An intercepted connection (one a value may go out on) must also reach a
/// globally routed address: no private (RFC 1918), shared (CGNAT, tailnet),
/// benchmarking or IETF-reserved IPv4, no cloud host endpoint (Azure's
/// 168.63.129.16) and no unique-local IPv6, so a name rebound into the
/// machine's network never gets a value. IPv6 forms that embed an IPv4
/// address (mapped, NAT64, 6to4) are judged by that address. A blind tunnel
/// may reach internal addresses, as the agent could without the proxy.
fn reachable(addr: &SocketAddr, intercept: bool) -> bool {
    let ip = match addr.ip() {
        IpAddr::V6(v6) => embedded_v4(&v6).map_or(IpAddr::V6(v6), IpAddr::V4),
        ip => ip,
    };
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, c, _] = v4.octets();
            let never = v4.is_loopback()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_multicast()
                || v4.is_broadcast()
                || a == 0;
            let internal = v4.is_private()
                || (a == 100 && (b & 0xc0) == 64)
                || (a == 198 && (b & 0xfe) == 18)
                || (a == 192 && b == 0 && c == 0)
                || v4.octets() == [168, 63, 129, 16]
                || a >= 240;
            !(never || (intercept && internal))
        }
        IpAddr::V6(v6) => {
            let never = v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || v6.is_unicast_link_local();
            let first = v6.segments()[0];
            let internal = (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfec0;
            !(never || (intercept && internal))
        }
    }
}

/// The IPv4 address an IPv6 one carries: IPv4-mapped, NAT64 (64:ff9b::/96)
/// or 6to4 (2002::/16).
fn embedded_v4(v6: &std::net::Ipv6Addr) -> Option<std::net::Ipv4Addr> {
    if let Some(v4) = v6.to_ipv4_mapped() {
        return Some(v4);
    }
    let s = v6.segments();
    let pair = |hi: u16, lo: u16| {
        std::net::Ipv4Addr::new((hi >> 8) as u8, hi as u8, (lo >> 8) as u8, lo as u8)
    };
    if s[..6] == [0x64, 0xff9b, 0, 0, 0, 0] {
        return Some(pair(s[6], s[7]));
    }
    (s[0] == 0x2002).then(|| pair(s[1], s[2]))
}

async fn open(
    resolver: &Resolver,
    host: &str,
    port: u16,
    intercept: bool,
) -> Result<TcpStream, Refused> {
    let addrs: Vec<SocketAddr> = match resolver {
        Resolver::Fixed(map) => map.get(&(host.to_owned(), port)).copied().into_iter().collect(),
        Resolver::Dns => {
            let found =
                tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::lookup_host((host, port)))
                    .await
                    .map_err(|_| Refused::Unreachable)?
                    .map_err(|_| Refused::Unreachable)?;
            let mut all: Vec<SocketAddr> = found.collect();
            if all.is_empty() {
                return Err(Refused::Unreachable);
            }
            all.retain(|a| reachable(a, intercept));
            if all.is_empty() {
                return Err(Refused::Denied);
            }
            all
        }
    };
    // IPv6 first and raced (crate::happy): the resolver's order is musl's, IPv4 first on a
    // ULA-only host, and tried one at a time IPv6 was never reached.
    let addrs = crate::happy::v6_first(&addrs);
    let stream = crate::happy::race(&addrs, crate::happy::STAGGER, CONNECT_TIMEOUT)
        .await
        .map_err(|_| Refused::Unreachable)?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

/// The intercepted connection: upstream TLS first (a failure closes the
/// client before it sends anything, unless the host is held), then the client
/// handshake with this host's leaf, then one request at a time, rewritten and
/// forwarded.
async fn intercepted(
    client: TokioIo<hyper::upgrade::Upgraded>,
    upstream: Option<TcpStream>,
    held: bool,
    host: String,
    port: u16,
    config: Arc<Config>,
) -> io::Result<()> {
    // The connection's tasks (its upstream connection, held requests) end with it.
    let scope = Arc::new(Scope::new("vault-egress connection"));
    let served = serve_intercepted(client, upstream, held, host, port, config, scope.clone()).await;
    let _ = scope.close(Duration::from_secs(1)).await;
    served
}

async fn serve_intercepted(
    client: TokioIo<hyper::upgrade::Upgraded>,
    upstream: Option<TcpStream>,
    held: bool,
    host: String,
    port: u16,
    config: Arc<Config>,
    scope: Arc<Scope>,
) -> io::Result<()> {
    let host = Arc::new(host);
    let mut link = Upstream {
        sender: None,
        task: None,
        host: host.clone(),
        port,
        config: config.clone(),
        scope: scope.clone(),
    };
    if let Some(tcp) = upstream {
        match link.handshake(tcp).await {
            Ok(()) => {}
            Err(_) if held => link.reset(),
            Err(e) => return Err(e),
        }
    }
    let leaf = config.authority.server_config(&host)?;
    let client = tokio::time::timeout(TLS_TIMEOUT, TlsAcceptor::from(leaf).accept(client))
        .await
        .map_err(io::Error::other)??;
    let link = Arc::new(Mutex::new(link));
    let service = service_fn(move |req| {
        forward(req, link.clone(), host.clone(), port, config.clone(), scope.clone())
    });
    hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_TIMEOUT)
        .serve_connection(TokioIo::new(client), service)
        .await
        .map_err(io::Error::other)
}

/// The upstream side of an intercepted connection: one HTTP/1.1 connection,
/// dialed again when a held request needs it ([`Hold`]).
pub(crate) struct Upstream {
    sender: Option<SendRequest<Body>>,
    task: Option<AbortHandle>,
    host: Arc<String>,
    port: u16,
    config: Arc<Config>,
    scope: Arc<Scope>,
}

impl Upstream {
    /// TLS and HTTP/1.1 on `tcp`.
    async fn handshake(&mut self, tcp: TcpStream) -> io::Result<()> {
        self.reset();
        let name = rustls::pki_types::ServerName::try_from(self.host.as_str().to_owned())
            .map_err(io::Error::other)?;
        let tls = tokio::time::timeout(
            TLS_TIMEOUT,
            TlsConnector::from(self.config.upstream_tls.clone()).connect(name, tcp),
        )
        .await
        .map_err(io::Error::other)??;
        let (sender, connection) = tokio::time::timeout(
            TLS_TIMEOUT,
            hyper::client::conn::http1::handshake(TokioIo::new(tls)),
        )
        .await
        .map_err(io::Error::other)?
        .map_err(io::Error::other)?;
        self.task = Some(
            self.scope.spawn_until_cancelled("vault-egress upstream", connection).abort_handle(),
        );
        self.sender = Some(sender);
        Ok(())
    }

    /// A fresh connection, through the same address checks as a `CONNECT`.
    async fn dial(&mut self) -> io::Result<()> {
        let tcp = open(&self.config.resolver, &self.host, self.port, true)
            .await
            .map_err(|_| io::Error::other("upstream unreachable"))?;
        self.handshake(tcp).await
    }

    /// Drop the connection; the next held send dials a new one.
    pub(crate) fn reset(&mut self) {
        self.sender = None;
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }

    /// Send `req`; with `redial`, on a new connection when this one is gone.
    /// `Err` is a transport failure: no answer came.
    pub(crate) async fn send(
        &mut self,
        req: Request<Body>,
        redial: bool,
    ) -> Result<Response<Incoming>, Gone> {
        if let Some(sender) = self.sender.as_mut()
            && sender.ready().await.is_err()
        {
            self.reset();
        }
        if self.sender.is_none() && (!redial || self.dial().await.is_err()) {
            return Err(Gone::Closed);
        }
        let Some(sender) = self.sender.as_mut() else { return Err(Gone::Closed) };
        match sender.send_request(req).await {
            Ok(response) => Ok(response),
            Err(_) => {
                self.reset();
                Err(Gone::Failed)
            }
        }
    }
}

impl Drop for Upstream {
    fn drop(&mut self) {
        self.reset();
    }
}

/// Why an upstream send got no answer.
#[derive(Debug)]
pub(crate) enum Gone {
    /// No connection, or it closed before the request went.
    Closed,
    /// The connection failed while the request was out.
    Failed,
}

/// Whether `text` (a Host header or request-target authority) names
/// `host:port`: same host, case-insensitive, and the same port (absent = 443).
fn same_authority(text: &str, host: &str, port: u16) -> bool {
    if text.contains('@') {
        return false;
    }
    // Zero-alloc fast path for standard ASCII DNS `host` or `host:port` authorities
    // (avoiding `http::uri::Authority::from_str` heap-allocating `Bytes` per request).
    if !text.as_bytes().contains(&b'[') {
        let (h, p_opt) = match text.split_once(':') {
            Some((h, p)) => (h, Some(p)),
            None => (text, None),
        };
        if !h.is_empty()
            && h.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
        {
            match p_opt {
                None => return port == 443 && h.eq_ignore_ascii_case(host),
                Some(p) if !p.is_empty() && p.len() <= 5 && !p.starts_with('0') => {
                    let mut parsed: u32 = 0;
                    let mut digits_ok = true;
                    for b in p.bytes() {
                        if !b.is_ascii_digit() {
                            digits_ok = false;
                            break;
                        }
                        parsed =
                            parsed.wrapping_mul(10).wrapping_add(u32::from(b.wrapping_sub(b'0')));
                    }
                    if digits_ok
                        && let Ok(parsed_port) = u16::try_from(parsed)
                    {
                        return parsed_port == port && h.eq_ignore_ascii_case(host);
                    }
                }
                _ => {}
            }
        }
    }
    let Ok(authority) = text.parse::<http::uri::Authority>() else { return false };
    authority.host().eq_ignore_ascii_case(host) && authority.port_u16().unwrap_or(443) == port
}

async fn forward(
    mut req: Request<Incoming>,
    upstream: Arc<Mutex<Upstream>>,
    host: Arc<String>,
    port: u16,
    config: Arc<Config>,
    scope: Arc<Scope>,
) -> Result<Response<Body>, Infallible> {
    // The request must be for the host it was connected to: a shared front
    // end would otherwise route it (and a value) to whoever Host names. One
    // Host header, no more: a second could be the one the front end reads.
    let mut hosts = req.headers().get_all(header::HOST).iter();
    let host_header = hosts.next().and_then(|v| v.to_str().ok());
    let one_host = hosts.next().is_none();
    let target_ok = req.uri().authority().is_none_or(|a| same_authority(a.as_str(), &host, port));
    if !one_host || !host_header.is_some_and(|h| same_authority(h, &host, port)) || !target_ok {
        return Ok(status(
            StatusCode::MISDIRECTED_REQUEST,
            "Host does not match the CONNECT target\n",
        ));
    }
    let held =
        config.hold.as_ref().filter(|h| h.wants(req.method(), req.uri().path(), &host, port));
    // A held request keeps its placeholders, so a retry after a hub 401 puts in the credential
    // as it is then (a rotated or re-read machine key; `hold.rs`, `Fresh`).
    let placeholders = held.is_some().then(|| req.headers().clone());
    let mut used = match fill(req.headers_mut(), &(config.policy)(), &host, port) {
        Ok(used) => used,
        Err(answer) => return Ok(*answer),
    };
    // A held model request toward the hub whose machine credential this daemon could not read
    // just now (a heartbeat rewriting it, a fingerprint read that failed once) would go out with
    // its placeholder, and the hub answers that 401: the agent counts it as a refused sign-in
    // and acpmux ends the turn signed out (lane VMs 2026-11-29 02:08Z). It is waited out:
    // re-read (the policy's own cache is short), and still unfilled it is answered 503, which
    // the agent retries, never sent.
    if let Some(hold) = held
        && unfilled(req.headers())
    {
        let deadline = tokio::time::Instant::now() + hold.timings.unfilled_wait;
        while unfilled(req.headers()) && tokio::time::Instant::now() < deadline {
            tokio::time::sleep(hold.timings.unfilled_step).await;
            match fill(req.headers_mut(), &(config.policy)(), &host, port) {
                Ok(more) => {
                    for n in more {
                        if !used.contains(&n) {
                            used.push(n);
                        }
                    }
                }
                Err(answer) => return Ok(*answer),
            }
        }
        if unfilled(req.headers()) {
            tracing::warn!(host = %host, port, "vault.egress_unfilled");
            let mut answer = status(
                StatusCode::SERVICE_UNAVAILABLE,
                "the machine credential is not readable yet\n",
            );
            answer.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from_static("2"));
            return Ok(answer);
        }
        tracing::info!(host = %host, port, "vault.egress_refilled");
    }
    for secret in &used {
        tracing::info!(secret = %secret, host = %host, port, "vault.egress_substituted");
    }
    if let Some(hold) = held
        && let Some(length) = req
            .headers()
            .get(header::CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse::<usize>().ok())
        && length <= hold.timings.max_body
    {
        let timings = hold.timings;
        let (parts, body) = req.into_parts();
        let Ok(body) = body.collect().await.map(|c| c.to_bytes()) else {
            return Ok(status(StatusCode::BAD_REQUEST, "request body failed\n"));
        };
        let (head, answer) = oneshot::channel();
        let fresh: Option<crate::hold::Fresh> = placeholders.map(|placeholders| {
            let (config, host) = (config.clone(), host.clone());
            Box::new(move || {
                let mut headers = placeholders.clone();
                fill(&mut headers, &(config.policy)(), &host, port)
                    .ok()
                    .filter(|_| !unfilled(&headers))
                    .map(|_| headers)
            }) as crate::hold::Fresh
        });
        scope.spawn_until_cancelled(
            "vault-egress hold",
            crate::hold::run(upstream, parts, body, timings, head, host, fresh),
        );
        return Ok(answer
            .await
            .unwrap_or_else(|_| status(StatusCode::BAD_GATEWAY, "upstream request failed\n")));
    }
    let mut upstream = upstream.lock().await;
    match upstream.send(req.map(BodyExt::boxed), false).await {
        Ok(response) => Ok(response.map(BodyExt::boxed)),
        Err(Gone::Closed) => Ok(status(StatusCode::BAD_GATEWAY, "upstream closed\n")),
        Err(Gone::Failed) => Ok(status(StatusCode::BAD_GATEWAY, "upstream request failed\n")),
    }
}

/// `headers`' placeholders filled from `policy` for `host:port`, in place; the names it used.
/// Err: the answer when a value is not a valid header value.
// The Err is the response sent back as is; boxing it only moves the allocation (clippy 1.95).
#[allow(clippy::result_large_err)]
fn fill(
    headers: &mut http::HeaderMap,
    policy: &Policy,
    host: &str,
    port: u16,
) -> Result<Vec<String>, Box<Response<Body>>> {
    let mut used: Vec<String> = Vec::new();
    // Headers can repeat: replace each rewritten value in place.
    for (name, value) in headers.iter_mut() {
        if name == header::HOST {
            continue;
        }
        let Ok(text) = value.to_str() else { continue };
        if let Some((new, names)) = policy.substitute_header(text, host, port) {
            let Ok(mut new) = HeaderValue::from_str(&new) else {
                return Err(Box::new(status(
                    StatusCode::BAD_GATEWAY,
                    "a vault value is not a valid header value\n",
                )));
            };
            new.set_sensitive(true);
            *value = new;
            for n in names {
                if !used.contains(&n) {
                    used.push(n);
                }
            }
        }
    }
    Ok(used)
}

/// Whether a header still holds a vault placeholder (`cmux-secret://`) after the fill.
fn unfilled(headers: &http::HeaderMap) -> bool {
    headers.iter().any(|(name, value)| {
        name != header::HOST
            && value.to_str().is_ok_and(|v| v.contains(crate::substitute::PLACEHOLDER_PREFIX))
    })
}

#[cfg(test)]
#[path = "proxy_tests.rs"]
mod tests;
