//! The joined route's forwarder for sandboxed remote chains.
//!
//! A remote chain on Linux runs with its network unshared (`hub/remote_sandbox.rs`): the only
//! host port it can reach is the one loopback API port its `ANTHROPIC_BASE_URL` names, which the
//! sandbox's keeper carries out. The joined route's egress proxy (`vault/egress.rs`) is another
//! loopback port, so a remote chain on the team route had no way to it and its start was refused
//! (`joined_model_plane::remote_no_sign_in`). This forwarder is that one API port: the chain's
//! `ANTHROPIC_BASE_URL` is `http://127.0.0.1:<port>` here, and every request is carried to one
//! fixed destination, the joined hub's origin read again per request, through the egress proxy,
//! which fills the machine credential's placeholder. The sandbox policy is unchanged.
//!
//! It is not a general proxy: origin-form requests only (no absolute URL, no CONNECT), the
//! Messages and Models paths only, the destination built from the hub origin and the path, never
//! from the request's Host. It never dials any loopback port but the egress proxy's.

use std::convert::Infallible;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt as _, Full, StreamBody, combinators::BoxBody};
use hyper::body::{Frame, Incoming};
use hyper::{Method, Request, Response, StatusCode};

/// What one request goes to: the hub's `https://` origin and the client that reaches it.
#[derive(Clone)]
pub struct Upstream {
    pub origin: String,
    pub client: reqwest::Client,
}

/// Reads the destination for one request; None answers 503 (no join, or no egress proxy).
pub type Resolve = Arc<dyn Fn() -> Option<Upstream> + Send + Sync>;

type Body = BoxBody<Bytes, std::io::Error>;

/// The largest request body carried (a Messages request with images stays well under it).
const MAX_BODY: usize = 64 << 20;
/// The paths a model call uses; anything else is refused.
const PATHS: [&str; 2] = ["/v1/messages", "/v1/models"];
/// Request headers never carried: hop-by-hop ones, and the agent's own copy of the route's header
/// (the forwarder sets it to the placeholder the egress proxy fills).
const DROPPED: [&str; 10] = [
    "host",
    "connection",
    "keep-alive",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "content-length",
];
const RESPONSE_DROPPED: [&str; 5] =
    ["connection", "keep-alive", "transfer-encoding", "upgrade", "content-length"];
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
/// A model stream pings well inside this; a silent upstream ends the response.
const READ_TIMEOUT: Duration = Duration::from_secs(300);

static PORT: Mutex<Option<u16>> = Mutex::new(None);

/// The forwarder's port, starting it once on `127.0.0.1:0`. None without a runtime or a bind.
pub(crate) fn ensure() -> Option<u16> {
    let mut port = PORT.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(port) = *port {
        return Some(port);
    }
    let runtime = tokio::runtime::Handle::try_current().ok()?;
    let listener = std::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).ok()?;
    listener.set_nonblocking(true).ok()?;
    let bound = listener.local_addr().ok()?.port();
    let _guard = runtime.enter();
    let listener = tokio::net::TcpListener::from_std(listener).ok()?;
    // lifetime-ok: the forwarder lives as long as the daemon; its port is handed to the chains it serves.
    let _accepting = runtime.spawn(serve_with(listener, Arc::new(joined_upstream)));
    tracing::info!(port = bound, "joined route forwarder started");
    *port = Some(bound);
    Some(bound)
}

/// A sandboxed chain's `ANTHROPIC_BASE_URL` for the forwarder on `port`.
pub(crate) fn base_url(port: u16) -> String {
    format!("http://127.0.0.1:{port}")
}

/// The joined hub now, through the egress proxy that fills the machine credential.
fn joined_upstream() -> Option<Upstream> {
    let join = crate::joined_model_plane::now()?;
    let (proxy_port, ca_pem) = crate::vault::egress::machine_credential_forward()?;
    let certs = reqwest::Certificate::from_pem_bundle(&ca_pem).ok()?;
    let proxy = reqwest::Proxy::https(format!("http://127.0.0.1:{proxy_port}")).ok()?;
    let client = cmux_egress::client_builder("acpmux::joined_forward")
        .no_proxy()
        .proxy(proxy)
        .tls_certs_only(certs)
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(CONNECT_TIMEOUT)
        .read_timeout(READ_TIMEOUT)
        .build()
        .ok()?;
    Some(Upstream { origin: join.origin().to_owned(), client })
}

/// Serve `listener` for tests: every request goes to `origin` with a plain client.
#[doc(hidden)]
pub async fn serve_for_tests(listener: tokio::net::TcpListener, origin: String) {
    let client = cmux_egress::client_builder("acpmux::joined_forward_tests")
        .no_proxy()
        .connect_timeout(CONNECT_TIMEOUT)
        .read_timeout(READ_TIMEOUT)
        .build()
        .expect("client");
    serve_with(
        listener,
        Arc::new(move || Some(Upstream { origin: origin.clone(), client: client.clone() })),
    )
    .await;
}

/// Accept on `listener` until it fails, each connection served with `resolve`.
pub async fn serve_with(listener: tokio::net::TcpListener, resolve: Resolve) {
    loop {
        let Ok((stream, peer)) = listener.accept().await else {
            tokio::time::sleep(Duration::from_millis(100)).await;
            continue;
        };
        if !peer.ip().is_loopback() {
            continue;
        }
        let resolve = resolve.clone();
        // lifetime-ok: one connection's task; it ends when the agent closes the connection.
        let _conn = tokio::spawn(async move {
            let io = hyper_util::rt::TokioIo::new(stream);
            let service = hyper::service::service_fn(move |request| {
                let resolve = resolve.clone();
                async move { Ok::<_, Infallible>(forward(request, resolve, peer).await) }
            });
            let _ = hyper::server::conn::http1::Builder::new().serve_connection(io, service).await;
        });
    }
}

fn answer(status: StatusCode, text: &str) -> Response<Body> {
    let body = Full::new(Bytes::from(format!("{text}\n"))).map_err(|never| match never {}).boxed();
    let mut response = Response::new(body);
    *response.status_mut() = status;
    response
}

/// The path and query a request may carry, or why not.
pub fn allowed_target(request: &Request<Incoming>) -> Result<String, StatusCode> {
    allowed_uri(request.method(), request.uri())
}

/// [`allowed_target`] on a method and URI.
pub fn allowed_uri(method: &Method, uri: &hyper::Uri) -> Result<String, StatusCode> {
    if uri.scheme().is_some() || uri.authority().is_some() {
        return Err(StatusCode::BAD_REQUEST);
    }
    if method != Method::GET && method != Method::POST {
        return Err(StatusCode::METHOD_NOT_ALLOWED);
    }
    let path = uri.path();
    if ["..", "%", "//", "\\", "@"].iter().any(|bad| path.contains(bad)) {
        return Err(StatusCode::NOT_FOUND);
    }
    let known = PATHS
        .iter()
        .any(|p| path == *p || path.strip_prefix(p).is_some_and(|rest| rest.starts_with('/')));
    if !known {
        return Err(StatusCode::NOT_FOUND);
    }
    Ok(uri.path_and_query().map_or(path, |pq| pq.as_str()).to_owned())
}

async fn forward(request: Request<Incoming>, resolve: Resolve, peer: SocketAddr) -> Response<Body> {
    let target = match allowed_target(&request) {
        Ok(target) => target,
        Err(status) => {
            tracing::info!(code = "joined_forward.refused", status = status.as_u16(), %peer, "joined route forwarder refused a request");
            return answer(status, "cmux: this port carries only model calls to the team route");
        }
    };
    let upstream = match tokio::task::spawn_blocking(move || resolve()).await {
        Ok(Some(upstream)) => upstream,
        _ => {
            return answer(
                StatusCode::SERVICE_UNAVAILABLE,
                "cmux: the team route is not available on this machine now (no hub join, or its proxy is not running)",
            );
        }
    };
    if cmux_egress::check(upstream.origin.trim_start_matches("https://"), "acpmux::joined_forward")
        .is_err()
    {
        return answer(
            StatusCode::FORBIDDEN,
            "cmux: the hub's host is not allowed by this machine's egress list",
        );
    }
    let (parts, body) = request.into_parts();
    let body = match http_body_util::Limited::new(body, MAX_BODY).collect().await {
        Ok(collected) => collected.to_bytes(),
        Err(_) => {
            return answer(
                StatusCode::PAYLOAD_TOO_LARGE,
                "cmux: request body too large or cut off",
            );
        }
    };
    let mut headers = reqwest::header::HeaderMap::new();
    for (name, value) in &parts.headers {
        let lower = name.as_str();
        if DROPPED.contains(&lower) || lower == crate::joined_model_plane::HEADER {
            continue;
        }
        if let (Ok(name), Ok(value)) = (
            reqwest::header::HeaderName::from_bytes(name.as_str().as_bytes()),
            reqwest::header::HeaderValue::from_bytes(value.as_bytes()),
        ) {
            headers.append(name, value);
        }
    }
    if let Ok(value) =
        reqwest::header::HeaderValue::from_str(&crate::joined_model_plane::header_value())
    {
        headers.insert(crate::joined_model_plane::HEADER, value);
    }
    let method =
        if parts.method == Method::POST { reqwest::Method::POST } else { reqwest::Method::GET };
    let url = format!("{}{target}", upstream.origin);
    let sent = upstream.client.request(method, &url).headers(headers).body(body).send().await;
    let mut reply = match sent {
        Ok(reply) => reply,
        Err(e) => {
            tracing::warn!(
                code = "joined_forward.upstream_failed",
                timeout = e.is_timeout(),
                connect = e.is_connect(),
                "joined route forwarder: upstream failed"
            );
            return answer(StatusCode::BAD_GATEWAY, "cmux: the team route's hub did not answer");
        }
    };
    let mut response = Response::builder().status(reply.status().as_u16());
    for (name, value) in reply.headers() {
        if RESPONSE_DROPPED.contains(&name.as_str()) {
            continue;
        }
        response = response.header(name.as_str(), value.as_bytes());
    }
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(16);
    // lifetime-ok: ends with the upstream body, or when the agent drops the response (send fails).
    let _pump = tokio::spawn(async move {
        loop {
            match reply.chunk().await {
                Ok(Some(chunk)) => {
                    if tx.send(Ok(chunk)).await.is_err() {
                        return;
                    }
                }
                Ok(None) => return,
                Err(_) => {
                    let _ = tx.send(Err(std::io::Error::other("upstream body ended early"))).await;
                    return;
                }
            }
        }
    });
    let frames = futures::stream::unfold(rx, |mut rx| async move {
        rx.recv().await.map(|item| (item.map(Frame::data), rx))
    });
    match response.body(StreamBody::new(frames).boxed()) {
        Ok(response) => response,
        Err(_) => answer(StatusCode::BAD_GATEWAY, "cmux: the hub's reply could not be carried"),
    }
}

#[cfg(test)]
#[path = "joined_forward_tests.rs"]
mod tests;
