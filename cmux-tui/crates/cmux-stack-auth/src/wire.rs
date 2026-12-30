//! The wire rules every call shares: the session pair, the form encoding of the OAuth token
//! endpoint, how a response's Stack headers read, `Retry-After`, and how a 429 is reported
//! with no id, token or address in it (the SDK's APIClient.swift and RateLimitObservation.swift).

use std::time::{Duration, SystemTime};

#[cfg(feature = "http")]
use reqwest::header::HeaderMap;

/// A signed-in session's token pair, as the caller's store holds it. A call that refreshes the
/// access token writes the new one here; the caller persists it.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct Session {
    pub access_token: Option<String>,
    pub refresh_token: Option<String>,
}

impl Session {
    pub fn new(access_token: Option<&str>, refresh_token: Option<&str>) -> Self {
        Session {
            access_token: access_token.map(str::to_owned),
            refresh_token: refresh_token.map(str::to_owned),
        }
    }
}

/// Never the tokens: only which are present.
impl std::fmt::Debug for Session {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Session")
            .field("access_token", &self.access_token.as_ref().map(|_| "<redacted>"))
            .field("refresh_token", &self.refresh_token.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

/// The shape of a 429 body: the Stack API answers JSON, an edge throttle in front of it HTML.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BodyKind {
    Json,
    Html,
    Other,
}

fn contains_ascii_icase(haystack: &str, needle: &[u8]) -> bool {
    !needle.is_empty()
        && haystack
            .as_bytes()
            .windows(needle.len())
            .any(|window| window.eq_ignore_ascii_case(needle))
}

impl BodyKind {
    /// By content type, then by the first non-space byte of the body's first 64.
    pub fn classify(content_type: Option<&str>, body: &[u8]) -> Self {
        if let Some(kind) = content_type {
            if contains_ascii_icase(kind, b"json") {
                return BodyKind::Json;
            }
            if contains_ascii_icase(kind, b"html") {
                return BodyKind::Html;
            }
        }
        match body.iter().take(64).find(|b| !b.is_ascii_whitespace()) {
            Some(b'<') => BodyKind::Html,
            Some(b'{' | b'[') => BodyKind::Json,
            _ => BodyKind::Other,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            BodyKind::Json => "json",
            BodyKind::Html => "html",
            BodyKind::Other => "other",
        }
    }
}

const MAX_REDACTED_ENDPOINT_LEN: usize = 200;

/// A URL path for telemetry: no query, and every segment that is not a route word (`users`,
/// `sign-in`, `v1`) replaced by `ID`, so no id, token or address survives. At most 200 chars.
pub fn redacted_endpoint(path: &str) -> String {
    let path = path.split(['?', '#']).next().unwrap_or_default();
    if path.is_empty() {
        return "/".to_owned();
    }
    // Every emitted piece is pure ASCII (either a lowercase route word / `vNN` or `"ID"`),
    // so byte length equals char count.
    let mut out = String::with_capacity(path.len().min(MAX_REDACTED_ENDPOINT_LEN));
    for (idx, segment) in path.split('/').enumerate() {
        if idx > 0 {
            if out.len() >= MAX_REDACTED_ENDPOINT_LEN {
                break;
            }
            out.push('/');
        }
        let remaining = MAX_REDACTED_ENDPOINT_LEN - out.len();
        if remaining == 0 {
            break;
        }
        let piece = if is_identifier_like(segment) { "ID" } else { segment };
        let take = piece.len().min(remaining);
        if let Some(slice) = piece.get(..take) {
            out.push_str(slice);
        }
        if out.len() >= MAX_REDACTED_ENDPOINT_LEN {
            break;
        }
    }
    out
}

fn is_identifier_like(segment: &str) -> bool {
    let bytes = segment.as_bytes();
    let Some((&first, rest)) = bytes.split_first() else { return false };
    // Non-ASCII bytes fail both `is_version` and `is_route_word`, so any segment longer
    // than 24 bytes is guaranteed to be identifier-like.
    if bytes.len() > 24 {
        return true;
    }
    let is_version =
        first == b'v' && (1..=2).contains(&rest.len()) && rest.iter().all(u8::is_ascii_digit);
    if is_version {
        return false;
    }
    let is_route_word = first.is_ascii_lowercase()
        && rest.iter().all(|b| b.is_ascii_lowercase() || *b == b'-' || *b == b'_');
    !is_route_word
}

/// The longest wait any `Retry-After` is taken for: a remote header, bounded for every caller.
const MAX_RETRY_AFTER: f64 = 86_400.0;

/// A `Retry-After` value (delta-seconds or an HTTP-date) as seconds from `now`, at most a day;
/// `None` when absent or unreadable.
pub fn retry_after_seconds(value: Option<&str>, now: SystemTime) -> Option<f64> {
    let raw = value?.trim();
    if raw.is_empty() {
        return None;
    }
    if let Ok(seconds) = raw.parse::<f64>() {
        return (seconds.is_finite() && seconds >= 0.0).then(|| seconds.min(MAX_RETRY_AFTER));
    }
    let date = httpdate::parse_http_date(raw).ok()?;
    let ahead = date.duration_since(now).unwrap_or(Duration::ZERO);
    Some(ahead.as_secs_f64().min(MAX_RETRY_AFTER))
}

/// Percent-encodes `value` into `out` for an `application/x-www-form-urlencoded` body: only
/// RFC 3986's unreserved characters stay (the SDK's `formURLEncode`; stricter than a query
/// encoder, which lets `&`, `=` and `+` through).
#[cfg(any(feature = "http", test))]
fn push_form_encoded(out: &mut String, value: &str) {
    let bytes = value.as_bytes();
    let mut start = 0;
    for (idx, &byte) in bytes.iter().enumerate() {
        if !(byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~')) {
            if start < idx
                && let Some(plain) = value.get(start..idx)
            {
                out.push_str(plain);
            }
            out.push('%');
            out.push(hex_digit(byte >> 4));
            out.push(hex_digit(byte & 0x0f));
            start = idx + 1;
        }
    }
    if start < bytes.len()
        && let Some(plain) = value.get(start..)
    {
        out.push_str(plain);
    }
}

/// Percent-encodes `value` for an `application/x-www-form-urlencoded` body.
#[cfg(test)]
pub(crate) fn form_encode(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    push_form_encoded(&mut out, value);
    out
}

#[cfg(any(feature = "http", test))]
fn hex_digit(nibble: u8) -> char {
    let nibble = nibble & 0x0f;
    if nibble < 10 { char::from(b'0' + nibble) } else { char::from(b'A' + (nibble - 10)) }
}

/// A form body from `pairs`, each value encoded.
#[cfg(any(feature = "http", test))]
pub(crate) fn form(pairs: &[(&str, &str)]) -> String {
    let capacity: usize = pairs.iter().map(|(name, value)| name.len() + value.len() + 2).sum();
    let mut out = String::with_capacity(capacity);
    for (idx, &(name, value)) in pairs.iter().enumerate() {
        if idx > 0 {
            out.push('&');
        }
        out.push_str(name);
        out.push('=');
        push_form_encoded(&mut out, value);
    }
    out
}

/// Looks up `<prefix><suffix>` in `headers` using a stack buffer when it fits.
#[cfg(feature = "http")]
fn prefixed_header_str<'a>(headers: &'a HeaderMap, prefix: &[u8], suffix: &str) -> Option<&'a str> {
    const STACK_CAP: usize = 64;
    let total = prefix.len().checked_add(suffix.len())?;
    if total <= STACK_CAP {
        let mut buf = [0_u8; STACK_CAP];
        buf.get_mut(..prefix.len())?.copy_from_slice(prefix);
        buf.get_mut(prefix.len()..total)?.copy_from_slice(suffix.as_bytes());
        let name = std::str::from_utf8(buf.get(..total)?).ok()?;
        return headers.get(name).and_then(|value| value.to_str().ok());
    }
    let prefix_str = std::str::from_utf8(prefix).ok()?;
    let mut name = String::with_capacity(total);
    name.push_str(prefix_str);
    name.push_str(suffix);
    headers.get(name.as_str()).and_then(|value| value.to_str().ok())
}

/// A Stack response header by its Hexclave name, else the legacy `x-stack-*` name, borrowed.
#[cfg(feature = "http")]
pub(crate) fn hexclave_header_str<'a>(headers: &'a HeaderMap, suffix: &str) -> Option<&'a str> {
    prefixed_header_str(headers, b"x-hexclave-", suffix)
        .or_else(|| prefixed_header_str(headers, b"x-stack-", suffix))
}

/// A Stack response header by its Hexclave name, else the legacy `x-stack-*` name.
#[cfg(feature = "http")]
pub(crate) fn hexclave_header(headers: &HeaderMap, suffix: &str) -> Option<String> {
    hexclave_header_str(headers, suffix).map(str::to_owned)
}

/// A response header as borrowed text.
#[cfg(feature = "http")]
pub(crate) fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name).and_then(|value| value.to_str().ok())
}

/// Why a request got no answer, in fixed words: reqwest's own text names the URL, which can
/// carry a code or a token.
#[cfg(feature = "http")]
pub(crate) fn transport_words(error: &reqwest::Error) -> &'static str {
    if error.is_timeout() {
        "timed out"
    } else if error.is_connect() {
        "could not connect"
    } else if error.is_body() || error.is_decode() {
        "the answer broke off"
    } else {
        "the request failed"
    }
}

/// One shared HTTP client: no redirects (a redirect would carry the token headers elsewhere).
#[cfg(feature = "http")]
pub(crate) fn http_client() -> Result<reqwest::Client, &'static str> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    cmux_egress::client_builder("cmux_stack_auth::wire")
        .redirect(reqwest::redirect::Policy::none())
        .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|_| "could not build the HTTP client")
}

#[cfg(test)]
#[path = "wire_tests.rs"]
mod tests;
