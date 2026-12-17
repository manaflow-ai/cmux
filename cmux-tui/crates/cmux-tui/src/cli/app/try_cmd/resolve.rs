//! What `cmux app try <PR|branch|sha>` names, as one full commit: a full sha
//! as it is; a PR, a branch or a short sha through GitHub's API, signed in with
//! the person's own `gh` login (or GH_TOKEN / GITHUB_TOKEN) when there is one.
//! When the API cannot answer (the anonymous limit is 60 reads an hour per
//! address), a PR or branch is read from git itself (`git ls-remote`, which
//! no API limit covers). Leo hit the limit on 2026-12-01: "this could all
//! probably made more ergonomic".

use serde_json::Value;

pub(super) const REPO: &str = "manaflow-ai/cmux";
/// Overrides `https://api.github.com` (a test server, a mirror).
pub(super) const API_ENV: &str = "CMUX_APP_TRY_GITHUB_API";
const API: &str = "https://api.github.com";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Spec {
    Commit(String),
    Pull(u64),
    Branch(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Unresolved {
    RateLimited,
    NotFound,
    Other(String),
}

/// `#123`, `123` (up to 6 digits) or a PR url is a PR; 7-40 hex digits a
/// commit; any other git-ref-shaped word a branch.
pub(super) fn classify(text: &str) -> Option<Spec> {
    let text = text.trim();
    let pull_url = format!("https://github.com/{REPO}/pull/");
    let number = text
        .strip_prefix('#')
        .or_else(|| text.strip_prefix(pull_url.as_str()).map(|rest| rest.trim_end_matches('/')));
    if let Some(number) = number {
        return number.parse::<u64>().ok().filter(|n| *n > 0).map(Spec::Pull);
    }
    if !text.is_empty() && text.len() <= 6 && text.bytes().all(|b| b.is_ascii_digit()) {
        return text.parse::<u64>().ok().filter(|n| *n > 0).map(Spec::Pull);
    }
    let lower = text.to_ascii_lowercase();
    if (7..=40).contains(&lower.len()) && lower.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(Spec::Commit(lower));
    }
    let shaped = !text.is_empty()
        && text.len() <= 255
        && !text.starts_with(['-', '/', '.'])
        && !text.ends_with(['/', '.'])
        && !text.contains("..")
        && !text.contains("//")
        && !text.ends_with(".lock")
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"._/-+".contains(&b));
    shaped.then(|| Spec::Branch(text.to_owned()))
}

/// The API path that answers `spec`'s commit; `None` for a full sha.
pub(super) fn api_path(spec: &Spec) -> Option<String> {
    match spec {
        Spec::Commit(sha) if sha.len() == 40 => None,
        Spec::Commit(sha) => Some(format!("/repos/{REPO}/commits/{sha}")),
        Spec::Pull(number) => Some(format!("/repos/{REPO}/pulls/{number}")),
        Spec::Branch(branch) => Some(format!("/repos/{REPO}/commits/{branch}")),
    }
}

/// The full commit in an API answer: a PR's `head.sha`, a commit's `sha`.
pub(super) fn commit_in(spec: &Spec, status: u16, body: &[u8]) -> Result<String, Unresolved> {
    let text = String::from_utf8_lossy(body);
    if matches!(status, 403 | 429) && text.to_ascii_lowercase().contains("rate limit") {
        return Err(Unresolved::RateLimited);
    }
    if matches!(status, 404 | 422) {
        return Err(Unresolved::NotFound);
    }
    if status != 200 {
        return Err(Unresolved::Other(format!("GitHub answered HTTP {status}")));
    }
    let value: Value = serde_json::from_slice(body)
        .map_err(|_| Unresolved::Other("GitHub's answer is not JSON".to_owned()))?;
    let sha = match spec {
        Spec::Pull(_) => value.pointer("/head/sha"),
        Spec::Commit(_) | Spec::Branch(_) => value.get("sha"),
    }
    .and_then(Value::as_str)
    .unwrap_or_default();
    if !cmux_host::updater::channel::lower_hex(sha, 40) {
        return Err(Unresolved::Other("GitHub's answer names no commit".to_owned()));
    }
    if let Spec::Commit(short) = spec
        && !sha.starts_with(short.as_str())
    {
        return Err(Unresolved::NotFound);
    }
    Ok(sha.to_owned())
}

/// `spec`'s full commit: the API first (signed in when the person is), then git's own transport for a
/// PR or branch when the API could not answer.
pub(super) fn resolve(spec: &Spec) -> Result<String, Unresolved> {
    resolve_with(spec, api_get, |name| crate::cli::github_read::ls_remote(REPO, name))
}

/// [`resolve`] with its two readers named, so a test can stub GitHub's API (a 403) and git.
pub(super) fn resolve_with(
    spec: &Spec,
    api: impl Fn(&str) -> Result<(u16, Vec<u8>), String>,
    ls_remote: impl Fn(&str) -> Result<Option<String>, String>,
) -> Result<String, Unresolved> {
    let Some(path) = api_path(spec) else {
        return match spec {
            Spec::Commit(sha) => Ok(sha.clone()),
            Spec::Pull(_) | Spec::Branch(_) => Err(Unresolved::NotFound),
        };
    };
    let answer = api(&path)
        .map_err(Unresolved::Other)
        .and_then(|(status, body)| commit_in(spec, status, &body));
    let Some(git_ref) = git_ref(spec) else { return answer };
    match answer {
        Ok(commit) => Ok(commit),
        // The API names it gone; git would say the same (or name a ref the API refused for cause).
        Err(Unresolved::NotFound) => Err(Unresolved::NotFound),
        Err(refused) => match ls_remote(&git_ref) {
            Ok(Some(commit)) => Ok(commit),
            Ok(None) => Err(Unresolved::NotFound),
            Err(_) => Err(refused),
        },
    }
}

/// The ref git names `spec` by (`refs/pull/N/head`, `refs/heads/BRANCH`); `None` for a commit, which git
/// cannot look up by a short id without fetching.
pub(super) fn git_ref(spec: &Spec) -> Option<String> {
    match spec {
        Spec::Pull(number) => Some(format!("refs/pull/{number}/head")),
        Spec::Branch(branch) => Some(format!("refs/heads/{branch}")),
        Spec::Commit(_) => None,
    }
}

/// One GitHub API GET of `path` under the API base, signed in when the person is (never toward a base
/// someone else named: the token goes to api.github.com alone).
fn api_get(path: &str) -> Result<(u16, Vec<u8>), String> {
    api_get_max(path, 4 << 20)
}

fn api_get_max(path: &str, max: u64) -> Result<(u16, Vec<u8>), String> {
    let named = std::env::var(API_ENV).ok().filter(|value| !value.trim().is_empty());
    let base = named.clone().unwrap_or_else(|| API.to_owned());
    let url = format!("{}{path}", base.trim_end_matches('/'));
    let headers = ["Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2022-11-28"];
    let token = if named.is_none() { crate::cli::github_read::token() } else { None };
    super::live::curl_get_authorized(&url, &headers, token.as_deref(), max)
}

/// Which commits contain `commit`, as far as one GitHub compare of `commit...head` tells:
/// `head`'s relation to it (`ahead`, `identical`, `behind`, `diverged`) and every listed
/// commit that has `commit` among its ancestors (closed over all parents, so a merge's side
/// branch never counts), `commit` included. GitHub lists at most 250 commits per answer:
/// `complete` is false when `head` is further ahead than that, and then only the nearest
/// 250 are known; `head` itself still contains `commit` whenever `status` is `ahead`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Descent {
    pub status: String,
    pub contains: Vec<String>,
    pub complete: bool,
}

impl Descent {
    /// `head` has `commit` in its history (or is it).
    pub(super) fn head_contains(&self) -> bool {
        matches!(self.status.as_str(), "ahead" | "identical")
    }

    /// `built` (a full or 7+ character short commit, as a feed names it) is known to contain
    /// the commit.
    pub(super) fn has(&self, built: &str) -> bool {
        let built = built.trim().to_ascii_lowercase();
        built.len() >= 7
            && built.bytes().all(|b| b.is_ascii_hexdigit())
            && self.contains.iter().any(|sha| sha.starts_with(built.as_str()))
    }
}

/// The compare API path for `commit...head`.
pub(super) fn descent_path(commit: &str, head: &str) -> String {
    format!("/repos/{REPO}/compare/{commit}...{head}")
}

/// The descent of `commit` in a compare answer.
pub(super) fn descent_in(commit: &str, status: u16, body: &[u8]) -> Result<Descent, Unresolved> {
    let text = String::from_utf8_lossy(body);
    if matches!(status, 403 | 429) && text.to_ascii_lowercase().contains("rate limit") {
        return Err(Unresolved::RateLimited);
    }
    if matches!(status, 404 | 422) {
        return Err(Unresolved::NotFound);
    }
    if status != 200 {
        return Err(Unresolved::Other(format!("GitHub answered HTTP {status}")));
    }
    let value: Value = serde_json::from_slice(body)
        .map_err(|_| Unresolved::Other("GitHub's answer is not JSON".to_owned()))?;
    let relation = value.get("status").and_then(Value::as_str).unwrap_or_default().to_owned();
    if !matches!(relation.as_str(), "ahead" | "identical" | "behind" | "diverged") {
        return Err(Unresolved::Other("GitHub's compare names no relation".to_owned()));
    }
    let listed: Vec<(String, Vec<String>)> = value
        .get("commits")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default()
        .iter()
        .filter_map(|entry| {
            let sha = entry.get("sha").and_then(Value::as_str)?.to_ascii_lowercase();
            let parents = entry
                .get("parents")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or_default()
                .iter()
                .filter_map(|parent| parent.get("sha").and_then(Value::as_str))
                .map(str::to_ascii_lowercase)
                .collect();
            Some((sha, parents))
        })
        .collect();
    let commit = commit.to_ascii_lowercase();
    let mut contains = vec![commit];
    // The list is oldest first but not promised in topological order: close to a fixpoint.
    loop {
        let before = contains.len();
        for (sha, parents) in &listed {
            if !contains.contains(sha) && parents.iter().any(|parent| contains.contains(parent)) {
                contains.push(sha.clone());
            }
        }
        if contains.len() == before {
            break;
        }
    }
    let ahead_by = value.get("ahead_by").and_then(Value::as_u64).unwrap_or(0);
    let complete = ahead_by <= listed.len() as u64;
    Ok(Descent { status: relation, contains, complete })
}

/// What GitHub says about which commits up to `head` contain `commit` (one API read, signed in when
/// the person is).
pub(super) fn descent(commit: &str, head: &str) -> Result<Descent, Unresolved> {
    let (status, body) =
        api_get_max(&descent_path(commit, head), 16 << 20).map_err(Unresolved::Other)?;
    descent_in(commit, status, body.as_slice())
}

/// The branch a landed commit's nearest live build is looked for on.
pub(super) const NEAREST_LIVE_HEAD: &str = "feat-cmux-next";
/// How many later commits are asked for a live build (one CDN read each) before giving up.
pub(super) const NEAREST_LIVE_MAX: usize = 60;

/// The oldest later commit on feat-cmux-next whose signed mac-live.json CI published and which
/// contains `commit`, with that file: CI builds one commit per window (base-coalesce), so most landed
/// commits never get a live build of their own, and the next window's build holds them. One GitHub
/// compare, then one CDN read per later commit, oldest first; None when GitHub cannot say or none has one.
pub(super) fn nearest_live(commit: &str, base: &str) -> Option<(String, super::Live)> {
    let descent = descent(commit, NEAREST_LIVE_HEAD).ok()?;
    nearest_live_in(commit, &descent, |sha| read_live(sha, base))
}

/// The testable core of `nearest_live`: the first commit after `commit` in `descent` (oldest first)
/// whose live file `read` finds and verifies. A missing or refused file is passed over.
pub(super) fn nearest_live_in(
    commit: &str,
    descent: &Descent,
    read: impl Fn(&str) -> super::Live,
) -> Option<(String, super::Live)> {
    let commit = commit.to_ascii_lowercase();
    descent.contains.iter().filter(|sha| **sha != commit).take(NEAREST_LIVE_MAX).find_map(|sha| {
        match read(sha) {
            found @ super::Live::Found(_) => Some((sha.clone(), found)),
            super::Live::Missing | super::Live::Refused(_) => None,
        }
    })
}

/// The signed mac-live.json `commit` resolves to under `base`.
pub(super) fn read_live(commit: &str, base: &str) -> super::Live {
    let url = format!("{base}{commit}/mac-live.json");
    match super::live::get_small(&url, super::live::LIVE_MAX_BYTES) {
        Ok(None) => super::Live::Missing,
        Err(error) => super::Live::Refused(error),
        Ok(Some(body)) => {
            match super::live::verify(&body, &cmux_host::updater::channel::trusted_keys(), commit) {
                Ok(payload) => super::Live::Found(Box::new(payload)),
                Err(error) => super::Live::Refused(error),
            }
        }
    }
}

#[cfg(test)]
#[path = "resolve_tests.rs"]
mod tests;
