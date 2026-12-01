//! Where a Cloud verb takes the caller's cmux credential from (`--token-file`, `--token-command`,
//! the environment, stdin or the signed-in app), kept from the removed inference gateway for
//! `cmux api-tokens`, `cmux hub` and `cmux mcp-servers`.

use std::path::PathBuf;
use std::time::Duration;

use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum TokenSource {
    File(PathBuf),
    Command(String),
    Env,
    /// The caller's held token on stdin (`--token-stdin`): a bare token or `cmux auth token --json`'s object. The app's
    /// Cloud start gate hands over the install token it already holds, so the read mints none (hq#19758: the nested
    /// `auth token` mint could take the gate's whole 10 s bound).
    Stdin,
    App,
}

/// The backend's token and, when its answer names one, the cmux API that issued it (`cmux auth token --json`'s
/// `api_origin`): a verb run by the app with no `--api` (the start gate's `inference gateway status`, hq#15762) asks
/// the API the app is signed in to.
pub(super) async fn backend_credential(
    source: &TokenSource,
    team: Option<&str>,
) -> Result<(String, Option<String>), String> {
    let raw = match source {
        TokenSource::Env => super::api_tokens::env_credential(|key: &str| std::env::var(key).ok())
            .unwrap_or_default(),
        TokenSource::Stdin => {
            use tokio::io::AsyncReadExt;
            let mut raw = String::new();
            tokio::io::stdin()
                .take(64 * 1024)
                .read_to_string(&mut raw)
                .await
                .map_err(|e| format!("cannot read the token on stdin: {e}"))?;
            raw
        }
        TokenSource::File(path) => tokio::fs::read_to_string(path)
            .await
            .map_err(|e| format!("cannot read the token file: {e}"))?,
        TokenSource::Command(cmd) => command_output("/bin/sh", &["-c", cmd]).await?,
        TokenSource::App => {
            let exe = std::env::current_exe().map_err(|e| e.to_string())?;
            // An install token acts only for the team it was minted for: mint it for the gateway's team.
            let mut args = vec!["auth", "token", "--json"];
            if let Some(team) = team {
                args.extend(["--team", team]);
            }
            command_output(&exe.to_string_lossy(), &args).await?
        }
    };
    let (token, issued_by) = credential_answer(&raw);
    if token.is_empty() || token.contains(char::is_whitespace) {
        return Err(
            "no cmux access token (sign in to cmux, or pass --token-file or --token-command)"
                .into(),
        );
    }
    Ok((token, issued_by))
}

/// A token source's answer: a bare token, or `cmux auth token --json`'s object (its `access_token`, and its
/// `api_origin` when it names one).
pub(super) fn credential_answer(raw: &str) -> (String, Option<String>) {
    let raw = raw.trim();
    match serde_json::from_str::<Value>(raw) {
        Ok(Value::Object(o)) => {
            let text = |key: &str| o.get(key).and_then(Value::as_str).map(str::trim);
            (
                text("access_token").unwrap_or_default().to_owned(),
                text("api_origin").filter(|v| !v.is_empty()).map(str::to_owned),
            )
        }
        _ => (raw.to_owned(), None),
    }
}

async fn command_output(program: &str, args: &[&str]) -> Result<String, String> {
    command_output_within(program, args, Duration::from_secs(40)).await
}

/// A command's stdout, or why not, ended at `limit` (killed then).
pub(super) async fn command_output_within(
    program: &str,
    args: &[&str],
    limit: Duration,
) -> Result<String, String> {
    let (program, args) =
        (program.to_owned(), args.iter().map(|a| (*a).to_owned()).collect::<Vec<_>>());
    // A token is far smaller than a pipe's buffer, so the child never blocks on its output while we wait.
    let out = tokio::task::spawn_blocking(move || {
        let mut child = cmux_process::Command::new(&program)
            .args(&args)
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::null())
            .spawn()
            .map_err(|e| format!("cannot run the token command: {e}"))?;
        if child.wait_timeout(limit).map_err(|e| e.to_string())?.is_none() {
            let _ = child.kill();
            let _ = child.wait();
            return Err("the token command timed out".to_owned());
        }
        child.wait_with_output().map_err(|e| format!("cannot run the token command: {e}"))
    })
    .await
    .map_err(|_| "the token command did not finish".to_owned())??;
    if !out.status.success() {
        return Err(format!("the token command failed ({})", out.status));
    }
    String::from_utf8(out.stdout).map_err(|_| "the token command printed non-UTF-8".into())
}
