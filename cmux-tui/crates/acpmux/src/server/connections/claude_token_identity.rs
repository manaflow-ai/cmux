//! Whose a Claude Code setup token is (`claude-token` routes).
//!
//! `claude setup-token` prints a token and nothing about its account, and the token has no
//! profile scope (Anthropic answers `/api/oauth/profile` with 403 `oauth_scope_insufficient`).
//! So a token's row named only the route ("Claude Code token"), beside rows that show an email.
//! The one thing Anthropic says about it is its organization, in the `anthropic-organization-id`
//! header of the same free read that checks a pasted token (`key_check`, `GET /v1/models`).
//! A Claude login on this Mac names its organization too (`oauthAccount.organizationUuid` in its
//! `.claude.json`), so a token of a person's own organization shows the email of the login here
//! that signs in to it.
//!
//! No email is guessed. Only a person's own organization names one (it has one member); a
//! team's token could be any member's, so it keeps its name. Two logins of one organization
//! with different emails name nobody.
//!
//! The organization id is kept beside the daemon's state (`claude-token-orgs.json`), by route
//! id, with a digest of the route's secret reference and credential instance: a replaced token
//! is asked again, and a removed route's entry is dropped. The token goes where its check goes
//! (`api.anthropic.com`), until one answer is read, and is never kept, logged or returned.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::json;
use zeroize::Zeroizing;

use super::super::accounts;
use crate::hub::Hub;
use crate::key_check::{self, Verdict};
use crate::routes::{self, RouteKind};
use crate::rpc::RpcError;

const FILE: &str = "claude-token-orgs.json";

/// How long a token whose read gave no answer (Anthropic not reached, a locked Keychain) waits
/// for the next one. It is also the time one read may take before another list starts a second.
const RETRY: Duration = Duration::from_secs(60);

/// How long the logins read for one list serve the next row of it.
const IDENTITIES_FRESH: Duration = Duration::from_secs(2);

/// What is kept for one route: which secret it was read for, and its organization.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Kept {
    /// [`digest`] of the route's secret, never the reference or the token.
    secret: String,
    org: String,
}

/// A digest of a route's secret reference and credential instance: it says "the same token"
/// without keeping a secret a route file holds inline.
fn digest(file: &routes::RouteFile) -> Option<String> {
    use sha2::Digest as _;
    let mut hash = sha2::Sha256::new();
    hash.update(file.secret.as_deref()?.as_bytes());
    hash.update([0]);
    hash.update(file.credential_instance.as_deref().unwrap_or_default().as_bytes());
    Some(hash.finalize().iter().take(12).map(|b| format!("{b:02x}")).collect())
}

/// Whether `route` is a setup token this module reads: one that goes to Anthropic itself. A
/// hand-written route with its own base URL sends its secret there, never to Anthropic.
fn reads(file: &routes::RouteFile) -> bool {
    file.kind == RouteKind::ClaudeToken && !file.disabled && file.anthropic_base_url.is_none()
}

/// One writer of [`FILE`] at a time: two reads that end together each keep their own entry.
fn file_lock() -> std::sync::MutexGuard<'static, ()> {
    static LOCK: Mutex<()> = Mutex::new(());
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

fn read(state: &Path) -> BTreeMap<String, Kept> {
    std::fs::read(state.join(FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn write(state: &Path, all: &BTreeMap<String, Kept>) -> bool {
    serde_json::to_vec_pretty(all)
        .is_ok_and(|bytes| crate::config::write_atomic(&state.join(FILE), &bytes).is_ok())
}

/// Keeps `org` for the route `id` and its secret's digest. False when it was not written: the
/// next read asks Anthropic again.
fn keep(state: &Path, id: &str, secret: &str, org: &str) -> bool {
    let _one = file_lock();
    let mut all = read(state);
    all.insert(id.to_owned(), Kept { secret: secret.to_owned(), org: org.to_owned() });
    write(state, &all)
}

/// The organization kept for `route`'s token, when it was read for the secret the route has now.
fn org_of(state: &Path, route: &routes::Route) -> Option<String> {
    let secret = digest(&route.file)?;
    read(state).remove(&route.id).filter(|kept| kept.secret == secret).map(|kept| kept.org)
}

/// The Claude logins in `user_home` that name a person's own organization: Claude Code's own
/// (`~/.claude.json`) and each account folder cmux made (`~/.cmux/accounts/<id>`), as
/// (organization id, email). A team's organization is left out: its token could be any member's.
fn local_identities(user_home: &Path) -> Vec<(String, String)> {
    // Claude Code's own login keeps its `.claude.json` in the home folder itself.
    let mut folders = vec![user_home.to_path_buf()];
    if let Ok(found) = std::fs::read_dir(user_home.join(".cmux/accounts")) {
        let mut made: Vec<PathBuf> = found.flatten().map(|entry| entry.path()).collect();
        made.sort();
        folders.extend(made);
    }
    folders
        .iter()
        .filter_map(|folder| {
            let login = accounts::claude_login(Some(folder));
            (login.signed_in && login.org.as_deref() == Some(accounts::PERSONAL_ORG))
                .then_some((login.org_id?, login.email?))
        })
        .collect()
}

/// [`local_identities`], read once for the rows of one list.
fn identities(user_home: &Path) -> Vec<(String, String)> {
    type Read = (PathBuf, Instant, Vec<(String, String)>);
    static LAST: Mutex<Option<Read>> = Mutex::new(None);
    let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((home, at, found)) = last.as_ref()
        && home == user_home
        && at.elapsed() < IDENTITIES_FRESH
    {
        return found.clone();
    }
    let found = local_identities(user_home);
    *last = Some((user_home.to_path_buf(), Instant::now(), found.clone()));
    found
}

/// The one email the logins of `org` have, as its login wrote it. None when no login is of that
/// organization, or when its logins disagree.
fn email_for_org(org: &str, identities: &[(String, String)]) -> Option<String> {
    let mut emails = identities.iter().filter(|(found, _)| found == org).map(|(_, email)| email);
    let first = emails.next()?;
    emails.all(|email| email.eq_ignore_ascii_case(first)).then(|| first.clone())
}

/// The email a `claude-token` route's row shows: its token's organization, as a Claude login on
/// this Mac names it. None until the organization is read, or when no login here is of it.
pub(in crate::server) fn email(state: &Path, route: &routes::Route) -> Option<String> {
    if !reads(&route.file) {
        return None;
    }
    let org = org_of(state, route)?;
    email_for_org(&org, &identities(&dirs::home_dir()?))
}

/// Keeps the organization the check of a token just added named, so its row has its email in
/// the answer to the add.
pub(in crate::server) fn keep_added(state: &Path, route: &routes::Route, org: Option<&str>) {
    if let (true, Some(secret), Some(org)) = (reads(&route.file), digest(&route.file), org) {
        keep(state, &route.id, &secret, org);
    }
}

/// A token's read in this daemon run, by [`digest`].
enum Asked {
    /// Anthropic answered about it: not asked again.
    Answered,
    /// A read runs, or one gave no answer: the next starts after this time.
    Waits(Instant),
}

fn asked() -> &'static Mutex<HashMap<String, Asked>> {
    static ASKED: OnceLock<Mutex<HashMap<String, Asked>>> = OnceLock::new();
    ASKED.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Whether a read of `secret` starts now. It does at most once in [`RETRY`], and never again
/// after an answer.
fn starts(secret: &str, now: Instant) -> bool {
    let mut asked = asked().lock().unwrap_or_else(|e| e.into_inner());
    match asked.get(secret) {
        Some(Asked::Answered) => false,
        Some(Asked::Waits(until)) if now < *until => false,
        _ => {
            asked.insert(secret.to_owned(), Asked::Waits(now + RETRY));
            true
        }
    }
}

fn answered(secret: &str) {
    asked().lock().unwrap_or_else(|e| e.into_inner()).insert(secret.to_owned(), Asked::Answered);
}

fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("claude token identity"))
}

/// The setup tokens whose organization is not kept yet: (route id, digest, reference). Entries
/// kept for routes that are gone are dropped here, so a removed token leaves nothing.
fn unread(dir: Option<&Path>, state: &Path) -> Vec<(String, String, String)> {
    let tokens: Vec<(String, String, String)> = routes::load(dir)
        .0
        .into_iter()
        .filter(|route| reads(&route.file))
        .filter_map(|route| {
            let secret = digest(&route.file)?;
            Some((route.id, secret, route.file.secret?))
        })
        .collect();
    let _one = file_lock();
    let mut kept = read(state);
    let before = kept.len();
    kept.retain(|id, _| tokens.iter().any(|(live, _, _)| live == id));
    if kept.len() != before {
        write(state, &kept);
    }
    tokens
        .into_iter()
        .filter(|(id, secret, _)| kept.get(id).is_none_or(|kept| &kept.secret != secret))
        .collect()
}

/// Reads the organization of each setup token that has none kept, without holding up the list
/// that asked: the rows that list shows have no email yet, and the next one has it. The
/// connection state is announced when one was learned, so an open Settings page reads again.
pub(in crate::server) fn learn_later(hub: &Arc<Hub>, dir: Option<PathBuf>, state: PathBuf) {
    // A unit test's routes hold made-up tokens, and its thread's check base does not reach
    // this task: never asked.
    if cfg!(test) {
        return;
    }
    let hub = hub.clone();
    scope().spawn_named("claude token identity", async move {
        let found = {
            let (dir, state) = (dir.clone(), state.clone());
            tokio::task::spawn_blocking(move || unread(dir.as_deref(), &state)).await
        };
        let mut learned = false;
        for (id, secret, reference) in found.unwrap_or_default() {
            if !starts(&secret, Instant::now()) {
                continue;
            }
            // The token as a chat gets it (a wrapped `file:` token, paste noise taken out).
            let token = tokio::task::spawn_blocking(move || {
                super::resolve_delivered("claude-token", "the token", &reference)
            });
            let Ok(Ok(token)) = token.await else { continue };
            let token = Zeroizing::new(token);
            let (verdict, org) = key_check::check_with_org(
                "anthropic",
                &token,
                key_check::ci_anthropic_check_base().as_deref(),
                key_check::CHECK_TIMEOUT,
            )
            .await;
            if matches!(verdict, Verdict::Unreachable(_)) {
                continue;
            }
            let Some(org) = org else {
                // Refused, or an answer with no organization: asking again says the same.
                answered(&secret);
                continue;
            };
            let state = state.clone();
            let digest = secret.clone();
            let kept = tokio::task::spawn_blocking(move || keep(&state, &id, &digest, &org)).await;
            if kept.unwrap_or(false) {
                answered(&secret);
                learned = true;
            }
        }
        if learned {
            super::announce_later(&hub);
        }
    });
}

/// `claude_token.add`'s refusal of a token Anthropic refused or that is no setup token
/// (reason `claude_token.rejected`); none when it saves (accepted, or Anthropic not reached).
pub(super) fn refusal(verdict: &Verdict) -> Result<(), RpcError> {
    let message = match verdict {
        Verdict::BadKey(_) => {
            "Anthropic refused this Claude token: run claude setup-token again and paste the new one"
        }
        Verdict::BadShape => "That is not a Claude token: it starts with sk-ant-oat",
        _ => return Ok(()),
    };
    Err(RpcError::invalid_params(message).with_data(json!({
        "reason": "claude_token.rejected",
        "result": verdict.as_str(),
    })))
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    fn token_route(dir: &Path, secret: &str) -> routes::Route {
        routes::add_claude_token(Some(dir), secret, None).unwrap()
    }

    fn login(folder: &Path, org: &str, org_name: &str, email: &str) {
        std::fs::create_dir_all(folder).unwrap();
        std::fs::write(
            folder.join(".claude.json"),
            serde_json::json!({"oauthAccount": {
                "organizationUuid": org, "organizationName": org_name, "emailAddress": email,
            }})
            .to_string(),
        )
        .unwrap();
    }

    /// The row of a setup token names the login on this Mac that signs in to the token's
    /// organization; it named only the route ("Claude Code token").
    #[test]
    fn a_setup_token_shows_the_email_of_the_login_of_its_organization() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        login(&home, "org-own", "own@cmux.dev's Organization", "own@cmux.dev");
        let accounts = home.join(".cmux/accounts");
        login(
            &accounts.join("claude-2"),
            "org-work",
            "Work@cmux.dev's Organization",
            "Work@cmux.dev",
        );
        let found = local_identities(&home);
        assert_eq!(email_for_org("org-work", &found).as_deref(), Some("Work@cmux.dev"));
        assert_eq!(email_for_org("org-own", &found).as_deref(), Some("own@cmux.dev"));
        assert_eq!(email_for_org("org-other", &found), None);
        // The same login in a second folder is still one email.
        login(
            &accounts.join("claude-3"),
            "org-work",
            "Work@cmux.dev's Organization",
            "work@cmux.dev",
        );
        let found = local_identities(&home);
        assert_eq!(email_for_org("org-work", &found).as_deref(), Some("Work@cmux.dev"));
        // Two logins of one organization with different emails name nobody.
        login(
            &accounts.join("claude-4"),
            "org-work",
            "Work@cmux.dev's Organization",
            "other@cmux.dev",
        );
        assert_eq!(email_for_org("org-work", &local_identities(&home)), None);
    }

    /// A team's token could be any member's: the one member signed in on this Mac is not named.
    #[test]
    fn a_team_organizations_token_names_nobody() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        login(&home.join(".cmux/accounts/claude-2"), "org-team", "Example Team", "me@cmux.dev");
        assert_eq!(email_for_org("org-team", &local_identities(&home)), None);
    }

    /// The organization is kept for the token it was read for: a replaced token is asked again,
    /// and a removed route's entry is dropped.
    #[test]
    fn a_kept_organization_is_for_the_secret_it_was_read_for() {
        let root = tempfile::tempdir().unwrap();
        let state = root.path().join("state");
        let routes_dir = root.path().join("routes");
        std::fs::create_dir_all(&state).unwrap();
        std::fs::create_dir_all(&routes_dir).unwrap();
        let state = state.as_path();
        let route = token_route(&routes_dir, "keychain:cmux-model-key/claude-token-1");
        let secret = digest(&route.file).unwrap();
        assert_eq!(org_of(state, &route), None);
        assert_eq!(unread(Some(&routes_dir), state).len(), 1);
        assert!(keep(state, &route.id, &secret, "org-work"));
        assert_eq!(org_of(state, &route).as_deref(), Some("org-work"));
        assert_eq!(unread(Some(&routes_dir), state), vec![]);
        // The same route with another token: its organization is not the kept one.
        let mut replaced = route.clone();
        replaced.file.secret = Some("keychain:cmux-model-key/claude-token-2".into());
        assert_eq!(org_of(state, &replaced), None);
        // Only a setup token that goes to Anthropic takes an email from it.
        let mut elsewhere = route.clone();
        elsewhere.file.anthropic_base_url = Some("https://proxy.example".into());
        assert_eq!(email(state, &elsewhere), None);
        // The file holds the digest, never the reference.
        let text = std::fs::read_to_string(state.join(FILE)).unwrap();
        assert!(!text.contains("claude-token-1"), "{text}");
        // An entry for a route that is gone is dropped by the next read.
        assert!(keep(state, "claude-token-gone", &secret, "org-old"));
        assert_eq!(unread(Some(&routes_dir), state), vec![]);
        assert_eq!(read(state).keys().collect::<Vec<_>>(), vec![&route.id]);
    }

    /// A read that got no answer is tried again after a wait; one that got an answer is not.
    #[test]
    fn a_read_with_no_answer_is_tried_again_later() {
        let now = Instant::now();
        assert!(starts("digest-of-a-test-token", now));
        assert!(!starts("digest-of-a-test-token", now + RETRY / 2));
        assert!(starts("digest-of-a-test-token", now + RETRY));
        answered("digest-of-a-test-token");
        assert!(!starts("digest-of-a-test-token", now + RETRY * 3));
    }
}
