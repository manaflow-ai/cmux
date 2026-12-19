//! Which listed accounts are one account (Leo, 2026-12-08: "how are we deduplicating logins").
//!
//! Settings > Models (`_acpmux/connections`, `_acpmux/accounts`) and the model picker
//! (`_acpmux/route/list`) show one row per account, however many ways it was added: a CLI login,
//! a browser sign-in and a device code for the same provider and email are one account. The rule
//! lives here; the page only groups rows by the key this module writes on each row and shows the
//! group's highest-ranked member.
//!
//! - `merge_key` / `mergeKey`: rows of one list scope (a provider family) with the same key are one
//!   account. It is the lowercased email and the account kind of the plan: one email can hold a
//!   personal account and an org one (a ChatGPT Plus and a Team workspace), and those stay apart.
//!   A row with no plan joins the first kind its email has. API keys, setup tokens, endpoints,
//!   routers and rows with no email get none: they never merge.
//! - `merge_rank` / `mergeRank`: the member that represents the group is the highest: a working
//!   sign-in first, then the active (default) one, then the richer record, the built-in login, and
//!   the bigger plan.
//! - `plan_rank` / `planRank`: the group shows its biggest signed-in plan.
//!
//! The email of a row whose source no longer reports one (a route whose login file went quiet, a
//! connection the picker lists without its email) is the one this Mac last saw signed in for that
//! id: `account-emails.json` in acpmux's state folder, written here when a list reads a signed-in
//! row with an email and cleared when it reads the row signed out. The page used to keep that map
//! in its own storage.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Mutex;

use serde_json::{Map, Value, json};

/// The remembered emails, by account or route id, in acpmux's state folder.
const EMAILS_FILE: &str = "account-emails.json";

/// One listed row, as the rule reads it.
#[derive(Clone, Debug, Default)]
pub(crate) struct Facts {
    /// Rows of different scopes (provider families) never merge.
    pub scope: String,
    pub email: Option<String>,
    /// False for credentials that are not an account: keys, setup tokens, endpoints, routers.
    pub mergeable: bool,
    pub signed_in: bool,
    pub enabled: bool,
    /// No blocking problem with the sign-in (a keychain item of another build).
    pub healthy: bool,
    /// The default (Settings) or the chat's current account (picker).
    pub active: bool,
    pub builtin: bool,
    /// Ties go to the row backed by more records.
    pub richness: u8,
    pub plan: Option<String>,
}

/// What the page reads for one row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Merge {
    pub key: Option<String>,
    pub rank: u32,
    pub plan_rank: u8,
}

pub(crate) fn normalize_email(email: Option<&str>) -> Option<String> {
    let trimmed = email?.trim();
    (!trimmed.is_empty() && trimmed.contains('@')).then(|| trimmed.to_lowercase())
}

/// How big a plan is: Ultra / Max 20x over Max over Enterprise over Team over Pro / Plus over Free.
pub(crate) fn plan_tier_rank(plan: Option<&str>) -> u8 {
    let norm = plan.unwrap_or("").trim().to_lowercase();
    if norm.is_empty() {
        0
    } else if norm.contains("ultra")
        || norm.contains("max_20x")
        || norm.contains("max20x")
        || norm.contains("20x")
    {
        6
    } else if norm.contains("max") {
        5
    } else if norm.contains("enterprise") {
        4
    } else if norm.contains("team") {
        3
    } else if norm.contains("pro") || norm.contains("plus") {
        2
    } else if norm == "free" {
        1
    } else {
        2
    }
}

/// Which account of an email a plan names: "personal" for every personal plan (one email has one
/// personal account, and two sources can spell its plan differently), else the org kind. None when
/// the row names no plan.
pub(crate) fn account_kind_of_plan(plan: Option<&str>) -> Option<&'static str> {
    let norm = plan.unwrap_or("").trim().to_lowercase();
    if norm.is_empty() {
        return None;
    }
    Some(
        ["enterprise", "business", "team", "edu"]
            .into_iter()
            .find(|kind| norm.contains(kind))
            .unwrap_or("personal"),
    )
}

/// Whether a row of this kind is an account sign-in that can be the same account as another row.
/// Connection kinds (`_acpmux/connections`), route kinds (`_acpmux/route/list`) and `builtin` for a
/// CLI's own login; keys, setup tokens, endpoints and routers are not.
pub(crate) fn kind_merges(kind: &str) -> bool {
    matches!(
        kind,
        "codex-login"
            | "claude-login"
            | "native-login"
            | "subscription"
            | "direct-subscription"
            | "chatgpt-plan"
            | "grok-plan"
            | "copilot-plan"
            | "kimi-plan"
            | "builtin"
    )
}

fn health_tier(f: &Facts) -> u32 {
    match (f.signed_in, f.enabled, f.healthy) {
        (true, true, true) => 5,
        (true, false, true) => 4,
        (true, true, false) => 3,
        (true, false, false) => 2,
        (false, true, _) => 1,
        (false, false, _) => 0,
    }
}

/// The representing order of one group's members, highest first: health, then active, then
/// richness, then the built-in login, then the plan. Equal ranks keep list order.
pub(crate) fn rank(f: &Facts) -> u32 {
    (health_tier(f) << 12)
        | (u32::from(f.active) << 11)
        | (u32::from(f.richness.min(7)) << 8)
        | (u32::from(f.builtin) << 7)
        | (u32::from(plan_tier_rank(f.plan.as_deref())) << 4)
}

/// The merge of every row of one list, in list order.
pub(crate) fn assign(rows: &[Facts]) -> Vec<Merge> {
    let emails: Vec<Option<String>> = rows
        .iter()
        .map(|f| f.mergeable.then(|| normalize_email(f.email.as_deref())).flatten())
        .collect();
    // The account kinds each (scope, email) names, in order of first appearance.
    let mut kinds: BTreeMap<(&str, &str), Vec<&'static str>> = BTreeMap::new();
    for (f, email) in rows.iter().zip(&emails) {
        let Some(email) = email else { continue };
        let seen = kinds.entry((f.scope.as_str(), email.as_str())).or_default();
        if let Some(kind) = account_kind_of_plan(f.plan.as_deref())
            && !seen.contains(&kind)
        {
            seen.push(kind);
        }
    }
    rows.iter()
        .zip(&emails)
        .map(|(f, email)| Merge {
            key: email.as_ref().map(|email| {
                let first = kinds
                    .get(&(f.scope.as_str(), email.as_str()))
                    .and_then(|k| k.first().copied())
                    .unwrap_or("personal");
                let kind = account_kind_of_plan(f.plan.as_deref()).unwrap_or(first);
                format!("{email}\u{0}{kind}")
            }),
            rank: rank(f),
            plan_rank: plan_tier_rank(f.plan.as_deref()),
        })
        .collect()
}

/// One group as the page shows it: its members' indexes, the representing one first, and its
/// email. For tests and for anyone reading the rule; the page does the same with the written keys.
pub(crate) fn groups(rows: &[Facts]) -> Vec<(Option<String>, Vec<usize>)> {
    let merges = assign(rows);
    let mut out: Vec<(Option<String>, Vec<usize>)> = Vec::new();
    let mut at: BTreeMap<(String, String), usize> = BTreeMap::new();
    for (i, m) in merges.iter().enumerate() {
        match &m.key {
            None => out.push((None, vec![i])),
            Some(key) => {
                let slot = (rows[i].scope.clone(), key.clone());
                if let Some(&g) = at.get(&slot) {
                    out[g].1.push(i);
                } else {
                    at.insert(slot, out.len());
                    let email = key.split('\u{0}').next().map(str::to_owned);
                    out.push((email, vec![i]));
                }
            }
        }
    }
    for (_, members) in &mut out {
        members.sort_by(|a, b| merges[*b].rank.cmp(&merges[*a].rank).then(a.cmp(b)));
    }
    out
}

// --- The remembered emails ----------------------------------------------------------------------

static EMAILS_LOCK: Mutex<()> = Mutex::new(());

/// The email this Mac last saw signed in for each id.
pub(crate) fn remembered(state: &Path) -> BTreeMap<String, String> {
    std::fs::read(state.join(EMAILS_FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

/// Sets (Some) or clears (None) ids' emails; writes only when something changed.
pub(crate) fn remember(
    state: &Path,
    updates: &[(String, Option<String>)],
) -> BTreeMap<String, String> {
    let _held = EMAILS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut map = remembered(state);
    let mut changed = false;
    for (id, email) in updates {
        match email {
            Some(email) if map.get(id) != Some(email) => {
                map.insert(id.clone(), email.clone());
                changed = true;
            }
            None if map.remove(id).is_some() => changed = true,
            _ => {}
        }
    }
    if changed && std::fs::create_dir_all(state).is_ok() {
        let path = state.join(EMAILS_FILE);
        let tmp = state.join(format!("{EMAILS_FILE}.{}.tmp", std::process::id()));
        let wrote = serde_json::to_vec_pretty(&map)
            .ok()
            .is_some_and(|text| std::fs::write(&tmp, text).is_ok());
        if wrote && std::fs::rename(&tmp, &path).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    }
    map
}

/// What a row of one list remembers: its email while signed in, nothing once signed out.
fn learned(id: &str, signed_in: bool, email: Option<&str>) -> Option<(String, Option<String>)> {
    let email = email.map(str::trim).filter(|e| e.contains('@'));
    match (signed_in, email) {
        (true, Some(email)) => Some((id.to_owned(), Some(email.to_owned()))),
        (false, _) => Some((id.to_owned(), None)),
        (true, None) => None,
    }
}

fn text<'a>(row: &'a Value, key: &str) -> Option<&'a str> {
    row.get(key).and_then(Value::as_str).filter(|s| !s.trim().is_empty())
}

fn flag(row: &Value, key: &str) -> Option<bool> {
    row.get(key).and_then(Value::as_bool)
}

fn first_family(row: &Value) -> Option<&str> {
    row.get("families").and_then(Value::as_array).and_then(|f| f.first()).and_then(Value::as_str)
}

fn write(row: &mut Value, merge: Merge, snake: bool) {
    let Some(obj) = row.as_object_mut() else { return };
    let names = if snake {
        ["merge_key", "merge_rank", "plan_rank"]
    } else {
        ["mergeKey", "mergeRank", "planRank"]
    };
    obj.insert(names[0].into(), merge.key.map_or(Value::Null, Value::String));
    obj.insert(names[1].into(), json!(merge.rank));
    obj.insert(names[2].into(), json!(merge.plan_rank));
}

/// `_acpmux/connections` rows (snake_case, Settings > Models).
pub(crate) fn annotate_connections(state: &Path, rows: &mut [Value]) {
    let updates: Vec<_> = rows
        .iter()
        .filter_map(|row| {
            learned(text(row, "id")?, flag(row, "signed_in") == Some(true), text(row, "email"))
        })
        .collect();
    let emails = remember(state, &updates);
    let facts: Vec<Facts> = rows.iter().map(|row| connection_facts(row, &emails)).collect();
    for (row, merge) in rows.iter_mut().zip(assign(&facts)) {
        write(row, merge, true);
    }
}

pub(crate) fn connection_facts(row: &Value, emails: &BTreeMap<String, String>) -> Facts {
    let kind = text(row, "kind").unwrap_or("");
    let signed_in = flag(row, "signed_in") == Some(true);
    Facts {
        scope: first_family(row).or_else(|| text(row, "provider")).unwrap_or("").to_owned(),
        email: text(row, "email")
            .map(str::to_owned)
            .or_else(|| text(row, "id").and_then(|id| emails.get(id)).cloned()),
        mergeable: kind_merges(kind),
        signed_in: signed_in || kind == "endpoint",
        enabled: flag(row, "enabled") != Some(false),
        healthy: signed_in && text(row, "sign_in_reason") != Some("keychain_other_build"),
        active: row.get("default_for").and_then(Value::as_array).is_some_and(|d| !d.is_empty()),
        builtin: matches!(kind, "claude-login" | "codex-login"),
        richness: 1,
        plan: text(row, "plan").map(str::to_owned),
    }
}

/// `_acpmux/accounts` rows (camelCase): the harness logins Settings lists beside connections.
pub(crate) fn annotate_accounts(state: &Path, rows: &mut [Value]) {
    let updates: Vec<_> = rows
        .iter()
        .filter(|row| flag(row, "key") != Some(true))
        .filter_map(|row| {
            learned(text(row, "id")?, flag(row, "signedIn") == Some(true), text(row, "email"))
        })
        .collect();
    let emails = remember(state, &updates);
    let facts: Vec<Facts> = rows.iter().map(|row| account_facts(row, &emails)).collect();
    for (row, merge) in rows.iter_mut().zip(assign(&facts)) {
        write(row, merge, false);
    }
}

pub(crate) fn account_facts(row: &Value, emails: &BTreeMap<String, String>) -> Facts {
    let signed_in = flag(row, "signedIn") == Some(true);
    Facts {
        scope: text(row, "family").unwrap_or("").to_owned(),
        email: text(row, "email")
            .map(str::to_owned)
            .or_else(|| text(row, "id").and_then(|id| emails.get(id)).cloned()),
        mergeable: flag(row, "key") != Some(true),
        signed_in,
        enabled: flag(row, "enabled") != Some(false),
        healthy: signed_in,
        active: flag(row, "default") == Some(true),
        builtin: flag(row, "builtin") == Some(true),
        richness: 0,
        plan: text(row, "plan").map(str::to_owned),
    }
}

/// The id a family's built-in login is listed under in Settings (`_acpmux/connections`).
pub(crate) fn builtin_login_id(family: &str) -> String {
    match family {
        "codex" => "codex-login".into(),
        "claude" => super::accounts::CLAUDE_LOGIN_ID.into(),
        "antigravity" => super::accounts::ANTIGRAVITY_LOGIN_ID.into(),
        other => format!("{other}-native-login"),
    }
}

/// A `_acpmux/route/list` reply (camelCase): its routes and its `builtins` (one CLI login per
/// family), merged together per family as the picker shows them. A row whose source names no email
/// gets the one this Mac last saw for it (never a setup token's: its email is its organization's
/// login, read by `claude_token_identity`).
pub(crate) fn annotate_route_list(state: &Path, reply: &mut Value) {
    let emails = remembered(state);
    let active = reply
        .get("active")
        .and_then(|a| a.get("routeId"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    let family = text(reply, "family").map(str::to_owned);
    let fill = |row: &mut Map<String, Value>, id: &str| {
        let has = row.get("email").and_then(Value::as_str).is_some_and(|e| !e.trim().is_empty());
        if !has && let Some(email) = emails.get(id) {
            row.insert("email".into(), json!(email));
        }
    };

    let mut facts = Vec::new();
    let builtin_families: Vec<String> = reply
        .get("builtins")
        .and_then(Value::as_object)
        .map(|b| b.iter().filter(|(_, v)| v.is_object()).map(|(k, _)| k.clone()).collect())
        .unwrap_or_default();
    if let Some(builtins) = reply.get_mut("builtins").and_then(Value::as_object_mut) {
        for fam in &builtin_families {
            let Some(entry) = builtins.get_mut(fam).and_then(Value::as_object_mut) else {
                continue;
            };
            fill(entry, &builtin_login_id(fam));
            let entry = Value::Object(entry.clone());
            facts.push(Facts {
                scope: fam.clone(),
                email: text(&entry, "email").map(str::to_owned),
                mergeable: true,
                signed_in: flag(&entry, "signedIn") == Some(true),
                enabled: flag(&entry, "enabled") != Some(false),
                healthy: true,
                active: active.is_none(),
                builtin: true,
                richness: 0,
                plan: text(&entry, "plan").map(str::to_owned),
            });
        }
    }
    let builtins_len = facts.len();
    if let Some(routes) = reply.get_mut("routes").and_then(Value::as_array_mut) {
        for route in routes.iter_mut() {
            let Some(obj) = route.as_object_mut() else { continue };
            let id = obj.get("id").and_then(Value::as_str).unwrap_or("").to_owned();
            let kind = obj.get("kind").and_then(Value::as_str).unwrap_or("").to_owned();
            if kind != "claude-token" {
                fill(obj, &id);
            }
            let route = &*route;
            facts.push(Facts {
                scope: family
                    .clone()
                    .or_else(|| first_family(route).map(str::to_owned))
                    .unwrap_or_default(),
                email: text(route, "email").map(str::to_owned),
                mergeable: kind_merges(&kind),
                signed_in: flag(route, "signedIn") != Some(false),
                enabled: flag(route, "enabled") != Some(false),
                healthy: true,
                active: active.as_deref() == Some(id.as_str()),
                builtin: false,
                richness: 0,
                plan: text(route, "plan").map(str::to_owned),
            });
        }
    }
    let mut merges = assign(&facts).into_iter();
    if let Some(builtins) = reply.get_mut("builtins").and_then(Value::as_object_mut) {
        for fam in &builtin_families {
            let Some(merge) = merges.next() else { break };
            if let Some(entry) = builtins.get_mut(fam) {
                write(entry, merge, false);
            }
        }
    }
    debug_assert_eq!(merges.len(), facts.len() - builtins_len);
    if let Some(routes) = reply.get_mut("routes").and_then(Value::as_array_mut) {
        for route in routes.iter_mut().filter(|r| r.is_object()) {
            let Some(merge) = merges.next() else { break };
            write(route, merge, false);
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
mod tests;
