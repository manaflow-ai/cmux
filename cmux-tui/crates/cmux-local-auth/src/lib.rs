//! The handshake rule every cmux localhost listener applies before its
//! protocol starts (plans/cmux-next/identity.md section 4; spec
//! identity-and-permissions.md section 3, "Localhost HTTP rule"):
//!
//! 1. `Host` names a loopback host (or a name the listener adds, such as its
//!    tailnet name), so a DNS-rebound name is refused.
//! 2. `Origin` is absent (not a browser) or one of the listener's own origins
//!    (or one it adds). `null` is always refused: sandboxed frames on any web
//!    page send it.
//! 3. A token is mandatory and compared in constant time.
//!
//! Pure: no I/O, no allocation on the accept path.
//! [`frontend_proof`] holds the Mac app's install-key proof (P8 slice 3b-2).

pub mod frontend_proof;

use subtle::ConstantTimeEq;

/// Why a handshake was refused. Every refusal is an HTTP 403 (a 401 for a
/// missing or wrong token) sent before any protocol byte.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// No `Host` header, or more than one.
    MissingHost,
    /// `Host` is not a loopback host or a host the listener added.
    ForeignHost,
    /// More than one `Origin` header.
    AmbiguousOrigin,
    /// `Origin: null`.
    NullOrigin,
    /// `Origin` is not one of the listener's origins.
    ForeignOrigin,
    /// No token was presented.
    MissingToken,
    /// The token does not match.
    WrongToken,
}

impl Refusal {
    /// The HTTP status for this refusal.
    pub fn status(self) -> u16 {
        match self {
            Self::MissingToken | Self::WrongToken => 401,
            _ => 403,
        }
    }

    /// A stable snake_case reason for logs and response bodies. It never
    /// contains the presented value.
    pub fn reason(self) -> &'static str {
        match self {
            Self::MissingHost => "missing_host",
            Self::ForeignHost => "foreign_host",
            Self::AmbiguousOrigin => "ambiguous_origin",
            Self::NullOrigin => "null_origin",
            Self::ForeignOrigin => "foreign_origin",
            Self::MissingToken => "missing_token",
            Self::WrongToken => "wrong_token",
        }
    }
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.reason())
    }
}

impl std::error::Error for Refusal {}

/// The Origin and Host rule of one listener.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListenerPolicy {
    port: u16,
    check_host: bool,
    address_literal_hosts: bool,
    extra_hosts: Vec<String>,
    extra_origins: Vec<String>,
}

impl ListenerPolicy {
    /// A listener bound on `port` of a loopback address. Its own origins are
    /// `http://127.0.0.1:<port>`, `http://localhost:<port>` and
    /// `http://[::1]:<port>`.
    pub fn loopback(port: u16) -> Self {
        Self {
            port,
            check_host: true,
            address_literal_hosts: false,
            extra_hosts: Vec::new(),
            extra_origins: Vec::new(),
        }
    }

    /// The policy for a listener bound on `address`. A loopback bind gets
    /// [`ListenerPolicy::loopback`]. A non-loopback bind (an explicit opt-in
    /// such as an acpmux peer listener or tailnet mode) is reached by names
    /// the daemon cannot list, so it skips the `Host` rule; its token and
    /// `Origin` rules still apply, and its only browser origins are the
    /// loopback ones.
    pub fn for_bind(address: std::net::SocketAddr) -> Self {
        let mut policy = Self::loopback(address.port());
        policy.check_host = address.ip().is_loopback();
        policy
    }

    /// The policy for a listener bound on `address` that keeps the `Host`
    /// rule on every bind. A non-loopback bind also accepts any IP address
    /// literal in `Host` (clients dial it by address; a DNS-rebound page
    /// always sends the domain name it loaded from), and names it is reached
    /// by must be added with [`ListenerPolicy::with_host`]. Use this where a
    /// wide bind must not turn the rebinding defense off (the daemon `--ws`
    /// listener).
    pub fn for_bind_keeping_host_rule(address: std::net::SocketAddr) -> Self {
        let mut policy = Self::loopback(address.port());
        policy.address_literal_hosts = !address.ip().is_loopback();
        policy
    }

    /// Also accept `host` (a name or address, without port) in `Host`, and
    /// `http://<host>:<port>` as an origin. For tailnet mode.
    pub fn with_host(mut self, host: &str) -> Self {
        let host = normalize_host_name(host);
        if !host.is_empty() && !self.extra_hosts.contains(&host) {
            self.extra_hosts.push(host);
        }
        self
    }

    /// Also accept `origin` (`scheme://host[:port]`, compared after
    /// [`parse_origin`] normalization). A value that does not parse, and
    /// `null`, are ignored; callers that take origins from users validate
    /// them with [`parse_origin`] first and report the error.
    pub fn with_origin(mut self, origin: &str) -> Self {
        if let Some(origin) = parse_origin(origin)
            && !self.extra_origins.contains(&origin)
        {
            self.extra_origins.push(origin);
        }
        self
    }

    /// The port this policy was built for.
    pub fn port(&self) -> u16 {
        self.port
    }

    /// Check the `Host` and `Origin` header values of one request (every
    /// value of each header, in order).
    pub fn check(&self, hosts: &[&str], origins: &[&str]) -> Result<(), Refusal> {
        let [host] = hosts else { return Err(Refusal::MissingHost) };
        if self.check_host && !self.host_allowed(host) {
            return Err(Refusal::ForeignHost);
        }
        match origins {
            [] => Ok(()),
            [origin] => self.origin_allowed(origin),
            _ => Err(Refusal::AmbiguousOrigin),
        }
    }

    fn host_allowed(&self, value: &str) -> bool {
        let Some(name) = host_without_port(value.trim()) else { return false };
        let bare = strip_host_decorators(name);
        is_loopback_name_ci(bare)
            || self.extra_hosts.iter().any(|h| h.eq_ignore_ascii_case(bare))
            || (self.address_literal_hosts && bare.parse::<std::net::IpAddr>().is_ok())
    }

    fn origin_allowed(&self, value: &str) -> Result<(), Refusal> {
        if value.trim().eq_ignore_ascii_case("null") {
            return Err(Refusal::NullOrigin);
        }
        let Some(parts) = parse_origin_parts(value) else {
            return Err(Refusal::ForeignOrigin);
        };
        if !self.extra_origins.is_empty()
            && self.extra_origins.iter().any(|allowed| parts.matches_normalized(allowed))
        {
            return Ok(());
        }
        if !parts.scheme.eq_ignore_ascii_case("http") || parts.host.is_empty() {
            return Err(Refusal::ForeignOrigin);
        }
        let port = parts.explicit_port.unwrap_or(80);
        if port != self.port {
            return Err(Refusal::ForeignOrigin);
        }
        let bare = strip_host_decorators(parts.host);
        let own_name = is_loopback_name_ci(bare)
            || self.extra_hosts.iter().any(|h| h.eq_ignore_ascii_case(bare));
        if own_name { Ok(()) } else { Err(Refusal::ForeignOrigin) }
    }
}

/// Constant-time token comparison. An empty expected token never matches,
/// so a listener cannot run "open" by configuring an empty string.
pub fn tokens_match(provided: &str, expected: &str) -> bool {
    if expected.is_empty() {
        return false;
    }
    bool::from(provided.as_bytes().ct_eq(expected.as_bytes()))
}

/// Check a presented token against the listener's token.
pub fn check_token(provided: Option<&str>, expected: &str) -> Result<(), Refusal> {
    match provided {
        None => Err(Refusal::MissingToken),
        Some("") => Err(Refusal::MissingToken),
        Some(provided) if tokens_match(provided, expected) => Ok(()),
        Some(_) => Err(Refusal::WrongToken),
    }
}

/// The token of an `Authorization: Bearer <token>` value.
pub fn bearer_token(authorization: &str) -> Option<&str> {
    let value = authorization.trim();
    let (scheme, token) = value.split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("bearer") {
        return None;
    }
    let token = token.trim();
    (!token.is_empty()).then_some(token)
}

/// The value of the first `token=` item of a URL query (no percent-decoding:
/// cmux tokens are base64url or hex).
pub fn query_token(query: &str) -> Option<&str> {
    query.split('&').find_map(|item| item.strip_prefix("token=")).filter(|token| !token.is_empty())
}

#[inline]
fn is_loopback_name_ci(name: &str) -> bool {
    name == "127.0.0.1" || name == "::1" || name.eq_ignore_ascii_case("localhost")
}

#[inline]
fn strip_host_decorators(name: &str) -> &str {
    let name = name.trim().trim_end_matches('.');
    name.strip_prefix('[').and_then(|inner| inner.strip_suffix(']')).unwrap_or(name)
}

/// Lowercase, without a trailing dot and without IPv6 brackets.
fn normalize_host_name(name: &str) -> String {
    strip_host_decorators(name).to_ascii_lowercase()
}

struct OriginParts<'a> {
    scheme: &'a str,
    host: &'a str,
    explicit_port: Option<u16>,
}

impl OriginParts<'_> {
    /// Zero-alloc comparison against an origin already normalized by [`parse_origin`].
    #[inline]
    fn matches_normalized(&self, normalized: &str) -> bool {
        let Some((a_scheme, rest)) = normalized.split_once("://") else {
            return false;
        };
        if !self.scheme.eq_ignore_ascii_case(a_scheme) {
            return false;
        }
        if self.host.is_empty() {
            return rest.is_empty();
        }
        match self.explicit_port {
            Some(port) => {
                let Some(a_host) = rest.get(..self.host.len()) else {
                    return false;
                };
                if !self.host.eq_ignore_ascii_case(a_host) {
                    return false;
                }
                let Some(port_str) = rest.get(self.host.len()..).and_then(|s| s.strip_prefix(':'))
                else {
                    return false;
                };
                let mut buf = [0u8; 5];
                let port_bytes = format_u16_stack(port, &mut buf);
                port_str.as_bytes() == port_bytes
            }
            None => self.host.eq_ignore_ascii_case(rest),
        }
    }
}

#[inline]
fn format_u16_stack(mut value: u16, buf: &mut [u8; 5]) -> &[u8] {
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(value.wrapping_rem(10)).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(digit);
        }
        value = value.wrapping_div(10);
        if value == 0 {
            break;
        }
    }
    buf.get(pos..).unwrap_or(b"0")
}

#[inline]
fn push_ascii_lowercased(out: &mut String, s: &str) {
    let bytes = s.as_bytes();
    let mut start = 0usize;
    for (idx, &b) in bytes.iter().enumerate() {
        if b.is_ascii_uppercase() {
            if let Some(chunk) = s.get(start..idx) {
                out.push_str(chunk);
            }
            out.push(b.to_ascii_lowercase() as char);
            start = idx.saturating_add(1);
        }
    }
    if let Some(tail) = s.get(start..) {
        out.push_str(tail);
    }
}

#[inline]
fn parse_origin_parts(origin: &str) -> Option<OriginParts<'_>> {
    let origin = origin.trim();
    let (scheme, rest) = origin.split_once("://")?;
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    if scheme.is_empty()
        || !scheme.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"+-.".contains(&byte))
    {
        return None;
    }
    if rest.is_empty() {
        return scheme.eq_ignore_ascii_case("file").then_some(OriginParts {
            scheme,
            host: "",
            explicit_port: None,
        });
    }
    let (name, port) = split_host_port(rest)?;
    let name = name.trim_end_matches('.');
    if name.is_empty() {
        return None;
    }
    let default = if scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("ws") {
        Some(80)
    } else if scheme.eq_ignore_ascii_case("https") || scheme.eq_ignore_ascii_case("wss") {
        Some(443)
    } else {
        None
    };
    let explicit_port = port.filter(|&p| Some(p) != default);
    Some(OriginParts { scheme, host: name, explicit_port })
}

/// The normalized form of an origin `scheme://host[:port]`: lowercase, no
/// trailing slash, no default port (80 for http and ws, 443 for https and
/// wss), IPv6 in brackets. None for `null`, a missing scheme, a path,
/// userinfo or a bad port. `file://` (no host) is kept as is; the policy
/// never accepts it unless a listener adds it.
pub fn parse_origin(origin: &str) -> Option<String> {
    let parts = parse_origin_parts(origin)?;
    if parts.host.is_empty() {
        return Some("file://".to_owned());
    }
    let mut port_buf = [0u8; 5];
    let port_str = parts
        .explicit_port
        .and_then(|p| std::str::from_utf8(format_u16_stack(p, &mut port_buf)).ok());
    let extra_port = port_str.map_or(0, |s| s.len().saturating_add(1));
    let mut out = String::with_capacity(
        parts
            .scheme
            .len()
            .saturating_add(3)
            .saturating_add(parts.host.len())
            .saturating_add(extra_port),
    );
    push_ascii_lowercased(&mut out, parts.scheme);
    out.push_str("://");
    push_ascii_lowercased(&mut out, parts.host);
    if let Some(p) = port_str {
        out.push(':');
        out.push_str(p);
    }
    Some(out)
}

/// The host part of a `Host` value (`name`, `name:port`, `[v6]`, `[v6]:port`).
/// None when the value is malformed.
#[inline]
fn host_without_port(value: &str) -> Option<&str> {
    split_host_port(value).map(|(name, _)| name)
}

fn split_host_port(value: &str) -> Option<(&str, Option<u16>)> {
    if value.is_empty() || value.as_bytes().iter().any(|&b| matches!(b, b'/' | b'@' | b' ' | b'\t'))
    {
        return None;
    }
    if let Some(rest) = value.strip_prefix('[') {
        let (address, after) = rest.split_once(']')?;
        let name = value.get(..address.len().saturating_add(2))?;
        return match after {
            "" => Some((name, None)),
            port => Some((name, Some(port.strip_prefix(':')?.parse().ok()?))),
        };
    }
    match value.rsplit_once(':') {
        // A bare IPv6 address without brackets is not a valid Host value.
        Some((name, _)) if name.as_bytes().contains(&b':') => None,
        Some((name, port)) => Some((name, Some(port.parse().ok()?))),
        None => Some((value, None)),
    }
}
