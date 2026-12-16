//! Antigravity's plan usage at rest: `agy usage --json`, the quota its own `/usage` shows, as
//! acpmux's `usageLimits` (`codex_app_server/usage_limits.rs`). agy reads its own sign-in file
//! and asks Google itself; acpmux reads no token and starts it only on a caller's ask.
//!
//! agy answers `command.data.groups[]`, each `{name, buckets: [{id, window: "5h" | "weekly",
//! remaining_fraction (0-1), reset_time (RFC 3339)}]}`. Its Gemini models are the plan's own
//! group: their windows are `session` and `weekly`, as Claude's and Codex's. Another group (agy's
//! "Claude and GPT models") gets `session_<tag>` and `weekly_<tag>`, with the group's name as the
//! window's `group`, so a row can name it.

use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};

use crate::agent_login::Cli;
use crate::rpc::RpcError;

/// The sign-in row id of Antigravity's own login (`server/connections.rs` `NATIVE_SIGN_INS`).
pub(super) const LOGIN_ID: &str = "antigravity-login";
// timeout: an agy that never answers fails this usage read, not the page.
const READ_TIMEOUT: Duration = Duration::from_secs(15);

/// One `agy usage --json` with `cli`'s program and env: its `usageLimits`, null when agy names
/// no window. An agy that cannot start, fails or does not answer in time is an error.
pub(super) async fn read(
    cli: &Cli,
    home: &Path,
    account_home: Option<&Path>,
) -> Result<Value, RpcError> {
    let mut cmd = tokio::process::Command::new(&cli.program);
    cmd.args(&cli.globals)
        .args(["usage", "--json"])
        .envs(&cli.env)
        .current_dir(home)
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    // `agy usage` has no `--gemini-dir` flag, reads `$HOME/.gemini`, and prefers the person's
    // keychain: it runs in the account's private home (agent_login/antigravity_home.rs).
    if let Some(dir) = account_home {
        let dir = dir.to_owned();
        let private = tokio::task::spawn_blocking(move || {
            crate::agent_login::antigravity_home::private_home(&dir)
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?
        .map_err(|e| RpcError::internal(format!("Antigravity usage: account home: {e}")))?;
        let (name, value) = crate::agent_login::antigravity_home::FILE_TOKENS;
        cmd.env("HOME", private).env(name, value);
    }
    let out = tokio::time::timeout(READ_TIMEOUT, cmd.output())
        .await
        .map_err(|_| RpcError::internal("Antigravity usage: agy did not answer in time"))?
        .map_err(|e| RpcError::internal(format!("Antigravity usage: cannot run agy: {e}")))?;
    if !out.status.success() {
        return Err(RpcError::internal(format!("Antigravity usage: agy exited {}", out.status)));
    }
    let answer: Value = serde_json::from_slice(&out.stdout)
        .map_err(|_| RpcError::internal("Antigravity usage: agy's answer is not JSON"))?;
    Ok(usage_limits(&answer).unwrap_or(Value::Null))
}

/// agy's `usage --json` answer as `usageLimits`; None when it names no usable window.
pub(super) fn usage_limits(answer: &Value) -> Option<Value> {
    let groups = answer.pointer("/command/data/groups")?.as_array()?;
    let mut windows = Vec::new();
    for (index, group) in groups.iter().enumerate() {
        let name = group.get("name").and_then(Value::as_str).map(str::trim).unwrap_or("");
        let plan_group = index == 0 || name.to_ascii_lowercase().starts_with("gemini");
        for bucket in group.get("buckets").and_then(Value::as_array).into_iter().flatten() {
            let Some(window) = window(bucket, plan_group) else { continue };
            let mut window = window;
            if !plan_group
                && !name.is_empty()
                && let Some(fields) = window.as_object_mut()
            {
                fields.insert("group".into(), json!(name));
            }
            windows.push(window);
        }
    }
    (!windows.is_empty()).then(|| json!({"windows": windows}))
}

/// One bucket as a window: its id from its length and group, the share used, its length in
/// minutes and its reset time in unix seconds. None for a bucket of an unknown length or with no
/// usable remaining share.
fn window(bucket: &Value, plan_group: bool) -> Option<Value> {
    let (slot, mins) = match bucket.get("window").and_then(Value::as_str)? {
        "5h" => ("session", 300),
        "weekly" => ("weekly", 10080),
        _ => return None,
    };
    let remaining = bucket.get("remaining_fraction")?.as_f64().filter(|r| r.is_finite())?;
    let used = ((1.0 - remaining.clamp(0.0, 1.0)) * 10000.0).round() / 100.0;
    let id = if plan_group {
        slot.to_owned()
    } else {
        // agy's bucket id is `<tag>-<window>` (`3p-weekly`): the tag keeps two groups apart.
        let tag = bucket
            .get("id")
            .and_then(Value::as_str)
            .and_then(|id| id.split('-').next())
            .filter(|tag| !tag.is_empty() && tag.chars().all(|c| c.is_ascii_alphanumeric()))
            .unwrap_or("other");
        format!("{slot}_{tag}")
    };
    let mut out = json!({"id": id, "usedPercent": used, "windowMins": mins});
    let resets = bucket
        .get("reset_time")
        .and_then(Value::as_str)
        .and_then(|at| chrono::DateTime::parse_from_rfc3339(at).ok())
        .map(|at| at.timestamp())
        .filter(|at| *at > 0);
    if let Some(at) = resets
        && let Some(fields) = out.as_object_mut()
    {
        fields.insert("resetsAt".into(), json!(at));
    }
    Some(out)
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    #[test]
    fn agy_groups_become_windows() {
        let answer = json!({"command": {"name": "usage", "data": {"groups": [
            {"name": "Gemini Models", "buckets": [
                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.2,
                 "reset_time": "2026-12-13T01:16:41Z"},
                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 1},
            ]},
            {"name": "Claude and GPT models", "buckets": [
                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.5},
                {"id": "3p-day", "window": "daily", "remaining_fraction": 0.5},
            ]},
        ]}}});
        let got = usage_limits(&answer).unwrap();
        assert_eq!(
            got,
            json!({"windows": [
                {"id": "weekly", "usedPercent": 80.0, "windowMins": 10080, "resetsAt": 1797124601},
                {"id": "session", "usedPercent": 0.0, "windowMins": 300},
                {"id": "weekly_3p", "usedPercent": 50.0, "windowMins": 10080,
                 "group": "Claude and GPT models"},
            ]})
        );
    }

    #[test]
    fn no_groups_no_limits() {
        assert_eq!(usage_limits(&json!({"command": {"data": {"groups": []}}})), None);
        assert_eq!(usage_limits(&json!({"status": "SUCCESS"})), None);
    }
}
