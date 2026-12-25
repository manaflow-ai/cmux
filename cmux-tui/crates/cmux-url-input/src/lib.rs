//! Normalization of user-typed browser URLs (scheme inference, loopback
//! detection, query encoding).
//!
//! A crate of its own, with no daemon dependency, so the app can link the
//! same rules through cmux-app-ffi; cmux-tui-core re-exports [`normalize_url`].
//!
//! Two policies, on purpose:
//! - the daemon policy, [`normalize_url`]: every daemon entrypoint (TUI
//!   omnibar, `browser-navigate`, `new-browser-tab`); explicit schemes pass
//!   through, so agents and the CLI can load `data:` and other pages;
//! - the typed policy, [`TypedInput`]: what a person types into the app's
//!   omnibox and New Tab field; only `http`, `https`, `file` and the cmux and
//!   Chrome pages load, every other scheme is a search (the app's C ABI,
//!   `ffi`, behind the `ffi` feature).
//!
//! They share no host rule yet: each keeps its current behavior exactly. Where
//! they differ, see the crate's PR (rust-migration A9) for the case list.

mod chromium;
#[cfg(any(feature = "ffi", test))]
pub mod ffi;
mod text;
mod typed;
mod uri;

pub use chromium::{ChromiumPageRoute, chromium_internal_url, chromium_page_route};
pub use typed::{CMUX_APP_PAGE_HOSTS, TypedInput, contains_pairing_link, is_loopback_host};
pub use uri::{UrlParts, url_parts};

/// Turn user-entered text into a navigable URL, the same way for every
/// entrypoint (TUI omnibar, `browser-navigate` and `new-browser-tab`
/// over the control socket, direct `BrowserSurface::navigate` in cmux-tui-core):
/// explicit schemes pass through, loopback hosts and intranet addresses
/// (`go/gday`, `devbox:8080`, `nas.local`, private IPs) get `http://`,
/// dotted hosts get `https://`, and anything else becomes a web search.
/// Idempotent, so layered callers may each apply it.
pub fn normalize_url(input: &str) -> String {
    let trimmed = input.trim();
    if trimmed.contains("://") {
        return trimmed.to_string();
    }
    if is_loopback_address(trimmed) {
        return format!("http://{trimmed}");
    }
    // Before the scheme check: `devbox:8080/api` is a host and port.
    if is_intranet_address(trimmed) {
        return format!("http://{trimmed}");
    }
    if has_bare_scheme(trimmed) {
        return trimmed.to_string();
    }
    if !trimmed.chars().any(char::is_whitespace) && trimmed.contains('.') {
        return format!("https://{trimmed}");
    }
    search_url(trimmed)
}

/// A scheme-looking prefix (`about:`, `mailto:`, `data:`, ...) that is
/// not a host:port pair: `myhost:8080` is a search, `mailto:x` is not.
fn has_bare_scheme(input: &str) -> bool {
    let Some((scheme, rest)) = input.split_once(':') else {
        return false;
    };
    if scheme.contains('.') || (!rest.is_empty() && rest.chars().all(|ch| ch.is_ascii_digit())) {
        return false;
    }
    let mut chars = scheme.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_ascii_alphabetic()
        && chars.all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '+' | '-'))
}

/// A scheme-less address whose host is not globally unique, so it never
/// has a public certificate (Chromium's `net::IsHostnameNonUnique`, the
/// cmux-next omnibar's `BrowserURLResolver`). A single label needs a path,
/// a trailing slash or a port: `go/gday` loads, `go` alone is a search.
fn is_intranet_address(input: &str) -> bool {
    if input.chars().any(char::is_whitespace) {
        return false;
    }
    let (authority, after_authority) = text::split_before(input, |c| matches!(c, '/' | '?' | '#'));
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let (host, has_port) = if let Some(rest) = authority.strip_prefix('[') {
        let Some((host, after)) = rest.split_once(']') else {
            return false;
        };
        match after.strip_prefix(':') {
            None if after.is_empty() => (host, false),
            Some(port) if is_port(port) => (host, true),
            _ => return false,
        }
    } else {
        match authority.split_once(':') {
            None => (authority, false),
            Some((host, port)) if is_port(port) => (host, true),
            Some(_) => return false,
        }
    };
    if host.is_empty() || !is_non_unique_host(host) {
        return false;
    }
    let has_path = after_authority.starts_with('/');
    host.contains(['.', ':']) || has_port || has_path
}

fn is_port(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()) && text.parse::<u16>().is_ok()
}

fn is_non_unique_host(host: &str) -> bool {
    if host.contains(':') {
        return ["fc", "fd", "fe8", "fe9", "fea", "feb"]
            .iter()
            .any(|prefix| text::starts_with_ignore_ascii_case(host, prefix));
    }
    if let Some([first, second, _, _]) = text::parse_ipv4_octets(host) {
        return matches!(
            (first, second),
            (10, _) | (192, 168) | (169, 254) | (172, 16..=31) | (100, 64..=127)
        );
    }
    if !host.contains('.') {
        return !host.is_empty()
            && !host.bytes().all(|b| b.is_ascii_digit())
            && host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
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
    SUFFIXES.iter().any(|suffix| text::has_domain_suffix_ignore_ascii_case(host, suffix))
}

fn is_loopback_address(input: &str) -> bool {
    let starts = ["localhost", "127.0.0.1", "[::1]"];
    starts.iter().any(|prefix| {
        let Some(rest) = input.strip_prefix(prefix) else {
            return false;
        };
        matches!(rest.bytes().next(), None | Some(b':' | b'/' | b'?'))
    })
}

fn search_url(input: &str) -> String {
    const PREFIX: &str = "https://www.google.com/search?q=";
    let mut out =
        String::with_capacity(PREFIX.len().saturating_add(input.len()).saturating_add(16));
    out.push_str(PREFIX);
    let bytes = input.as_bytes();
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            let start = i;
            i = i.saturating_add(1);
            while bytes.get(i).is_some_and(|&next| {
                next.is_ascii_alphanumeric() || matches!(next, b'-' | b'_' | b'.' | b'~')
            }) {
                i = i.saturating_add(1);
            }
            if let Some(slice) = input.get(start..i) {
                out.push_str(slice);
            }
        } else {
            text::push_percent_byte(&mut out, b);
            i = i.saturating_add(1);
        }
    }
    out
}

#[cfg(test)]
mod chromium_corpus;
#[cfg(test)]
mod ffi_tests;
#[cfg(test)]
mod normalize_url_corpus;
#[cfg(test)]
mod typed_corpus;
#[cfg(test)]
mod url_parts_tests;
