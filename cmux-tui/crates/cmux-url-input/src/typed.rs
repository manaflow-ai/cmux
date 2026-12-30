//! The typed policy: what a person types into an address bar, ported line by
//! line from CmuxNextBrowserCore `Omnibox/BrowserURLResolver.swift` (the app
//! omnibox, the New Tab field and `newTab.submit`). The daemon policy,
//! [`crate::normalize_url`], is a separate rule set on purpose: agents and
//! the CLI navigate `data:` and other schemes that typed text never loads.
//!
//! Rules, in order:
//! 1. Line breaks and tabs from a wrapped terminal paste are removed only when
//!    the break comes after the URL's authority (host) has ended, so
//!    `https://example.com/very/\nlong/path` loads while `example.\ncom` searches.
//! 2. Explicit `http`, `https`, `file`, and `about:blank` load; with
//!    `allows_chromium_schemes` (Chromium tabs) also `chrome://` WebUI and
//!    `chrome-extension://` pages and `about:` aliases of WebUI pages, in
//!    Chromium's canonical form; every tab also takes the `chrome://` pages
//!    cmux shows itself, `cmux://stashed` (the App opens it), and Mac Screen
//!    addresses (`cmux://mac-screen`; an old `cmux-vnc://pair?…` pairing link,
//!    which the host refuses with a word and never loads). Every other scheme
//!    (`javascript:`, `data:`, `mailto:`, ...) is searched, so typed text can
//!    never run script or open another app.
//! 3. `/abs/path`, `~`, and `~/path` are file URLs, spaces allowed.
//! 4. Remaining text with whitespace is a search, except an explicit `http`,
//!    `https` or `file` URL whose spaces all come after its host: it loads
//!    with them percent-encoded, as in Chrome.
//! 5. Scheme-less text: userinfo (`user@host`) is refused, loopback hosts and
//!    non-unique hosts (private IPs, `devbox:8080`, `router/`, `nas.local`)
//!    get `http`, other dotted hosts, IPv6 literals or hosts with a port get
//!    `https`, and single words search.

use std::borrow::Cow;

use crate::chromium::{chromium_page_route, internal_url_with_scheme};
use crate::text::{
    has_domain_suffix_ignore_ascii_case, parse_ipv4_octets, split_before,
    starts_with_ignore_ascii_case,
};
use crate::uri::{file_url, parse_lenient, parse_strict};

/// cmux's own pages that are no browser page, which the App opens instead of
/// loading. Every other `cmux:` link (`cmux://tab/…`) is searched, never run.
pub const CMUX_APP_PAGE_HOSTS: [&str; 1] = ["stashed"];

/// The typed policy for one tab.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TypedInput<'a> {
    /// The person's home folder as a path (`/Users/me` or `/Users/me/`): `~`
    /// and `~/path` resolve in it.
    pub home: &'a str,
    /// Chromium tabs also load `chrome://` WebUI and extension pages.
    pub allows_chromium_schemes: bool,
}

/// Whether `text` holds an old Mac Screen pairing link (`cmux-vnc://pair?…`
/// or `cmux-vnc:pair?…`, any case, anywhere in the text). The link carries a
/// room secret, so no input surface loads, searches or sends such text.
pub fn contains_pairing_link(text: &str) -> bool {
    for (colon, _) in text.match_indices(':') {
        let Some(start) = colon.checked_sub(8) else { continue };
        if text.get(start..colon).is_some_and(|s| s.eq_ignore_ascii_case("cmux-vnc")) {
            let after = text.get(colon.saturating_add(1)..).unwrap_or_default();
            if starts_with_ignore_ascii_case(after, "pair")
                || starts_with_ignore_ascii_case(after, "//pair")
            {
                return true;
            }
        }
    }
    false
}

/// `localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, and `0.0.0.0`. `host` is
/// lowercased (or matched ASCII case-insensitively), IPv6 brackets stripped.
pub fn is_loopback_host(host: &str) -> bool {
    if has_domain_suffix_ignore_ascii_case(host, "localhost") || host == "::1" || host == "0.0.0.0"
    {
        return true;
    }
    matches!(parse_ipv4_octets(host), Some([127, _, _, _]))
}

/// Names and addresses that are not globally unique, so they never get a
/// public certificate: private, shared (CGNAT, tailnet) and link-local IPv4,
/// unique-local and link-local IPv6, single-label hosts, and the reserved or
/// intranet suffixes (RFC 6761, RFC 6762, `home.arpa`, `internal`).
/// Chromium's `net::IsHostnameNonUnique`.
fn is_non_unique_host(host: &str) -> bool {
    if host.contains(':') {
        return ["fc", "fd", "fe8", "fe9", "fea", "feb"]
            .iter()
            .any(|prefix| starts_with_ignore_ascii_case(host, prefix));
    }
    if let Some([first, second, _, _]) = parse_ipv4_octets(host) {
        return matches!(
            (first, second),
            (10, _) | (192, 168) | (169, 254) | (172, 16..=31) | (100, 64..=127)
        );
    }
    if !host.contains('.') {
        return !host.is_empty() && !host.chars().all(char::is_numeric);
    }
    if host.split('.').any(str::is_empty) {
        return false;
    }
    const SUFFIXES: [&str; 11] = [
        "local",
        "lan",
        "internal",
        "intranet",
        "corp",
        "home",
        "localdomain",
        "test",
        "example",
        "invalid",
        "home.arpa",
    ];
    SUFFIXES.iter().any(|suffix| has_domain_suffix_ignore_ascii_case(host, suffix))
}

/// Borrowed host (brackets stripped from IPv6) and whether a numeric port
/// follows it. A non-numeric "port" yields an empty host.
fn split_host_and_port(authority: &str) -> (&str, bool) {
    if let Some(after_open) = authority.strip_prefix('[') {
        let Some((host, rest)) = after_open.split_once(']') else {
            return ("", false);
        };
        if rest.is_empty() {
            return (host, false);
        }
        return match rest.strip_prefix(':') {
            Some(port) if is_port(port) => (host, true),
            _ => ("", false),
        };
    }
    match authority.split_once(':') {
        None => (authority, false),
        Some((host, port)) if is_port(port) => (host, true),
        Some(_) => ("", false),
    }
}

fn is_port(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()) && text.parse::<u16>().is_ok()
}

/// A host with at least two labels whose last label looks like a TLD
/// (letters, or a numeric IPv4 address).
fn is_dotted_host(host: &str) -> bool {
    let Some((_, tld)) = host.rsplit_once('.') else {
        return false;
    };
    if host.split('.').any(str::is_empty) {
        return false;
    }
    if parse_ipv4_octets(host).is_some() {
        return true;
    }
    if tld.is_ascii() {
        tld.len() >= 2
            && (tld.bytes().all(|b| b.is_ascii_alphabetic())
                || starts_with_ignore_ascii_case(tld, "xn--"))
    } else {
        tld.chars().count() >= 2
            && (tld.chars().all(char::is_alphabetic) || starts_with_ignore_ascii_case(tld, "xn--"))
    }
}

fn is_wrap_break(c: char) -> bool {
    // Swift's `Character.isNewline`, and tabs.
    matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}' | '\t')
}

fn is_authority_end(c: char) -> bool {
    matches!(c, '/' | '?' | '#')
}

/// Byte offset just after the first `://`, or 0.
fn authority_start(text: &str) -> usize {
    text.find("://").map_or(0, |at| at.saturating_add(3))
}

impl TypedInput<'_> {
    /// A URL to load, or `None` when the text should be searched.
    pub fn resolve(&self, input: &str) -> Option<String> {
        let trimmed = input.trim();
        if trimmed.is_empty() {
            return None;
        }
        let text = removing_wrap_breaks(trimmed)?;
        let text = text.as_ref();
        if let Some(file) = self.file_url(text) {
            return Some(file);
        }
        if has_whitespace(text) {
            return self.encoding_spaces(text);
        }
        if let Some(scheme) = explicit_scheme(text) {
            return self.explicit_url(text, scheme);
        }
        scheme_less_url(text)
    }

    /// An `http`, `https` or `file` URL with spaces only after its host: the
    /// spaces percent-encoded. `None` for everything else with a space.
    fn encoding_spaces(&self, text: &str) -> Option<String> {
        let scheme = explicit_scheme(text)?;
        if !(scheme.eq_ignore_ascii_case("http")
            || scheme.eq_ignore_ascii_case("https")
            || scheme.eq_ignore_ascii_case("file"))
        {
            return None;
        }
        let start = text.find("://")?.saturating_add(3);
        let authority_end = start.saturating_add(text.get(start..)?.find(is_authority_end)?);
        let first_space = text.find(char::is_whitespace)?;
        if authority_end >= first_space || text.chars().any(|c| c.is_whitespace() && c != ' ') {
            return None;
        }
        let encoded = text.replace(' ', "%20");
        if scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https") {
            let parts = parse_strict(&encoded)?;
            parts.host.filter(|host| !host.is_empty())?;
            return Some(encoded);
        }
        self.explicit_url(&encoded, scheme)
    }

    fn file_url(&self, text: &str) -> Option<String> {
        if text.starts_with('/') {
            return Some(file_url(text));
        }
        if text == "~" {
            let home = self.home;
            return Some(if home.ends_with('/') {
                file_url(home)
            } else {
                file_url(&format!("{home}/"))
            });
        }
        let rest = text.strip_prefix("~/")?;
        Some(file_url(&format!("{}/{rest}", self.home.trim_end_matches('/'))))
    }

    fn explicit_url(&self, text: &str, scheme: &str) -> Option<String> {
        if scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https") {
            let parts = parse_strict(text)?;
            parts.host.filter(|host| !host.is_empty())?;
            Some(text.to_string())
        } else if scheme.eq_ignore_ascii_case("file") {
            if let Some(parts) = parse_strict(text) {
                return parts.path.starts_with('/').then(|| text.to_string());
            }
            let url = parse_lenient(text)?;
            parse_strict(&url).filter(|parts| parts.path.starts_with('/'))?;
            Some(url)
        } else if scheme.eq_ignore_ascii_case("about") {
            if text.eq_ignore_ascii_case("about:blank") {
                return Some("about:blank".to_string());
            }
            self.chromium_page(text, "about")
        } else if scheme.eq_ignore_ascii_case("chrome") {
            self.chromium_page(text, "chrome")
        } else if scheme.eq_ignore_ascii_case("chrome-extension") {
            self.chromium_page(text, "chrome-extension")
        } else if scheme.eq_ignore_ascii_case("cmux-vnc") {
            mac_screen_address(text, "cmux-vnc")
        } else if scheme.eq_ignore_ascii_case("cmux") {
            mac_screen_address(text, "cmux").or_else(|| cmux_app_page(text))
        } else {
            None
        }
    }

    /// A Chromium internal page in canonical form. A WebKit tab takes only the
    /// pages cmux shows itself (`chrome://history`, `chrome://bookmarks`,
    /// `chrome://settings`).
    fn chromium_page(&self, text: &str, scheme: &str) -> Option<String> {
        let page = internal_url_with_scheme(text, scheme)?;
        if self.allows_chromium_schemes {
            return Some(page);
        }
        chromium_page_route(&page).is_some_and(|route| route.is_cmux_owned()).then_some(page)
    }
}

#[inline]
fn has_whitespace(text: &str) -> bool {
    if text.is_ascii() {
        text.bytes().any(|b| b.is_ascii_whitespace())
    } else {
        text.chars().any(char::is_whitespace)
    }
}

/// The text with wrap breaks removed, the text unchanged when it has none, or
/// `None` when a break sits inside what would be the host.
fn removing_wrap_breaks(text: &str) -> Option<Cow<'_, str>> {
    let first_break = if text.is_ascii() {
        text.bytes().position(|b| matches!(b, b'\n' | 0x0B | 0x0C | b'\r' | b'\t'))
    } else {
        text.find(is_wrap_break)
    };
    let Some(first_break) = first_break else {
        return Some(Cow::Borrowed(text));
    };
    let start = authority_start(text);
    if start > first_break {
        return None;
    }
    let authority_end = start.saturating_add(text.get(start..)?.find(is_authority_end)?);
    if authority_end >= first_break {
        return None;
    }
    let mut compacted = String::with_capacity(text.len());
    if text.is_ascii() {
        for b in text.bytes() {
            if !matches!(b, b'\n' | 0x0B | 0x0C | b'\r' | b'\t') {
                compacted.push(char::from(b));
            }
        }
    } else {
        for c in text.chars() {
            if !is_wrap_break(c) {
                compacted.push(c);
            }
        }
    }
    (!has_whitespace(&compacted)).then_some(Cow::Owned(compacted))
}

/// The scheme slice when the text starts with one. `localhost:3000` and
/// `example.com:8080/x` are host-and-port, not schemes.
fn explicit_scheme(text: &str) -> Option<&str> {
    let (candidate, after_colon) = text.split_once(':')?;
    if candidate.is_ascii() {
        let mut bytes = candidate.bytes();
        let first = bytes.next()?;
        if !first.is_ascii_alphabetic()
            || !bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
        {
            return None;
        }
    } else {
        let mut chars = candidate.chars();
        let first = chars.next()?;
        if !first.is_alphabetic()
            || !chars.all(|c| c.is_alphabetic() || c.is_numeric() || matches!(c, '+' | '-' | '.'))
        {
            return None;
        }
    }
    let (port, rest) = split_before(after_colon, |c| !c.is_numeric());
    if !port.is_empty()
        && !after_colon.starts_with("//")
        && rest.chars().next().is_none_or(is_authority_end)
    {
        return None;
    }
    Some(candidate)
}

/// A Mac Screen address the host handles itself, never searched: a Mac Screen
/// tab record (`cmux://mac-screen`), or an old pairing link (`cmux-vnc://pair?…`).
fn mac_screen_address(text: &str, scheme: &str) -> Option<String> {
    if scheme == "cmux-vnc" {
        if !contains_pairing_link(text) {
            return None;
        }
        return parse_lenient(text);
    }
    if let Some(parts) = parse_strict(text) {
        return parts
            .host
            .is_some_and(|h| h.eq_ignore_ascii_case("mac-screen"))
            .then(|| text.to_string());
    }
    let url = parse_lenient(text)?;
    let host = parse_strict(&url)?.host?;
    host.eq_ignore_ascii_case("mac-screen").then_some(url)
}

/// `cmux://stashed` in canonical form, with any path, query or fragment dropped.
fn cmux_app_page(text: &str) -> Option<String> {
    let canonical = |host: &str| {
        CMUX_APP_PAGE_HOSTS
            .iter()
            .find(|&&known| host.eq_ignore_ascii_case(known))
            .map(|known| format!("cmux://{known}"))
    };
    if let Some(parts) = parse_strict(text) {
        return parts.host.and_then(canonical);
    }
    let url = parse_lenient(text)?;
    parse_strict(&url)?.host.and_then(canonical)
}

fn scheme_less_url(text: &str) -> Option<String> {
    let (authority, after_authority) = split_before(text, is_authority_end);
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    let (host, has_port) = split_host_and_port(authority);
    if host.is_empty() {
        return None;
    }
    let has_path = after_authority.starts_with('/');
    let scheme = if is_loopback_host(host) {
        "http"
    } else if is_non_unique_host(host) {
        // Chromium never upgrades IP literals in private ranges or non-unique
        // (intranet) names to https: a router, NAS or dev server has no
        // certificate. A single label needs a port or a path ("devbox:8080",
        // "router/"); alone it is a search (`AutocompleteInput::Parse`).
        if !(host.contains(['.', ':']) || has_port || has_path) {
            return None;
        }
        "http"
    } else if has_port || is_dotted_host(host) || host.contains(':') {
        "https"
    } else {
        return None;
    };
    let mut url = String::with_capacity(scheme.len().saturating_add(3).saturating_add(text.len()));
    url.push_str(scheme);
    url.push_str("://");
    url.push_str(text);
    parse_strict(&url)?.host.filter(|host| !host.is_empty())?;
    Some(url)
}
