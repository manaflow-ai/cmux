//! The HTTP (`reqwest`) half of the egress gate (feature `http`).

use std::error::Error;
use std::fmt;
use std::sync::Arc;

use reqwest::dns::{Addrs, Name, Resolve, Resolving};

#[cfg(feature = "capture")]
use crate::capture;
use crate::{Refused, allow_proxy_env, check, check_normalized, host_of_cow};

/// The resolver every gated client uses: [`check`], then the inner resolver's
/// lookup (the system's, unless [`client_builder_with`] names another).
#[derive(Clone)]
pub struct Gate {
    site: &'static str,
    inner: Option<Arc<dyn Resolve>>,
}

impl fmt::Debug for Gate {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Gate").field("site", &self.site).finish_non_exhaustive()
    }
}

impl Gate {
    pub fn new(site: &'static str) -> Gate {
        Gate { site, inner: None }
    }

    /// The gate in front of `inner` (acpmux's IPv6-first resolver).
    pub fn wrapping(site: &'static str, inner: impl Resolve + 'static) -> Gate {
        Gate { site, inner: Some(Arc::new(inner)) }
    }
}

impl Resolve for Gate {
    fn resolve(&self, name: Name) -> Resolving {
        if let Some(host) = refused_by_proxy(name.as_str()) {
            // The proxy [`gated_proxy`] picks for a refused request: refuse it here, naming
            // the host that was refused, not the proxy.
            let refused = Refused { host, site: self.site };
            return Box::pin(async move { Err(Box::new(refused) as Box<dyn Error + Send + Sync>) });
        }
        if let Err(refused) = check(name.as_str(), self.site) {
            return Box::pin(async move { Err(Box::new(refused) as Box<dyn Error + Send + Sync>) });
        }
        #[cfg(feature = "capture")]
        if let Some(addr) = capture::redirect(name.as_str()) {
            return Box::pin(async move { Ok(Box::new(std::iter::once(addr)) as Addrs) });
        }
        if let Some(inner) = &self.inner {
            return inner.resolve(name);
        }
        let host = name.as_str().to_owned();
        Box::pin(async move {
            let addrs: Vec<_> = tokio::net::lookup_host((host.as_str(), 0)).await?.collect();
            Ok(Box::new(addrs.into_iter()) as Addrs)
        })
    }
}

/// A builder with the capture CA trusted when capture is on (feature `capture`).
fn trusting_capture(builder: reqwest::ClientBuilder) -> reqwest::ClientBuilder {
    #[cfg(feature = "capture")]
    if let Some(root) = capture::root() {
        return builder.add_root_certificate(root);
    }
    builder
}

/// The host of the proxy a refused request is sent to: [`Gate`] refuses it, so
/// the request fails before a packet leaves even when another proxy is set.
pub(crate) const REFUSED_PROXY_HOST: &str = "egress-refused.cmux.invalid";

/// The proxy URL for a refused request to `host`: `HOST.`[`REFUSED_PROXY_HOST`], so the
/// resolver's refusal names the host (2026-11-29: `harness install claude` read only
/// "egress-refused.cmux.invalid is not a host", hiding the unlisted `downloads.claude.ai`);
/// a name too long for that gets the bare proxy host.
pub(crate) fn refused_proxy(host: &str) -> Option<reqwest::Url> {
    reqwest::Url::parse(&format!("http://{host}.{REFUSED_PROXY_HOST}:9"))
        .ok()
        .filter(|url| url.host_str().is_some_and(|h| h.len() <= 253))
        .or_else(|| reqwest::Url::parse(&format!("http://{REFUSED_PROXY_HOST}:9")).ok())
}

/// The refused host a [`refused_proxy`] name stands for, or None for any other name.
pub(crate) fn refused_by_proxy(name: &str) -> Option<String> {
    if name == REFUSED_PROXY_HOST {
        return Some(REFUSED_PROXY_HOST.to_owned());
    }
    name.strip_suffix(REFUSED_PROXY_HOST)
        .and_then(|rest| rest.strip_suffix('.'))
        .filter(|host| !host.is_empty())
        .map(str::to_owned)
}

/// Reads one environment variable (the process's, or a test's).
pub(crate) type Env = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;

fn process_env() -> Env {
    Arc::new(|name| std::env::var(name).ok())
}

/// The proxy the environment names for `scheme` (`HTTPS_PROXY` for https,
/// `HTTP_PROXY` for http, else `ALL_PROXY`; either case).
fn env_proxy(scheme: &str, env: &Env) -> Option<reqwest::Url> {
    let names: [&str; 4] = if scheme == "https" {
        ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
    } else {
        ["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"]
    };
    let raw = names
        .iter()
        .find_map(|name| env(name).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty()))?;
    reqwest::Url::parse(&raw)
        .ok()
        .filter(|url| url.has_host())
        .or_else(|| reqwest::Url::parse(&format!("http://{raw}")).ok())
}

/// Whether `NO_PROXY` (either case) sends `host` direct: `*`, the host, or a
/// parent domain (`example.com` and `.example.com` both cover `a.example.com`).
pub(crate) fn no_proxy_covers(host: &str, env: &Env) -> bool {
    let list = env("NO_PROXY").or_else(|| env("no_proxy")).unwrap_or_default();
    list.split(',').map(str::trim).filter(|entry| !entry.is_empty()).any(|entry| {
        if entry == "*" {
            return true;
        }
        let entry = host_of_cow(entry);
        let domain = entry.trim_start_matches('.');
        !domain.is_empty()
            && (host == domain
                || (host.len() > domain.len()
                    && host.ends_with(domain)
                    && host.as_bytes().get(host.len() - domain.len() - 1) == Some(&b'.')))
    })
}

/// The proxy for one request to `url` made for `site`: a refused host gets
/// [`REFUSED_PROXY_HOST`] (whatever proxy is set), a passing one the
/// environment's proxy unless `NO_PROXY` covers it, else none (direct, and
/// the resolver checks the host again).
pub(crate) fn gated_proxy(
    url: &reqwest::Url,
    site: &'static str,
    env: &Env,
) -> Option<reqwest::Url> {
    let host = host_of_cow(url.host_str()?);
    if check_normalized(&host, site).is_err() {
        return refused_proxy(&host);
    }
    if no_proxy_covers(&host, env) {
        return None;
    }
    env_proxy(url.scheme(), env)
}

/// reqwest's proxy for a gated client, in place of its own reading of the
/// environment: [`gated_proxy`] for each connection.
pub(crate) fn gated_proxy_matcher(site: &'static str, env: Env) -> reqwest::Proxy {
    reqwest::Proxy::custom(move |url| gated_proxy(url, site, &env))
}

#[allow(deprecated)]
pub(crate) fn install_crypto_provider() {
    // reqwest is built without a default rustls provider; a client built before one is installed panics.
    let _ = rustls::crypto::ring::default_provider().install_default();
    // Every gated builder comes through here: the person's proxy is theirs to name.
    allow_proxy_env();
}

/// A reqwest client builder whose every connection passes the gate. `site`
/// names the caller (`"cmux_cloud_api::http"`) for the refusal line. The
/// environment's proxy is picked by the gate after the target host passes; a
/// proxy the caller adds comes after it, so it too sees only passing hosts.
pub fn client_builder(site: &'static str) -> reqwest::ClientBuilder {
    install_crypto_provider();
    trusting_capture(
        reqwest::Client::builder()
            .dns_resolver(Arc::new(Gate::new(site)))
            .proxy(gated_proxy_matcher(site, process_env())),
    )
}

/// [`client_builder`] with the gate in front of `resolver` instead of the
/// system's lookup.
pub fn client_builder_with(
    site: &'static str,
    resolver: impl Resolve + 'static,
) -> reqwest::ClientBuilder {
    install_crypto_provider();
    trusting_capture(
        reqwest::Client::builder()
            .dns_resolver(Arc::new(Gate::wrapping(site, resolver)))
            .proxy(gated_proxy_matcher(site, process_env())),
    )
}

/// [`client_builder`] for reqwest's blocking client (feature `blocking`).
#[cfg(feature = "blocking")]
pub fn blocking_client_builder(site: &'static str) -> reqwest::blocking::ClientBuilder {
    install_crypto_provider();
    let builder = reqwest::blocking::Client::builder()
        .dns_resolver(Arc::new(Gate::new(site)))
        .proxy(gated_proxy_matcher(site, process_env()));
    #[cfg(feature = "capture")]
    if let Some(root) = capture::root() {
        return builder.add_root_certificate(root);
    }
    builder
}

/// A gated `reqwest::Client::new()`: a client with reqwest's defaults whose
/// every connection passes the gate. Err where `Client::new()` would panic
/// (no TLS backend).
pub fn client(site: &'static str) -> reqwest::Result<reqwest::Client> {
    client_builder(site).build()
}

/// A gated `reqwest::get(url)`.
pub async fn get<U: reqwest::IntoUrl>(
    url: U,
    site: &'static str,
) -> reqwest::Result<reqwest::Response> {
    client(site)?.get(url).send().await
}
