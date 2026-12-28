//! Human-readable table formatting and usage-window summarization for `acpmux accounts`.

use serde_json::Value;

use super::{AccountEntry, AccountUsageSummary, UsageWindowSummary, non_empty};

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
