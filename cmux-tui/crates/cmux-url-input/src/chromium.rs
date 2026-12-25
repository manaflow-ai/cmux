//! Chromium internal pages, ported from CmuxNextBrowserCore
//! `Core/ChromiumInternalURL.swift` and `Core/ChromiumPageRoute.swift`.
//!
//! A typed `chrome://`, `chrome-extension://` or `about:` alias of a
//! `chrome://` page in Chromium's canonical form, so every spelling of one
//! page is one URL:
//!
//! - `chrome` and `chrome-extension` are standard schemes: scheme and host are
//!   lowercased, the slashes after the colon are optional, and an empty path
//!   becomes `/` (`chrome://extensions?id=x` is `chrome://extensions/?id=x`),
//!   as GURL canonicalizes them.
//! - `about:<page>` is `chrome://<page>`, as `url_formatter::FixupURL` maps it;
//!   `about:blank` and `about:srcdoc` are not aliases.
//! - Userinfo, a port, or a host with other characters than ASCII letters,
//!   digits, `-`, `_` and `.` is not an internal page.

use crate::text::split_before;
use crate::uri::parse_strict;

/// Where a Chromium internal page opens (spec decision CHROME-INTERNAL-PAGES):
/// cmux's own page when cmux has a page for the same data, else Chromium's
/// own WebUI in a Chromium tab.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChromiumPageRoute {
    /// cmux's own page for the same data (`cmux://history`, `cmux://bookmarks`).
    CmuxPage(&'static str),
    /// Settings, Browser section (`chrome://settings`, the root only).
    BrowserSettings,
    /// cmux's Passwords page (`chrome://password-manager`, `chrome://settings/passwords`).
    PasswordsPage,
    /// Chromium's own page, in canonical form.
    Chromium(String),
}

impl ChromiumPageRoute {
    /// True when cmux shows the page itself, so a WebKit tab can open it too.
    pub fn is_cmux_owned(&self) -> bool {
        !matches!(self, Self::Chromium(_))
    }
}

/// Hosts whose pages cmux shows itself, and the cmux page for each.
const CMUX_PAGES: [(&str, &str); 2] =
    [("history", "cmux://history"), ("bookmarks", "cmux://bookmarks")];

fn is_host_character(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.')
}

/// `ChromiumInternalURL(text, scheme:)`: `scheme` is the lowercased scheme of
/// `text`. The canonical URL, or `None`.
pub(crate) fn internal_url_with_scheme(text: &str, scheme: &str) -> Option<String> {
    let (_, mut rest) = text.split_once(':')?;
    let canonical_scheme = match scheme {
        "chrome" | "chrome-extension" => scheme,
        "about" => {
            let (page, _) = split_before(rest, |c| matches!(c, '?' | '#'));
            if page.eq_ignore_ascii_case("blank") || page.eq_ignore_ascii_case("srcdoc") {
                return None;
            }
            "chrome"
        }
        _ => return None,
    };
    rest = rest.trim_start_matches('/');
    let (raw_host, tail) = split_before(rest, |c| matches!(c, '/' | '?' | '#'));
    if raw_host.is_empty() || !raw_host.chars().all(is_host_character) {
        return None;
    }
    let slash = if tail.starts_with('/') { "" } else { "/" };
    let mut url = String::with_capacity(
        canonical_scheme
            .len()
            .saturating_add(3)
            .saturating_add(raw_host.len())
            .saturating_add(slash.len())
            .saturating_add(tail.len()),
    );
    url.push_str(canonical_scheme);
    url.push_str("://");
    let host_start = url.len();
    for b in raw_host.bytes() {
        url.push(char::from(b.to_ascii_lowercase()));
    }
    let host_end = url.len();
    url.push_str(slash);
    url.push_str(tail);
    let expected_host = url.get(host_start..host_end)?;
    let parts = parse_strict(&url)?;
    (parts.host == Some(expected_host)).then_some(url)
}

/// `ChromiumInternalURL(typed:)`: typed text that names a Chromium internal
/// page, in canonical form; `None` for anything else (`about:blank` included:
/// every engine has it).
pub fn chromium_internal_url(text: &str) -> Option<String> {
    let (scheme, _) = text.split_once(':')?;
    let canonical = if scheme.eq_ignore_ascii_case("chrome") {
        "chrome"
    } else if scheme.eq_ignore_ascii_case("chrome-extension") {
        "chrome-extension"
    } else if scheme.eq_ignore_ascii_case("about") {
        "about"
    } else {
        return None;
    };
    internal_url_with_scheme(text, canonical)
}

/// `ChromiumPageRoute(url)`: the route of a URL string, `None` when it is not
/// a `chrome://` page. Any spelling works: `CHROME://History`, `about:history`
/// and `chrome://history` route alike.
pub fn chromium_page_route(url: &str) -> Option<ChromiumPageRoute> {
    let (scheme, mut rest) = url.split_once(':')?;
    if scheme.eq_ignore_ascii_case("about") {
        let (page, _) = split_before(rest, |c| matches!(c, '?' | '#'));
        if page.eq_ignore_ascii_case("blank") || page.eq_ignore_ascii_case("srcdoc") {
            return None;
        }
    } else if !scheme.eq_ignore_ascii_case("chrome") {
        return None;
    }
    rest = rest.trim_start_matches('/');
    let (raw_host, tail) = split_before(rest, |c| matches!(c, '/' | '?' | '#'));
    if raw_host.is_empty() || !raw_host.chars().all(is_host_character) {
        return None;
    }
    let slash = if tail.starts_with('/') { "" } else { "/" };
    let mut page = String::with_capacity(
        9usize
            .saturating_add(raw_host.len())
            .saturating_add(slash.len())
            .saturating_add(tail.len()),
    );
    page.push_str("chrome://");
    let host_start = page.len();
    for b in raw_host.bytes() {
        page.push(char::from(b.to_ascii_lowercase()));
    }
    let host_end = page.len();
    page.push_str(slash);
    page.push_str(tail);
    let expected_host = page.get(host_start..host_end)?;
    let parts = parse_strict(&page)?;
    if parts.host != Some(expected_host) {
        return None;
    }
    let host = expected_host;
    let path = parts.path;
    if let Some((_, address)) = CMUX_PAGES.iter().find(|(page_host, _)| *page_host == host) {
        return Some(ChromiumPageRoute::CmuxPage(address));
    }
    if host == "password-manager"
        || (host == "settings" && (path == "/passwords" || path.starts_with("/passwords/")))
    {
        return Some(ChromiumPageRoute::PasswordsPage);
    }
    if host == "settings" && path == "/" {
        return Some(ChromiumPageRoute::BrowserSettings);
    }
    Some(ChromiumPageRoute::Chromium(page))
}
