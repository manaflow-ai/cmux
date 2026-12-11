//! Detects when an app update replaced an active `cmux app try` (live or in-place app),
//! clears the dangling receipt instead of refusing `undo` or showing a stale try in `status`,
//! and reports plainly that the try is gone.

use std::path::{Path, PathBuf};

use cmux_json::JsonGet as _;
use serde_json::{Value, json};

use super::super::super::{GlobalArgs, OutputMode};
use super::live::{self, Store};
use super::{app_build, app_commit, now, short};

/// Whether a recorded try receipt is still live on `app` or has been replaced by an update.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum TryState {
    Active,
    Replaced { reason: String },
}

/// Checks whether a live try receipt (`path == "live"` or absent) is still on `app`.
pub(super) fn live_try_state(app: &Path, receipt: &Value) -> Result<TryState, String> {
    let commit = receipt.get_str("commit").unwrap_or_default();
    let was = receipt.get("app_commit").and_then(Value::as_str);
    let current = app_commit(app);
    if was != current.as_deref() {
        return Ok(TryState::Replaced {
            reason: format!(
                "{} is at {} now (was {} at the try): an update replaced the try of {}, so the try is gone and nothing goes back",
                app.display(),
                current.as_deref().unwrap_or("an unknown commit"),
                was.unwrap_or("an unknown commit"),
                short(commit),
            ),
        });
    }
    let set =
        receipt.pointer("/steps/files").and_then(Value::as_object).cloned().unwrap_or_default();
    let bin = app.join(live::BIN);
    for (file, want) in &set {
        let target = bin.join(file);
        let have = if target.is_file() { Some(live::sha256_file(&target)?) } else { None };
        if have.as_deref() != want.as_str() {
            return Ok(TryState::Replaced {
                reason: format!(
                    "{} changed since the try of {} (an update replaced it), so the try is gone and nothing goes back",
                    target.display(),
                    short(commit),
                ),
            });
        }
    }
    Ok(TryState::Active)
}

/// Checks whether a try receipt (live or in-place app) is still active on `app`.
pub(super) fn try_state(app: &Path, store: &Store, receipt: &Value) -> Result<TryState, String> {
    if receipt.get_str("action") != Some("try") || receipt.get_bool("ok") != Some(true) {
        return Ok(TryState::Active);
    }
    match receipt.get_str("path") {
        Some("full") => Ok(TryState::Active),
        Some("app") => {
            let commit = receipt.get_str("commit").unwrap_or_default();
            let original = app_build::receipt_original(receipt)
                .unwrap_or_else(|| app_build::original_path(store, app));
            if !app_build::is_try(app) || !original.is_dir() {
                let text = super::messages()
                    .undo_app_updated
                    .replace("{app}", &app.to_string_lossy())
                    .replace("{commit}", short(commit));
                Ok(TryState::Replaced { reason: text })
            } else {
                Ok(TryState::Active)
            }
        }
        _ => live_try_state(app, receipt),
    }
}

/// Records a cleared receipt replacing the dangling try receipt in `store`.
pub(super) fn record_cleared(
    store: &Store,
    last: &Value,
    action: &str,
    reason: &str,
) -> Result<Value, String> {
    let commit = last.get_str("commit").unwrap_or_default();
    let path = last.get_str("path").unwrap_or("live");
    let app = last.get_str("app").unwrap_or_default();
    if path == "app" {
        let app_path = Path::new(app);
        let original = app_build::receipt_original(last)
            .unwrap_or_else(|| app_build::original_path(store, app_path));
        let _ = std::fs::remove_dir_all(&original);
    }
    let receipt = json!({
        "schema": 1,
        "action": action,
        "path": path,
        "commit": commit,
        "app": app,
        "at": now(),
        "ok": true,
        "replaced": true,
        "active": false,
        "note": reason,
    });
    store.record(&receipt)?;
    Ok(receipt)
}

/// Handles `cmux app try undo` when the recorded try was already replaced by an update.
/// Returns `Some(exit_code)` when handled, `None` to continue with a normal undo.
pub(super) fn undo_if_replaced(
    global: &GlobalArgs,
    store: &Store,
    last: Option<&Value>,
    dry_run: bool,
) -> Option<i32> {
    let last = last?;
    if last.get_str("action") == Some("replaced") {
        let commit = last.get_str("commit").unwrap_or_default();
        let app = last.get_str("app").unwrap_or_default();
        let path = last.get_str("path").unwrap_or("live");
        let note = last
            .get_str("note")
            .map(str::to_owned)
            .unwrap_or_else(|| format!("try of {} on {app} is already gone", short(commit)));
        if !dry_run {
            let _lock = store.lock();
            let _ = record_cleared(store, last, "undo", &note);
        }
        return Some(print_replaced_undo(global, path, commit, app, &note));
    }
    if last.get_str("action") != Some("try") || last.get_bool("ok") != Some(true) {
        return None;
    }
    let app = PathBuf::from(last.get_str("app").unwrap_or_default());
    let _lock = (!dry_run).then(|| store.lock().ok()).flatten();
    let Ok(TryState::Replaced { reason }) = try_state(&app, store, last) else {
        return None;
    };
    let commit = last.get_str("commit").unwrap_or_default();
    let path = last.get_str("path").unwrap_or("live");
    if !dry_run {
        let _ = record_cleared(store, last, "undo", &reason);
    }
    Some(print_replaced_undo(global, path, commit, &app.to_string_lossy(), &reason))
}

fn print_replaced_undo(
    global: &GlobalArgs,
    path: &str,
    commit: &str,
    app: &str,
    reason: &str,
) -> i32 {
    if global.output == OutputMode::Human {
        println!("{reason}");
        return 0;
    }
    super::super::super::wire::print_local_success(
        &json!({
            "path": path,
            "commit": commit,
            "app": app,
            "replaced": true,
            "updated": true,
            "active": false,
            "message": reason,
        }),
        global.output,
    )
}

/// Handles `cmux app try status` when the recorded try is already gone (replaced by an update),
/// clearing any dangling try receipt so `status` and `undo` both reflect the current app.
pub(super) fn status_if_replaced(global: &GlobalArgs, store: &Store, last: &Value) -> Option<i32> {
    if last.get_str("action") == Some("replaced")
        || (last.get_str("action") == Some("undo") && last.get_bool("replaced") == Some(true))
    {
        return Some(print_replaced_status(global, last));
    }
    if last.get_str("action") != Some("try") || last.get_bool("ok") != Some(true) {
        return None;
    }
    let app = PathBuf::from(last.get_str("app").unwrap_or_default());
    let _lock = store.lock().ok();
    let Ok(TryState::Replaced { reason }) = try_state(&app, store, last) else {
        return None;
    };
    let cleared = record_cleared(store, last, "replaced", &reason).unwrap_or_else(|_| {
        json!({
            "schema": 1,
            "action": "replaced",
            "path": last.get_str("path").unwrap_or("live"),
            "commit": last.get_str("commit").unwrap_or_default(),
            "app": app.to_string_lossy(),
            "at": now(),
            "ok": true,
            "replaced": true,
            "active": false,
            "note": reason,
        })
    });
    Some(print_replaced_status(global, &cleared))
}

fn print_replaced_status(global: &GlobalArgs, receipt: &Value) -> i32 {
    if global.output != OutputMode::Human {
        return super::super::super::wire::print_local_success(receipt, global.output);
    }
    let commit = short(receipt.get_str("commit").unwrap_or_default());
    let app = receipt.get_str("app").unwrap_or_default();
    let note = receipt.get_str("note").unwrap_or("an update replaced the try");
    println!("try of {commit} on {app} is gone: {note}");
    0
}

#[cfg(test)]
#[path = "replaced_tests.rs"]
mod tests;
