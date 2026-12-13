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
    let commit = text(info, "CMUXCommit");
    let dirty = info.get("CMUXCommitDirty").and_then(Value::as_bool).unwrap_or(false);
    let slot = text(object, "tag");
    let branch = info.get("CMUXBranch").and_then(Value::as_str).and_then(branch_label);
    let built = text(info, "CMUXBuildTime");
    let mut details = vec![
        "DEV build".to_string(),
        commit.clone().unwrap_or_else(|| "with no commit".to_string()),
    ];
    if dirty {
        details.push("(with local edits)".to_string());
    }
    if let Some(slot) = &slot {
        details.push(format!("slot {slot}"));
    }
    if let Some(branch) = &branch {
        details.push(format!("from {branch}"));
    }
    if let Some(built) = &built {
        details.push(format!("built {built}"));
    }
    let mut parts = vec![format!(
        "DEV {}",
        commit.map_or_else(
            || "(no commit)".to_string(),
            |value| {
                let short: String = value.chars().take(7).collect();
                format!("{short}{}", if dirty { "*" } else { "" })
            }
        )
    )];
    parts.extend(slot);
    parts.extend(built_display(object, built.as_deref()));
    parts.extend(branch);
    Ok(json!({ "line": parts.join(" · "), "details": details.join(" ") }))
}

/// The build time's display: the short time on the build's own day in the request's time zone, else
/// the full date. Nothing when the stamp or the clock does not parse.
fn built_display(object: &Map<String, Value>, built: Option<&str>) -> Option<String> {
    let zone: Tz = text(object, "time_zone").and_then(|id| id.parse().ok()).unwrap_or(Tz::UTC);
    let built = DateTime::parse_from_rfc3339(built?).ok()?.with_timezone(&zone);
    let now = DateTime::<Utc>::from_timestamp(object.get("now")?.as_f64()?.floor() as i64, 0)?
        .with_timezone(&zone);
    let locale = text(object, "locale").unwrap_or_default().replace('-', "_");
    let mut ids = locale.split('_');
    let language = ids.next().unwrap_or("");
    let twelve_hour = language == "en"
        && ids
            .find(|part| part.len() == 2)
            .is_none_or(|region| ["US", "CA", "AU", "NZ", "IN", "PH"].contains(&region));
    let time = if twelve_hour { "%-I:%M %p" } else { "%H:%M" };
    let format = if built.date_naive() == now.date_naive() {
        time.to_string()
    } else if language == "en" {
        format!("%b %-d, {time}")
    } else {
        format!("%Y-%m-%d {time}")
    };
    Some(built.format(&format).to_string())
}

fn text(object: &Map<String, Value>, key: &str) -> Option<String> {
    object.get(key).and_then(Value::as_str).filter(|value| !value.is_empty()).map(ToOwned::to_owned)
}

fn branch_label(raw: &str) -> Option<String> {
    let original = raw.trim();
    let mut name = original.to_string();
    for prefix in ["refs/heads/", "refs/remotes/origin/", "origin/"] {
        if let Some(rest) = name.strip_prefix(prefix) {
            name = rest.to_string();
            break;
        }
    }
    let number = original.split('/').rev().find(|part| part.parse::<u64>().is_ok());
    if let Some(number) = number {
        if original.starts_with("refs/pull/")
            || original.starts_with("pull/")
            || original.starts_with("pr/")
        {
            return Some(format!("PR #{number}"));
        }
    }
    if name.is_empty() || name == "HEAD" { None } else { Some(name) }
}

fn invalid() -> OpError {
    OpError::Invalid("dev_build_mark request".to_string())
}

#[cfg(test)]
#[path = "dev_build_mark_tests.rs"]
mod tests;
