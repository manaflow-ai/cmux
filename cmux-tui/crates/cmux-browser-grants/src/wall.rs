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

use std::collections::HashSet;

use crate::{AgentScope, DEFAULT_LEASE_MS, GrantError, Tier, grant_site, site_of};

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

/// The site whose sign-in the agent needs, when `signal` is a sign-in
/// wall: a lease refusal always is; a loaded page is when it shows a
/// password field, or its host or path names a sign-in. `None` otherwise,
/// and for a page that is no site (`about:blank`, a file).
pub fn sign_in_wall(signal: WallSignal<'_>) -> Option<String> {
    let (url, is_wall) = match signal {
        WallSignal::LeaseRefused { url } => (url, true),
        WallSignal::Page { url, password_field } => (url, password_field || names_sign_in(url)),
    };
    if !is_wall {
        return None;
    }
    let parsed = url::Url::parse(url).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    grant_site(parsed.host_str()?).ok()
}

fn names_sign_in(url: &str) -> bool {
    let Ok(parsed) = url::Url::parse(url) else {
        return false;
    };
    let host = parsed.host_str().unwrap_or("").to_ascii_lowercase();
    let first_label = host.split('.').next().unwrap_or("");
    if host.contains('.') && SIGN_IN_HOST_LABELS.contains(&first_label) {
        return true;
    }
    // The first segment names a sign-in in any case (`/Login`); a later one
    // only as a route does, in lower case (`/oauth/authorize`,
    // `/v3/signin/...`), so an article titled `/wiki/Login` is no wall.
    parsed.path_segments().is_some_and(|segments| {
        segments.enumerate().any(|(index, segment)| {
            let lower = segment.to_ascii_lowercase();
            SIGN_IN_SEGMENTS.contains(&lower.as_str()) && (index == 0 || lower == segment)
        })
    })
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
        let labels: Vec<&str> = CHIP_CHOICES.iter().map(|choice| choice.label).collect();
        format!("{}: {}", self.title(), labels.join(", "))
    }

    /// The checkbox beside the choices, when offered.
    pub const REMEMBER_LABEL: &'static str = "Remember for this workspace";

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

/// The page a browser host's lease refusal names, when the refusal is for
/// want of a lease (`cmux-browser-host` `gate/lease_tiers.rs`: "<method>:
/// <url> is blocked: <site> is not lent to this session ..." or "... is lent
/// to this session for read only; ..."). Any other refusal is `None`: a
/// blocked domain or a bad URL is no sign-in wall.
pub fn lease_refused_url(error: &str) -> Option<&str> {
    let (head, reason) = error.split_once(" is blocked: ")?;
    if !(reason.contains(" is not lent to this session")
        || reason.contains(" is lent to this session for "))
    {
        return None;
    }
    let url = head.rsplit_once(": ").map_or(head, |(_, url)| url).trim();
    (url.starts_with("http://") || url.starts_with("https://")).then_some(url)
}

/// "Once": which walls a session was already asked about. A chip answered
/// or dismissed is not shown again for that site in that session; a new
/// session asks again.
#[derive(Debug, Clone, Default)]
pub struct WallAsks {
    asked: HashSet<(String, String)>,
}

impl WallAsks {
    /// Records the ask and returns whether to show the chip: `true` the
    /// first time `session` meets `site`'s wall, `false` after.
    pub fn ask(&mut self, session: &str, site: &str) -> bool {
        self.asked.insert((session.to_owned(), site_of(site)))
    }

    /// The session ended: its walls ask again in a new session.
    pub fn end_session(&mut self, session: &str) {
        self.asked.retain(|(held, _)| held != session);
    }
}

#[cfg(test)]
#[path = "wall_tests.rs"]
mod tests;
