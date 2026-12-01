//! Reading manaflow-ai/cmux on GitHub without the anonymous API limit (60 reads an hour per address,
//! which a shared office or fleet address runs out of in minutes): the person's own sign-in for the API,
//! and git's transport, which no API limit covers, for a PR's or branch's head. Leo, 2026-12-01, after
//! `cmux app try` answered "GitHub's API refused this unauthenticated read": "this could all probably
//! made more ergonomic".
//!
//! The token is the person's: GH_TOKEN, else GITHUB_TOKEN, else `gh auth token` (the `gh` login). It is
//! sent to api.github.com alone and never printed or put in an argument list another process can read.

use std::sync::OnceLock;

use cmux_process::{Command as Process, Stdio};

/// Set to `1` and no token is read (tests, or a person who wants anonymous reads).
pub(crate) const NO_TOKEN_ENV: &str = "CMUX_GITHUB_NO_TOKEN";
/// Overrides `https://github.com` for git's reads (a test's local repository, a mirror).
pub(crate) const GIT_BASE_ENV: &str = "CMUX_GITHUB_GIT_BASE";
const GIT_BASE: &str = "https://github.com";

/// The person's GitHub token, read once per process: the environment's, else `gh`'s login.
pub(crate) fn token() -> Option<String> {
    static TOKEN: OnceLock<Option<String>> = OnceLock::new();
    TOKEN
        .get_or_init(|| {
            if std::env::var(NO_TOKEN_ENV).is_ok_and(|value| value == "1") {
                return None;
            }
            token_from(
                std::env::var("GH_TOKEN").ok(),
                std::env::var("GITHUB_TOKEN").ok(),
                gh_token,
            )
        })
        .clone()
}

/// The first token there is: GH_TOKEN, GITHUB_TOKEN, then `gh` (asked only when neither is set).
pub(crate) fn token_from(
    gh_env: Option<String>,
    github_env: Option<String>,
    gh: impl FnOnce() -> Option<String>,
) -> Option<String> {
    [gh_env, github_env]
        .into_iter()
        .flatten()
        .map(|token| token.trim().to_owned())
        .find(|token| plausible(token))
        .or_else(|| gh().filter(|token| plausible(token)))
}

/// A token is one word of visible ASCII: anything else is not sent as a header.
fn plausible(token: &str) -> bool {
    !token.is_empty() && token.len() <= 512 && token.bytes().all(|b| b.is_ascii_graphic())
}

fn gh_token() -> Option<String> {
    let output = Process::new("gh")
        .args(["auth", "token", "--hostname", "github.com"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    Some(String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

/// The commit `git_ref` (`refs/pull/N/head`, `refs/heads/B`) of `repo` points at, through `git ls-remote`:
/// `Ok(None)` when the repository has no such ref, `Err` when git could not ask.
pub(crate) fn ls_remote(repo: &str, git_ref: &str) -> Result<Option<String>, String> {
    let base = std::env::var(GIT_BASE_ENV)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| GIT_BASE.to_owned());
    ls_remote_at(&base, repo, git_ref)
}

/// [`ls_remote`] against `base` (`https://github.com`, or a test's `file://` folder).
pub(crate) fn ls_remote_at(base: &str, repo: &str, git_ref: &str) -> Result<Option<String>, String> {
    let url = format!("{}/{repo}.git", base.trim_end_matches('/'));
    let output = Process::new("git")
        .args(["ls-remote", "--", &url, git_ref])
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("git: {error}"))?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).trim().to_owned());
    }
    Ok(commit_listed(&String::from_utf8_lossy(&output.stdout), git_ref))
}

/// The commit `git ls-remote` lists for exactly `git_ref`.
pub(crate) fn commit_listed(listing: &str, git_ref: &str) -> Option<String> {
    listing.lines().find_map(|line| {
        let (sha, name) = line.split_once('\t')?;
        let sha = sha.trim().to_ascii_lowercase();
        (name.trim() == git_ref && sha.len() == 40 && sha.bytes().all(|b| b.is_ascii_hexdigit()))
            .then_some(sha)
    })
}

#[cfg(test)]
#[path = "github_read_tests.rs"]
mod tests;
