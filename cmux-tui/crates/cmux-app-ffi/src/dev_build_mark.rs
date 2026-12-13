//! The DEV build mark shown by CmuxNext's window chrome.
//
//! The app passes its bundle metadata through the existing settings JSON ABI. This
//! module owns the DEV gate, stamped fields, branch/PR label, accessibility text,
//! and the visible line's ordering. The app supplies only Foundation's localized
//! rendering of the build timestamp.

use cmux_config::app_ops::OpError;
use serde_json::{Map, Value, json};

/// Answers `dev_build_mark.parse` and `dev_build_mark.line` through the existing
/// `cmux_settings_call` ABI. Other operations are left to the settings areas.
pub fn call(op: &str, request: &Value) -> Option<Result<Value, OpError>> {
    if !op.starts_with("dev_build_mark.") {
        return None;
    }
    Some(match op {
        "dev_build_mark.parse" => parse(request),
        "dev_build_mark.line" => line(request),
        _ => Err(OpError::Unknown),
    })
}

fn parse(request: &Value) -> Result<Value, OpError> {
    let object = request.as_object().ok_or_else(invalid)?;
    let is_dev = object
        .get("is_dev")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let bundle_id = object
        .get("bundle_id")
        .and_then(Value::as_str)
        .unwrap_or("");
    if !is_dev || !bundle_id.starts_with("com.cmuxterm.app.") {
        return Ok(Value::Null);
    }
    let info = object
        .get("info")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    let commit = text(info, "CMUXCommit");
    let dirty = info
        .get("CMUXCommitDirty")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let slot = text(object, "tag");
    let branch = info
        .get("CMUXBranch")
        .and_then(Value::as_str)
        .and_then(branch_label);
    let built = text(info, "CMUXBuildTime");
    let mut details = vec![
        "DEV build".to_string(),
        commit
            .clone()
            .unwrap_or_else(|| "with no commit".to_string()),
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
    Ok(json!({
        "commit": commit,
        "dirty": dirty,
        "slot": slot,
        "branch": branch,
        "built": built,
        "details": details.join(" "),
    }))
}

fn line(request: &Value) -> Result<Value, OpError> {
    let object = request.as_object().ok_or_else(invalid)?;
    let commit = text(object, "commit");
    let dirty = object
        .get("dirty")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let slot = text(object, "slot");
    let branch = text(object, "branch");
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
    if let Some(slot) = slot {
        parts.push(slot);
    }
    if let Some(built) = built_display(object) {
        parts.push(built);
    }
    if let Some(branch) = branch {
        parts.push(branch);
    }
    Ok(json!({ "line": parts.join(" · ") }))
}

/// The build time's display: the short form on the build's own day in the request's offset, else the full date.
/// Swift formats both (Foundation's localized rendering); Rust picks one from the epoch seconds.
fn built_display(object: &Map<String, Value>) -> Option<String> {
    let built = object.get("built_unix")?.as_f64()?;
    let now = object.get("now_unix")?.as_f64()?;
    let offset = object.get("offset")?.as_f64()?;
    let day = |seconds: f64| ((seconds + offset) / 86_400.0).floor();
    let key = if day(built) == day(now) {
        "built_short"
    } else {
        "built_long"
    };
    text(object, key)
}

fn text(object: &Map<String, Value>, key: &str) -> Option<String> {
    object
        .get(key)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned)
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
    let number = original
        .split('/')
        .rev()
        .find(|part| part.parse::<u64>().is_ok());
    if let Some(number) = number {
        if original.starts_with("refs/pull/")
            || original.starts_with("pull/")
            || original.starts_with("pr/")
        {
            return Some(format!("PR #{number}"));
        }
    }
    if name.is_empty() || name == "HEAD" {
        None
    } else {
        Some(name)
    }
}

fn invalid() -> OpError {
    OpError::Invalid("dev_build_mark request".to_string())
}

#[cfg(test)]
#[path = "dev_build_mark_tests.rs"]
mod tests;
