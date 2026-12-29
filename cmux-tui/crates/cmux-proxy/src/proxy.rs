//! Which proxy a connection goes through, and the tunnel through it.
//!
//! The system's proxy settings decide, per destination, as URLSession does:
//! on iOS and macOS CFNetwork's (a manual HTTP, HTTPS or SOCKS proxy, a PAC
//! file or script, WPAD, an MDM payload: `super::apple`), elsewhere the
//! `https_proxy`, `http_proxy`, `all_proxy` and `no_proxy` environment
//! variables. The answer is a list of hops to try in order (a PAC file's
//! `PROXY a:8080; PROXY b:8080; DIRECT`). An HTTP proxy carries the
//! connection with `CONNECT host:port` (RFC 9110 §9.3.6), a SOCKS proxy
//! with SOCKS5 (RFC 1928), each with the system's user name and password when
//! it has them (HTTP Basic, SOCKS5 RFC 1929).
//!
//! A proxy that asks for NTLM or Kerberos (Negotiate) sign-in fails with
//! [`crate::EgressError::ProxyAuthUnsupported`], which says so: the link has no
//! NTLM or Kerberos client (PROTOCOL.md "Corporate networks" has why).

use std::borrow::Cow;
#[cfg(feature = "net")]
use std::collections::HashMap;
use std::fmt::{self, Write as _};
use std::net::IpAddr;
#[cfg(feature = "net")]
use std::sync::Mutex;
#[cfg(feature = "net")]
use std::time::{Duration, Instant};

#[cfg(feature = "net")]
use base64::Engine;
#[cfg(feature = "net")]
use tokio::io::{AsyncReadExt, AsyncWriteExt};
#[cfg(feature = "net")]
use tokio::net::TcpStream;

#[cfg(feature = "net")]
use super::EgressError;

/// The proxy settings a connection follows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum ProxyConfig {
    /// The system's (module docs). `CMUX_MOBILE_DEV_PROXY=URL` in the
    /// environment replaces them (the simulator rig and tests).
    #[default]
    System,
    /// No proxy.
    Direct,
    /// These hops, for every destination (tests).
    Fixed(Vec<Hop>),
}

/// One way out to a destination.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Hop {
    Direct,
    /// An HTTP proxy, tunneled with `CONNECT`.
    Http(ProxyServer),
    /// A SOCKS5 proxy.
    Socks5(ProxyServer),
}

impl fmt::Display for Hop {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Direct => f.write_str("direct"),
            Self::Http(server) => write!(f, "HTTP proxy {server}"),
            Self::Socks5(server) => write!(f, "SOCKS proxy {server}"),
        }
    }
}

/// A proxy's address and the credentials the system has for it.
#[derive(Clone, PartialEq, Eq)]
pub struct ProxyServer {
    pub host: String,
    pub port: u16,
    pub credentials: Option<Credentials>,
}

impl ProxyServer {
    pub fn new(host: impl Into<String>, port: u16) -> Self {
        Self { host: host.into(), port, credentials: None }
    }

    #[must_use]
    pub fn with_credentials(mut self, username: &str, password: &str) -> Self {
        self.credentials =
            Some(Credentials { username: username.to_owned(), password: password.to_owned() });
        self
    }

    /// `http://[user:password@]host:port`, percent-encoded (an HTTP client's
    /// proxy URL).
    pub fn http_url(&self) -> String {
        let extra = self
            .credentials
            .as_ref()
            .map_or(0, |c| c.username.len().saturating_add(c.password.len()).saturating_add(2));
        let mut out =
            String::with_capacity(self.host.len().saturating_add(extra).saturating_add(16));
        out.push_str("http://");
        if let Some(c) = &self.credentials {
            push_percent_encoded(&mut out, &c.username);
            out.push(':');
            push_percent_encoded(&mut out, &c.password);
            out.push('@');
        }
        push_authority(&mut out, &self.host, self.port);
        out
    }
}

impl fmt::Display for ProxyServer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.host.contains(':') {
            write!(f, "[{}]:{}", self.host, self.port)
        } else {
            write!(f, "{}:{}", self.host, self.port)
        }
    }
}

/// Never prints the password.
impl fmt::Debug for ProxyServer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProxyServer")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("credentials", &self.credentials.as_ref().map(|c| c.username.as_str()))
            .finish()
    }
}

/// A user name and password the system holds for a proxy.
#[derive(Clone, PartialEq, Eq)]
pub struct Credentials {
    pub username: String,
    pub password: String,
}

impl fmt::Debug for Credentials {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Credentials").field("username", &self.username).finish_non_exhaustive()
    }
}

#[inline]
fn push_authority(out: &mut String, host: &str, port: u16) {
    if host.contains(':') {
        out.push('[');
        out.push_str(host);
        out.push_str("]:");
    } else {
        out.push_str(host);
        out.push(':');
    }
    let _ = write!(out, "{port}");
}

/// `host:port`, with brackets around an IPv6 host.
#[cfg(feature = "net")]
pub(crate) fn authority(host: &str, port: u16) -> String {
    let mut out = String::with_capacity(host.len().saturating_add(8));
    push_authority(&mut out, host, port);
    out
}

#[inline]
fn push_percent_encoded(out: &mut String, text: &str) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let bytes = text.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            continue;
        }
        if let Some(chunk) = text.get(start..i) {
            out.push_str(chunk);
        }
        out.push('%');
        out.push(char::from(HEX.get(usize::from(b >> 4)).copied().unwrap_or(b'0')));
        out.push(char::from(HEX.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0')));
        start = i.saturating_add(1);
    }
    if let Some(tail) = text.get(start..) {
        out.push_str(tail);
    }
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.saturating_sub(b'0')),
        b'a'..=b'f' => Some(b.saturating_sub(b'a').saturating_add(10)),
        b'A'..=b'F' => Some(b.saturating_sub(b'A').saturating_add(10)),
        _ => None,
    }
}

fn percent_decode(text: &str) -> Cow<'_, str> {
    let bytes = text.as_bytes();
    if !bytes.contains(&b'%') {
        return Cow::Borrowed(text);
    }
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0usize;
    while let Some(&current) = bytes.get(at) {
        if current == b'%'
            && let (Some(&hi), Some(&lo)) =
                (bytes.get(at.saturating_add(1)), bytes.get(at.saturating_add(2)))
            && let (Some(h), Some(l)) = (hex_nibble(hi), hex_nibble(lo))
        {
            out.push((h << 4) | l);
            at = at.saturating_add(3);
            continue;
        }
        out.push(current);
        at = at.saturating_add(1);
    }
    Cow::Owned(match String::from_utf8(out) {
        Ok(valid) => valid,
        Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
    })
}

/// A proxy URL (`http://user:pass@host:8080`, `socks5://host:1080`, or a
/// bare `host:port`, which is HTTP). `None` for what the link cannot use
/// (an `https://` proxy, which wants TLS to the proxy itself).
pub fn parse_proxy_url(text: &str) -> Option<Hop> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    let with_scheme: Cow<'_, str> = if text.contains("://") {
        Cow::Borrowed(text)
    } else {
        Cow::Owned(format!("http://{text}"))
    };
    let url = url::Url::parse(&with_scheme).ok()?;
    let host = url.host_str()?.trim_start_matches('[').trim_end_matches(']').to_owned();
    if host.is_empty() {
        return None;
    }
    // An explicit port, even the scheme's own (`url` hides `:80` on http);
    // none is curl's default proxy port.
    let port = url
        .port()
        .or_else(|| has_port(&with_scheme).then(|| url.port_or_known_default()).flatten());
    let port = port.unwrap_or(1080);
    let mut server = ProxyServer::new(host, port);
    if !url.username().is_empty() {
        let user = percent_decode(url.username());
        let pass = percent_decode(url.password().unwrap_or(""));
        server = server.with_credentials(&user, &pass);
    }
    match url.scheme() {
        "http" => Some(Hop::Http(server)),
        "socks5" | "socks5h" | "socks" => Some(Hop::Socks5(server)),
        _ => None,
    }
}

/// Whether a URL's authority names a port (`host:80`, `[::1]:80`).
fn has_port(url: &str) -> bool {
    let rest = url.split_once("://").map_or(url, |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, host_port)| host_port);
    host_port.rsplit_once(':').is_some_and(|(host, port)| {
        !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) && !host.ends_with(':')
    }) && !host_port.ends_with(']')
}

/// Whether `host` is never proxied, whatever the system settings say: this
/// machine (`localhost`, a loopback address), a link-local address, or a
/// tailnet address (Tailscale's `100.64.0.0/10` and `fd7a:115c:a1e0::/48`,
/// which the WireGuard or tailnet interface carries, never a proxy).
#[inline]
fn ends_with_ascii_ci(haystack: &str, suffix: &str) -> bool {
    haystack
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| haystack.as_bytes().get(start..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix.as_bytes()))
}

#[inline]
fn v4_never_proxied(v4: std::net::Ipv4Addr) -> bool {
    v4.is_loopback()
        || v4.is_link_local()
        || in_network(IpAddr::V4(v4), IpAddr::V4([100, 64, 0, 0].into()), 10)
}

pub fn never_proxied(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") || ends_with_ascii_ci(host, ".localhost") {
        return true;
    }
    let Ok(ip) = host.trim_start_matches('[').trim_end_matches(']').parse::<IpAddr>() else {
        return false;
    };
    match ip {
        IpAddr::V4(v4) => v4_never_proxied(v4),
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || v6.to_ipv4_mapped().is_some_and(v4_never_proxied)
                || (v6.segments().first().copied().unwrap_or(0) & 0xffc0) == 0xfe80
                || in_network(ip, IpAddr::V6([0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 0].into()), 48)
        }
    }
}

/// Whether a `no_proxy` list (`*`, `example.com`, `.example.com`,
/// `10.0.0.0/8`, `::1`) names `host`.
pub fn no_proxy_matches(list: &str, host: &str) -> bool {
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let ip = host.parse::<IpAddr>().ok();
    list.split([',', ' ']).map(str::trim).filter(|entry| !entry.is_empty()).any(|entry| {
        if entry == "*" {
            return true;
        }
        if let Some((net, bits)) = entry.split_once('/')
            && let (Ok(net), Ok(bits), Some(ip)) = (net.parse::<IpAddr>(), bits.parse::<u32>(), ip)
        {
            return in_network(ip, net, bits);
        }
        let entry = entry.trim_start_matches("*.").trim_start_matches('.');
        host.eq_ignore_ascii_case(entry)
            || host.len().checked_sub(entry.len() + 1).is_some_and(|dot| {
                host.as_bytes().get(dot) == Some(&b'.')
                    && host
                        .as_bytes()
                        .get(dot + 1..)
                        .is_some_and(|tail| tail.eq_ignore_ascii_case(entry.as_bytes()))
            })
    })
}

fn in_network(ip: IpAddr, net: IpAddr, bits: u32) -> bool {
    match (ip, net) {
        (IpAddr::V4(ip), IpAddr::V4(net)) if bits <= 32 => {
            let mask = if bits == 0 { 0 } else { u32::MAX << (32 - bits) };
            u32::from(ip) & mask == u32::from(net) & mask
        }
        (IpAddr::V6(ip), IpAddr::V6(net)) if bits <= 128 => {
            let mask = if bits == 0 { 0 } else { u128::MAX << (128 - bits) };
            u128::from(ip) & mask == u128::from(net) & mask
        }
        _ => false,
    }
}

/// The environment's proxy for a connection to `host` (`secure`: TLS, as
/// an `https` URL would be): `no_proxy`, then `https_proxy` or `http_proxy`,
/// then `all_proxy`, lowercase before uppercase (curl's order).
pub fn env_hops(host: &str, secure: bool, var: impl Fn(&str) -> Option<String>) -> Vec<Hop> {
    let pick = |names: &[&str]| {
        names.iter().find_map(|name| var(name).filter(|value| !value.trim().is_empty()))
    };
    if pick(&["no_proxy", "NO_PROXY"]).is_some_and(|list| no_proxy_matches(&list, host)) {
        return vec![Hop::Direct];
    }
    let scheme = if secure { ["https_proxy", "HTTPS_PROXY"] } else { ["http_proxy", "HTTP_PROXY"] };
    match pick(&scheme)
        .or_else(|| pick(&["all_proxy", "ALL_PROXY"]))
        .and_then(|url| parse_proxy_url(&url))
    {
        Some(hop) => vec![hop],
        None => vec![Hop::Direct],
    }
}

/// One entry of the system's proxy list for a URL (CFNetwork's
/// `CFNetworkCopyProxiesForURL`), before PAC is run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SystemEntry {
    Direct,
    Http(ProxyServer),
    Socks(ProxyServer),
    /// Run this PAC file (a URL; WPAD's `http://wpad/wpad.dat` too).
    PacUrl(String),
    /// Run this PAC script.
    PacScript(String),
    /// A kind the link cannot use (an FTP proxy, a new kind).
    Other(String),
}

/// The hops of the system's list, a PAC entry replaced by what `run_pac`
/// answers for it (its own PAC entries dropped: PAC does not nest). An entry
/// the link cannot use is skipped; nothing usable is direct.
pub fn hops_from_entries(
    entries: Vec<SystemEntry>,
    mut run_pac: impl FnMut(&SystemEntry) -> Option<Vec<SystemEntry>>,
) -> Vec<Hop> {
    let mut hops = Vec::new();
    let push = |hops: &mut Vec<Hop>, hop: Hop| {
        if !hops.contains(&hop) {
            hops.push(hop);
        }
    };
    for entry in entries {
        match entry {
            SystemEntry::Direct => push(&mut hops, Hop::Direct),
            SystemEntry::Http(server) => push(&mut hops, Hop::Http(server)),
            SystemEntry::Socks(server) => push(&mut hops, Hop::Socks5(server)),
            SystemEntry::PacUrl(_) | SystemEntry::PacScript(_) => match run_pac(&entry) {
                Some(answer) => {
                    for inner in answer {
                        match inner {
                            SystemEntry::Direct => push(&mut hops, Hop::Direct),
                            SystemEntry::Http(server) => push(&mut hops, Hop::Http(server)),
                            SystemEntry::Socks(server) => push(&mut hops, Hop::Socks5(server)),
                            other => {
                                #[cfg(feature = "net")]
                                tracing::debug!(?other, "a PAC answer the link cannot use");
                                #[cfg(not(feature = "net"))]
                                let _ = other;
                            }
                        }
                    }
                }
                // A PAC file that cannot be fetched or run: CFNetwork and
                // browsers go direct.
                None => push(&mut hops, Hop::Direct),
            },
            SystemEntry::Other(kind) => {
                #[cfg(feature = "net")]
                tracing::debug!(%kind, "a system proxy kind the link cannot use");
                #[cfg(not(feature = "net"))]
                let _ = kind;
            }
        }
    }
    if hops.is_empty() {
        hops.push(Hop::Direct);
    }
    hops
}

#[cfg(feature = "net")]
mod net_lookup {
    use super::*;

    /// How long the system's answer for a destination is kept: a PAC file is
    /// fetched and run once per destination in this time, not per connection.
    const CACHE_FOR: Duration = Duration::from_secs(30);
    /// Cap on distinct cached hosts and per-host port entries so bursty traffic stays bounded.
    const MAX_CACHE_HOSTS: usize = 512;
    const MAX_ENTRIES_PER_HOST: usize = 16;
    /// Bound on asking the system (PAC fetch and run included): past it, direct.
    const SYSTEM_WAIT: Duration = Duration::from_secs(5);

    /// A destination: host, port and whether TLS runs on it.
    type CacheKey = (String, u16, bool);
    /// Each destination's cached entries keyed by lowercased host so cache lookups borrow `&str`.
    type HostEntries = Vec<(u16, bool, Instant, Vec<Hop>)>;
    type Cache = Mutex<HashMap<String, HostEntries>>;

    fn cache() -> &'static Cache {
        static CACHE: std::sync::OnceLock<Cache> = std::sync::OnceLock::new();
        CACHE.get_or_init(|| Mutex::new(HashMap::new()))
    }

    fn lower_host(host: &str) -> Cow<'_, str> {
        if host.bytes().any(|b| b.is_ascii_uppercase()) {
            Cow::Owned(host.to_ascii_lowercase())
        } else {
            Cow::Borrowed(host)
        }
    }

    /// Forget every destination's answer: the network changed, and its proxy
    /// settings (a PAC URL from DHCP, a VPN's proxy) may have too.
    pub fn forget() {
        cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner).clear();
    }

    fn cached_for(host: &str, port: u16, secure: bool) -> Option<Vec<Hop>> {
        let host = lower_host(host);
        let now = Instant::now();
        let cache = cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        cache.get(host.as_ref())?.iter().find_map(|(p, s, at, hops)| {
            (*p == port && *s == secure && now.saturating_duration_since(*at) < CACHE_FOR)
                .then(|| hops.clone())
        })
    }

    pub(super) fn remember(key: CacheKey, hops: &[Hop]) {
        let (host, port, secure) = key;
        let now = Instant::now();
        let mut cache = cache().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        cache.retain(|_, entries| {
            entries.retain(|(_, _, at, _)| now.saturating_duration_since(*at) < CACHE_FOR);
            !entries.is_empty()
        });
        if !cache.contains_key(&host)
            && cache.len() >= MAX_CACHE_HOSTS
            && let Some(oldest) = cache
                .iter()
                .min_by_key(|(_, entries)| entries.iter().map(|(_, _, at, _)| *at).max())
                .map(|(k, _)| k.clone())
        {
            cache.remove(&oldest);
        }
        let entries = cache.entry(host).or_default();
        if let Some(slot) = entries.iter_mut().find(|(p, s, _, _)| *p == port && *s == secure) {
            slot.2 = now;
            slot.3 = hops.to_vec();
        } else {
            if entries.len() >= MAX_ENTRIES_PER_HOST
                && let Some((idx, _)) =
                    entries.iter().enumerate().min_by_key(|(_, (_, _, at, _))| *at)
            {
                entries.swap_remove(idx);
            }
            entries.push((port, secure, now, hops.to_vec()));
        }
    }

    /// The cached answer for `host:port` (`secure`: TLS), if one is still fresh:
    /// what a caller that must not wait checks before it races the lookup.
    pub fn cached_hops(host: &str, port: u16, secure: bool) -> Option<Vec<Hop>> {
        cached_for(host, port, secure)
    }

    /// The environment's override of the system settings (`CMUX_MOBILE_DEV_PROXY`).
    fn dev_override() -> Option<Vec<Hop>> {
        let text = std::env::var("CMUX_MOBILE_DEV_PROXY").ok()?;
        match text.trim() {
            "" => None,
            "direct" | "DIRECT" => Some(vec![Hop::Direct]),
            text => parse_proxy_url(text).map(|hop| vec![hop]),
        }
    }

    /// The system's hops to `host:port`, asking the OS (blocking: a PAC file may
    /// be fetched and run).
    fn system_hops_blocking(host: &str, port: u16, secure: bool) -> Vec<Hop> {
        if never_proxied(host) {
            return vec![Hop::Direct];
        }
        if let Some(hops) = dev_override() {
            return hops;
        }
        #[cfg(target_vendor = "apple")]
        {
            let scheme = if secure { "https" } else { "http" };
            crate::apple::hops_for_url(&format!("{scheme}://{}/", authority(host, port)))
        }
        #[cfg(not(target_vendor = "apple"))]
        {
            let _ = port;
            env_hops(host, secure, |name| std::env::var(name).ok())
        }
    }

    /// The hops to try, in order, for a connection to `host:port` (`secure`:
    /// TLS). The system's answer is cached for `CACHE_FOR`.
    pub async fn hops(host: &str, port: u16, secure: bool, config: &ProxyConfig) -> Vec<Hop> {
        match config {
            ProxyConfig::Direct => vec![Hop::Direct],
            ProxyConfig::Fixed(hops) if hops.is_empty() => vec![Hop::Direct],
            ProxyConfig::Fixed(hops) => hops.clone(),
            ProxyConfig::System => {
                if let Some(hops) = cached_for(host, port, secure) {
                    return hops;
                }
                let key = (host.to_ascii_lowercase(), port, secure);
                let owned = host.to_owned();
                let asked =
                    tokio::task::spawn_blocking(move || system_hops_blocking(&owned, port, secure));
                let hops = match tokio::time::timeout(SYSTEM_WAIT, asked).await {
                    Ok(Ok(hops)) => hops,
                    Ok(Err(error)) => {
                        tracing::warn!(%error, "the system proxy lookup failed; connecting directly");
                        vec![Hop::Direct]
                    }
                    Err(_) => {
                        tracing::warn!(
                            host,
                            "the system proxy lookup took too long; connecting directly"
                        );
                        vec![Hop::Direct]
                    }
                };
                remember(key, &hops);
                hops
            }
        }
    }

    /// [`hops`] without waiting: the cached answer, else the system's asked now
    /// on this thread (an HTTP client's proxy callback, which cannot await).
    /// [`warm`] first keeps PAC off the caller's thread.
    pub fn hops_now(host: &str, port: u16, secure: bool, config: &ProxyConfig) -> Vec<Hop> {
        match config {
            ProxyConfig::System => {
                if let Some(hops) = cached_for(host, port, secure) {
                    return hops;
                }
                let key = (host.to_ascii_lowercase(), port, secure);
                let hops = system_hops_blocking(host, port, secure);
                remember(key, &hops);
                hops
            }
            ProxyConfig::Fixed(hops) if !hops.is_empty() => hops.clone(),
            ProxyConfig::Fixed(_) | ProxyConfig::Direct => vec![Hop::Direct],
        }
    }

    /// The proxy an HTTP client with one proxy and no SOCKS (reqwest's
    /// `Proxy::custom`) sends a request for `url` through: the first HTTP proxy the
    /// system names for it, unless the settings go direct before it; `None` is
    /// direct. It reads the cached answer, else asks on this thread ([`hops_now`]):
    /// [`warm`] the origin first.
    pub fn http_proxy_url(url: &url::Url) -> Option<String> {
        let host = url.host_str()?.trim_start_matches('[').trim_end_matches(']');
        let secure = matches!(url.scheme(), "https" | "wss");
        let port = url.port_or_known_default()?;
        for hop in hops_now(host, port, secure, &ProxyConfig::System) {
            match hop {
                Hop::Direct => return None,
                Hop::Http(server) => return Some(server.http_url()),
                Hop::Socks5(_) => {}
            }
        }
        None
    }

    /// Ask the system for `url`'s proxy now, off this thread, so a later
    /// [`hops_now`] finds it cached.
    pub async fn warm(url: &str) {
        let Ok(url) = url::Url::parse(url) else { return };
        let Some(host) = url.host_str() else { return };
        let secure = matches!(url.scheme(), "https" | "wss");
        let port = url.port_or_known_default().unwrap_or(if secure { 443 } else { 80 });
        let _ = hops(
            host.trim_start_matches('[').trim_end_matches(']'),
            port,
            secure,
            &ProxyConfig::System,
        )
        .await;
    }

    /// Bound on reading a proxy's answer head.
    const MAX_HEAD: usize = 16 * 1024;

    /// The proxy's answer to `CONNECT`, up to the blank line, read byte by byte
    /// so not one byte of the tunnel is taken.
    pub(super) async fn read_head(stream: &mut TcpStream) -> std::io::Result<String> {
        let mut head = Vec::with_capacity(256);
        let mut byte = [0u8; 1];
        while !head.ends_with(b"\r\n\r\n") {
            if stream.read(&mut byte).await? == 0 {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "the proxy closed the connection before it answered",
                ));
            }
            let [b] = byte;
            head.push(b);
            if head.len() > MAX_HEAD {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "the proxy's answer is too long",
                ));
            }
        }
        Ok(String::from_utf8_lossy(&head).into_owned())
    }
}

#[cfg(feature = "net")]
use net_lookup::read_head;
#[cfg(all(test, feature = "net"))]
use net_lookup::remember;
#[cfg(feature = "net")]
pub use net_lookup::{cached_hops, forget, hops, hops_now, http_proxy_url, warm};

/// The authentication schemes of a 407's `Proxy-Authenticate` headers
/// (`Basic`, `NTLM`, `Negotiate`, `Digest`).
pub fn auth_schemes(head: &str) -> Vec<String> {
    let mut schemes = Vec::new();
    for line in head.lines().skip(1) {
        let Some((name, value)) = line.split_once(':') else { continue };
        if !name.trim().eq_ignore_ascii_case("proxy-authenticate") {
            continue;
        }
        // Several challenges may share a header, comma separated; a scheme is
        // a challenge's first token (parameters follow it with `=`).
        for part in value.split(',') {
            let token = part.split_whitespace().next().unwrap_or("");
            if !token.is_empty()
                && !token.contains('=')
                && !schemes.iter().any(|s: &String| s.eq_ignore_ascii_case(token))
            {
                schemes.push(token.to_owned());
            }
        }
    }
    schemes
}

/// Whether `host` can stand in a `CONNECT` line as it is: no space, control
/// character (a CR or LF would end the line and smuggle a header), `@`, `/`
/// or other character a host name or bracketed IP literal never has.
pub fn is_plain_host(host: &str) -> bool {
    let bare = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(host);
    !bare.is_empty()
        && bare.len() <= 253
        && bare
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b':' | b'%'))
}

/// Tunnel `stream` (connected to `proxy`) to `host:port` with `CONNECT`,
/// sending Basic credentials when the system has them.
#[cfg(feature = "net")]
pub(crate) async fn http_connect(
    mut stream: TcpStream,
    proxy: &ProxyServer,
    host: &str,
    port: u16,
) -> Result<TcpStream, EgressError> {
    // A name with a space or a line break would end the request line or
    // smuggle headers into the proxy's request.
    if host.is_empty() || host.bytes().any(|b| b.is_ascii_whitespace() || b.is_ascii_control()) {
        return Err(EgressError::Io(format!("not a host name to tunnel to: {host:?}")));
    }
    if !is_plain_host(host) {
        let target = authority(host, port);
        return Err(EgressError::Io(format!(
            "HTTP proxy {proxy}: the destination {target:?} is not a plain host name or address"
        )));
    }
    let auth_extra = proxy.credentials.as_ref().map_or(0, |c| {
        let raw_len = c.username.len().saturating_add(c.password.len()).saturating_add(1);
        raw_len.div_ceil(3).saturating_mul(4).saturating_add(32)
    });
    let mut request = String::with_capacity(
        host.len().saturating_mul(2).saturating_add(auth_extra).saturating_add(112),
    );
    request.push_str("CONNECT ");
    push_authority(&mut request, host, port);
    request.push_str(" HTTP/1.1\r\nHost: ");
    push_authority(&mut request, host, port);
    request.push_str("\r\nUser-Agent: cmux-mobile-link\r\nProxy-Connection: Keep-Alive\r\n");
    if let Some(credentials) = &proxy.credentials {
        let raw_len =
            credentials.username.len().saturating_add(credentials.password.len()).saturating_add(1);
        let mut raw = Vec::with_capacity(raw_len);
        raw.extend_from_slice(credentials.username.as_bytes());
        raw.push(b':');
        raw.extend_from_slice(credentials.password.as_bytes());
        request.push_str("Proxy-Authorization: Basic ");
        base64::engine::general_purpose::STANDARD.encode_string(&raw, &mut request);
        request.push_str("\r\n");
    }
    request.push_str("\r\n");
    let io = |error: std::io::Error| EgressError::Io(format!("HTTP proxy {proxy}: {error}"));
    stream.write_all(request.as_bytes()).await.map_err(io)?;
    let head = read_head(&mut stream).await.map_err(io)?;
    let status_line = head.lines().next().unwrap_or("").trim();
    let code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .unwrap_or(0);
    match code {
        200..=299 => Ok(stream),
        407 => {
            let schemes = auth_schemes(&head);
            let basic = schemes.iter().any(|scheme| scheme.eq_ignore_ascii_case("basic"));
            Err(match (&proxy.credentials, basic) {
                (Some(credentials), true) if credentials.password.is_empty() => {
                    EgressError::ProxyAuthNoPassword {
                        proxy: proxy.to_string(),
                        username: credentials.username.clone(),
                    }
                }
                (Some(_), true) => EgressError::ProxyAuthRefused { proxy: proxy.to_string() },
                (None, true) => EgressError::ProxyAuthMissing { proxy: proxy.to_string() },
                _ => EgressError::ProxyAuthUnsupported {
                    proxy: proxy.to_string(),
                    target: authority(host, port),
                    schemes: if schemes.is_empty() {
                        "an unnamed".to_owned()
                    } else {
                        schemes.join(" or ")
                    },
                },
            })
        }
        _ => Err(EgressError::ProxyRefused {
            proxy: proxy.to_string(),
            target: authority(host, port),
            status: status_line.to_owned(),
        }),
    }
}

/// Tunnel `stream` (connected to `proxy`) to `host:port` with SOCKS5,
/// sending the host name (the proxy resolves it) and, when the system has
/// them, the user name and password (RFC 1929).
#[cfg(feature = "net")]
pub(crate) async fn socks5_connect(
    mut stream: TcpStream,
    proxy: &ProxyServer,
    host: &str,
    port: u16,
) -> Result<TcpStream, EgressError> {
    let io = |error: std::io::Error| EgressError::Io(format!("SOCKS proxy {proxy}: {error}"));
    let refused = |status: String| EgressError::ProxyRefused {
        proxy: proxy.to_string(),
        target: authority(host, port),
        status,
    };
    let hello: &[u8] =
        if proxy.credentials.is_some() { &[0x05, 0x02, 0x00, 0x02] } else { &[0x05, 0x01, 0x00] };
    stream.write_all(hello).await.map_err(io)?;
    let mut choice = [0u8; 2];
    stream.read_exact(&mut choice).await.map_err(io)?;
    match (choice, &proxy.credentials) {
        ([0x05, 0x00], _) => {}
        ([0x05, 0x02], Some(credentials)) => {
            let (user, pass) = (credentials.username.as_bytes(), credentials.password.as_bytes());
            let (Ok(user_len), Ok(pass_len)) = (u8::try_from(user.len()), u8::try_from(pass.len()))
            else {
                return Err(refused("credentials too long for SOCKS5".into()));
            };
            let mut auth =
                Vec::with_capacity(user.len().saturating_add(pass.len()).saturating_add(3));
            auth.push(0x01);
            auth.push(user_len);
            auth.extend_from_slice(user);
            auth.push(pass_len);
            auth.extend_from_slice(pass);
            stream.write_all(&auth).await.map_err(io)?;
            let mut answer = [0u8; 2];
            stream.read_exact(&mut answer).await.map_err(io)?;
            let [_, status] = answer;
            if status != 0x00 {
                return Err(EgressError::ProxyAuthRefused { proxy: proxy.to_string() });
            }
        }
        ([0x05, 0xFF], None) => {
            return Err(EgressError::ProxyAuthMissing { proxy: proxy.to_string() });
        }
        ([0x05, method], _) => {
            return Err(EgressError::ProxyAuthUnsupported {
                proxy: proxy.to_string(),
                target: authority(host, port),
                schemes: format!("SOCKS method {method:#04x}"),
            });
        }
        _ => return Err(refused("not a SOCKS5 proxy".into())),
    }
    let host_bytes = host.trim_start_matches('[').trim_end_matches(']');
    let mut req_buf = [0u8; 263];
    let mut req_len = 3usize;
    if let Some(prefix) = req_buf.get_mut(..3) {
        prefix.copy_from_slice(&[0x05, 0x01, 0x00]);
    }
    match host_bytes.parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            if let Some(slot) = req_buf.get_mut(req_len) {
                *slot = 0x01;
            }
            req_len = req_len.saturating_add(1);
            if let Some(dst) = req_buf.get_mut(req_len..req_len.saturating_add(4)) {
                dst.copy_from_slice(&ip.octets());
            }
            req_len = req_len.saturating_add(4);
        }
        Ok(IpAddr::V6(ip)) => {
            if let Some(slot) = req_buf.get_mut(req_len) {
                *slot = 0x04;
            }
            req_len = req_len.saturating_add(1);
            if let Some(dst) = req_buf.get_mut(req_len..req_len.saturating_add(16)) {
                dst.copy_from_slice(&ip.octets());
            }
            req_len = req_len.saturating_add(16);
        }
        Err(_) => {
            let Ok(name_len) = u8::try_from(host_bytes.len()) else {
                return Err(refused("host name too long for SOCKS5".into()));
            };
            if let Some(slot) = req_buf.get_mut(req_len) {
                *slot = 0x03;
            }
            req_len = req_len.saturating_add(1);
            if let Some(slot) = req_buf.get_mut(req_len) {
                *slot = name_len;
            }
            req_len = req_len.saturating_add(1);
            if let Some(dst) = req_buf.get_mut(req_len..req_len.saturating_add(host_bytes.len())) {
                dst.copy_from_slice(host_bytes.as_bytes());
            }
            req_len = req_len.saturating_add(host_bytes.len());
        }
    }
    if let Some(dst) = req_buf.get_mut(req_len..req_len.saturating_add(2)) {
        dst.copy_from_slice(&port.to_be_bytes());
    }
    req_len = req_len.saturating_add(2);
    stream.write_all(req_buf.get(..req_len).unwrap_or_default()).await.map_err(io)?;
    let mut reply = [0u8; 4];
    stream.read_exact(&mut reply).await.map_err(io)?;
    let [_, rep, _, atyp] = reply;
    if rep != 0x00 {
        return Err(refused(format!("SOCKS5 reply {rep}")));
    }
    // The bound address that follows: IPv4, a name, or IPv6, then the port.
    let rest = match atyp {
        0x01 => 4 + 2,
        0x04 => 16 + 2,
        0x03 => {
            let mut len = [0u8; 1];
            stream.read_exact(&mut len).await.map_err(io)?;
            let [name_len] = len;
            usize::from(name_len).saturating_add(2)
        }
        _ => return Err(refused("SOCKS5 reply with an unknown address type".into())),
    };
    let mut skip = [0u8; 257];
    if let Some(dst) = skip.get_mut(..rest) {
        stream.read_exact(dst).await.map_err(io)?;
    }
    Ok(stream)
}

#[cfg(test)]
#[path = "proxy_tests.rs"]
mod tests;
