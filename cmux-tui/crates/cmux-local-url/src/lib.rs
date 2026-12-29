//! The loopback URLs a dev server prints, and the TCP connect that confirms
//! one listens (plans/cmux-next/workspace-proxy-DESIGN.md section 6).
//!
//! No process scanning (plans/cmux-next/pty-holder.md section 4): a server
//! prints where it listens (`http://localhost:5173/`, `127.0.0.1:8000`), and
//! [`candidates`] finds each port named on a loopback or wildcard host in that
//! text. [`probe`] then connects to 127.0.0.1 and ::1: only a port that
//! accepts is a server. The daemon's `terminal-ports` reads a terminal's text
//! this way (cmux-tui-core), and acpmux a background process's output file.

use std::borrow::Cow;
use std::net::{Ipv6Addr, SocketAddr, TcpStream};
use std::time::Duration;

pub mod side;

/// Distinct ports [`candidates`] returns, most recently printed first.
pub const MAX_CANDIDATES: usize = 32;
const PROBE_TIMEOUT: Duration = Duration::from_millis(150);

/// A port the text names on a loopback or wildcard host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub port: u16,
    /// The host as printed: `localhost`, `127.0.0.1`, `0.0.0.0`, `[::1]`...
    pub host: String,
    /// The printed URL, or `http://<host>:<port>/` when the text had no scheme.
    pub url: String,
}

/// ASCII bytes that terminate the optional URL path (`/[^\s'"<>()\[\],]*`).
#[inline]
const fn is_ascii_path_stop(b: u8) -> bool {
    matches!(
        b,
        b' ' | b'\t'
            | b'\n'
            | 0x0b
            | 0x0c
            | b'\r'
            | b'\''
            | b'"'
            | b'<'
            | b'>'
            | b'('
            | b')'
            | b'['
            | b']'
            | b','
    )
}

#[derive(Clone, Copy)]
enum HostKind {
    Localhost,
    Wildcard,
    Unspecified,
    Ipv6Loopback,
    Ipv6Unspecified,
    Ipv4Loopback,
    Ipv6MappedV4,
}

/// Matches `127(?:\.\d{1,3}){3}` ending at `end` with start `>= min_start`.
fn match_127_ipv4(bytes: &[u8], min_start: usize, end: usize) -> Option<usize> {
    let mut pos = end;
    for _ in 0..3 {
        let mut digits = 0usize;
        while digits < 3
            && pos > min_start
            && bytes.get(pos.saturating_sub(1)).is_some_and(u8::is_ascii_digit)
        {
            pos = pos.saturating_sub(1);
            digits = digits.saturating_add(1);
        }
        if digits == 0 || pos <= min_start || bytes.get(pos.saturating_sub(1)) != Some(&b'.') {
            return None;
        }
        pos = pos.saturating_sub(1);
    }
    let start = pos.checked_sub(3)?;
    if start < min_start {
        return None;
    }
    (bytes.get(start..pos) == Some(b"127")).then_some(start)
}

/// Matches one of the loopback/wildcard hosts ending immediately before `colon`,
/// bounded on the left by `min_start`.
fn match_host(bytes: &[u8], min_start: usize, colon: usize) -> Option<(usize, HostKind)> {
    if colon <= min_start {
        return None;
    }
    let last = *bytes.get(colon.saturating_sub(1))?;
    match last {
        b't' | b'T' => {
            let start = colon.checked_sub(9)?;
            if start >= min_start
                && bytes.get(start..colon).is_some_and(|s| s.eq_ignore_ascii_case(b"localhost"))
            {
                Some((start, HostKind::Localhost))
            } else {
                None
            }
        }
        b'*' => Some((colon.saturating_sub(1), HostKind::Wildcard)),
        b']' => {
            if let Some(start) = colon.checked_sub(5)
                && start >= min_start
                && bytes.get(start..colon) == Some(b"[::1]")
            {
                return Some((start, HostKind::Ipv6Loopback));
            }
            if let Some(start) = colon.checked_sub(4)
                && start >= min_start
                && bytes.get(start..colon) == Some(b"[::]")
            {
                return Some((start, HostKind::Ipv6Unspecified));
            }
            let ip_start = match_127_ipv4(bytes, min_start, colon.saturating_sub(1))?;
            let start = ip_start.checked_sub(8)?;
            if start >= min_start
                && bytes.get(start..ip_start).is_some_and(|s| s.eq_ignore_ascii_case(b"[::ffff:"))
            {
                Some((start, HostKind::Ipv6MappedV4))
            } else {
                None
            }
        }
        b'0'..=b'9' => {
            if let Some(start) = match_127_ipv4(bytes, min_start, colon) {
                return Some((start, HostKind::Ipv4Loopback));
            }
            if last == b'0'
                && let Some(start) = colon.checked_sub(7)
                && start >= min_start
                && bytes.get(start..colon) == Some(b"0.0.0.0")
            {
                return Some((start, HostKind::Unspecified));
            }
            None
        }
        _ => None,
    }
}

/// Checks for an optional ASCII case-insensitive `https://` scheme
/// ending at `host_start` and starting at or after `min_start`.
fn match_is_https(bytes: &[u8], min_start: usize, host_start: usize) -> bool {
    let Some(slashes) = host_start.checked_sub(3) else {
        return false;
    };
    if slashes < min_start || bytes.get(slashes..host_start) != Some(b"://") {
        return false;
    }
    if let Some(start) = slashes.checked_sub(5)
        && start >= min_start
        && bytes.get(start..slashes).is_some_and(|s| s.eq_ignore_ascii_case(b"https"))
    {
        return true;
    }
    false
}

/// Whether the character starting at `pos` is a regex `\w` word character
/// (so `\b` immediately before `pos` after an ASCII digit would fail).
fn is_word_start(text: &str, pos: usize) -> bool {
    let Some(&byte) = text.as_bytes().get(pos) else {
        return false;
    };
    if byte < 0x80 {
        return byte.is_ascii_alphanumeric() || byte == b'_';
    }
    let Some(ch) = text.get(pos..).and_then(|rest| rest.chars().next()) else {
        return false;
    };
    ch.is_alphanumeric() || ch == '_' || matches!(ch, '\u{200c}' | '\u{200d}')
}

/// Formats a `u16` port directly onto `out` without `fmt::Display` overhead.
fn push_port(out: &mut String, mut port: u16) {
    let mut digits = [0u8; 5];
    let mut len = 0usize;
    loop {
        if let Some(slot) = digits.get_mut(len) {
            *slot = b'0'.saturating_add(u8::try_from(port.rem_euclid(10)).unwrap_or(0));
        }
        len = len.saturating_add(1);
        port = port.wrapping_div(10);
        if port == 0 {
            break;
        }
    }
    for &digit in digits.get(..len).unwrap_or_default().iter().rev() {
        out.push(char::from(digit));
    }
}

/// Ports named in `text` on a loopback or wildcard host, the last printed
/// first, each port once, at most [`MAX_CANDIDATES`]. `text` is plain: pass
/// a program's raw output through [`strip_ansi`] first.
///
/// The address pattern is scanned directly in bytes with zero retained or
/// per-call regex search cache (previously a `meta::Regex` searched with a
/// fresh cache per call because `regex::Regex` keeps a ~0.7 MB search cache
/// in a pool slot per thread that ever searched, and the daemon's
/// terminal-ports worker is a new thread after every idle linger, holding
/// 6.8 MB after nine worker threads).
pub fn candidates(text: &str) -> Vec<Candidate> {
    let bytes = text.as_bytes();
    let mut found: Vec<Candidate> = Vec::new();
    let mut cursor = 0usize;
    let mut search_from = 0usize;
    while let Some(rel) = text.get(search_from..).and_then(|rest| rest.find(':')) {
        let colon = search_from.saturating_add(rel);
        let port_start = colon.saturating_add(1);
        // Fast reject: almost all colons in terminal logs are not followed by a digit.
        if !bytes.get(port_start).is_some_and(u8::is_ascii_digit) {
            search_from = port_start;
            continue;
        }
        let Some((host_start, host_kind)) = match_host(bytes, cursor, colon) else {
            search_from = port_start;
            continue;
        };
        // Parse 1..=5 ASCII port digits followed by a word boundary `\b`.
        let mut port_end = port_start;
        let mut port_val = 0u32;
        while port_end.saturating_sub(port_start) < 5 {
            let Some(&b) = bytes.get(port_end) else {
                break;
            };
            if !b.is_ascii_digit() {
                break;
            }
            port_val =
                port_val.saturating_mul(10).saturating_add(u32::from(b.saturating_sub(b'0')));
            port_end = port_end.saturating_add(1);
        }
        if is_word_start(text, port_end) {
            search_from = port_start;
            continue;
        }
        // Optional path: `/[^\s'"<>()\[\],]*`.
        let (path, match_end) = if bytes.get(port_end) == Some(&b'/') {
            let mut p = port_end.saturating_add(1);
            while let Some(&b) = bytes.get(p) {
                if b < 0x80 {
                    if is_ascii_path_stop(b) {
                        break;
                    }
                    p = p.saturating_add(1);
                } else {
                    let Some(ch) = text.get(p..).and_then(|rest| rest.chars().next()) else {
                        break;
                    };
                    if ch.is_whitespace() {
                        break;
                    }
                    p = p.saturating_add(ch.len_utf8());
                }
            }
            (text.get(port_end..p).unwrap_or("/"), p)
        } else {
            ("/", port_end)
        };
        // A regex match consumes through `match_end` even when the port is 0 or > 65535.
        let prev_cursor = cursor;
        cursor = match_end;
        search_from = match_end;
        let Ok(port) = u16::try_from(port_val) else {
            continue;
        };
        if port == 0 {
            continue;
        }
        let scheme =
            if match_is_https(bytes, prev_cursor, host_start) { "https://" } else { "http://" };
        let host = match host_kind {
            HostKind::Localhost => "localhost".to_owned(),
            HostKind::Wildcard => "*".to_owned(),
            HostKind::Unspecified => "0.0.0.0".to_owned(),
            HostKind::Ipv6Loopback => "[::1]".to_owned(),
            HostKind::Ipv6Unspecified => "[::]".to_owned(),
            HostKind::Ipv4Loopback => text.get(host_start..colon).unwrap_or_default().to_owned(),
            HostKind::Ipv6MappedV4 => {
                let tail = text.get(host_start.saturating_add(8)..colon).unwrap_or_default();
                let mut host = String::with_capacity(8usize.saturating_add(tail.len()));
                host.push_str("[::ffff:");
                host.push_str(tail);
                host
            }
        };
        let url_host =
            if matches!(host_kind, HostKind::Wildcard) { "localhost" } else { host.as_str() };
        let cap = scheme
            .len()
            .saturating_add(url_host.len())
            .saturating_add(6)
            .saturating_add(path.len());
        let mut url = String::with_capacity(cap);
        url.push_str(scheme);
        url.push_str(url_host);
        url.push(':');
        push_port(&mut url, port);
        url.push_str(path);
        found.retain(|candidate| candidate.port != port);
        found.push(Candidate { port, host, url });
    }
    found.reverse();
    found.truncate(MAX_CANDIDATES);
    found
}

/// The tail of `text` that is at most `max` bytes, cut on a char boundary.
pub fn tail(text: &str, max: usize) -> &str {
    if text.len() <= max {
        return text;
    }
    let mut start = text.len().saturating_sub(max);
    while !text.is_char_boundary(start) {
        start = start.saturating_add(1);
    }
    text.get(start..).unwrap_or_default()
}

/// `text` without its terminal escapes: CSI sequences (colors, `ESC [ 1 m`),
/// string sequences with their payloads (OSC titles and links, DCS queries,
/// APC graphics, PM and SOS; ended by BEL or `ESC \`) and other two-byte
/// escapes. Vite prints `localhost:\x1b[1m5173\x1b[22m/`, which only
/// matches once its color codes are gone. An escape cut off at the end of
/// `text` is dropped.
pub fn strip_ansi(text: &str) -> Cow<'_, str> {
    let Some(first_esc) = text.find('\x1b') else {
        return Cow::Borrowed(text);
    };
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    if let Some(head) = text.get(..first_esc) {
        out.push_str(head);
    }
    let mut i = first_esc;
    while i < bytes.len() {
        // `bytes[i]` is `0x1b`; skip the escape sequence starting here.
        match bytes.get(i.saturating_add(1)) {
            // CSI: parameter and intermediate bytes, then one final byte in @..~.
            Some(b'[') => {
                let start = i.saturating_add(2);
                i = match bytes
                    .get(start..)
                    .and_then(|rest| rest.iter().position(|&b| (b'@'..=b'~').contains(&b)))
                {
                    Some(rel) => start.saturating_add(rel).saturating_add(1),
                    None => bytes.len(),
                };
            }
            // OSC, DCS, SOS, PM and APC: up to BEL or ST (`ESC \`).
            Some(b']' | b'P' | b'X' | b'^' | b'_') => {
                let start = i.saturating_add(2);
                i = match bytes
                    .get(start..)
                    .and_then(|rest| rest.iter().position(|&b| b == 0x07 || b == 0x1b))
                {
                    Some(rel) => {
                        let stop = start.saturating_add(rel);
                        if bytes.get(stop) == Some(&0x1b)
                            && bytes.get(stop.saturating_add(1)) == Some(&b'\\')
                        {
                            stop.saturating_add(2)
                        } else {
                            stop.saturating_add(1)
                        }
                    }
                    None => bytes.len(),
                };
            }
            // Any other escape is two bytes (or one UTF-8 char after ESC).
            Some(&b) if b < 0x80 => i = i.saturating_add(2),
            Some(_) => {
                let char_len = text
                    .get(i.saturating_add(1)..)
                    .and_then(|rest| rest.chars().next())
                    .map_or(1, char::len_utf8);
                i = i.saturating_add(1).saturating_add(char_len);
            }
            None => break,
        }
        // Bulk-copy the next plain run up to the following ESC (or end of text).
        match text.get(i..).and_then(|rest| rest.find('\x1b')) {
            Some(rel) => {
                let next_esc = i.saturating_add(rel);
                if let Some(chunk) = text.get(i..next_esc) {
                    out.push_str(chunk);
                }
                i = next_esc;
            }
            None => {
                if let Some(chunk) = text.get(i..) {
                    out.push_str(chunk);
                }
                break;
            }
        }
    }
    Cow::Owned(out)
}

/// The loopback address that accepts a TCP connect on `port`, if any. It
/// blocks for up to 300 ms: call it off an async runtime's threads.
pub fn probe(port: u16) -> Option<&'static str> {
    let v4 = SocketAddr::from(([127, 0, 0, 1], port));
    if TcpStream::connect_timeout(&v4, PROBE_TIMEOUT).is_ok() {
        return Some("127.0.0.1");
    }
    let v6 = SocketAddr::from((Ipv6Addr::LOCALHOST, port));
    TcpStream::connect_timeout(&v6, PROBE_TIMEOUT).is_ok().then_some("::1")
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
