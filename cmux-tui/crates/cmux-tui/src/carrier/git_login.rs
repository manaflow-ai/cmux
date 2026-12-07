//! Inactive fallback parser retained for egress gate test coverage; silent git
//! credential helper / Keychain scraping is disabled (`secrets.rs` and
//! `github_login_sync.rs` read only `gh`).
#![cfg_attr(not(test), allow(dead_code))]
//!
//! A Mac with no gh login often still pushes to github.com over HTTPS: git's
//! own credential helper (Apple git's `osxkeychain`, Git Credential Manager,
//! `store`) holds a GitHub token for it. Before, such a Mac carried nothing,
//! so the person's first Cloud workspace could not clone a private repository
//! until they installed the cmux GitHub App. Now the carry asks git once,
//! with no prompt of any kind, the way VS Code Remote forwards the local
//! credential manager:
//!
//! - `git credential fill` for `https://github.com` only, with terminal
//!   prompts, askpass and GCM's interactive sign-in turned off, bounded by
//!   [`WAIT`]. Nothing is ever written back: never `approve`, never `reject`
//!   (a reject would delete the person's saved login).
//! - Only a token GitHub issued (`gho_`, `ghp_`, `ghu_`, `github_pat_`) is
//!   considered. A password or another host's secret is dropped here.
//! - GitHub itself must accept it (`GET https://api.github.com/user`, the
//!   token only in `Authorization`) and name the login; a classic token must
//!   have the `repo` scope (RFD 0241: "Without the `repo` scope nothing is
//!   carried: the App serves instead"). Anything else carries nothing.
//!
//! The token stays in this process; the carry seals it to the machine's
//! daemon key like gh's (`carrier/secrets.rs`).

use std::ffi::{OsStr, OsString};
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::Value;
use zeroize::Zeroizing;

use super::github_login_sync::Local;

/// How long git's credential helper may take to answer, and the GitHub check.
pub(super) const WAIT: Duration = Duration::from_secs(10);
/// What `git credential fill` is asked: github.com over HTTPS, nothing more.
const FILL_REQUEST: &[u8] = b"protocol=https\nhost=github.com\n\n";
/// GitHub's REST API.
const GITHUB_API: &str = "https://api.github.com";

/// A token GitHub issued: an OAuth app token (`gho_`, what GCM and gh keep),
/// a classic or fine-grained personal access token, or a GitHub App user
/// token. Never a password.
pub(super) fn is_github_token(value: &str) -> bool {
    const PREFIXES: [&str; 4] = ["gho_", "ghp_", "ghu_", "github_pat_"];
    PREFIXES.iter().any(|prefix| value.len() > prefix.len() + 8 && value.starts_with(prefix))
        && cmux_remote::secrets::files::is_git_host_token(value)
}

/// The `password` of a `git credential fill` answer, when it is a GitHub token.
pub(super) fn token_from_fill(out: &str) -> Option<Zeroizing<String>> {
    out.lines()
        .find_map(|line| line.strip_prefix("password="))
        .map(|token| Zeroizing::new(token.trim_end_matches('\r').to_owned()))
        .filter(|token| is_github_token(token))
}

/// The git to ask: the first on `PATH`, else Homebrew's, else the developer
/// tools' own. Never `/usr/bin/git` on macOS: without the Command Line Tools
/// that stub opens the "install developer tools" dialog, a window the person
/// never asked for. None when no git is installed.
pub(super) fn resolve_git_with(
    path_env: Option<OsString>,
    exists: impl Fn(&Path) -> bool,
) -> Option<PathBuf> {
    let skip = |dir: &Path| cfg!(target_os = "macos") && dir == Path::new("/usr/bin");
    let on_path = path_env
        .iter()
        .flat_map(std::env::split_paths)
        .filter(|dir| !dir.as_os_str().is_empty() && !skip(dir))
        .map(|dir| dir.join("git"));
    let fixed = [
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    ]
    .into_iter()
    .map(PathBuf::from);
    let linux = (!cfg!(target_os = "macos")).then(|| PathBuf::from("/usr/bin/git"));
    on_path.chain(fixed).chain(linux).find(|candidate| exists(candidate))
}

fn is_executable_file(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::metadata(path)
            .is_ok_and(|meta| meta.is_file() && (meta.permissions().mode() & 0o111 != 0))
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}

/// git's saved token for github.com, asked of `git` with no prompt of any
/// kind; `envs` are added to the child's environment (a test's config).
pub(super) fn fill_with(git: &OsStr, envs: &[(&str, &OsStr)]) -> Option<Zeroizing<String>> {
    let mut child = cmux_process::Command::new(git)
        .args(["-c", "credential.interactive=false", "-c", "core.askPass=", "credential", "fill"])
        // No prompt: not in a terminal, not through an askpass program, not
        // through Git Credential Manager's browser or dialog.
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GCM_INTERACTIVE", "never")
        .env_remove("GIT_ASKPASS")
        .env_remove("SSH_ASKPASS")
        // Nothing traces the answer to a file.
        .env("GIT_TRACE", "0")
        .env("GIT_TRACE_CURL", "0")
        .env("GIT_TRACE2", "0")
        .env("GIT_TRACE2_EVENT", "0")
        .env("GIT_TRACE2_PERF", "0")
        .env("GCM_TRACE", "0")
        .envs(envs.iter().copied())
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .spawn()
        .ok()?;
    {
        let mut stdin = child.stdin.take()?;
        stdin.write_all(FILL_REQUEST).ok()?;
        // Dropped here: git reads the end of the request.
    }
    // The Child is owned here: a drop past the wait ends git (and its helper) with it.
    let status = child.wait_timeout(WAIT).ok()??;
    if !status.success() {
        return None;
    }
    let mut out = Zeroizing::new(String::new());
    child.stdout.take()?.take(16 * 1024).read_to_string(&mut out).ok()?;
    token_from_fill(&out)
}

/// What GitHub said of a token: its status, its `X-OAuth-Scopes` header and
/// its body, as a [`Local`] (the same reading as gh's `api -i user`).
pub(super) fn local_from_answer(
    fingerprint: String,
    status: u16,
    scopes: Option<&str>,
    body: &str,
) -> Local {
    let scopes = scopes
        .map(|value| {
            value.split(',').map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned).collect()
        })
        .filter(|list: &Vec<String>| !list.is_empty());
    let login = serde_json::from_str::<Value>(body)
        .ok()
        .and_then(|v| v.get("login").and_then(Value::as_str).map(str::to_owned))
        .filter(|login| super::secrets::is_github_login(login));
    match (status, login) {
        (200, Some(login)) => Local::Valid { login, fingerprint, scopes },
        (401, _) => Local::Rejected { fingerprint },
        _ => Local::Unreachable,
    }
}

/// Ask GitHub (`api`, `https://api.github.com` outside tests) whose token this
/// is: the token rides only in `Authorization`.
pub(super) fn check_at(api: &str, token: &str) -> Local {
    let fingerprint = super::github_login_sync::fingerprint(token);
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread().enable_all().build() else {
        return Local::Unreachable;
    };
    let answer = runtime.block_on(async {
        // The egress gate site (tests/egress_seeded.json).
        let client = cmux_egress::client_builder("cmux_tui::carrier::git_login")
            .timeout(WAIT)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("cmux-tui/", env!("CARGO_PKG_VERSION")))
            .build()
            .ok()?;
        let response = client
            .get(format!("{api}/user"))
            .header("authorization", format!("Bearer {token}"))
            .header("accept", "application/vnd.github+json")
            .send()
            .await
            .ok()?;
        let status = response.status().as_u16();
        let scopes = response
            .headers()
            .get("x-oauth-scopes")
            .and_then(|value| value.to_str().ok())
            .map(str::to_owned);
        let body = response.text().await.unwrap_or_default();
        Some((status, scopes, body))
    });
    match answer {
        Some((status, scopes, body)) => {
            local_from_answer(fingerprint, status, scopes.as_deref(), &body)
        }
        None => Local::Unreachable,
    }
}

/// Whether a checked token may be carried: GitHub accepted it and, for a
/// classic token, it can reach private repositories (`repo`). Fine-grained
/// and App user tokens send no scopes; the machine's own check judges them.
pub(super) fn carryable(local: &Local) -> bool {
    match local {
        Local::Valid { scopes: None, .. } => true,
        Local::Valid { scopes: Some(scopes), .. } => scopes.iter().any(|scope| scope == "repo"),
        _ => false,
    }
}

/// `fill`'s token, checked by `check`: the token with what GitHub said, only
/// when it may be carried. Pure, for tests.
pub(super) fn login_with(
    fill: impl FnOnce() -> Option<Zeroizing<String>>,
    check: impl FnOnce(&str) -> Local,
) -> Option<(Local, Zeroizing<String>)> {
    let token = fill()?;
    let local = check(&token);
    carryable(&local).then_some((local, token))
}

/// This Mac's git login for github.com, checked with GitHub; none when git
/// has none, GitHub refuses it, or it cannot reach private repositories.
pub(super) fn login_here() -> Option<(Local, Zeroizing<String>)> {
    let git = resolve_git_with(std::env::var_os("PATH"), is_executable_file)?;
    login_with(|| fill_with(git.as_os_str(), &[]), |token| check_at(GITHUB_API, token))
}

#[cfg(test)]
#[path = "git_login_tests.rs"]
mod tests;
