//! What `cmux app try <PR|branch|sha>` names, as one full commit: a full sha
//! as it is; a PR, a branch or a short sha through GitHub's public API
//! (unauthenticated, 60 reads an hour per address).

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

/// `spec`'s full commit.
pub(super) fn resolve(spec: &Spec) -> Result<String, Unresolved> {
    let Some(path) = api_path(spec) else {
        return match spec {
            Spec::Commit(sha) => Ok(sha.clone()),
            Spec::Pull(_) | Spec::Branch(_) => Err(Unresolved::NotFound),
        };
    };
    let url = format!("{}{path}", api_base());
    let headers = ["Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2022-11-28"];
    let (status, body) =
        super::live::curl_get(&url, &headers, 4 << 20).map_err(Unresolved::Other)?;
    commit_in(spec, status, &body)
}

/// The PR a commit came from, as GitHub's commit-to-PR index lists it: its number and, once it
/// merged, the commit it landed as on the base (which CI builds; a PR branch's own commits it never
/// does). `merged` is `None` for an open PR, and for a commit that is the landing itself.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Landing {
    pub pull: u64,
    pub open: bool,
    pub merged: Option<String>,
}

/// The commit-to-PR API path for `commit`.
pub(super) fn pulls_path(commit: &str) -> String {
    format!("/repos/{REPO}/commits/{commit}/pulls")
}

/// The PR `commit` came from in a commit-to-PR answer: a merged PR first (its landing is a commit
/// on the base), else an open one; `None` when it names neither.
pub(super) fn landing_in(
    commit: &str,
    status: u16,
    body: &[u8],
) -> Result<Option<Landing>, Unresolved> {
    let text = String::from_utf8_lossy(body);
    if matches!(status, 403 | 429) && text.to_ascii_lowercase().contains("rate limit") {
        return Err(Unresolved::RateLimited);
    }
    if matches!(status, 404 | 422) {
        return Ok(None);
    }
    if status != 200 {
        return Err(Unresolved::Other(format!("GitHub answered HTTP {status}")));
    }
    let value: Value = serde_json::from_slice(body)
        .map_err(|_| Unresolved::Other("GitHub's answer is not JSON".to_owned()))?;
    let commit = commit.to_ascii_lowercase();
    let pulls = value.as_array().map(Vec::as_slice).unwrap_or_default();
    let landing = |pull: &Value| {
        let number = pull.get("number").and_then(Value::as_u64).filter(|n| *n > 0)?;
        let open = pull.get("state").and_then(Value::as_str) == Some("open");
        let merged = pull
            .get("merged_at")
            .and_then(Value::as_str)
            .filter(|at| !at.is_empty())
            .and(pull.get("merge_commit_sha").and_then(Value::as_str))
            .map(str::to_ascii_lowercase)
            .filter(|sha| cmux_host::updater::channel::lower_hex(sha, 40) && *sha != commit);
        Some(Landing { pull: number, open, merged })
    };
    let all: Vec<Landing> = pulls.iter().filter_map(landing).collect();
    Ok(all
        .iter()
        .find(|landing| landing.merged.is_some())
        .or_else(|| all.iter().find(|landing| landing.open))
        .cloned())
}

/// The PR `commit` came from (one public API read).
pub(super) fn landing(commit: &str) -> Result<Option<Landing>, Unresolved> {
    let url = format!("{}{}", api_base(), pulls_path(commit));
    let headers = ["Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2022-11-28"];
    let (status, body) =
        super::live::curl_get(&url, &headers, 4 << 20).map_err(Unresolved::Other)?;
    landing_in(commit, status, &body)
}

fn api_base() -> String {
    std::env::var(API_ENV)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .map_or_else(|| API.to_owned(), |base| base.trim_end_matches('/').to_owned())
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

/// What GitHub says about which commits up to `head` contain `commit` (one public API read).
pub(super) fn descent(commit: &str, head: &str) -> Result<Descent, Unresolved> {
    let url = format!("{}{}", api_base(), descent_path(commit, head));
    let headers = ["Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2022-11-28"];
    let (status, body) =
        super::live::curl_get(&url, &headers, 16 << 20).map_err(Unresolved::Other)?;
    descent_in(commit, status, body.as_slice())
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
