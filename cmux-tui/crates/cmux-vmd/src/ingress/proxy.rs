//! The proxy: host to rule, forward auth, then the VM's port.

use std::convert::Infallible;
use std::io;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use axum::http::StatusCode;
use bytes::Bytes;
use http::header::{self, HeaderName, HeaderValue};
use http::{HeaderMap, Request, Response};
use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt as _, Empty, Full};
use hyper::body::Incoming;
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::net::TcpListener;

use super::{HEADER_READ_TIMEOUT, Ingress, PUBLIC_PROTO, ReloadingCert, hv, valid_hostname};

type BoxError = Box<dyn std::error::Error + Send + Sync>;
type Body = BoxBody<Bytes, BoxError>;

/// Serve plain HTTP on `listener` until it fails.
pub async fn serve_plain(listener: TcpListener, ing: Arc<Ingress>) -> io::Result<()> {
    ing.listening.store(true, Ordering::Relaxed);
    loop {
        let (sock, peer) = listener.accept().await?;
        let conn_ing = Arc::clone(&ing);
        ing.scope.spawn_until_cancelled("ingress-http-conn", async move {
            let ing = conn_ing;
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
        let (conn_ing, acceptor) = (Arc::clone(&ing), acceptor.clone());
        ing.scope.spawn_until_cancelled("ingress-https-conn", async move {
            let ing = conn_ing;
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

pub(super) fn strip_hop_by_hop(h: &mut HeaderMap, keep_upgrade: bool) {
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

pub(super) fn spoofable(name: &str, secret: &HeaderName) -> bool {
    name.starts_with("x-forwarded-")
        || name == "forwarded"
        || name == "x-real-ip"
        || name.starts_with("x-freestyle-")
        || name.starts_with("x-cmux-ingress-")
        || (*secret != header::AUTHORIZATION && name == secret.as_str())
}

pub(super) fn is_upgrade(h: &HeaderMap) -> bool {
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
    ing.scope.spawn_until_cancelled("ingress-vm-conn", async move {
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
        ing.scope.spawn_until_cancelled("ingress-upgraded", async move {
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
