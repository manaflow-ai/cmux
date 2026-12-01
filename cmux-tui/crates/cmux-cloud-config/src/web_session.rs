//! Opening cmux's own site signed in. A person who just signed in to the app and opened the
//! dashboard, billing, pricing or a team page was asked to sign in again (first-time user walkthrough,
//! 2026-12-01: "Sign in to cmux / One account for the app, cloud and the dashboard.").
//!
//! The one path every page of the build's sign-in web origin takes when it opens in a cmux browser
//! tab: [`plan`] says whether the page gets a handoff first. A handoff asks cmux's platform
//! ([`SESSION_PATH`], with the app's access and refresh tokens and the page) for the web's session
//! cookies of a NEW session of the same person (7 days, so signing out on the web never ends the
//! app's own session), and the app writes those cookies ([`session_answer`]) into the tab's browser
//! profile before the page loads. Any step that fails opens the page as it is.
//!
//! The platform makes the session, not the web: one call, with the app's whole session, and no web
//! route between the app and its cookies.
//!
//! Pure: the bundled `cmux cloud web-session` (cmux-tui) reads the app's facts (its sign-in, the
//! profile's cookie names) on stdin, asks here, makes the one HTTP call and answers the cookies; the
//! app writes them into the profile and opens the page.

use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::origin;

/// The platform route that answers the web's session cookies for a signed-in person's page.
pub const SESSION_PATH: &str = "/v1/web-session";
/// The header that carries the app's refresh token beside its bearer: the platform makes a web
/// session only for a caller that holds the person's whole app session.
pub const REFRESH_HEADER: &str = "x-stack-refresh-token";
/// The web's sign-in handler (sign-in, sign-out, its hand-off routes): never opened with a handoff.
pub const HANDLER_PATH: &str = "/handler";
/// The whole handoff (the platform call, the cookie write) gets this long before the page opens as it is.
pub const TIMEOUT: Duration = Duration::from_secs(6);
/// The most cookies an answer may carry; the web's session is two.
const MAX_COOKIES: usize = 8;

/// What the app knows when it opens a page.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Facts {
    /// The build's sign-in web origin (cmux.com in production).
    pub auth_web_origin: String,
    /// The origin of cmux's platform for this build's backend. The app may leave it out: the bundled
    /// CLI then reads it from the deployment whose sign-in web origin this is.
    #[serde(default)]
    pub platform_origin: Option<String>,
    /// The page to open.
    pub url: String,
    /// Whether the app is signed in to cmux.
    pub signed_in: bool,
    /// The build's Stack project, which names the web's session cookie.
    pub stack_project_id: String,
    /// This app's bundle id.
    #[serde(default)]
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
    /// The web's sign-in handler itself.
    HandoffPage,
    /// The profile already holds the web's session.
    AlreadySignedIn,
    /// No platform is known for this build's sign-in web origin.
    NoPlatform,
}

/// What opening a page takes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "kind")]
pub enum Plan {
    /// Open the page now, as it is.
    Plain { reason: Plain },
    /// Ask the platform for the web's session cookies, write them, then open the page.
    Handoff {
        /// `POST`, JSON `{"url": page}`, the app's access token as the bearer and its refresh token in
        /// [`REFRESH_HEADER`].
        session_url: String,
        /// The page as the platform is asked for it: an absolute URL on the web origin.
        page: String,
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
    let path = after.split(['?', '#']).next().unwrap_or("").to_ascii_lowercase();
    if path == HANDLER_PATH || path.starts_with(&format!("{HANDLER_PATH}/")) {
        return plain(Plain::HandoffPage);
    }
    if !facts.signed_in {
        return plain(Plain::SignedOut);
    }
    if has_web_session(&facts.cookie_names, &facts.stack_project_id) {
        return plain(Plain::AlreadySignedIn);
    }
    let Some(platform) = facts.platform_origin.as_deref().and_then(platform_origin) else {
        return plain(Plain::NoPlatform);
    };
    let web = facts.auth_web_origin.trim_end_matches('/');
    Plan::Handoff {
        session_url: format!("{platform}{SESSION_PATH}"),
        page: format!("{web}{after}"),
        after,
    }
}

/// `raw` without a trailing slash when it is an origin the app's tokens may go to: https, or http on
/// loopback (a local platform); `None` for anything else, or one with credentials, a path or a query.
fn platform_origin(raw: &str) -> Option<&str> {
    let trimmed = raw.trim().trim_end_matches('/');
    let parts = origin::parse(trimmed)?;
    let secure =
        parts.scheme == "https" || (parts.scheme == "http" && origin::is_loopback(trimmed));
    let bare = parts.path.is_empty() && parts.query.is_none() && parts.fragment.is_none();
    (secure && bare && !parts.host.is_empty() && parts.user.is_none() && parts.password.is_none())
        .then_some(trimmed)
}

/// The path, query and fragment of `url` when it is a page of `auth_web_origin` (same scheme, host and
/// port, no credentials); `None` for any other URL. An https origin's pages only, or a loopback one's
/// (a local web).
pub fn own_page(auth_web_origin: &str, url: &str) -> Option<String> {
    let web = origin::parse(auth_web_origin.trim_end_matches('/'))?;
    let page = origin::parse(url)?;
    let secure =
        web.scheme == "https" || (web.scheme == "http" && origin::is_loopback(auth_web_origin));
    if !secure || web.host.is_empty() || page.user.is_some() || page.password.is_some() {
        return None;
    }
    if page.scheme != web.scheme || page.host != web.host || page.port != web.port {
        return None;
    }
    let mut after = if page.path.is_empty() { "/".to_owned() } else { page.path.to_owned() };
    if !after.starts_with('/') || after.starts_with("//") || after.starts_with("/\\") {
        return None;
    }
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

/// One cookie of the platform's answer, as the app writes it into the browser profile.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Cookie {
    pub name: String,
    pub value: String,
    /// Always none: the web's session cookies are host-only cookies of the page's host.
    pub domain: Option<String>,
    pub path: String,
    pub secure: bool,
    pub http_only: bool,
    /// `lax`, `strict` or `none`; none when the answer named another value.
    pub same_site: Option<String>,
    /// Seconds since 1970 when it ends (`max_age` from `now`).
    pub expires_at: Option<u64>,
}

/// One cookie as the platform answers it.
#[derive(Deserialize)]
struct Answered {
    name: String,
    value: String,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    secure: bool,
    #[serde(default)]
    http_only: bool,
    #[serde(default)]
    same_site: Option<String>,
    max_age: i64,
}

#[derive(Deserialize)]
struct Answer {
    cookies: Vec<Answered>,
}

/// The cookies of the platform's answer when it carried the web's session for `stack_project_id`:
/// a 200 whose `cookies` are each a well-formed, unexpired, host-only cookie (a `__Host-` one keeps
/// its prefix's rules) and together hold the session ([`has_web_session`]). `None` for anything
/// else: the page opens as it is. `now` is seconds since 1970.
pub fn session_answer(
    status: u16,
    body: &[u8],
    stack_project_id: &str,
    now: u64,
) -> Option<Vec<Cookie>> {
    if status != 200 {
        return None;
    }
    let answer: Answer = serde_json::from_slice(body).ok()?;
    if answer.cookies.is_empty() || answer.cookies.len() > MAX_COOKIES {
        return None;
    }
    let mut out: Vec<Cookie> = Vec::new();
    for cookie in answer.cookies {
        let cookie = cookie_of(cookie, now)?;
        out.retain(|kept| kept.name != cookie.name);
        out.push(cookie);
    }
    let names: Vec<String> = out.iter().map(|cookie| cookie.name.clone()).collect();
    has_web_session(&names, stack_project_id).then_some(out)
}

/// One answered cookie as the profile stores it; `None` when it is not one the app writes.
fn cookie_of(answered: Answered, now: u64) -> Option<Cookie> {
    let token = |text: &str| {
        !text.is_empty() && text.bytes().all(|b| b.is_ascii_graphic() && !b";,\"".contains(&b))
    };
    // A name and a value as a `Set-Cookie` header carries them (the value percent-encoded).
    if !token(&answered.name) || answered.name.contains('=') || !token(&answered.value) {
        return None;
    }
    let path = answered.path.unwrap_or_else(|| "/".to_owned());
    if !path.starts_with('/') || !token(&path) || answered.max_age <= 0 {
        return None;
    }
    if answered.name.starts_with("__Host-") && (!answered.secure || path != "/") {
        return None;
    }
    let same_site = answered
        .same_site
        .map(|value| value.to_ascii_lowercase())
        .filter(|value| matches!(value.as_str(), "lax" | "strict" | "none"));
    Some(Cookie {
        name: answered.name,
        value: answered.value,
        domain: None,
        path,
        secure: answered.secure,
        http_only: answered.http_only,
        same_site,
        expires_at: Some(now.saturating_add(answered.max_age.unsigned_abs())),
    })
}

#[cfg(test)]
#[path = "web_session_tests.rs"]
mod tests;
