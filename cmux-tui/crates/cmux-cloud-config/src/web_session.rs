//! Opening cmux's own site signed in. A person who just signed in to the app and opened the
//! dashboard, billing, pricing or a team page was asked to sign in again (first-time user walkthrough,
//! 2026-12-01: "Sign in to cmux / One account for the app, cloud and the dashboard."): the web has a
//! native handoff route (`POST /handler/app-session-handoff`), and nothing in the app called it.
//!
//! The one path every page of the build's sign-in web origin takes when it opens in a cmux browser
//! tab: [`plan`] says whether the page gets a handoff first. A handoff mints a NEW session for the
//! browser (the web route [`handoff::MINT_PATH`], 7 days, so signing out on the web never ends the
//! app's own session), trades it at [`EXCHANGE_PATH`] for the web's session cookies
//! ([`exchange_form`], [`exchange_answer`]), and the app writes those cookies into the tab's browser
//! profile before the page loads. Any step that fails opens the page as it is.
//!
//! Pure: the bundled `cmux cloud web-session` (cmux-tui) reads the app's facts (its sign-in, the
//! profile's cookie names) on stdin, asks here, makes the two HTTP calls and answers the cookies
//! ([`parse_set_cookie`]); the app writes them into the profile and opens the page.

use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::handoff::{self, MintRequest, Recipient};
use crate::origin;

/// The web route that trades a session's tokens for the web's session cookies.
pub const EXCHANGE_PATH: &str = "/handler/app-session-handoff";
/// The header that marks the exchange as the native app's (a browser form cannot set it).
pub const HANDOFF_HEADER: &str = "x-cmux-app-session-handoff";
/// The header that asks for the cookies in a 204 answer instead of a redirect.
pub const RESPONSE_HEADER: &str = "x-cmux-app-session-response";
/// The tag the browser's minted session carries (a label on the route's span).
pub const RECIPIENT_TAG: &str = "web";
/// The whole handoff (mint, exchange, cookie write) gets this long before the page opens as it is.
pub const TIMEOUT: Duration = Duration::from_secs(6);

/// What the app knows when it opens a page.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Facts {
    /// The build's sign-in web origin (cmux.com in production).
    pub auth_web_origin: String,
    /// The page to open.
    pub url: String,
    /// Whether the app is signed in to cmux.
    pub signed_in: bool,
    /// The build's Stack project, which names the web's session cookie.
    pub stack_project_id: String,
    /// This app's bundle id: the minted session's recipient.
    pub bundle_id: String,
    /// The names of the unexpired cookies the tab's browser profile holds for the page's host. Never values.
    #[serde(default)]
    pub cookie_names: Vec<String>,
}

/// Why a page opens as it is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Plain {
    /// The app is signed out: there is no session to hand over.
    SignedOut,
    /// Not a page of the sign-in web origin.
    OtherSite,
    /// The handoff route itself.
    HandoffPage,
    /// The profile already holds the web's session.
    AlreadySignedIn,
}

/// What opening a page takes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "kind")]
pub enum Plan {
    /// Open the page now, as it is.
    Plain { reason: Plain },
    /// Mint the browser's session, trade it for cookies, write them, then open the page.
    Handoff {
        mint: MintRequest,
        /// `POST`, form-encoded ([`exchange_form`]), with [`exchange_headers`].
        exchange_url: String,
        exchange_headers: Vec<(String, String)>,
        /// The page's path, query and fragment on the web origin.
        after: String,
    },
}

/// Whether `facts.url` gets a handoff before it opens.
pub fn plan(facts: &Facts) -> Plan {
    let plain = |reason| Plan::Plain { reason };
    let Some(after) = own_page(&facts.auth_web_origin, &facts.url) else {
        return plain(Plain::OtherSite);
    };
    if after
        .strip_prefix(EXCHANGE_PATH)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with('?') || rest.starts_with('#'))
    {
        return plain(Plain::HandoffPage);
    }
    if !facts.signed_in {
        return plain(Plain::SignedOut);
    }
    if has_web_session(&facts.cookie_names, &facts.stack_project_id) {
        return plain(Plain::AlreadySignedIn);
    }
    let origin = facts.auth_web_origin.trim_end_matches('/');
    let recipient =
        Recipient { bundle_id: facts.bundle_id.clone(), tag: Some(RECIPIENT_TAG.to_owned()) };
    Plan::Handoff {
        mint: handoff::mint_request(origin, &recipient),
        exchange_url: format!("{origin}{EXCHANGE_PATH}"),
        exchange_headers: exchange_headers(),
        after,
    }
}

/// The exchange's headers: the native marker, and the ask for cookies in a 204.
pub fn exchange_headers() -> Vec<(String, String)> {
    vec![
        (HANDOFF_HEADER.to_owned(), "1".to_owned()),
        (RESPONSE_HEADER.to_owned(), "cookies".to_owned()),
        ("content-type".to_owned(), "application/x-www-form-urlencoded".to_owned()),
    ]
}

/// The path, query and fragment of `url` when it is a page of `auth_web_origin` (same scheme, host and
/// port, no credentials); `None` for any other URL. An https origin's pages only, or a loopback one's
/// (a local web).
pub fn own_page(auth_web_origin: &str, url: &str) -> Option<String> {
    let web = origin::parse_raw(auth_web_origin.trim_end_matches('/'))?;
    let page = origin::parse_raw(url)?;
    let secure = web.scheme.eq_ignore_ascii_case("https")
        || (web.scheme.eq_ignore_ascii_case("http")
            && (web.host.eq_ignore_ascii_case("localhost")
                || matches!(web.host, "127.0.0.1" | "::1")));
    if !secure || web.host.is_empty() || page.user.is_some() || page.password.is_some() {
        return None;
    }
    if !page.scheme.eq_ignore_ascii_case(web.scheme)
        || !page.host.eq_ignore_ascii_case(web.host)
        || page.port != web.port
    {
        return None;
    }
    let path = if page.path.is_empty() { "/" } else { page.path };
    if !path.starts_with('/') || path.starts_with("//") || path.starts_with("/\\") {
        return None;
    }
    let extra_query = page.query.map_or(0, |q| q.len().saturating_add(1));
    let extra_fragment = page.fragment.map_or(0, |f| f.len().saturating_add(1));
    let mut after = String::with_capacity(
        path.len().saturating_add(extra_query).saturating_add(extra_fragment),
    );
    after.push_str(path);
    if let Some(query) = page.query {
        after.push('?');
        after.push_str(query);
    }
    if let Some(fragment) = page.fragment {
        after.push('#');
        after.push_str(fragment);
    }
    Some(after)
}

/// Whether `cookie_names` hold the web's Stack session for `stack_project_id`: its refresh cookie
/// (`__Host-hexclave-refresh-<project>--default` over https, without the prefix over http, or the older
/// `stack-refresh-<project>` names). The access cookie alone is not a session: it lasts a day.
pub fn has_web_session(cookie_names: &[String], stack_project_id: &str) -> bool {
    if stack_project_id.is_empty() {
        return false;
    }
    cookie_names.iter().any(|name| {
        let bare = name.strip_prefix("__Host-").unwrap_or(name);
        ["hexclave-refresh-", "stack-refresh-"].iter().any(|prefix| {
            bare.strip_prefix(prefix).is_some_and(|rest| {
                rest == stack_project_id
                    || rest
                        .strip_prefix(stack_project_id)
                        .is_some_and(|tail| tail.starts_with("--"))
            })
        })
    })
}

/// The exchange's form body: `after`, `access_token`, `refresh_token`, form-encoded.
pub fn exchange_form(after: &str, access_token: &str, refresh_token: &str) -> String {
    let mut out = String::with_capacity(
        "after=&access_token=&refresh_token="
            .len()
            .saturating_add(after.len())
            .saturating_add(access_token.len())
            .saturating_add(refresh_token.len()),
    );
    out.push_str("after=");
    push_form_encoded(&mut out, after);
    out.push_str("&access_token=");
    push_form_encoded(&mut out, access_token);
    out.push_str("&refresh_token=");
    push_form_encoded(&mut out, refresh_token);
    out
}

/// Whether the exchange's answer carried the session: a 204 whose
/// `x-cmux-app-session-handoff` header is `ready`. Anything else opens the page as it is.
pub fn exchange_answer(status: u16, ready_header: Option<&str>) -> bool {
    status == 204 && ready_header.is_some_and(|value| value.trim().eq_ignore_ascii_case("ready"))
}

/// One cookie of the exchange's answer, as the app writes it into the browser profile.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Cookie {
    pub name: String,
    pub value: String,
    /// The `Domain` attribute, when the answer set one; none is a host-only cookie of the page's host.
    pub domain: Option<String>,
    pub path: String,
    pub secure: bool,
    pub http_only: bool,
    /// `lax`, `strict` or `none`, lowercased; none when the answer set none.
    pub same_site: Option<String>,
    /// Seconds since 1970 when it ends (`Max-Age` from `now`); none is a session cookie.
    pub expires_at: Option<u64>,
}

/// One `Set-Cookie` header's cookie, `now` in seconds since 1970; none for a header that names no
/// cookie, a `Max-Age` of zero or less (a delete), or a `__Host-` cookie that breaks its prefix's rules.
pub fn parse_set_cookie(header: &str, now: u64) -> Option<Cookie> {
    let mut parts = header.split(';');
    let (name, value) = parts.next()?.split_once('=')?;
    let (name, value) = (name.trim(), value.trim());
    if name.is_empty() || name.chars().any(|c| c.is_control() || c == ' ') {
        return None;
    }
    let mut cookie = Cookie {
        name: name.to_owned(),
        value: value.to_owned(),
        domain: None,
        path: "/".to_owned(),
        secure: false,
        http_only: false,
        same_site: None,
        expires_at: None,
    };
    for attribute in parts {
        let (key, raw) = attribute.split_once('=').unwrap_or((attribute, ""));
        let key = key.trim();
        let raw = raw.trim();
        if key.eq_ignore_ascii_case("domain") {
            if !raw.is_empty() {
                cookie.domain = Some(raw.to_ascii_lowercase());
            }
        } else if key.eq_ignore_ascii_case("path") {
            if raw.starts_with('/') {
                cookie.path = raw.to_owned();
            }
        } else if key.eq_ignore_ascii_case("secure") {
            cookie.secure = true;
        } else if key.eq_ignore_ascii_case("httponly") {
            cookie.http_only = true;
        } else if key.eq_ignore_ascii_case("samesite") {
            if raw.eq_ignore_ascii_case("lax") {
                cookie.same_site = Some("lax".to_owned());
            } else if raw.eq_ignore_ascii_case("strict") {
                cookie.same_site = Some("strict".to_owned());
            } else if raw.eq_ignore_ascii_case("none") {
                cookie.same_site = Some("none".to_owned());
            }
        } else if key.eq_ignore_ascii_case("max-age") {
            let seconds: i64 = raw.parse().ok()?;
            if seconds <= 0 {
                return None;
            }
            cookie.expires_at = Some(now.saturating_add(seconds.unsigned_abs()));
        }
    }
    if cookie.name.starts_with("__Host-")
        && (!cookie.secure || cookie.path != "/" || cookie.domain.is_some())
    {
        return None;
    }
    Some(cookie)
}

/// The cookies of the exchange's `Set-Cookie` headers ([`parse_set_cookie`]), the last of a name winning.
pub fn cookies(set_cookie_headers: &[String], now: u64) -> Vec<Cookie> {
    let mut out: Vec<Cookie> = Vec::new();
    for cookie in set_cookie_headers.iter().filter_map(|header| parse_set_cookie(header, now)) {
        out.retain(|kept| kept.name != cookie.name);
        out.push(cookie);
    }
    out
}

const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

/// Appends `application/x-www-form-urlencoded` for one value: unreserved bytes stay, a space is
/// `+`, the rest is `%XX`.
fn push_form_encoded(out: &mut String, value: &str) {
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'*' => {
                out.push(char::from(byte));
            }
            b' ' => out.push('+'),
            _ => {
                if let (Some(&hi), Some(&lo)) =
                    (HEX_UPPER.get(usize::from(byte >> 4)), HEX_UPPER.get(usize::from(byte & 0x0f)))
                {
                    out.push('%');
                    out.push(char::from(hi));
                    out.push(char::from(lo));
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "web_session_tests.rs"]
mod tests;
