//! Which secret may go to which host, and the header rewrite. No I/O.

use base64::Engine as _;
use zeroize::{Zeroize as _, Zeroizing};

/// What an agent holds in place of a value: `cmux-secret://NAME`.
pub const PLACEHOLDER_PREFIX: &str = "cmux-secret://";

/// The placeholder agents get for `name`.
pub fn placeholder(name: &str) -> String {
    let mut out = String::with_capacity(PLACEHOLDER_PREFIX.len().saturating_add(name.len()));
    out.push_str(PLACEHOLDER_PREFIX);
    out.push_str(name);
    out
}

const DEFAULT_PORT: u16 = 443;

/// One allowed host, as the hub writes it: a lowercase DNS name, optionally
/// `*.`-prefixed (its subdomains, never the apex), optionally `:port`
/// (default 443). No scheme, path, IP literal, userinfo or trailing dot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostPattern {
    /// The name without `*.`.
    host: String,
    wildcard: bool,
    port: u16,
}

impl HostPattern {
    /// The contract's rule; `None` for anything else.
    pub fn parse(text: &str) -> Option<HostPattern> {
        let (rest, wildcard) = match text.strip_prefix("*.") {
            Some(rest) => (rest, true),
            None => (text, false),
        };
        let (host, port) = match rest.split_once(':') {
            Some((host, port_str)) => (host, parse_port(port_str)?),
            None => (rest, DEFAULT_PORT),
        };
        dns_name(host).then(|| HostPattern { host: host.to_owned(), wildcard, port })
    }

    /// Whether a connection to `host:port` (host lowercased) is allowed.
    pub fn matches(&self, host: &str, port: u16) -> bool {
        if port != self.port {
            return false;
        }
        if self.wildcard {
            // At least one label, then the dot, before the pattern's host.
            host.strip_suffix(self.host.as_str())
                .and_then(|label| label.strip_suffix('.'))
                .is_some_and(|label| !label.is_empty())
        } else {
            host == self.host
        }
    }
}

impl std::fmt::Display for HostPattern {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.wildcard {
            f.write_str("*.")?;
        }
        f.write_str(&self.host)?;
        if self.port != DEFAULT_PORT {
            write!(f, ":{}", self.port)?;
        }
        Ok(())
    }
}

/// A lowercase DNS name of at least two labels whose last label starts with a
/// letter (never an IP literal): labels of 1-63 `[a-z0-9-]`, no leading or
/// trailing hyphen, 253 bytes at most.
fn parse_port(port_str: &str) -> Option<u16> {
    let bytes = port_str.as_bytes();
    if bytes.is_empty() || bytes.len() > 5 {
        return None;
    }
    let first = *bytes.first()?;
    if !matches!(first, b'1'..=b'9') {
        return None;
    }
    let mut value = u32::from(first.wrapping_sub(b'0'));
    for &b in bytes.get(1..)? {
        if !b.is_ascii_digit() {
            return None;
        }
        value = value.wrapping_mul(10).wrapping_add(u32::from(b.wrapping_sub(b'0')));
    }
    u16::try_from(value).ok()
}

pub(crate) fn dns_name(host: &str) -> bool {
    let bytes = host.as_bytes();
    if bytes.is_empty() || bytes.len() > 253 {
        return false;
    }
    let mut dots: usize = 0;
    let mut label_len: usize = 0;
    let mut label_first: u8 = 0;
    let mut prev: u8 = 0;
    for &b in bytes {
        if b == b'.' {
            if label_len == 0 || prev == b'-' {
                return false;
            }
            dots = dots.saturating_add(1);
            label_len = 0;
            prev = b'.';
        } else {
            if !(b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') {
                return false;
            }
            if label_len == 0 {
                if b == b'-' {
                    return false;
                }
                label_first = b;
            }
            label_len = label_len.saturating_add(1);
            if label_len > 63 {
                return false;
            }
            prev = b;
        }
    }
    label_len > 0 && prev != b'-' && dots >= 1 && label_first.is_ascii_lowercase()
}

/// One vault entry the proxy may put into requests.
pub struct Secret {
    name: String,
    value: Zeroizing<String>,
    hosts: Vec<HostPattern>,
}

impl Secret {
    pub fn new(name: impl Into<String>, value: Zeroizing<String>, hosts: Vec<HostPattern>) -> Self {
        Secret { name: name.into(), value, hosts }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn hosts(&self) -> &[HostPattern] {
        &self.hosts
    }

    fn allows(&self, host: &str, port: u16) -> bool {
        self.hosts.iter().any(|p| p.matches(host, port))
    }
}

impl std::fmt::Debug for Secret {
    /// Never the value.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Secret").field("name", &self.name).field("hosts", &self.hosts).finish()
    }
}

/// The secrets the proxy serves now. Read once per request, so a revoked or
/// narrowed entry takes effect on the next request.
#[derive(Debug, Default)]
pub struct Policy {
    secrets: Vec<Secret>,
}

impl Policy {
    pub fn new(secrets: Vec<Secret>) -> Self {
        Policy { secrets }
    }

    pub fn is_empty(&self) -> bool {
        self.secrets.is_empty()
    }

    pub fn secrets(&self) -> &[Secret] {
        &self.secrets
    }

    /// Whether a connection to `host:port` is intercepted: some secret allows it.
    pub fn intercepts(&self, host: &str, port: u16) -> bool {
        self.secrets.iter().any(|s| s.allows(host, port))
    }

    fn allowed(&self, name: &str, host: &str, port: u16) -> Option<&Secret> {
        self.secrets.iter().find(|s| s.name == name && s.allows(host, port))
    }

    /// `text` with each `cmux-secret://NAME` whose NAME allows `host:port`
    /// replaced by its value, and the names replaced (in order, repeats
    /// once). `None` when nothing was replaced. Other placeholders stay.
    pub fn substitute_text(
        &self,
        text: &str,
        host: &str,
        port: u16,
    ) -> Option<(Zeroizing<String>, Vec<String>)> {
        if self.secrets.is_empty() || text.len() <= PLACEHOLDER_PREFIX.len() {
            return None;
        }
        let mut out: Option<Zeroizing<String>> = None;
        let mut names: Vec<String> = Vec::new();
        let mut rest = text;
        let mut scanned: usize = 0;
        while let Some((before, after)) = rest.split_once(PLACEHOLDER_PREFIX) {
            // The name ends at the first byte outside [A-Za-z0-9_], an ASCII
            // byte, so the split is on a char boundary.
            let len = after
                .bytes()
                .position(|b| !(b.is_ascii_alphanumeric() || b == b'_'))
                .unwrap_or(after.len());
            let (name, tail) = after.split_at_checked(len).unwrap_or((after, ""));
            let allowed = (!name.is_empty()).then(|| self.allowed(name, host, port)).flatten();
            match (out.as_mut(), allowed) {
                (Some(buf), Some(secret)) => {
                    buf.push_str(before);
                    buf.push_str(&secret.value);
                    if !names.iter().any(|n| n == name) {
                        names.push(name.to_owned());
                    }
                }
                (Some(buf), None) => {
                    buf.push_str(before);
                    buf.push_str(PLACEHOLDER_PREFIX);
                    buf.push_str(name);
                }
                (None, Some(secret)) => {
                    let prefix_end = scanned.saturating_add(before.len());
                    let mut buf = Zeroizing::new(String::with_capacity(
                        text.len().saturating_add(secret.value.len()),
                    ));
                    if let Some((head, _)) = text.split_at_checked(prefix_end) {
                        buf.push_str(head);
                    }
                    buf.push_str(&secret.value);
                    names.push(name.to_owned());
                    out = Some(buf);
                }
                (None, None) => {
                    scanned = scanned
                        .saturating_add(before.len())
                        .saturating_add(PLACEHOLDER_PREFIX.len())
                        .saturating_add(name.len());
                }
            }
            rest = tail;
        }
        let mut buf = out?;
        buf.push_str(rest);
        Some((buf, names))
    }

    /// One header value rewritten for `host:port`: placeholders in the text,
    /// and in the decoded credentials of `Basic` (git's form for a token).
    pub fn substitute_header(
        &self,
        value: &str,
        host: &str,
        port: u16,
    ) -> Option<(Zeroizing<String>, Vec<String>)> {
        if self.secrets.is_empty() {
            return None;
        }
        if let Some((scheme, encoded)) = basic_credentials(value) {
            let engine = base64::engine::general_purpose::STANDARD;
            let trimmed = encoded.trim();
            let (plain, names) = if base64::decoded_len_estimate(trimmed.len()) <= 256 {
                let mut stack = ZeroizePrefix::<256>::new();
                let n = engine.decode_slice(trimmed, stack.buf_mut()).ok()?;
                stack.set_len(n);
                let text = std::str::from_utf8(stack.as_bytes()).ok()?;
                self.substitute_text(text, host, port)?
            } else {
                let decoded = Zeroizing::new(engine.decode(trimmed).ok()?);
                let text = std::str::from_utf8(&decoded).ok()?;
                self.substitute_text(text, host, port)?
            };
            let encoded_len =
                base64::encoded_len(plain.len(), true).unwrap_or(plain.len().saturating_mul(2));
            let mut out = Zeroizing::new(String::with_capacity(
                scheme.len().saturating_add(1).saturating_add(encoded_len),
            ));
            out.push_str(scheme);
            out.push(' ');
            engine.encode_string(plain.as_bytes(), &mut out);
            return Some((out, names));
        }
        self.substitute_text(value, host, port)
    }
}

/// The base64 part of `Basic <credentials>` (scheme case-insensitive).
fn basic_credentials(value: &str) -> Option<(&str, &str)> {
    let (scheme, rest) = value.split_once(' ')?;
    scheme.eq_ignore_ascii_case("basic").then_some((scheme, rest))
}


/// Stack buffer that zeroizes only the initialized prefix on drop, avoiding both heap
/// allocation and full-capacity volatile scrubbing for small `Basic` credential headers.
struct ZeroizePrefix<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> ZeroizePrefix<N> {
    const fn new() -> Self {
        Self { buf: [0u8; N], len: 0 }
    }

    fn buf_mut(&mut self) -> &mut [u8] {
        &mut self.buf
    }

    fn set_len(&mut self, len: usize) {
        self.len = len.min(N);
    }

    fn as_bytes(&self) -> &[u8] {
        self.buf.get(..self.len).unwrap_or(&[])
    }
}

impl<const N: usize> Drop for ZeroizePrefix<N> {
    fn drop(&mut self) {
        if let Some(used) = self.buf.get_mut(..self.len) {
            used.zeroize();
        }
    }
}

#[cfg(test)]
#[path = "substitute_tests.rs"]
mod tests;
