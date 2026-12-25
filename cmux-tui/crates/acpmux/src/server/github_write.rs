//! `_acpmux/github/write {args, env, cwd?}`: one GitHub write (`gh ARGS`) run by this daemon for a
//! caller on this machine, with the caller's own login, metered against GitHub's secondary write
//! limits (`github_pool::admit_write`, the ledger's `write` row). `acpmux gh-write -- ARGS` is
//! its CLI (`cli/gh_write.rs`). Answers `{exitCode, stdout, stderr, class}`.
//!
//! The boundary:
//!
//! - Local only: served on this daemon's owner-only socket (`Origin::Local` with
//!   `ConnAuth::LocalSocket`) and to no session a remote is controlling. A peer, a forwarded mesh
//!   call, the app's or a web connection is refused (`github.write.local_only`).
//! - The caller's token, never the daemon's: `gh` runs with the daemon's own GitHub env removed
//!   (`github_broker::login_env`, which also sets the shim's refusal env so `gh` cannot come back
//!   here), then only the caller's [`ENV_NAMES`]. A call that sends no token is refused, so `gh`
//!   never falls back to this machine's keyring login. The token is never logged or echoed.
//! - Public text: a title, body or comment bound for a repo not known private is refused when it
//!   names a readable agent link, a private word the caller sent (`leakWords`) or the calling
//!   session's own id (`github_write_leaks.rs`, `github.write.leak`).
//! - The cmux PR target, off unless the daemon's owner sets `ACPMUX_GH_PR_TARGET=1`: a `pr create`
//!   into cmux with no base goes to `feat-cmux-next`, and NEXT work into `main` needs
//!   `--ack-cmux-main` (`github_write_pr_target.rs`, `github.write.pr_target`).
//! - A merge or a run cancel, when the daemon's owner names a judge in `ACPMUX_GH_WRITE_JUDGE`,
//!   runs only if that program allows it; the caller's `override` and `overrideReceipt` reach it
//!   (`github_write_judge.rs`, `github.write.judge_refused`). With no judge named, nothing changes.
//! - The Mac broker's five-action boundary (`github_broker.rs`) is untouched: this is not it.

use super::{
    Conn, Origin, conn_auth::ConnAuth, github_write_leaks, github_write_pr_target, str_param,
};
use crate::github_pool::{self, Class};
use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;

/// The caller's env a write may carry: its login and which GitHub it is for.
pub const ENV_NAMES: [&str; 5] =
    ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_HOST"];
const TOKEN_NAMES: [&str; 4] =
    ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"];
/// How long one write may run (a merge waits on GitHub's checks of its head).
const GH_TIMEOUT: Duration = Duration::from_secs(120);
/// The most bytes of `gh`'s stdout and stderr answered.
const MAX_OUTPUT: usize = 4 * 1024 * 1024;
/// The most words in one call.
const MAX_ARGS: usize = 256;

/// The reply to a write, or None for any other method.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if m != method::MUX_GITHUB_WRITE {
        return None;
    }
    Some(handle(hub, conn, params).await)
}

/// Apply the configured merge/cancel judge to a fixed remote broker action. The remote broker
/// never accepts the caller's token or an arbitrary argument vector, so it supplies no env or
/// checkout; the same owner-configured judge still decides whether a merge may run.
pub(crate) async fn check_remote_judge(args: &[String]) -> Result<(), RpcError> {
    let Some(path) = judge::judge() else { return Ok(()) };
    let call = Call { args: args.to_vec(), ..Call::default() };
    judge::check(&path, &call, &judge::Override::default()).await
}

/// Whether a connection may ask for a write: this daemon's own socket, nothing else.
pub(super) fn local_only(origin: Origin, auth: ConnAuth) -> bool {
    origin == Origin::Local && auth == ConnAuth::LocalSocket
}

fn not_local(message: &str) -> RpcError {
    RpcError::new(-32003, message).with_data(json!({"reason": "github.write.local_only"}))
}

/// One write call: `gh`'s words, the caller's env (only [`ENV_NAMES`], a token among them), and
/// an absolute directory to run in.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Call {
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    pub cwd: Option<String>,
}

pub(super) fn parse(params: &Value) -> Result<Call, RpcError> {
    let args: Vec<String> = params
        .get("args")
        .and_then(Value::as_array)
        .map(|a| a.iter().map(|w| w.as_str().map(str::to_owned)).collect::<Option<Vec<_>>>())
        .unwrap_or_default()
        .filter(|a| !a.is_empty() && a.len() <= MAX_ARGS)
        .ok_or_else(|| RpcError::invalid_params("args must be gh's words, as strings"))?;
    let mut env = Vec::new();
    if let Some(given) = params.get("env") {
        let given =
            given.as_object().ok_or_else(|| RpcError::invalid_params("env must be an object"))?;
        for (name, value) in given {
            if !ENV_NAMES.contains(&name.as_str()) {
                return Err(RpcError::invalid_params(format!(
                    "env may name only {}; not {name}",
                    ENV_NAMES.join(", ")
                )));
            }
            let value = value
                .as_str()
                .filter(|v| !v.is_empty() && !v.contains(['\0', '\n']))
                .ok_or_else(|| RpcError::invalid_params(format!("env {name} must be a string")))?;
            env.push((name.clone(), value.to_owned()));
        }
    }
    if !env.iter().any(|(n, _)| TOKEN_NAMES.contains(&n.as_str())) {
        return Err(RpcError::new(
            -32602,
            "a write runs with the caller's own GitHub login: send GH_TOKEN (the daemon never lends its own)",
        )
        .with_data(json!({"reason": "github.write.no_token"})));
    }
    let cwd = match str_param(params, "cwd") {
        None => None,
        Some(c) if std::path::Path::new(c).is_absolute() => Some(c.to_owned()),
        Some(_) => return Err(RpcError::invalid_params("cwd must be an absolute path")),
    };
    Ok(Call { args, env, cwd })
}

async fn handle(hub: &Arc<Hub>, conn: &Arc<Conn>, params: &Value) -> Result<Value, RpcError> {
    if !local_only(conn.origin, conn.auth) {
        return Err(not_local("GitHub writes are served only on this daemon's local socket"));
    }
    let mut sessions: Vec<String> = Vec::new();
    let caller = match conn.caller() {
        Some(name) => {
            let session = hub.resolve(name)?;
            // Detects both the current and the last remote-controlled turn.
            if hub.subsession_attach_check(&session).is_err() {
                return Err(not_local("a remote-controlled session cannot run GitHub writes here"));
            }
            sessions.push(session.id.clone());
            sessions.extend(session.read_meta(|m| m.agent_session_id.clone()));
            name.to_owned()
        }
        None => "local".to_owned(),
    };
    let mut call = parse(params)?;
    let mut guard = github_write_leaks::guard_of(params)?;
    let given = judge::override_of(params)?;
    sessions.extend(session_ids(params));
    if let Some(list) = github_write_leaks::private_list() {
        let repo = match github_write_leaks::named_repo(&call.args) {
            Some(r) => Some(r),
            None => github_write_pr_target::repo_of(call.cwd.as_deref()).await,
        };
        guard.private = github_write_leaks::is_private(guard.private, repo.as_deref(), Some(&list));
    }
    github_write_leaks::check(&call.args, call.cwd.as_deref(), &guard, &sessions)?;
    // A bot's squash merge credits enrolled people it misses (fails open; inert with no config).
    coauthors::rewrite(&mut call).await;
    let target = if github_write_pr_target::enabled() {
        github_write_pr_target::check(&call.args, call.cwd.as_deref()).await?
    } else {
        github_write_pr_target::Target { args: std::mem::take(&mut call.args), warning: None }
    };
    call.args = target.args;
    if let Some(path) = judge::judge() {
        judge::check(&path, &call, &given).await?;
    }
    let class = github_pool::write_class_of(&call.args);
    github_pool::admit_write(&caller, class)?;
    let (code, stdout, mut stderr) = run(&call).await?;
    if let Some(warning) = target.warning {
        stderr = format!("cmux-pr-target: warning: {warning}\n{stderr}");
    }
    Ok(json!({
        "exitCode": code,
        "stdout": stdout,
        "stderr": stderr,
        "class": if class == Class::MergeCritical { "merge" } else { "write" },
    }))
}

/// The caller's own session ids it sent (`sessionIds`), checked as the daemon's are.
fn session_ids(params: &Value) -> Vec<String> {
    params
        .get("sessionIds")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

fn capped(bytes: &[u8]) -> String {
    let cut = bytes.len().min(MAX_OUTPUT);
    String::from_utf8_lossy(bytes.get(..cut).unwrap_or(bytes)).into_owned()
}

/// `gh ARGS` with the daemon's GitHub env removed and the caller's put in its place.
async fn run(call: &Call) -> Result<(i32, String, String), RpcError> {
    let mut std_cmd = std::process::Command::new("gh");
    std_cmd.args(&call.args);
    crate::github_broker::login_env(&mut std_cmd, None);
    for (name, value) in &call.env {
        std_cmd.env(name, value);
    }
    if let Some(cwd) = &call.cwd {
        std_cmd.current_dir(cwd);
    }
    let mut cmd = tokio::process::Command::from(std_cmd);
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let failed = |message: String| {
        RpcError::new(-32000, message).with_data(json!({"reason": "github.write.gh_failed"}))
    };
    let out = match tokio::time::timeout(GH_TIMEOUT, cmd.output()).await {
        Err(_) => return Err(failed(format!("gh did not finish in {}s", GH_TIMEOUT.as_secs()))),
        Ok(Err(e)) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(failed("gh is not installed or not on the daemon's PATH".to_owned()));
        }
        // The error names the program or the directory, never the env.
        Ok(Err(e)) => return Err(failed(format!("gh could not run: {e}"))),
        Ok(Ok(out)) => out,
    };
    Ok((out.status.code().unwrap_or(-1), capped(&out.stdout), capped(&out.stderr)))
}

#[path = "github_write_coauthors.rs"]
mod coauthors;

#[path = "github_write_judge.rs"]
mod judge;

#[cfg(all(test, acpmux_tests_server))]
#[path = "github_write_tests.rs"]
mod tests;
