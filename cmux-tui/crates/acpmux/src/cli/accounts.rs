//! `acpmux accounts` / `cmux agent accounts`: unified read-only view of all configured
//! provider accounts across Claude, Codex/ChatGPT, and Antigravity/Gemini, with route IDs,
//! emails/labels, active/default status, live chat counts, and optional 5h + weekly usage.
//!
//! 100% manual / read-only: never modifies routes or switches accounts.

use std::collections::{BTreeMap, HashSet};
use std::future::Future;
use std::pin::Pin;

use anyhow::{Result, bail};
use clap::Args;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::client::Client;
use crate::output::print_json;
use crate::routes;
use crate::rpc::method;

/// Arguments for `acpmux accounts` / `cmux agent accounts`.
#[derive(Args, Debug, Clone, Default, PartialEq, Eq)]
pub struct AccountsArgs {
    /// Filter accounts by harness family (`claude`, `codex`, `antigravity`; also accepts
    /// aliases `chatgpt`, `openai`, `gemini`, `agy`, `anthropic`).
    #[arg(long, value_name = "FAMILY")]
    pub family: Option<String>,
    /// Include cached/current 5h + weekly usage % and reset times for each signed-in account.
    #[arg(long)]
    pub usage: bool,
    /// With `--usage`: return cached/kept usage numbers only without triggering live probes.
    #[arg(long, requires = "usage")]
    pub cached: bool,
    /// Inspect accounts for a specific session (supports peer / Cloud V3 chats via `HOST/SESSION`).
    #[arg(long, value_name = "SESSION")]
    pub session: Option<String>,
    /// Inspect accounts and usage on a connected peer / Cloud V3 machine (read-only).
    #[arg(long, value_name = "PEER")]
    pub peer: Option<String>,
}

/// One normalized usage window (e.g. 5-hour session or 7-day weekly quota).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageWindowSummary {
    pub id: String,
    pub used_percent: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window_mins: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_in: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
}

/// Usage summary attached to an account when `--usage` is requested.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountUsageSummary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_5h: Option<UsageWindowSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub weekly: Option<UsageWindowSummary>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub windows: Vec<UsageWindowSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<i64>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stale: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub kept: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skipped: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// One normalized account / route row returned by `accounts`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountEntry {
    pub route_id: String,
    pub family: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    pub signed_in: bool,
    pub enabled: bool,
    pub builtin: bool,
    pub default: bool,
    pub active: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_home: Option<String>,
    pub live_chats: u64,
    pub quota_blocked_chats: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<AccountUsageSummary>,
}

/// Canonical family name from user input (`chatgpt` -> `codex`, `gemini` -> `antigravity`, etc.).
pub fn normalize_family(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "chatgpt" | "openai" => "codex".to_owned(),
        "gemini" | "agy" => "antigravity".to_owned(),
        "anthropic" => "claude".to_owned(),
        other => other.to_owned(),
    }
}

/// Built-in CLI login route id for an agent family.
pub fn builtin_route_id(family: &str) -> Option<&'static str> {
    match family {
        "claude" => Some(routes::CLAUDE_LOGIN_ROUTE_ID),
        "codex" => Some(routes::CODEX_LOGIN_ROUTE_ID),
        "antigravity" => Some(routes::ANTIGRAVITY_LOGIN_ROUTE_ID),
        _ => None,
    }
}

/// Default human label for a built-in family login when the daemon omits one.
fn builtin_label(family: &str) -> &'static str {
    match family {
        "claude" => "Claude Code login",
        "codex" => "Codex login",
        "antigravity" => "Antigravity",
        _ => "Built-in login",
    }
}

/// Family ordering for human output: Claude, Codex, Antigravity, then alphabetical.
fn family_rank(family: &str) -> (u8, &str) {
    let rank = match family {
        "claude" => 0,
        "codex" => 1,
        "antigravity" => 2,
        _ => 3,
    };
    (rank, family)
}

/// Whether `session` (an `_acpmux/list` or `_acpmux/info` row) is currently blocked by an
/// account usage/quota limit or disabled account error.
pub fn is_quota_blocked(session: &Value) -> bool {
    let status = session.get("status").and_then(Value::as_str).unwrap_or_default();
    if status == "closed" {
        return false;
    }
    if status == "running"
        && session.pointer("/turn/doing/answered").and_then(Value::as_bool) == Some(true)
    {
        return false;
    }
    let Some(last) = session.get("lastTurn").and_then(Value::as_object) else {
        return false;
    };
    let error_kind = last.get("errorKind").and_then(Value::as_str);
    if matches!(error_kind, Some("usage.limit" | "account.disabled")) {
        return true;
    }
    if last.get("details").and_then(|d| d.get("action")).and_then(Value::as_str)
        == Some(crate::usage_limit::SWITCH_ACCOUNT_RETRY_ACTION)
    {
        return true;
    }
    let failed = matches!(last.get("status").and_then(Value::as_str), Some("failed" | "capacity"));
    if failed
        && let Some(text) = last.get("errorText").and_then(Value::as_str)
        && crate::usage_limit::account_limit(text).is_some()
    {
        return true;
    }
    false
}

/// Infer a session row's harness family from `family` or `harness`.
pub fn session_family(session: &Value) -> String {
    if let Some(family) = non_empty(session, "family") {
        return normalize_family(family);
    }
    let harness = non_empty(session, "harness").unwrap_or_default().to_ascii_lowercase();
    if harness.contains("claude") {
        "claude".to_owned()
    } else if harness.contains("codex") || harness.contains("chatgpt") {
        "codex".to_owned()
    } else if harness.contains("antigravity") || harness.contains("gemini") || harness == "agy" {
        "antigravity".to_owned()
    } else {
        harness
    }
}

/// Resolve the active `routeId` for a live local session from `bindings` and `accounts`.
pub fn session_route_id(
    session: &Value,
    bindings: &Value,
    accounts: &[AccountEntry],
) -> Option<String> {
    let family = session_family(session);
    let session_id = non_empty(session, "sessionId").or_else(|| non_empty(session, "id"))?;
    let serves = |route_id: &str| {
        accounts
            .iter()
            .find(|a| a.route_id == route_id)
            .is_none_or(|a| family.is_empty() || a.family == family)
    };
    let bare_id = session_id.split_once('/').map_or(session_id, |(_, bare)| bare);
    for key in [session_id, bare_id] {
        if let Some(chat_route) =
            bindings.pointer(&format!("/chats/{key}")).and_then(Value::as_str)
            && !chat_route.is_empty()
        {
            return Some(chat_route.to_owned());
        }
    }
    let workspace_id = session
        .pointer("/sessionEnv/CMUX_WORKSPACE_ID")
        .and_then(Value::as_str)
        .or_else(|| non_empty(session, "workspaceId"));
    if let Some(ws) = workspace_id
        && let Some(ws_route) =
            bindings.pointer(&format!("/workspaces/{ws}")).and_then(Value::as_str)
        && !ws_route.is_empty()
        && serves(ws_route)
    {
        return Some(ws_route.to_owned());
    }
    if !family.is_empty()
        && let Some(fam_route) =
            bindings.pointer(&format!("/families/{family}")).and_then(Value::as_str)
        && !fam_route.is_empty()
    {
        return Some(fam_route.to_owned());
    }
    if let Some(global_route) = bindings.get("global").and_then(Value::as_str)
        && !global_route.is_empty()
        && serves(global_route)
    {
        return Some(global_route.to_owned());
    }
    accounts
        .iter()
        .find(|a| a.family == family && a.default)
        .map(|a| a.route_id.clone())
        .or_else(|| builtin_route_id(&family).map(str::to_owned))
}

/// Merge `_acpmux/accounts`, `_acpmux/route/list`, and `_acpmux/list` into normalized account rows.
pub fn collect_local_accounts(
    accounts_reply: &Value,
    routes_reply: &Value,
    sessions_reply: &Value,
    family_filter: Option<&str>,
) -> Vec<AccountEntry> {
    collect_accounts_for_host(accounts_reply, routes_reply, sessions_reply, None, family_filter)
}

/// Merge `_acpmux/accounts`, optional `_acpmux/route/list`, and `_acpmux/list` into normalized
/// account rows for either the local host (`peer_name == None`) or a connected peer (`Some(peer)`).
pub fn collect_accounts_for_host(
    accounts_reply: &Value,
    routes_reply: &Value,
    sessions_reply: &Value,
    peer_name: Option<&str>,
    family_filter: Option<&str>,
) -> Vec<AccountEntry> {
    let filter = family_filter.map(normalize_family);
    let include_github = filter.as_deref() == Some("github");
    let active_for_session =
        routes_reply.pointer("/active/routeId").and_then(Value::as_str).filter(|s| !s.is_empty());
    let bindings = routes_reply.get("bindings").unwrap_or(&Value::Null);

    let mut entries = Vec::new();
    let mut seen = HashSet::new();

    for raw in accounts_reply.get("accounts").and_then(Value::as_array).into_iter().flatten() {
        let Some(id) = non_empty(raw, "id") else { continue };
        let family = non_empty(raw, "family").map(normalize_family).unwrap_or_default();
        if family == "github" && !include_github {
            continue;
        }
        if let Some(want) = &filter
            && &family != want
        {
            continue;
        }
        let default = raw.get("default").and_then(Value::as_bool).unwrap_or(false);
        let active = active_for_session.map_or(default, |act| act == id);
        if seen.insert(id.to_owned()) {
            entries.push(AccountEntry {
                route_id: id.to_owned(),
                family,
                label: non_empty(raw, "name").unwrap_or(id).to_owned(),
                email: non_empty(raw, "email").map(str::to_owned),
                plan: non_empty(raw, "plan").map(str::to_owned),
                signed_in: raw.get("signedIn").and_then(Value::as_bool).unwrap_or(false),
                enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(true),
                builtin: raw.get("builtin").and_then(Value::as_bool).unwrap_or(false),
                default,
                active,
                account_home: non_empty(raw, "home").map(str::to_owned),
                live_chats: 0,
                quota_blocked_chats: 0,
                usage: None,
            });
        }
    }

    // Include any configured route from `_acpmux/route/list` not already covered by `_acpmux/accounts`
    // (for example ChatGPT Plan / Claude Token / custom routes).
    for raw in routes_reply.get("routes").and_then(Value::as_array).into_iter().flatten() {
        let Some(id) = non_empty(raw, "id") else { continue };
        if seen.contains(id) {
            continue;
        }
        if raw.get("serves").and_then(Value::as_bool) == Some(false) {
            continue;
        }
        let families: Vec<String> = raw
            .get("families")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(normalize_family)
            .collect();
        let family = if let Some(want) = &filter {
            if !families.iter().any(|f| f == want) {
                continue;
            }
            want.clone()
        } else if let Some(first) = families.first() {
            first.clone()
        } else {
            continue;
        };
        if family == "github" && !include_github {
            continue;
        }
        let default = is_default_in_bindings(bindings, &family, id, false);
        let active = active_for_session.map_or(default, |act| act == id);
        seen.insert(id.to_owned());
        entries.push(AccountEntry {
            route_id: id.to_owned(),
            family,
            label: non_empty(raw, "name").unwrap_or(id).to_owned(),
            email: non_empty(raw, "email").map(str::to_owned),
            plan: non_empty(raw, "plan").map(str::to_owned),
            signed_in: raw.get("signedIn").and_then(Value::as_bool).unwrap_or(true),
            enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(true),
            builtin: false,
            default,
            active,
            account_home: non_empty(raw, "accountHome").map(str::to_owned),
            live_chats: 0,
            quota_blocked_chats: 0,
            usage: None,
        });
    }

    // Count live chats (and quota-blocked chats) per local account.
    let mut live_counts: BTreeMap<String, (u64, u64)> = BTreeMap::new();
    for session in sessions_reply.get("sessions").and_then(Value::as_array).into_iter().flatten() {
        let status = session.get("status").and_then(Value::as_str).unwrap_or_default();
        if status == "closed" {
            continue;
        }
        if session.get("ephemeral").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let session_peer = non_empty(session, "peer").or_else(|| non_empty(session, "host"));
        if session_peer != peer_name {
            continue;
        }
        if let Some(route_id) = session_route_id(session, bindings, &entries) {
            let counts = live_counts.entry(route_id).or_insert((0, 0));
            counts.0 += 1;
            if is_quota_blocked(session) {
                counts.1 += 1;
            }
        }
    }
    for entry in &mut entries {
        if let Some((live, blocked)) = live_counts.get(&entry.route_id) {
            entry.live_chats = *live;
            entry.quota_blocked_chats = *blocked;
        }
    }

    sort_accounts(&mut entries);
    entries
}

/// Build normalized account rows from a peer/Cloud V3 `_acpmux/route/list {"sessionId": ...}` reply.
pub fn collect_peer_accounts(
    routes_reply: &Value,
    sessions_reply: &Value,
    peer_name: &str,
    family_filter: Option<&str>,
) -> Vec<AccountEntry> {
    let filter = family_filter.map(normalize_family);
    let session_family = non_empty(routes_reply, "family").map(normalize_family);
    let active_id =
        routes_reply.pointer("/active/routeId").and_then(Value::as_str).filter(|s| !s.is_empty());
    let bindings = routes_reply.get("bindings").unwrap_or(&Value::Null);

    let mut entries = Vec::new();
    let mut seen = HashSet::new();

    if let Some(builtins) = routes_reply.get("builtins").and_then(Value::as_object) {
        for (raw_fam, info) in builtins {
            let family = normalize_family(raw_fam);
            if let Some(want) = &filter
                && &family != want
            {
                continue;
            }
            if let Some(sfam) = &session_family
                && filter.is_none()
                && &family != sfam
            {
                continue;
            }
            let Some(id) = builtin_route_id(&family) else { continue };
            let enabled = info.get("enabled").and_then(Value::as_bool).unwrap_or(true);
            let default = is_default_in_bindings(bindings, &family, id, true);
            let active = active_id.map_or(default, |act| act == id);
            seen.insert(id.to_owned());
            entries.push(AccountEntry {
                route_id: id.to_owned(),
                family: family.clone(),
                label: builtin_label(&family).to_owned(),
                email: non_empty(info, "email").map(str::to_owned),
                plan: non_empty(info, "plan").map(str::to_owned),
                signed_in: info.get("signedIn").and_then(Value::as_bool).unwrap_or(false),
                enabled,
                builtin: true,
                default,
                active,
                account_home: None,
                live_chats: 0,
                quota_blocked_chats: 0,
                usage: None,
            });
        }
    }

    if let Some(sfam) = &session_family
        && sfam == "antigravity"
        && filter.as_deref().is_none_or(|w| w == "antigravity")
        && !seen.contains(routes::ANTIGRAVITY_LOGIN_ROUTE_ID)
    {
        let id = routes::ANTIGRAVITY_LOGIN_ROUTE_ID;
        let default = is_default_in_bindings(bindings, "antigravity", id, true);
        let active = active_id.is_none_or(|act| act == id);
        seen.insert(id.to_owned());
        entries.push(AccountEntry {
            route_id: id.to_owned(),
            family: "antigravity".to_owned(),
            label: builtin_label("antigravity").to_owned(),
            email: None,
            plan: None,
            signed_in: true,
            enabled: true,
            builtin: true,
            default,
            active,
            account_home: None,
            live_chats: 0,
            quota_blocked_chats: 0,
            usage: None,
        });
    }

    for raw in routes_reply.get("routes").and_then(Value::as_array).into_iter().flatten() {
        let Some(id) = non_empty(raw, "id") else { continue };
        if seen.contains(id) {
            continue;
        }
        if raw.get("serves").and_then(Value::as_bool) == Some(false) {
            continue;
        }
        let families: Vec<String> = raw
            .get("families")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(normalize_family)
            .collect();
        let family = if let Some(want) = &filter {
            if !families.iter().any(|f| f == want) {
                continue;
            }
            want.clone()
        } else if let Some(sfam) = &session_family {
            if !families.iter().any(|f| f == sfam) {
                continue;
            }
            sfam.clone()
        } else if let Some(first) = families.first() {
            first.clone()
        } else {
            continue;
        };
        let default = is_default_in_bindings(bindings, &family, id, false);
        let active = active_id.map_or(default, |act| act == id);
        seen.insert(id.to_owned());
        entries.push(AccountEntry {
            route_id: id.to_owned(),
            family,
            label: non_empty(raw, "name").unwrap_or(id).to_owned(),
            email: non_empty(raw, "email").map(str::to_owned),
            plan: non_empty(raw, "plan").map(str::to_owned),
            signed_in: raw.get("signedIn").and_then(Value::as_bool).unwrap_or(true),
            enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(true),
            builtin: false,
            default,
            active,
            account_home: non_empty(raw, "accountHome").map(str::to_owned),
            live_chats: 0,
            quota_blocked_chats: 0,
            usage: None,
        });
    }

    let mut live_counts: BTreeMap<String, (u64, u64)> = BTreeMap::new();
    for session in sessions_reply.get("sessions").and_then(Value::as_array).into_iter().flatten() {
        let status = session.get("status").and_then(Value::as_str).unwrap_or_default();
        if status == "closed" {
            continue;
        }
        let session_peer = non_empty(session, "peer").or_else(|| non_empty(session, "host"));
        if session_peer != Some(peer_name) {
            continue;
        }
        if let Some(route_id) = session_route_id(session, bindings, &entries) {
            let counts = live_counts.entry(route_id).or_insert((0, 0));
            counts.0 += 1;
            if is_quota_blocked(session) {
                counts.1 += 1;
            }
        }
    }
    for entry in &mut entries {
        if let Some((live, blocked)) = live_counts.get(&entry.route_id) {
            entry.live_chats = *live;
            entry.quota_blocked_chats = *blocked;
        }
    }

    sort_accounts(&mut entries);
    entries
}

/// Resolve an account selector (`routeId`, email, or label) cleanly and unambiguously.
///
/// Precedence:
/// 1. Exact `routeId`
/// 2. Case-insensitive `routeId`
/// 3. Case-insensitive `email`
/// 4. Case-insensitive `label`
///
/// When `family_hint` is provided, an exact `routeId` belonging to another family returns a
/// clear cross-family error, while email/label matches are narrowed to `family_hint` so a user
/// signed in with the same email on Claude, Codex, and Antigravity can switch by email alone.
pub fn resolve_account<'a>(
    accounts: &'a [AccountEntry],
    query: &str,
    family_hint: Option<&str>,
) -> Result<&'a AccountEntry> {
    let query = query.trim();
    if query.is_empty() {
        bail!("account selector cannot be empty");
    }
    let hint = family_hint.map(normalize_family);

    if let Some(want_family) = &hint
        && let Some(exact) = accounts.iter().find(|a| a.route_id == query)
        && &exact.family != want_family
    {
        bail!("account {:?} serves {}, not {}", exact.route_id, exact.family, want_family);
    }

    let pool: Vec<&AccountEntry> = match &hint {
        Some(want_family) => accounts.iter().filter(|a| &a.family == want_family).collect(),
        None => accounts.iter().collect(),
    };

    let tier1: Vec<&AccountEntry> = pool.iter().copied().filter(|a| a.route_id == query).collect();
    if let Some(found) = settle_tier(query, &tier1)? {
        return Ok(found);
    }
    let tier2: Vec<&AccountEntry> =
        pool.iter().copied().filter(|a| a.route_id.eq_ignore_ascii_case(query)).collect();
    if let Some(found) = settle_tier(query, &tier2)? {
        return Ok(found);
    }
    let tier3: Vec<&AccountEntry> = pool
        .iter()
        .copied()
        .filter(|a| a.email.as_deref().is_some_and(|e| e.eq_ignore_ascii_case(query)))
        .collect();
    if let Some(found) = settle_tier(query, &tier3)? {
        return Ok(found);
    }
    let tier4: Vec<&AccountEntry> =
        pool.iter().copied().filter(|a| a.label.eq_ignore_ascii_case(query)).collect();
    if let Some(found) = settle_tier(query, &tier4)? {
        return Ok(found);
    }

    let available = pool.iter().copied().map(describe_candidate).collect::<Vec<_>>().join(", ");
    if available.is_empty() {
        if let Some(want_family) = hint {
            bail!("no configured {want_family} accounts match {query:?}");
        }
        bail!("no configured accounts match {query:?}");
    }
    if let Some(want_family) = hint {
        bail!("no {want_family} account matches {query:?} (available: {available})");
    }
    bail!("no account matches {query:?} (available: {available})")
}

fn settle_tier<'a>(query: &str, matches: &[&'a AccountEntry]) -> Result<Option<&'a AccountEntry>> {
    match matches {
        [] => Ok(None),
        [one] => Ok(Some(*one)),
        many => {
            let list = many.iter().map(|a| describe_candidate(a)).collect::<Vec<_>>().join(", ");
            bail!("ambiguous account {query:?}: matches {list}; pass the exact routeId")
        }
    }
}

fn describe_candidate(a: &AccountEntry) -> String {
    match &a.email {
        Some(email) => format!("{} ({}, {})", a.route_id, a.family, email),
        None => format!("{} ({}, {})", a.route_id, a.family, a.label),
    }
}

/// Summarize one `_acpmux/account/usage` reply into 5h, weekly, and full window structs.
pub fn summarize_usage(reply: &Value, now_secs: i64) -> AccountUsageSummary {
    let mut windows = Vec::new();
    let mut session_5h = None;
    let mut weekly = None;

    for raw in reply.pointer("/usageLimits/windows").and_then(Value::as_array).into_iter().flatten()
    {
        let Some(id) = non_empty(raw, "id") else { continue };
        let Some(used_percent) = raw.get("usedPercent").and_then(Value::as_f64) else {
            continue;
        };
        let window_mins = raw.get("windowMins").and_then(Value::as_u64);
        let resets_at = raw.get("resetsAt").and_then(Value::as_i64);
        let resets_in = resets_at.map(|at| format_reset_in(at, now_secs));
        let group = non_empty(raw, "group").map(str::to_owned);
        let summary = UsageWindowSummary {
            id: id.to_owned(),
            used_percent,
            window_mins,
            resets_at,
            resets_in,
            group: group.clone(),
        };
        if group.is_none() && (id == "session" || window_mins == Some(300)) && session_5h.is_none()
        {
            session_5h = Some(summary.clone());
        } else if group.is_none()
            && (id == "weekly" || window_mins == Some(10080))
            && weekly.is_none()
        {
            weekly = Some(summary.clone());
        }
        windows.push(summary);
    }

    AccountUsageSummary {
        session_5h,
        weekly,
        windows,
        updated_at: reply.get("updatedAt").and_then(Value::as_i64),
        stale: reply.get("stale").and_then(Value::as_bool).unwrap_or(false),
        kept: reply.get("kept").and_then(Value::as_bool).unwrap_or(false),
        skipped: non_empty(reply, "skipped").map(str::to_owned),
        error: non_empty(reply, "error").map(str::to_owned),
    }
}

/// Human-friendly relative duration until `resets_at` (unix seconds).
pub fn format_reset_in(resets_at: i64, now_secs: i64) -> String {
    let delta = resets_at - now_secs;
    if delta <= 0 {
        return "now".to_owned();
    }
    let mins = delta / 60;
    let hours = mins / 60;
    let days = hours / 24;
    if days > 0 {
        let rem_h = hours % 24;
        if rem_h > 0 { format!("{days}d{rem_h}h") } else { format!("{days}d") }
    } else if hours > 0 {
        let rem_m = mins % 60;
        if rem_m > 0 { format!("{hours}h{rem_m}m") } else { format!("{hours}h") }
    } else {
        let mins = mins.max(1);
        format!("{mins}m")
    }
}

/// Render human-readable table lines for `accounts`.
pub fn format_table(accounts: &[AccountEntry], show_usage: bool) -> Vec<String> {
    if accounts.is_empty() {
        return vec!["No matching accounts configured.".to_owned()];
    }
    let mut lines = Vec::with_capacity(accounts.len() + 1);
    if show_usage {
        lines.push(format!(
            "{:<24} {:<11} {:<30} {:<14} {:<12} {:<16} {}",
            "ROUTE_ID", "FAMILY", "ACCOUNT", "STATUS", "CHATS", "5H", "WEEKLY"
        ));
    } else {
        lines.push(format!(
            "{:<24} {:<11} {:<30} {:<14} {}",
            "ROUTE_ID", "FAMILY", "ACCOUNT", "STATUS", "CHATS"
        ));
    }
    for a in accounts {
        let account_col = match &a.email {
            Some(email) if !email.eq_ignore_ascii_case(&a.label) && !a.builtin => {
                format!("{} <{}>", a.label, email)
            }
            Some(email) => email.clone(),
            None => a.label.clone(),
        };
        let mut status_parts = Vec::new();
        if a.active && !a.default {
            status_parts.push("active");
        } else if a.default {
            status_parts.push("default");
        }
        if !a.enabled {
            status_parts.push("disabled");
        } else if !a.signed_in {
            status_parts.push("signed-out");
        } else if status_parts.is_empty() {
            status_parts.push("ready");
        }
        let status_col = status_parts.join(",");
        let chats_col = if a.quota_blocked_chats > 0 {
            format!("{} ({} blocked)", a.live_chats, a.quota_blocked_chats)
        } else {
            a.live_chats.to_string()
        };
        if show_usage {
            let (h5, wk) = format_usage_cols(a.usage.as_ref());
            lines.push(format!(
                "{:<24} {:<11} {:<30} {:<14} {:<12} {:<16} {}",
                a.route_id, a.family, account_col, status_col, chats_col, h5, wk
            ));
        } else {
            lines.push(format!(
                "{:<24} {:<11} {:<30} {:<14} {}",
                a.route_id, a.family, account_col, status_col, chats_col
            ));
        }
    }
    lines
}

/// Render human-readable table lines for `accounts`, with an optional peer header.
pub fn format_table_for_peer(
    accounts: &[AccountEntry],
    show_usage: bool,
    peer: Option<&str>,
) -> Vec<String> {
    let Some(peer) = peer.map(str::trim).filter(|p| !p.is_empty()) else {
        return format_table(accounts, show_usage);
    };
    if accounts.is_empty() {
        return vec![format!("No matching accounts configured on {peer}.")];
    }
    let mut lines = Vec::with_capacity(accounts.len() + 2);
    lines.push(format!("Accounts on {peer}:"));
    lines.extend(format_table(accounts, show_usage));
    lines
}

fn format_usage_cols(usage: Option<&AccountUsageSummary>) -> (String, String) {
    let Some(u) = usage else {
        return ("-".to_owned(), "-".to_owned());
    };
    if let Some(skipped) = &u.skipped {
        return (format!("({skipped})"), "-".to_owned());
    }
    if u.session_5h.is_none() && u.weekly.is_none() {
        if let Some(err) = &u.error {
            let short = err.chars().take(24).collect::<String>();
            return (format!("err:{short}"), "-".to_owned());
        }
        return ("-".to_owned(), "-".to_owned());
    }
    let stale_tag = if u.stale { "*" } else { "" };
    let fmt_win = |w: Option<&UsageWindowSummary>| match w {
        Some(w) => {
            let pct = w.used_percent.round() as i64;
            match &w.resets_in {
                Some(r) => format!("{pct}%{stale_tag} ({r})"),
                None => format!("{pct}%{stale_tag}"),
            }
        }
        None => "-".to_owned(),
    };
    (fmt_win(u.session_5h.as_ref()), fmt_win(u.weekly.as_ref()))
}

fn is_default_in_bindings(bindings: &Value, family: &str, id: &str, is_builtin: bool) -> bool {
    if let Some(bound) = bindings.pointer(&format!("/families/{family}")).and_then(Value::as_str)
        && !bound.is_empty()
    {
        return bound == id;
    }
    if let Some(global) = bindings.get("global").and_then(Value::as_str)
        && !global.is_empty()
    {
        return global == id;
    }
    is_builtin
}

fn sort_accounts(entries: &mut [AccountEntry]) {
    entries.sort_by(|a, b| {
        family_rank(&a.family)
            .cmp(&family_rank(&b.family))
            .then_with(|| b.active.cmp(&a.active))
            .then_with(|| b.default.cmp(&a.default))
            .then_with(|| b.builtin.cmp(&a.builtin))
            .then_with(|| a.route_id.cmp(&b.route_id))
    });
}

fn non_empty<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
}

fn now_unix_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

/// Abstract daemon transport so `accounts` execution (including `--peer` and `--usage`) is
/// unit-tested hermetically.
pub trait AccountsTransport {
    fn request<'a>(
        &'a self,
        method: &'a str,
        params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>>;
    fn list_sessions<'a>(&'a self) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>>;
    fn resolve_id<'a>(&'a self, key: &'a str)
        -> Pin<Box<dyn Future<Output = Result<String>> + 'a>>;
}

struct DaemonAccountsTransport<'c> {
    client: &'c Client,
}

impl AccountsTransport for DaemonAccountsTransport<'_> {
    fn request<'a>(
        &'a self,
        method: &'a str,
        params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>> {
        Box::pin(async move { self.client.request(method, params).await })
    }

    fn list_sessions<'a>(&'a self) -> Pin<Box<dyn Future<Output = Result<Value>> + 'a>> {
        Box::pin(async move {
            self.client.whole_list(method::MUX_SESSIONS, json!({"excludeStatus": ["closed"]})).await
        })
    }

    fn resolve_id<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String>> + 'a>> {
        Box::pin(async move { crate::cli::run::resolve_id(self.client, key).await })
    }
}

/// Execute `accounts` against an injected transport and return the structured JSON payload.
pub async fn execute_with_transport(
    transport: &dyn AccountsTransport,
    args: &AccountsArgs,
) -> Result<Value> {
    let explicit_peer = match &args.peer {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                bail!("--peer must be a non-empty peer name");
            }
            Some(trimmed.to_owned())
        }
        None => None,
    };
    let family_filter = args.family.as_deref().map(normalize_family);
    let sessions_reply =
        transport.list_sessions().await.unwrap_or_else(|_| json!({"sessions": []}));

    let mut resolved_session: Option<String> = None;
    let mut peer_name: Option<String> = None;

    let mut accounts = if let Some(session_key) = &args.session {
        let lookup_key = match &explicit_peer {
            Some(peer) if !session_key.contains('/') => format!("{peer}/{session_key}"),
            _ => session_key.clone(),
        };
        let sid = transport.resolve_id(&lookup_key).await?;
        let session_peer = sid.split_once('/').map(|(p, _)| p.to_owned());
        if let Some(want_peer) = &explicit_peer
            && session_peer.as_deref() != Some(want_peer.as_str())
        {
            match session_peer {
                Some(other) => bail!("session {sid:?} is on peer {other:?}, not {want_peer:?}"),
                None => bail!("session {sid:?} is local, not on peer {want_peer:?}"),
            }
        }
        resolved_session = Some(sid.clone());
        let routes_reply =
            transport.request(method::MUX_ROUTE_LIST, json!({"sessionId": sid})).await?;
        if let Some(peer) = session_peer {
            peer_name = Some(peer.clone());
            collect_peer_accounts(&routes_reply, &sessions_reply, &peer, family_filter.as_deref())
        } else {
            let acct_params = match &family_filter {
                Some(f) => json!({"family": f}),
                None => json!({}),
            };
            let accounts_reply = transport.request(method::MUX_ACCOUNTS, acct_params).await?;
            collect_local_accounts(
                &accounts_reply,
                &routes_reply,
                &sessions_reply,
                family_filter.as_deref(),
            )
        }
    } else if let Some(peer) = explicit_peer {
        peer_name = Some(peer.clone());
        let mut acct_params = json!({"peer": peer});
        if let Some(f) = &family_filter {
            acct_params["family"] = json!(f);
        }
        let accounts_reply = transport.request(method::MUX_ACCOUNTS, acct_params).await?;
        collect_accounts_for_host(
            &accounts_reply,
            &Value::Null,
            &sessions_reply,
            Some(&peer),
            family_filter.as_deref(),
        )
    } else {
        let acct_params = match &family_filter {
            Some(f) => json!({"family": f}),
            None => json!({}),
        };
        let (accounts_reply, routes_reply) = tokio::try_join!(
            transport.request(method::MUX_ACCOUNTS, acct_params),
            transport.request(method::MUX_ROUTE_LIST, json!({})),
        )?;
        collect_local_accounts(
            &accounts_reply,
            &routes_reply,
            &sessions_reply,
            family_filter.as_deref(),
        )
    };

    if args.usage {
        let now = now_unix_secs();
        let kept_only = args.cached;
        let peer_for_usage = peer_name.clone();
        let futs = accounts.iter().map(|entry| {
            let id = entry.route_id.clone();
            let peer_arg = peer_for_usage.clone();
            let eligible = entry.signed_in
                && matches!(entry.family.as_str(), "claude" | "codex" | "antigravity");
            async move {
                if !eligible {
                    return None;
                }
                let mut params = json!({"id": id});
                if let Some(peer) = peer_arg {
                    params["peer"] = json!(peer);
                }
                if kept_only {
                    params["keptOnly"] = json!(true);
                }
                match transport.request(method::MUX_ACCOUNT_USAGE, params).await {
                    Ok(reply) => Some(summarize_usage(&reply, now)),
                    Err(err) => Some(AccountUsageSummary {
                        error: Some(err.to_string()),
                        ..AccountUsageSummary::default()
                    }),
                }
            }
        });
        let usages = futures_util::future::join_all(futs).await;
        for (entry, usage) in accounts.iter_mut().zip(usages) {
            entry.usage = usage;
        }
    }

    Ok(json!({
        "accounts": accounts,
        "family": family_filter,
        "session": resolved_session,
        "peer": peer_name,
    }))
}

/// Execute `accounts` against a connected daemon client and return the structured JSON payload.
pub async fn execute(client: &Client, args: &AccountsArgs) -> Result<Value> {
    let transport = DaemonAccountsTransport { client };
    execute_with_transport(&transport, args).await
}

/// CLI entrypoint for `acpmux accounts` / `cmux agent accounts`.
pub async fn run(args: AccountsArgs, json_out: bool) -> Result<()> {
    let client = crate::daemon::connect(true).await?;
    let payload = execute(&client, &args).await?;
    if json_out {
        print_json(&payload);
        return Ok(());
    }
    let accounts: Vec<AccountEntry> =
        serde_json::from_value(payload["accounts"].clone()).unwrap_or_default();
    let peer = payload.get("peer").and_then(Value::as_str);
    for line in format_table_for_peer(&accounts, args.usage, peer) {
        println!("{line}");
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "accounts_tests.rs"]
mod tests;
