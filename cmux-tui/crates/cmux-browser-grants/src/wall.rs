//! The ask at the wall (RFD 0125 D7.3): when an agent's tab meets a sign-in
//! it has no lease for, one chip appears in its chat and on the pane:
//! "Lend your github.com sign-in to Claude: Read, Read and act". One click
//! is a lease for that session, ending with it or after 8 hours. "Remember
//! for this workspace" is offered for read and act. Commit is never offered
//! here: it is one approved action (D7.4), not a lease the chip hands out.
//!
//! The rules both the app and the daemon follow, with no I/O:
//! - [`sign_in_wall`]: whether a page the agent reached is a sign-in wall,
//!   and for which site.
//! - [`WallChip`]: the chip's words and its choices.
//! - [`WallChip::answer`]: the grant one click makes.
//! - [`WallAsks`]: "once": a session is asked about a site at most once,
//!   until it ends.

use std::collections::{HashMap, HashSet};

use crate::{AgentScope, DEFAULT_LEASE_MS, GrantError, Tier, grant_site};

/// How long "Remember for this workspace" lasts: 30 days, after which the
/// next wall asks again. The person revokes it sooner from the profile
/// menu or site info (D9).
pub const REMEMBER_LEASE_MS: u64 = 30 * 24 * 60 * 60 * 1000;

/// Path segments that name a sign-in page.
const SIGN_IN_SEGMENTS: &[&str] = &[
    "login",
    "log-in",
    "signin",
    "sign-in",
    "sign_in",
    "auth",
    "authorize",
    "oauth",
    "oauth2",
    "sso",
    "saml",
    "session",
    "sessions",
    "challenge",
];

/// Hosts whose every page is a sign-in (identity providers).
const SIGN_IN_HOST_LABELS: &[&str] = &["accounts", "login", "signin", "auth", "sso", "id", "idp"];

/// What the tab saw that may be a wall.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WallSignal<'a> {
    /// The browser host refused the page: the session holds grants and
    /// none covers this site (D7.2 enforcement).
    LeaseRefused { url: &'a str },
    /// The page loaded. `password_field` is whether it shows a visible
    /// password input (read by the host, not by page script).
    Page { url: &'a str, password_field: bool },
}

#[inline]
fn host_names_sign_in(host: &str) -> bool {
    let Some((first_label, _)) = host.split_once('.') else {
        return false;
    };
    SIGN_IN_HOST_LABELS.iter().any(|label| first_label.eq_ignore_ascii_case(label))
}

#[inline]
fn segment_names_sign_in(index: usize, segment: &str) -> bool {
    if index == 0 {
        SIGN_IN_SEGMENTS.iter().any(|s| segment.eq_ignore_ascii_case(s))
    } else {
        SIGN_IN_SEGMENTS.contains(&segment)
    }
}

/// Fast zero-alloc split for clean ASCII `http://` / `https://` URLs without
/// userinfo, backslashes, brackets, percent-escapes, dot segments, or control
/// characters. Returns `None` to defer any unusual input to `url::Url::parse`.
fn fast_http_host_and_path(url: &str) -> Option<(&str, &str)> {
    let bytes = url.as_bytes();
    let rest = if bytes.len() >= 8
        && bytes.get(..8).is_some_and(|p| p.eq_ignore_ascii_case(b"https://"))
    {
        url.get(8..)?
    } else if bytes.len() >= 7 && bytes.get(..7).is_some_and(|p| p.eq_ignore_ascii_case(b"http://"))
    {
        url.get(7..)?
    } else {
        return None;
    };

    let rest_bytes = rest.as_bytes();
    let mut auth_end = rest_bytes.len();
    let mut path_end = rest_bytes.len();
    for (i, &b) in rest_bytes.iter().enumerate() {
        if b <= 0x20 || b >= 0x7f || matches!(b, b'\\' | b'%') {
            return None;
        }
        if auth_end == rest_bytes.len() {
            if matches!(b, b'@' | b'[' | b']') {
                return None;
            }
            if matches!(b, b'/' | b'?' | b'#') {
                auth_end = i;
                if b != b'/' {
                    path_end = i;
                    break;
                }
            }
        } else if matches!(b, b'?' | b'#') {
            path_end = i;
            break;
        }
    }

    let authority = rest.get(..auth_end)?;
    if authority.is_empty() {
        return None;
    }
    let host = match authority.split_once(':') {
        Some((h, port)) => {
            if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            if port.parse::<u16>().is_err() {
                return None;
            }
            h
        }
        None => authority,
    };
    if host.is_empty() || !host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
    {
        return None;
    }

    let path =
        if auth_end < path_end { rest.get(auth_end.saturating_add(1)..path_end)? } else { "" };
    // Defer dot segments (`/.` or `/..`) to `url::Url::parse` for RFC 3986
    // path normalization.
    if !path.is_empty() && path.split('/').any(|seg| seg == "." || seg == "..") {
        return None;
    }
    Some((host, path))
}

/// The site whose sign-in the agent needs, when `signal` is a sign-in
/// wall: a lease refusal always is; a loaded page is when it shows a
/// password field, or its host or path names a sign-in. `None` otherwise,
/// and for a page that is no site (`about:blank`, a file).
pub fn sign_in_wall(signal: WallSignal<'_>) -> Option<String> {
    let (url, always_wall) = match signal {
        WallSignal::LeaseRefused { url } => (url, true),
        WallSignal::Page { url, password_field } => (url, password_field),
    };

    if let Some((host, path)) = fast_http_host_and_path(url) {
        if !always_wall {
            let is_wall = host_names_sign_in(host)
                || path.split('/').enumerate().any(|(i, seg)| segment_names_sign_in(i, seg));
            if !is_wall {
                return None;
            }
        }
        return grant_site(host).ok();
    }

    let parsed = url::Url::parse(url).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    let host = parsed.host_str()?;
    if !always_wall {
        // The first segment names a sign-in in any case (`/Login`); a later one
        // only as a route does, in lower case (`/oauth/authorize`,
        // `/v3/signin/...`), so an article titled `/wiki/Login` is no wall.
        let is_wall = host_names_sign_in(host)
            || parsed.path_segments().is_some_and(|segments| {
                segments.enumerate().any(|(index, segment)| segment_names_sign_in(index, segment))
            });
        if !is_wall {
            return None;
        }
    }
    grant_site(host).ok()
}

/// One choice on the chip.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChipChoice {
    pub tier: Tier,
    /// The words on its button.
    pub label: &'static str,
}

/// The chip's choices, in order. Commit is never one of them.
pub const CHIP_CHOICES: [ChipChoice; 2] = [
    ChipChoice { tier: Tier::Read, label: "Read" },
    ChipChoice { tier: Tier::Act, label: "Read and act" },
];

/// The chip for one wall: in the agent's chat and on its pane.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WallChip {
    /// The registrable domain (`github.com`).
    pub site: String,
    /// The agent's name as the chat shows it (`Claude`).
    pub agent: String,
    /// The agent session that met the wall.
    pub session: String,
    /// The workspace it runs in; `None` offers no "Remember".
    pub workspace: Option<String>,
    /// The browser profile whose sign-in is lent.
    pub profile: String,
}

/// The grant one click on the chip makes, for the daemon's
/// `browser_grants` row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChipGrant {
    pub profile: String,
    pub scope: AgentScope,
    /// The session or workspace id `scope` names.
    pub holder: String,
    pub site: String,
    pub tier: Tier,
    pub expires_at_ms: u64,
    /// Always `chip`.
    pub granted_via: &'static str,
}

impl WallChip {
    /// "Lend your github.com sign-in to Claude"
    pub fn title(&self) -> String {
        format!("Lend your {} sign-in to {}", self.site, self.agent)
    }

    /// "Lend your github.com sign-in to Claude: Read, Read and act"
    pub fn text(&self) -> String {
        let mut out = String::with_capacity(
            self.site.len().saturating_add(self.agent.len()).saturating_add(48),
        );
        out.push_str("Lend your ");
        out.push_str(&self.site);
        out.push_str(" sign-in to ");
        out.push_str(&self.agent);
        out.push_str(": ");
        for (i, choice) in CHIP_CHOICES.iter().enumerate() {
            if i > 0 {
                out.push_str(", ");
            }
            out.push_str(choice.label);
        }
        out
    }

    /// Whether "Remember for this workspace" is offered.
    pub fn offers_remember(&self) -> bool {
        self.workspace.is_some()
    }

    /// The grant a click on `tier` makes at `now_ms`; with `remember`, for
    /// every agent in the workspace for [`REMEMBER_LEASE_MS`], else for the
    /// session for 8 hours. Refuses commit, and "Remember" with no
    /// workspace.
    pub fn answer(&self, tier: Tier, remember: bool, now_ms: u64) -> Result<ChipGrant, GrantError> {
        if !CHIP_CHOICES.iter().any(|choice| choice.tier == tier) {
            return Err(GrantError(format!(
                "the chip lends read or act, not {}: commit is one approved action",
                tier.as_str()
            )));
        }
        let (scope, holder, lasts) = if remember {
            let workspace = self
                .workspace
                .clone()
                .ok_or_else(|| GrantError("remember: this session is in no workspace".into()))?;
            (AgentScope::Workspace, workspace, REMEMBER_LEASE_MS)
        } else {
            (AgentScope::Session, self.session.clone(), DEFAULT_LEASE_MS)
        };
        crate::check_scope(scope, tier)?;
        Ok(ChipGrant {
            profile: self.profile.clone(),
            scope,
            holder,
            site: grant_site(&self.site)?,
            tier,
            expires_at_ms: now_ms.saturating_add(lasts),
            granted_via: "chip",
        })
    }
}

/// "Once": which walls a session was already asked about. A chip answered
/// or dismissed is not shown again for that site in that session; a new
/// session asks again.
#[derive(Debug, Clone, Default)]
pub struct WallAsks {
    asked: HashMap<String, HashSet<String>>,
}

impl WallAsks {
    /// Records the ask and returns whether to show the chip: `true` the
    /// first time `session` meets `site`'s wall, `false` after.
    pub fn ask(&mut self, session: &str, site: &str) -> bool {
        let site = crate::site::site_of_cow(site);
        if let Some(sites) = self.asked.get_mut(session) {
            if sites.contains(site.as_ref()) {
                return false;
            }
            sites.insert(site.into_owned())
        } else {
            let mut sites = HashSet::new();
            sites.insert(site.into_owned());
            self.asked.insert(session.to_owned(), sites);
            true
        }
    }

    /// The session ended: its walls ask again in a new session.
    pub fn end_session(&mut self, session: &str) {
        self.asked.remove(session);
    }
}

#[cfg(test)]
#[path = "wall_tests.rs"]
mod tests;
