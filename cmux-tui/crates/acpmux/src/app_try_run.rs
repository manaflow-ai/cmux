//! `_acpmux/app_try_run`: the composer's `/try` and the command palette's Try actions, run as `cmux try`
//! on this machine (cmux-tui `cli/app/try_cmd.rs`): the same Rust path as the terminal command, with no
//! second implementation. The page never names a command: it sends one typed request, which this turns
//! into the argv after `cmux`, run without a shell. Every field is checked against a short allowlist
//! first, so a call cannot carry a flag or a second command.
//!
//! Leo, 2026-12-01: "but how does it even work/where do i run it from? do i have to run it from teh app?
//! can't i test it against another build/copy on my computer that may or may not already be running?
//! what is the / command in the composer in the app for stuff like that".
//!
//! Unlike a wrap-up card's `customize_run` (a click only), a typed `/try 71655` and Enter is the person's
//! own gesture: the request is person-only (`person_asks`) and the host admits it with a gesture ticket
//! (policy.json `gesture_rules`), so an agent or a page script never starts one.

use serde_json::{Value, json};
use std::time::Duration;

/// The longest a try may run: a copy's first make (a minute for the checkout, then the copy), or a build
/// requested on CI and waited for (copies.rs waits up to 45 minutes).
const TRY_LIMIT: Duration = Duration::from_secs(50 * 60);
/// The longest a list, stop, open, undo or share may run.
const QUICK_LIMIT: Duration = Duration::from_secs(180);

/// Whether `target` is something `cmux try` takes: a PR number (`71655`, `#71655`), a PR link of
/// manaflow-ai/cmux, a commit, a branch, or an https share link. Never a flag, never a control character
/// or a space.
pub(crate) fn valid_target(target: &str) -> bool {
    if target.is_empty() || target.len() > 400 || target.starts_with('-') {
        return false;
    }
    if target.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return false;
    }
    if let Some(rest) = target.strip_prefix("https://") {
        return !rest.is_empty();
    }
    let digits = target.strip_prefix('#').unwrap_or(target);
    if !digits.is_empty() && digits.len() <= 9 && digits.bytes().all(|b| b.is_ascii_digit()) {
        return true;
    }
    !target.contains("..")
        && !target.starts_with(['/', '.'])
        && target.bytes().all(|b| b.is_ascii_alphanumeric() || b"._/+-".contains(&b))
}

/// Whether `which` names copies `cmux try stop|open` takes: `all`, a PR number, or a copy's name.
pub(crate) fn valid_copy(which: &str) -> bool {
    let which = which.strip_prefix('#').unwrap_or(which);
    !which.is_empty()
        && which.len() <= 40
        && !which.starts_with('-')
        && which.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// Whether `app` names another cmux on this Mac for `--app`: an absolute path to a `.app`.
pub(crate) fn valid_app(app: &str) -> bool {
    app.starts_with('/')
        && app.len() <= 1024
        && app.trim_end_matches('/').ends_with(".app")
        && !app.contains("/../")
        && !app.chars().any(char::is_control)
}

/// The argv after `cmux` for the typed request `run` (`{try: VERB, ...}`), or why it is refused.
pub(crate) fn argv(run: &Value) -> Result<Vec<String>, String> {
    let verb = run.get("try").and_then(Value::as_str).unwrap_or_default();
    let text = |key: &str| run.get(key).and_then(Value::as_str).map(str::trim).unwrap_or_default();
    let target = || {
        let target = text("target");
        if valid_target(target) {
            Ok(target.to_owned())
        } else {
            Err("target is a PR number or link, a branch, a commit or a share link".to_owned())
        }
    };
    let which = |words: &mut Vec<String>| -> Result<(), String> {
        let which = text("which");
        if which.is_empty() {
            return Ok(());
        }
        if !valid_copy(which) {
            return Err("which is all, a PR number or a copy's name".to_owned());
        }
        words.push(which.to_owned());
        Ok(())
    };
    let mut out = vec!["try".to_owned()];
    match verb {
        "run" => {
            out.push(target()?);
            // Only spaces are trimmed: a path with a control character (a newline) is refused,
            // never cut down to one that passes.
            let app = run.get("app").and_then(Value::as_str).unwrap_or_default().trim_matches(' ');
            if !app.is_empty() {
                if !valid_app(app) {
                    return Err("app is the full path of another cmux .app on this Mac".to_owned());
                }
                out.extend(["--app".to_owned(), app.to_owned()]);
            }
        }
        "list" => out.push("list".to_owned()),
        "stop" => {
            out.push("stop".to_owned());
            which(&mut out)?;
        }
        "open" => {
            out.push("open".to_owned());
            which(&mut out)?;
        }
        "undo" => out.push("undo".to_owned()),
        "status" => out.push("status".to_owned()),
        "share" => out.extend([target()?, "--share".to_owned()]),
        _ => return Err("try is run, list, stop, open, undo, status or share".into()),
    }
    Ok(out)
}

fn limit_for(run: &Value) -> Duration {
    if run.get("try").and_then(Value::as_str) == Some("run") { TRY_LIMIT } else { QUICK_LIMIT }
}

/// What the person reads from a finished `cmux try`: its words on stdout, and its progress and refusal
/// on stderr (a refusal's last lines say why and what to do).
pub(crate) fn said(ok: bool, stdout: &[u8], stderr: &[u8]) -> String {
    let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).trim().to_owned();
    let (out, err) = (text(stdout), text(stderr));
    let joined = match (ok, out.is_empty(), err.is_empty()) {
        (true, false, _) | (false, false, true) => out,
        (true, true, _) | (false, true, _) => err,
        (false, false, false) => format!("{out}\n{err}"),
    };
    // The end of it: the result and the why are last.
    let chars: Vec<char> = joined.chars().collect();
    chars[chars.len().saturating_sub(6000)..].iter().collect()
}

/// Runs the typed request `params.run`: `{ok, output}` (and `line` for a share), `ok` false with the
/// command's own words when it failed.
pub(crate) async fn run(params: &Value) -> Result<Value, String> {
    let request = params.get("run").unwrap_or(&Value::Null);
    let args = argv(request)?;
    let mut command = tokio::process::Command::new(crate::login_env::cmux_cli());
    command.kill_on_drop(true).args(&args).stdin(std::process::Stdio::null());
    if let Some(socket) = std::env::var_os("CMUX_SOCKET_PATH").filter(|v| !v.is_empty()) {
        command.env("CMUX_SOCKET_PATH", socket);
    }
    let output = tokio::time::timeout(limit_for(request), command.output())
        .await
        .map_err(|_| "cmux try took too long".to_owned())?
        .map_err(|e| format!("cmux try did not start: {e}"))?;
    let ok = output.status.success();
    let output_text = said(ok, &output.stdout, &output.stderr);
    if request.get("try").and_then(Value::as_str) == Some("share") && ok {
        let line = String::from_utf8_lossy(&output.stdout)
            .trim()
            .lines()
            .next()
            .unwrap_or_default()
            .to_owned();
        let note = String::from_utf8_lossy(&output.stderr).trim().to_owned();
        return Ok(json!({"ok": true, "output": note, "line": line}));
    }
    Ok(json!({"ok": ok, "output": output_text}))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "app_try_run_tests.rs"]
mod tests;
