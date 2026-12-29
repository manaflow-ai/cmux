//! Harness failures are independent of whether the agent process is alive.
//! Three failed attempts (the original plus the first two auto-resumes, normally
//! 10 s and 60 s apart) flag an outage before the retry policy's five-minute wait.
//! No timer: turn results update this persisted projection; a success clears it.

use serde_json::Value;

pub use acpmux_store::session_liveness::{
    FAILED_ATTEMPTS, HarnessFailures, HarnessSandbox, RESTORE_RESULTS, StuckReason,
};

/// Record a turn result into `failures`, classifying errors and redacting credentials.
pub fn observe_failures(failures: &mut HarnessFailures, result: &Value, seq: u64, at: u64) {
    failures.observe_with(
        result,
        seq,
        at,
        |kind| {
            kind == crate::recovery::kind::AGENT_EXITED
                || kind == crate::recovery::kind::SPAWN_FAILED
        },
        classify,
        redact,
    );
}

/// Record a mux sandbox event into `sandbox`, redacting credentials.
pub fn observe_sandbox(sandbox: &mut HarnessSandbox, kind: &str, msg: &Value, at: u64) {
    sandbox.observe_with(kind, msg, at, redact);
}

/// An agent's explicit blocked result, not an incidental mention of a blocker.
/// Keep this separate from process/turn failure: the harness may have ended normally.
pub fn blocked_reply(reply: &str) -> Option<&str> {
    let mut lines = reply.lines().map(str::trim).filter(|line| !line.is_empty());
    let line = lines.next()?.trim_matches(['#', '*', ' ']);
    if matches!(line, "BLOCKED" | "Blocked") {
        return Some(lines.next().unwrap_or(line));
    }
    let tail = line.strip_prefix("BLOCKED:").or_else(|| line.strip_prefix("Blocked:"))?;
    Some(tail.trim_start_matches(['*', ' ']))
}

pub fn sandbox_failed(summary: &Value) -> bool {
    summary["harnessSandboxFailing"] == true
}

pub fn blocked(summary: &Value) -> bool {
    summary["preview"].as_str().and_then(blocked_reply).is_some()
}

pub fn failure_error(summary: &Value) -> Value {
    if sandbox_failed(summary) {
        summary["harnessSandboxError"].clone()
    } else {
        summary["lastTurn"]["errorText"]
            .as_str()
            .or_else(|| summary["preview"].as_str().and_then(blocked_reply))
            .map_or(Value::Null, |error| Value::String(error.to_owned()))
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod blocked_reply_tests {
    use super::{blocked_reply, failure_error, sandbox_failed};
    use serde_json::json;

    #[test]
    fn only_an_explicit_blocked_result_changes_the_row() {
        assert_eq!(blocked_reply("**BLOCKED:** cannot create .git"), Some("cannot create .git"));
        assert_eq!(blocked_reply("## BLOCKED\n\ncannot create .git"), Some("cannot create .git"));
        assert_eq!(blocked_reply("**BLOCKED**"), Some("BLOCKED"));
        assert_eq!(
            blocked_reply("Blocked: broker unavailable\nNext step: retry"),
            Some("broker unavailable")
        );
        let mut row = serde_json::json!({"status": "idle", "preview": "BLOCKED: cannot write .git", "lastTurn": {"status": "completed"}});
        assert_eq!(crate::hub::views::status_indicator(&row), Some("failed"));
        assert_eq!(crate::hub::views::lane(&row)["error"], "cannot write .git");
        row["status"] = serde_json::json!("running");
        assert_eq!(crate::hub::views::status_indicator(&row), Some("working"));
        for reply in [
            "Fixed the blocked request",
            "Not blocked: ready",
            "> BLOCKED: quoted log",
            "Tests pass\nBLOCKED: quoted fixture",
        ] {
            assert_eq!(blocked_reply(reply), None, "{reply}");
        }
    }

    #[test]
    fn failure_projection_preserves_sandbox_reason_and_blocked_reply() {
        let sandbox =
            json!({"harnessSandboxFailing": true, "harnessSandboxError": "bwrap unavailable"});
        assert!(sandbox_failed(&sandbox));
        assert_eq!(failure_error(&sandbox), json!("bwrap unavailable"));

        let blocked = json!({"preview": "BLOCKED: cannot create .git", "lastTurn": {}});
        assert!(!sandbox_failed(&blocked));
        assert_eq!(failure_error(&blocked), json!("cannot create .git"));
    }
}

fn redact(error: &str) -> String {
    // The shared scanner deliberately ignores short arbitrary tokens. Diagnostics
    // must also hide those when explicitly labelled and all URL query credentials.
    // A credential value is masked whole: a quoted one to its closing quote (escapes
    // included, or to the end when the error was cut off), else up to whitespace or a comma.
    const VALUE: &str = r#"(?:"(?:[^"\\]|\\.)*"?|'(?:[^'\\]|\\.)*'?|[^\s,"']+)"#;
    static CREDENTIALS: std::sync::LazyLock<Option<regex::Regex>> = std::sync::LazyLock::new(
        || {
            regex::Regex::new(&format!(
                r#"(?i)[a-z][a-z0-9+.-]*://[^\s<>"']+|\b(?:bearer|basic)\s+{VALUE}|\b(?:[a-z_]*(?:token|secret|password|api[_-]?key))["']?\s*[:=]\s*{VALUE}"#
            ))
            .ok()
        },
    );
    let Some(pattern) = CREDENTIALS.as_ref() else { return "[redacted]".into() };
    crate::secret_scan::mask(&pattern.replace_all(error, "[redacted]")).chars().take(500).collect()
}

fn classify(result: &Value, error: &str) -> Option<StuckReason> {
    use crate::turn_errors;
    use StuckReason::*;
    let m = error.to_lowercase();
    // A gateway's 503 mentioning authentication is still an unavailable harness.
    if (500..=599).any(|code| turn_errors::has_status(&m, &code.to_string())) {
        return Some(HarnessUnavailable);
    }
    // A 403 that refuses a permission or a tool use is the request's, not the harness's.
    let refused_permission = ["permission_error", "permission denied", "tool use was rejected"]
        .iter()
        .any(|marker| m.contains(marker));
    if crate::recovery::auth_kind(error).is_some()
        || turn_errors::has_status(&m, "401")
        || (turn_errors::has_status(&m, "403") && !refused_permission)
        || m.contains("authentication_error")
        || m.contains("unauthorized")
    {
        return Some(Auth);
    }
    if result["errorKind"] == crate::recovery::kind::SPAWN_FAILED {
        return Some(SpawnFailed);
    }
    if turn_errors::is_refused_request(error) {
        return None;
    }
    if turn_errors::is_capacity_error(error)
        || (turn_errors::has_status(&m, "429") && turn_errors::is_usage_limit_error(error))
    {
        return Some(Capacity);
    }
    turn_errors::is_transport_error(error).then_some(HarnessUnavailable)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_liveness_tests.rs"]
mod tests;
