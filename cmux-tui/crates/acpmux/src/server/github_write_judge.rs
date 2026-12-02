//! The write judge on `_acpmux/github/write` (`github_write.rs`): a merge or a run cancel is asked
//! of a program this daemon's owner names in [`JUDGE_ENV`] before `gh` runs. With no judge named,
//! nothing changes: every call goes on as before.
//!
//! The judge is run as `JUDGE KIND -- GH_ARGS...` (KIND is `merge` or `cancel`) in the call's
//! directory, with the caller's GitHub env (no token of this daemon's own) and, when the caller
//! sent one, its override reason and receipt in [`OVERRIDE_ENV`] and [`RECEIPT_ENV`]. Exit 0 lets
//! the call run; any other exit refuses it with the judge's first lines. A judge that cannot be
//! run, or does not answer in [`JUDGE_TIMEOUT`], refuses: a merge or a cancel nobody could judge
//! does not go through (`github.write.judge_refused`, `github.write.judge_failed`).
//!
//! What stays the judge's: which merges and cancels are allowed, and what an override waives.

use serde_json::{Value, json};
use std::time::Duration;

use super::Call;
use crate::rpc::RpcError;

/// The env naming the judge: an absolute path to a program. Unset, empty or relative: no judge.
pub const JUDGE_ENV: &str = "ACPMUX_GH_WRITE_JUDGE";
/// The caller's override reason, as the judge sees it.
pub const OVERRIDE_ENV: &str = "ACPMUX_GH_WRITE_OVERRIDE";
/// The caller's override receipt (the check runs the reason is about), as the judge sees it.
pub const RECEIPT_ENV: &str = "ACPMUX_GH_WRITE_OVERRIDE_RECEIPT";
/// How long the judge may take (it may read the PR's checks and holds).
const JUDGE_TIMEOUT: Duration = Duration::from_secs(90);
/// How many times a judge that did not answer in [`JUDGE_TIMEOUT`] is asked before the write is refused.
const JUDGE_ASKS: u32 = 2;
/// The most characters of the judge's answer kept in a refusal.
const MAX_WHY: usize = 2000;
/// The most characters of an override reason or receipt.
const MAX_OVERRIDE: usize = 2000;

/// What a call is, as far as the judge goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Kind {
    Merge,
    Cancel,
}

impl Kind {
    fn word(self) -> &'static str {
        match self {
            Kind::Merge => "merge",
            Kind::Cancel => "cancel",
        }
    }
}

/// The override a caller sent with its call (`override`, `overrideReceipt`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Override {
    pub reason: Option<String>,
    pub receipt: Option<String>,
}

pub(super) fn override_of(params: &Value) -> Result<Override, RpcError> {
    let field = |name: &str| -> Result<Option<String>, RpcError> {
        match params.get(name) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(s)) if s.is_empty() => Ok(None),
            Some(Value::String(s))
                if s.chars().count() <= MAX_OVERRIDE && !s.contains(['\0', '\n']) =>
            {
                Ok(Some(s.clone()))
            }
            Some(_) => Err(RpcError::invalid_params(format!(
                "{name} must be one line of at most {MAX_OVERRIDE} characters"
            ))),
        }
    };
    Ok(Override { reason: field("override")?, receipt: field("overrideReceipt")? })
}

/// The judge this daemon's owner named, or None (inert).
pub(super) fn judge() -> Option<std::path::PathBuf> {
    let named = std::env::var_os(JUDGE_ENV)?;
    let path = std::path::PathBuf::from(named);
    path.is_absolute().then_some(path)
}

/// Whether ARGS merge a PR or cancel a run, or neither.
pub(super) fn kind_of(args: &[String]) -> Option<Kind> {
    if crate::github_pool::write_class_of(args) == crate::github_pool::Class::MergeCritical {
        return Some(Kind::Merge);
    }
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["run", "cancel", ..] => Some(Kind::Cancel),
        ["api", rest @ ..] => {
            if rest.iter().any(|w| w.contains("mergePullRequest")) {
                return Some(Kind::Merge);
            }
            let cancel = rest.iter().any(|w| {
                let segs: Vec<&str> = w.trim_start_matches('/').split(['/', '?']).collect();
                segs.windows(4).any(|s| {
                    matches!(s, ["actions", "runs", id, "cancel" | "force-cancel"]
                        if !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()))
                })
            });
            cancel.then_some(Kind::Cancel)
        }
        _ => None,
    }
}

fn refused(reason: &str, message: String) -> RpcError {
    RpcError::new(-32003, &message).with_data(json!({"reason": reason}))
}

/// The judge's answer cut to its first [`MAX_WHY`] characters.
fn why_of(stdout: &[u8], stderr: &[u8]) -> String {
    let text = String::from_utf8_lossy(if stdout.iter().any(|b| !b.is_ascii_whitespace()) {
        stdout
    } else {
        stderr
    });
    let text = text.trim();
    if text.is_empty() {
        return "the judge refused it and said nothing".to_owned();
    }
    text.chars().take(MAX_WHY).collect()
}

/// Ask JUDGE about CALL when it is a merge or a cancel; Ok when it is neither or the judge allows it.
pub(super) async fn check(
    judge: &std::path::Path,
    call: &Call,
    given: &Override,
) -> Result<(), RpcError> {
    let Some(kind) = kind_of(&call.args) else {
        return Ok(());
    };
    let mut std_cmd = std::process::Command::new(judge);
    std_cmd.arg(kind.word()).arg("--").args(&call.args);
    for name in crate::github_broker::LOGIN_REMOVED {
        std_cmd.env_remove(name);
    }
    for (name, value) in &call.env {
        std_cmd.env(name, value);
    }
    std_cmd.env_remove(OVERRIDE_ENV).env_remove(RECEIPT_ENV);
    if let Some(reason) = &given.reason {
        std_cmd.env(OVERRIDE_ENV, reason);
    }
    if let Some(receipt) = &given.receipt {
        std_cmd.env(RECEIPT_ENV, receipt);
    }
    if let Some(cwd) = &call.cwd {
        std_cmd.current_dir(cwd);
    }
    let mut cmd = tokio::process::Command::from(std_cmd);
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let failed = |why: String| {
        refused(
            "github.write.judge_failed",
            format!("this {} was not judged ({why}); nothing ran", kind.word()),
        )
    };
    // A judge that did not answer in time is asked once more by itself (JUDGE_ASKS) before
    // the write is refused; one that could not run at all would not run the second time either.
    let mut ask = 1;
    let out = loop {
        match tokio::time::timeout(JUDGE_TIMEOUT, cmd.output()).await {
            Err(_) if ask < JUDGE_ASKS => ask += 1,
            Err(_) => {
                return Err(failed(format!(
                    "the judge did not answer in {}s, asked {JUDGE_ASKS} times",
                    JUDGE_TIMEOUT.as_secs()
                )));
            }
            Ok(Err(e)) => return Err(failed(format!("the judge could not run: {e}"))),
            Ok(Ok(out)) => break out,
        }
    };
    if out.status.success() {
        return Ok(());
    }
    Err(refused("github.write.judge_refused", why_of(&out.stdout, &out.stderr)))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "github_write_judge_tests.rs"]
mod tests;
