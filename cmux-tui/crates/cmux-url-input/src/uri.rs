//! The URL syntax the typed policy needs, in place of the three Foundation
//! parsers the Swift resolver called:
//!
//! - [`parse_strict`] is `URLComponents(string:)`: RFC 3986 generic syntax,
//!   nil (here `None`) for any character the grammar does not allow. The
//!   string a valid input gives back (`components.url`) is the input itself.
//! - [`parse_lenient`] is `URL(string:)` as linked on macOS 14 and later: it
//!   percent-encodes characters the grammar does not allow, then parses.
//! - [`file_url`] is `URL(filePath:)` with the path's directory hint taken
//!   from a trailing slash: `file://` and the path, percent-encoded with
//!   `CharacterSet.urlPathAllowed`.
//!
//! The outputs for ASCII input that is already valid are byte-equal to
//! Foundation's (the ported Swift corpus holds them). Non-ASCII hosts (Foundation
//! IDNA-encodes them in `URL(string:)`) are not modelled; the Swift side-by-side
//! test of the app half compares them before the Swift copy goes.

use crate::text::{push_percent_byte, split_before};

/// The parts of a parsed URL the resolver reads.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Parts<'a> {
    /// As written (not lowercased).
    pub scheme: &'a str,
    /// The host as written, brackets kept for an IP literal; `None` when the
    /// URL has no authority (`about:blank`, `cmux:stashed`), `Some("")` for
    /// `file:///x`.
    pub host: Option<&'a str>,
    /// The path as written (percent-encoded).
    pub path: &'a str,
    /// The port digits as written, `""` when the authority names none.
    pub port: &'a str,
    /// The query after `?`, as written (percent-encoded); `None` without a `?`.
    pub query: Option<&'a str>,
}

#[inline]
fn is_unreserved_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~')
}

#[inline]
fn is_sub_delim_byte(b: u8) -> bool {
    matches!(b, b'!' | b'$' | b'&' | b'\'' | b'(' | b')' | b'*' | b'+' | b',' | b';' | b'=')
}

#[inline]
fn is_gen_delim_byte(b: u8) -> bool {
    matches!(b, b':' | b'/' | b'?' | b'#' | b'[' | b']' | b'@')
}

#[inline]
fn is_pchar_byte(b: u8) -> bool {
    is_unreserved_byte(b) || is_sub_delim_byte(b) || matches!(b, b':' | b'@')
}

/// Every byte in `text` is `allowed` (ASCII) or starts a `%HH` escape.
#[inline]
fn valid_component(text: &str, allowed: impl Fn(u8) -> bool) -> bool {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b == b'%' {
            let ok = bytes.get(i.saturating_add(1)).is_some_and(u8::is_ascii_hexdigit)
                && bytes.get(i.saturating_add(2)).is_some_and(u8::is_ascii_hexdigit);
            if !ok {
                return false;
            }
            i = i.saturating_add(3);
        } else if allowed(b) {
            i = i.saturating_add(1);
        } else {
            return false;
        }
    }
    true
}

#[inline]
fn valid_scheme(scheme: &str) -> bool {
    let mut bytes = scheme.bytes();
    bytes.next().is_some_and(|b| b.is_ascii_alphabetic())
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

fn valid_ip_literal(literal: &str) -> bool {
    if let Some(future) = literal.strip_prefix(['v', 'V']) {
        let Some((version, rest)) = future.split_once('.') else {
            return false;
        };
        return !version.is_empty()
            && version.bytes().all(|b| b.is_ascii_hexdigit())
            && !rest.is_empty()
            && rest.bytes().all(|b| is_unreserved_byte(b) || is_sub_delim_byte(b) || b == b':');
    }
    literal.parse::<std::net::Ipv6Addr>().is_ok()
}

/// `host[:port]` of an authority; the host (brackets kept) and the port digits when valid.
fn valid_host_port(host_port: &str) -> Option<(&str, &str)> {
    let (host, port) = if let Some(after_open) = host_port.strip_prefix('[') {
        let (literal, rest) = after_open.split_once(']')?;
        if !valid_ip_literal(literal) {
            return None;
        }
        let port = match rest.strip_prefix(':') {
            Some(port) => port,
            None if rest.is_empty() => "",
            None => return None,
        };
        // The host with its brackets: `host_port` without the `rest` after `]`.
        (host_port.strip_suffix(rest)?, port)
    } else {
        let (host, port) = host_port.split_once(':').unwrap_or((host_port, ""));
        if !valid_component(host, |b| is_unreserved_byte(b) || is_sub_delim_byte(b)) {
            return None;
        }
        (host, port)
    };
    port.bytes().all(|b| b.is_ascii_digit()).then_some((host, port))
}

/// `URLComponents(string:)` for an absolute URL; `None` when the text is not
/// valid RFC 3986 (a space, `|`, a stray `%`, a non-ASCII character...).
pub(crate) fn parse_strict(text: &str) -> Option<Parts<'_>> {
    let (scheme, after) = text.split_once(':')?;
    if !valid_scheme(scheme) {
        return None;
    }
    let (host, port, rest) = if let Some(authority_and_rest) = after.strip_prefix("//") {
        let (authority, rest) = split_before(authority_and_rest, |c| matches!(c, '/' | '?' | '#'));
        let host_port = match authority.rsplit_once('@') {
            Some((userinfo, host_port)) => {
                if !valid_component(userinfo, |b| {
                    is_unreserved_byte(b) || is_sub_delim_byte(b) || b == b':'
                }) {
                    return None;
                }
                host_port
            }
            None => authority,
        };
        let (host, port) = valid_host_port(host_port)?;
        (Some(host), port, rest)
    } else {
        (None, "", after)
    };
    let (before_fragment, fragment) = split_before(rest, |c| c == '#');
    let (path, query) = split_before(before_fragment, |c| c == '?');
    let query_or_fragment = |b: u8| is_pchar_byte(b) || matches!(b, b'/' | b'?');
    let valid = valid_component(path, |b| is_pchar_byte(b) || b == b'/')
        && valid_component(query.strip_prefix('?').unwrap_or(""), query_or_fragment)
        && valid_component(fragment.strip_prefix('#').unwrap_or(""), query_or_fragment);
    valid.then_some(Parts { scheme, host, path, port, query: query.strip_prefix('?') })
}

fn encode_lenient_bytes(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut encoded = String::with_capacity(text.len().saturating_add(8));
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        let keep = if b == b'%' {
            bytes.get(i.saturating_add(1)).is_some_and(u8::is_ascii_hexdigit)
                && bytes.get(i.saturating_add(2)).is_some_and(u8::is_ascii_hexdigit)
        } else {
            is_unreserved_byte(b) || is_sub_delim_byte(b) || is_gen_delim_byte(b)
        };
        if keep {
            let start = i;
            i = i.saturating_add(if b == b'%' { 3 } else { 1 });
            while let Some(&next) = bytes.get(i) {
                if next == b'%' {
                    if bytes.get(i.saturating_add(1)).is_some_and(u8::is_ascii_hexdigit)
                        && bytes.get(i.saturating_add(2)).is_some_and(u8::is_ascii_hexdigit)
                    {
                        i = i.saturating_add(3);
                    } else {
                        break;
                    }
                } else if is_unreserved_byte(next)
                    || is_sub_delim_byte(next)
                    || is_gen_delim_byte(next)
                {
                    i = i.saturating_add(1);
                } else {
                    break;
                }
            }
            if let Some(slice) = text.get(start..i) {
                encoded.push_str(slice);
            }
        } else {
            push_percent_byte(&mut encoded, b);
            i = i.saturating_add(1);
        }
    }
    encoded
}

/// `URL(string:)`: the text when it is valid, else the text with every
/// character the grammar never allows (and every `%` that starts no escape)
/// percent-encoded, when that is valid. Returns the URL string.
pub(crate) fn parse_lenient(text: &str) -> Option<String> {
    if parse_strict(text).is_some() {
        return Some(text.to_string());
    }
    let encoded = encode_lenient_bytes(text);
    parse_strict(&encoded).is_some().then_some(encoded)
}

/// `CharacterSet.urlPathAllowed`: no `;`, `?`, `#` or `%`.
#[inline]
fn is_path_allowed_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'!' | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b'-'
                | b'.'
                | b'/'
                | b':'
                | b'='
                | b'@'
                | b'_'
                | b'~'
        )
}

/// `URL(filePath: path).absoluteString` for an absolute path.
pub(crate) fn file_url(path: &str) -> String {
    let mut out = String::with_capacity(path.len().saturating_add(8));
    out.push_str("file://");
    let bytes = path.as_bytes();
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if is_path_allowed_byte(b) {
            let start = i;
            i = i.saturating_add(1);
            while bytes.get(i).is_some_and(|&next| is_path_allowed_byte(next)) {
                i = i.saturating_add(1);
            }
            if let Some(slice) = path.get(start..i) {
                out.push_str(slice);
            }
        } else {
            push_percent_byte(&mut out, b);
            i = i.saturating_add(1);
        }
    }
    out
}

/// The parts of a URL as Foundation's `URL` gives them, for the app's URL rules that read a
/// `URL` (`url.scheme`, `url.host(percentEncoded: true)`, `url.port`,
/// `url.path(percentEncoded: true)`, `url.query(percentEncoded: true)`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UrlParts {
    /// As written (not lowercased).
    pub scheme: String,
    /// The host as written (percent-encoded, brackets kept for an IP literal); `None` when the URL
    /// has no authority (`about:blank`), `Some("")` for `file:///x`.
    pub host: Option<String>,
    /// The port, `None` when the URL names none (or it does not fit).
    pub port: Option<i64>,
    /// The path as written (percent-encoded), `""` for `https://a.org`.
    pub path: String,
    /// The query after `?` as written (percent-encoded); `None` without a `?`.
    pub query: Option<String>,
}

/// The parts of `text` read the way `URL(string:)` reads it (characters the grammar never allows
/// are percent-encoded first); `None` when `URL(string:)` gives nil or the URL has no scheme.
fn owned_parts(parts: Parts<'_>) -> UrlParts {
    UrlParts {
        scheme: parts.scheme.to_string(),
        host: parts.host.map(str::to_string),
        port: if parts.port.is_empty() { None } else { parts.port.parse().ok() },
        path: parts.path.to_string(),
        query: parts.query.map(str::to_string),
    }
}

pub fn url_parts(text: &str) -> Option<UrlParts> {
    if let Some(parts) = parse_strict(text) {
        return Some(owned_parts(parts));
    }
    let encoded = encode_lenient_bytes(text);
    parse_strict(&encoded).map(owned_parts)
}
