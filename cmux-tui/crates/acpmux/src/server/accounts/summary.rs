//! `_acpmux/accounts/usage`: every signed-in Claude and Codex account's plan usage windows at
//! once, labeled and ordered for display, for the sidebar footer's usage readout and Settings >
//! Usage (Leo, 2026-12-10: "the bottom left i wanted the usage as an option, and usage data in
//! settings").
//!
//! Each account is read as `_acpmux/account/usage` reads one (`usage::read_one`): Codex from one
//! short-lived app-server (cached a minute), Claude from the windows its chats here saved. This
//! module only joins those to the accounts list and decides what a person reads: each window's
//! label ("5-hour", "Weekly", "Weekly · Opus"), its short form for the footer ("5h", "wk"), its
//! kind, the fullest window (`peak`), and a `state` with a `note` when there is nothing to show.
//! The app renders it as is. Like the one-account read: only on a caller's ask, never on a timer,
//! never the keychain, and only the unix socket and the local app may ask.

use std::sync::Arc;

use serde_json::{Value, json};

use super::usage;
use crate::hub::Hub;
use crate::routes;
use crate::rpc::RpcError;
use crate::server::Origin;

pub(super) async fn handle(hub: &Arc<Hub>, origin: Origin) -> Result<Value, RpcError> {
    if origin.web_class() {
        return Err(RpcError::invalid_params(
            "account usage is read only from the local app or the unix socket",
        ));
    }
    let (dir, state) = routes::places(&*hub.config.read().await);
    let listed = tokio::task::spawn_blocking(move || {
        super::list(dir.as_deref(), &state, &routes::bindings(&state))
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?;
    let accounts: Vec<Value> = listed.into_iter().filter(wanted).collect();
    let reads = futures::future::join_all(accounts.iter().map(|a| {
        let id = a["id"].as_str().unwrap_or_default().to_owned();
        usage::read_one(hub, id)
    }))
    .await;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64);
    let rows = accounts.iter().zip(reads).map(|(a, read)| row(a, read)).collect();
    Ok(json!({"checkedAt": now, "accounts": sorted(rows)}))
}

/// An account with plan limits to read: a signed-in Claude or Codex login, not an API key.
fn wanted(account: &Value) -> bool {
    let family = account["family"].as_str().unwrap_or_default();
    matches!(family, "claude" | "codex")
        && account["signedIn"].as_bool().unwrap_or(false)
        && !account["key"].as_bool().unwrap_or(false)
}

/// The provider's name as people know it.
fn provider(family: &str) -> &'static str {
    match family {
        "claude" => "Claude",
        "codex" => "Codex",
        _ => "Agent",
    }
}

/// A window's `(label, short, kind)` from its id and length: the 5-hour window, the week (and
/// Claude's per-model weeks), a month; any other length named by its hours or days.
pub(crate) fn window_names(id: &str, mins: Option<u64>) -> (String, String, &'static str) {
    let named = |l: &str, s: &str, k| (l.to_owned(), s.to_owned(), k);
    match (id, mins) {
        ("session", _) | (_, Some(300)) => named("5-hour", "5h", "session"),
        ("weekly", _) | (_, Some(10080)) => named("Weekly", "wk", "weekly"),
        ("weekly_opus", _) => named("Weekly · Opus", "opus", "weekly"),
        ("weekly_sonnet", _) => named("Weekly · Sonnet", "son", "weekly"),
        (_, Some(m)) if m >= 28 * 1440 => named("Monthly", "mo", "monthly"),
        (_, Some(m)) if m % 1440 == 0 => {
            (format!("{}-day", m / 1440), format!("{}d", m / 1440), "other")
        }
        (_, Some(m)) if m % 60 == 0 => {
            (format!("{}-hour", m / 60), format!("{}h", m / 60), "other")
        }
        (_, Some(m)) => (format!("{m}-minute"), format!("{m}m"), "other"),
        ("primary", None) => named("Primary", "1st", "other"),
        ("secondary", None) => named("Secondary", "2nd", "other"),
        (other, None) => (other.to_owned(), other.chars().take(3).collect(), "other"),
    }
}

/// What a person reads for a skipped account.
fn skipped_note(why: &str) -> &'static str {
    match why {
        "signedOut" => "Signed out",
        "keychain" => "Codex keeps this login in the keychain; cmux does not read it",
        "provider" => "Not a ChatGPT sign-in, so it has no plan limits",
        "launchesOff" => "Agent launches are off",
        _ => "Not read",
    }
}

/// One account's row from its accounts-list entry and its usage read.
pub(crate) fn row(account: &Value, read: Result<Value, RpcError>) -> Value {
    let family = account["family"].as_str().unwrap_or_default();
    let mut out = json!({
        "id": account["id"],
        "family": family,
        "provider": provider(family),
        "name": account["name"],
        "email": account["email"],
        "plan": account["plan"],
        "default": account["default"].as_bool().unwrap_or(false),
        "windows": [],
    });
    let read = match read {
        Ok(read) => read,
        Err(e) => {
            out["state"] = json!("error");
            out["note"] = json!(format!("Could not read usage: {}", e.message));
            return out;
        }
    };
    if let Some(why) = read.get("skipped").and_then(Value::as_str) {
        out["state"] = json!("skipped");
        out["note"] = json!(skipped_note(why));
        return out;
    }
    let limits = &read["usageLimits"];
    if let Some(plan) = limits.get("plan").filter(|p| p.is_string()) {
        out["plan"] = plan.clone();
    }
    if let Some(credits) = limits.get("credits").filter(|c| !c.is_null()) {
        out["credits"] = credits.clone();
    }
    let windows: Vec<Value> = limits
        .get("windows")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|w| {
            let id = w.get("id")?.as_str()?;
            let used = w.get("usedPercent")?.as_f64()?;
            let mins = w.get("windowMins").and_then(Value::as_u64);
            let (label, short, kind) = window_names(id, mins);
            let mut v = json!({
                "id": id, "label": label, "short": short, "kind": kind,
                "usedPercent": used.clamp(0.0, 100.0),
            });
            if let Some(at) = w.get("resetsAt").filter(|a| a.is_i64()) {
                v["resetsAt"] = at.clone();
            }
            if let Some(m) = mins {
                v["windowMins"] = json!(m);
            }
            Some(v)
        })
        .collect();
    let peak = windows
        .iter()
        .max_by(|a, b| {
            let p = |w: &Value| w["usedPercent"].as_f64().unwrap_or(0.0);
            p(a).total_cmp(&p(b))
        })
        .cloned();
    if windows.is_empty() {
        out["state"] = json!("noData");
        out["note"] = json!(match family {
            "claude" => "Claude reports its limits during a chat; run one to see them",
            _ => "No plan limits reported",
        });
    } else {
        out["state"] = json!("ok");
    }
    out["windows"] = json!(windows);
    if let Some(peak) = peak {
        out["peak"] = peak;
    }
    out
}

/// Claude first, then Codex; within a family the default account first, then by name.
pub(crate) fn sorted(mut rows: Vec<Value>) -> Vec<Value> {
    let key = |r: &Value| {
        let family = match r["family"].as_str() {
            Some("claude") => 0,
            Some("codex") => 1,
            _ => 2,
        };
        let default = !r["default"].as_bool().unwrap_or(false);
        (family, default, r["name"].as_str().unwrap_or_default().to_lowercase())
    };
    rows.sort_by_key(key);
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account(id: &str, family: &str, default: bool) -> Value {
        json!({"id": id, "family": family, "name": id, "signedIn": true, "key": false,
               "default": default, "plan": null, "email": null})
    }

    #[test]
    fn names_each_window_kind() {
        assert_eq!(window_names("session", Some(300)).0, "5-hour");
        assert_eq!(window_names("weekly", None).1, "wk");
        assert_eq!(window_names("weekly_opus", None).0, "Weekly · Opus");
        assert_eq!(window_names("43200m", Some(43200)).2, "monthly");
        assert_eq!(window_names("60m", Some(60)).0, "1-hour");
        assert_eq!(window_names("primary", None).0, "Primary");
    }

    #[test]
    fn row_labels_windows_and_picks_the_fullest() {
        let read = json!({"id": "codex-login", "usageLimits": {"plan": "pro", "windows": [
            {"id": "session", "usedPercent": 12.0, "windowMins": 300, "resetsAt": 1_800_000_000},
            {"id": "weekly", "usedPercent": 64.5, "windowMins": 10080},
        ]}});
        let r = row(&account("codex-login", "codex", true), Ok(read));
        assert_eq!(r["state"], "ok");
        assert_eq!(r["provider"], "Codex");
        assert_eq!(r["plan"], "pro");
        assert_eq!(r["windows"][0]["label"], "5-hour");
        assert_eq!(r["windows"][0]["resetsAt"], 1_800_000_000);
        assert_eq!(r["peak"]["id"], "weekly");
    }

    #[test]
    fn row_says_why_there_is_nothing() {
        let claude =
            row(&account("claude-login", "claude", true), Ok(json!({"usageLimits": null})));
        assert_eq!(claude["state"], "noData");
        assert!(claude["note"].as_str().unwrap().contains("during a chat"));
        let skipped = row(
            &account("codex-login", "codex", true),
            Ok(json!({"usageLimits": null, "skipped": "keychain"})),
        );
        assert_eq!(skipped["state"], "skipped");
        let failed = row(&account("x", "codex", false), Err(RpcError::internal("boom")));
        assert_eq!(failed["state"], "error");
        assert!(failed.get("peak").is_none());
    }

    #[test]
    fn wants_signed_in_plan_logins_only() {
        assert!(wanted(&account("a", "claude", false)));
        let mut key = account("k", "codex", false);
        key["key"] = json!(true);
        assert!(!wanted(&key));
        assert!(!wanted(&account("g", "github", false)));
    }

    #[test]
    fn sorts_claude_then_codex_default_first() {
        let rows = sorted(vec![
            json!({"family": "codex", "default": true, "name": "a"}),
            json!({"family": "claude", "default": false, "name": "b"}),
            json!({"family": "claude", "default": true, "name": "z"}),
        ]);
        let names: Vec<_> = rows.iter().map(|r| r["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["z", "b", "a"]);
    }
}
