//! The DEV build mark shown by CmuxNext's window chrome.
//
//! The app passes its bundle metadata, the clock, the locale id and the time zone id through the
//! existing settings JSON ABI (`dev_build_mark.render`). This module owns the DEV gate, the stamped
//! fields, the branch/PR label, the accessibility text, the visible line's ordering and the build
//! time's formatting (the short form on the build's own day, else the full date).

use chrono::{DateTime, Utc};
use chrono_tz::Tz;
use cmux_config::app_ops::OpError;
use serde_json::{Map, Value, json};
use std::borrow::Cow;
use std::fmt::Write as _;

/// Answers `dev_build_mark.render` through the existing `cmux_settings_call` ABI. Other operations
/// are left to the settings areas.
pub fn call(op: &str, request: &Value) -> Option<Result<Value, OpError>> {
    if !op.starts_with("dev_build_mark.") {
        return None;
    }
    Some(match op {
        "dev_build_mark.render" => render(request),
        _ => Err(OpError::Unknown),
    })
}

/// `{line, details}` for a DEV build's request, or null for any other build.
fn render(request: &Value) -> Result<Value, OpError> {
    let object = request.as_object().ok_or_else(invalid)?;
    let is_dev = object.get("is_dev").and_then(Value::as_bool).unwrap_or(false);
    let bundle_id = object.get("bundle_id").and_then(Value::as_str).unwrap_or("");
    if !is_dev || !bundle_id.starts_with("com.cmuxterm.app.") {
        return Ok(Value::Null);
    }
    let info = object.get("info").and_then(Value::as_object).ok_or_else(invalid)?;
    let commit = text_str(info, "CMUXCommit");
    let dirty = info.get("CMUXCommitDirty").and_then(Value::as_bool).unwrap_or(false);
    let slot = text_str(object, "tag");
    let branch = info.get("CMUXBranch").and_then(Value::as_str).and_then(branch_label);
    let built = text_str(info, "CMUXBuildTime");

    let mut details = String::with_capacity(96);
    details.push_str("DEV build ");
    details.push_str(commit.unwrap_or("with no commit"));
    if dirty {
        details.push_str(" (with local edits)");
    }
    if let Some(slot) = slot {
        details.push_str(" slot ");
        details.push_str(slot);
    }
    if let Some(branch) = branch.as_deref() {
        details.push_str(" from ");
        details.push_str(branch);
    }
    if let Some(built) = built {
        details.push_str(" built ");
        details.push_str(built);
    }

    let mut line = String::with_capacity(64);
    line.push_str("DEV ");
    match commit {
        None => line.push_str("(no commit)"),
        Some(value) => {
            for c in value.chars().take(7) {
                line.push(c);
            }
            if dirty {
                line.push('*');
            }
        }
    }
    if let Some(slot) = slot {
        line.push_str(" · ");
        line.push_str(slot);
    }
    if let Some(built_str) = built_display(object, built) {
        line.push_str(" · ");
        line.push_str(&built_str);
    }
    if let Some(branch) = branch.as_deref() {
        line.push_str(" · ");
        line.push_str(branch);
    }
    Ok(json!({ "line": line, "details": details }))
}

#[allow(
    clippy::cast_possible_truncation,
    reason = "Unix timestamp in seconds is clamped to exact i64-representable f64 range"
)]
fn floor_timestamp(seconds: f64) -> Option<i64> {
    if !seconds.is_finite() {
        return None;
    }
    Some(seconds.floor().clamp(-9_007_199_254_740_992.0, 9_007_199_254_740_992.0) as i64)
}

/// The build time's display: the short time on the build's own day in the request's time zone, else
/// the full date. Nothing when the stamp or the clock does not parse.
fn built_display(object: &Map<String, Value>, built: Option<&str>) -> Option<String> {
    let zone: Tz = text_str(object, "time_zone").and_then(|id| id.parse().ok()).unwrap_or(Tz::UTC);
    let built = DateTime::parse_from_rfc3339(built?).ok()?.with_timezone(&zone);
    let now_secs = floor_timestamp(object.get("now")?.as_f64()?)?;
    let now = DateTime::<Utc>::from_timestamp(now_secs, 0)?.with_timezone(&zone);
    let locale = text_str(object, "locale").unwrap_or("");
    let mut ids = locale.split(['-', '_']);
    let language = ids.next().unwrap_or("");
    let twelve_hour = language == "en"
        && ids
            .find(|part| part.len() == 2)
            .is_none_or(|region| ["US", "CA", "AU", "NZ", "IN", "PH"].contains(&region));
    let fmt = match (built.date_naive() == now.date_naive(), language == "en", twelve_hour) {
        (true, _, true) => "%-I:%M %p",
        (true, _, false) => "%H:%M",
        (false, true, true) => "%b %-d, %-I:%M %p",
        (false, true, false) => "%b %-d, %H:%M",
        (false, false, true) => "%Y-%m-%d %-I:%M %p",
        (false, false, false) => "%Y-%m-%d %H:%M",
    };
    let mut out = String::with_capacity(24);
    let _ = write!(out, "{}", built.format(fmt));
    Some(out)
}

fn text_str<'a>(object: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    object.get(key).and_then(Value::as_str).filter(|value| !value.is_empty())
}

fn branch_label(raw: &str) -> Option<Cow<'_, str>> {
    let original = raw.trim();
    if let Some(number) = original.split('/').rev().find(|part| part.parse::<u64>().is_ok())
        && (original.starts_with("refs/pull/")
            || original.starts_with("pull/")
            || original.starts_with("pr/"))
    {
        return Some(Cow::Owned(format!("PR #{number}")));
    }
    let mut name = original;
    for prefix in ["refs/heads/", "refs/remotes/origin/", "origin/"] {
        if let Some(rest) = name.strip_prefix(prefix) {
            name = rest;
            break;
        }
    }
    if name.is_empty() || name == "HEAD" { None } else { Some(Cow::Borrowed(name)) }
}

fn invalid() -> OpError {
    OpError::Invalid("dev_build_mark request".to_string())
}

#[cfg(test)]
#[path = "dev_build_mark_tests.rs"]
mod tests;
