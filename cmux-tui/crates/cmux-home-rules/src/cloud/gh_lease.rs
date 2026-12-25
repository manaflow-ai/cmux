//! `GitHubAppLease`'s rules: which backend team a sign-in lends the GitHub App token for, what an
//! install token claims, when the lease renews or retries, and how the lease's sequence moves.
//! Swift keeps the queue, the timer, the token fetches and the `_acpmux/github_app_lease` call.

use super::lease;
use crate::mapping::{cloud::worker_user_id, sha256};
use crate::ops::Cost::{Constant, Derived};
use crate::ops::{Op, op};
use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// `GitHubAppLease.renewMargin`: renew this long before the token expires.
pub const RENEW_MARGIN_SECS: f64 = 90.0;
/// `GitHubAppLease.resend`: renew at least this often.
pub const RESEND_SECS: f64 = 300.0;
/// `GitHubAppLease.retryDelays`: the waits after each failure in a row; the last repeats.
pub const RETRY_DELAYS_SECS: [u64; 4] = [5, 15, 60, 300];

fn hex20(text: &str) -> String {
    let hex = sha256::hex(text.as_bytes());
    hex.get(..20).unwrap_or(&hex).to_string()
}

/// `GitHubAppLease.backendTeam`: a Stack team's id hashed as the Worker does (case kept), else the
/// user's personal team, which a managed sign-in has none of. Signed out: none.
pub fn backend_team(
    stack_project_id: &str,
    user_id: Option<&str>,
    stack_team_id: Option<&str>,
    managed: bool,
) -> Option<String> {
    let user_id = user_id?;
    if let Some(team) = stack_team_id {
        return Some(format!("team_{}", hex20(&format!("stack-team:{stack_project_id}:{team}"))));
    }
    if managed {
        return None;
    }
    let user = worker_user_id(stack_project_id, user_id);
    Some(format!("team_{}", hex20(&format!("personal:{user}"))))
}

/// The `sub` and `team` claims of a token as `GitHubAppLease.claims(ofToken:)` reads them.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Claims {
    pub user: Option<String>,
    pub team: Option<String>,
}

/// `claims(ofToken:)`: three non-empty dot parts whose middle is a JSON object; a string `sub` and
/// `team` (an empty one stays empty, unlike `lease::team`).
pub fn claims(token: &str) -> Claims {
    let parts: Vec<&str> = token.split('.').filter(|part| !part.is_empty()).collect();
    let [_, payload, _] = parts.as_slice() else {
        return Claims::default();
    };
    let Some(map) = lease::claims(&format!("x.{payload}.x")) else {
        return Claims::default();
    };
    let string = |key: &str| map.get(key).and_then(Value::as_str).map(str::to_string);
    Claims { user: string("sub"), team: string("team") }
}

/// The install's own token serves `team` when it claims that team; else one is minted for it.
pub fn own_token_serves(own_token: &str, team: &str) -> bool {
    claims(own_token).team.as_deref() == Some(team)
}

/// A fetched token is lent only when it is of this user and team.
pub fn token_fits(token: &str, user: &str, team: &str) -> bool {
    let claims = claims(token);
    claims.user.as_deref() == Some(user) && claims.team.as_deref() == Some(team)
}

/// `GitHubAppLease.Account.changed`: the first account seen is a change (signed out too); after
/// that only a different user or team is.
pub fn account_changed(last: Option<&Claims>, user: Option<&str>, team: Option<&str>) -> bool {
    !matches!(last, Some(last) if last.user.as_deref() == user && last.team.as_deref() == team)
}

/// The lease's `exp` in Unix milliseconds, else the fallback lifetime from now.
pub fn expires_at_ms(token: &str, now_ms: f64) -> u64 {
    lease::expiry(token, now_ms).unwrap_or_else(|| lease::fallback_expiry(now_ms))
}

/// Seconds until the next renewal: the margin before expiry, at most `RESEND_SECS`, at least 10.
pub fn renew_wait_secs(expires_at_ms: u64, now_ms: f64) -> f64 {
    let remaining = expires_at_ms as f64 / 1000.0 - now_ms / 1000.0;
    10f64.max(RESEND_SECS.min(remaining - RENEW_MARGIN_SECS))
}

/// The wait after `failures` failures in a row.
pub fn retry_delay_secs(failures: usize) -> u64 {
    let last = RETRY_DELAYS_SECS.len() - 1;
    RETRY_DELAYS_SECS.get(failures.min(last)).copied().unwrap_or(300)
}

/// The seq an account change starts from: past the last one and at least now.
pub fn account_seq(seq: u64, now_ms: f64) -> u64 {
    (seq + 1).max(now_ms as u64)
}

/// The seq to resend with after a stale reply that held `held` (or none).
pub fn stale_seq(seq: u64, held: Option<u64>) -> u64 {
    seq.max(held.unwrap_or(seq)) + 1
}

/// How many times `take` sends before a still-stale reply counts as a failure.
pub const TAKE_TRIES: u32 = 2;

// MARK: ops

/// This module's op names (without the `cloud.` prefix).
pub const OPS: &[Op] = &[
    op("gh_lease_account_changed", Constant),
    op("gh_lease_account_seq", Constant),
    op("gh_lease_backend_team", Constant),
    op("gh_lease_claims", Constant),
    op("gh_lease_expires_at", Constant),
    op("gh_lease_own_token", Constant),
    op("gh_lease_renew_wait", Constant),
    op("gh_lease_retry_delay", Constant),
    op("gh_lease_rules", Derived),
    op("gh_lease_stale_seq", Constant),
    op("gh_lease_token_fits", Constant),
];

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct TeamRequest {
    stack_project_id: String,
    user_id: Option<String>,
    stack_team_id: Option<String>,
    managed: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct TokenRequest {
    token: String,
    user: Option<String>,
    team: Option<String>,
    now_ms: f64,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct AccountRequest {
    last: Option<Claims>,
    user: Option<String>,
    team: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct TimingRequest {
    expires_at_ms: u64,
    now_ms: f64,
    failures: usize,
    seq: u64,
    held: Option<u64>,
}

/// `gh_lease_backend_team`: the backend team a lend names (none signed out, or managed with no team).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamReply {
    pub team: Option<String>,
}

/// `gh_lease_own_token`: whether the install's own token serves the team.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServesReply {
    pub serves: bool,
}

/// `gh_lease_token_fits`: whether a fetched token is of this user and team.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FitsReply {
    pub fits: bool,
}

/// `gh_lease_expires_at`: the lease's expiry in Unix milliseconds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExpiresReply {
    pub expires_at_ms: u64,
}

/// `gh_lease_account_changed`: whether the account changed, and the account now last.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountReply {
    pub changed: bool,
    pub last: Claims,
}

/// `gh_lease_renew_wait`, `gh_lease_retry_delay`, `gh_lease_account_seq`, `gh_lease_stale_seq`:
/// each sets the fields it decides.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimingReply {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wait_secs: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failures: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let request = &if request.is_null() { json!({}) } else { request.clone() };
    match name {
        "gh_lease_backend_team" => {
            let r: TeamRequest = parse(request)?;
            let team = backend_team(
                &r.stack_project_id,
                r.user_id.as_deref(),
                r.stack_team_id.as_deref(),
                r.managed,
            );
            reply(&TeamReply { team })
        }
        "gh_lease_claims" => {
            let r: TokenRequest = parse(request)?;
            reply(&claims(&r.token))
        }
        "gh_lease_own_token" => {
            let r: TokenRequest = parse(request)?;
            let serves = r.team.as_deref().is_some_and(|team| own_token_serves(&r.token, team));
            reply(&ServesReply { serves })
        }
        "gh_lease_token_fits" => {
            let r: TokenRequest = parse(request)?;
            let fits = match (r.user.as_deref(), r.team.as_deref()) {
                (Some(user), Some(team)) => token_fits(&r.token, user, team),
                _ => false,
            };
            reply(&FitsReply { fits })
        }
        "gh_lease_expires_at" => {
            let r: TokenRequest = parse(request)?;
            reply(&ExpiresReply { expires_at_ms: expires_at_ms(&r.token, r.now_ms) })
        }
        "gh_lease_account_changed" => {
            let r: AccountRequest = parse(request)?;
            let changed = account_changed(r.last.as_ref(), r.user.as_deref(), r.team.as_deref());
            reply(&AccountReply { changed, last: Claims { user: r.user, team: r.team } })
        }
        "gh_lease_renew_wait" => {
            let r: TimingRequest = parse(request)?;
            reply(&TimingReply {
                wait_secs: Some(renew_wait_secs(r.expires_at_ms, r.now_ms)),
                ..TimingReply::default()
            })
        }
        "gh_lease_retry_delay" => {
            let r: TimingRequest = parse(request)?;
            reply(&TimingReply {
                wait_secs: Some(retry_delay_secs(r.failures) as f64),
                failures: Some(r.failures + 1),
                seq: None,
            })
        }
        "gh_lease_account_seq" => {
            let r: TimingRequest = parse(request)?;
            reply(&TimingReply {
                seq: Some(account_seq(r.seq, r.now_ms)),
                ..TimingReply::default()
            })
        }
        "gh_lease_stale_seq" => {
            let r: TimingRequest = parse(request)?;
            reply(&TimingReply { seq: Some(stale_seq(r.seq, r.held)), ..TimingReply::default() })
        }
        "gh_lease_rules" => Ok(json!({
            "renewMarginSecs": RENEW_MARGIN_SECS,
            "resendSecs": RESEND_SECS,
            "retryDelaysSecs": RETRY_DELAYS_SECS,
            "takeTries": TAKE_TRIES,
        })),
        _ => Err(OpError::Unknown),
    }
}
