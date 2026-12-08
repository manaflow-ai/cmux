//! Which repositories a bare GitHub id in a chat belongs to: an Actions run (`run 47442234064`), a
//! commit (`3a7bd3e`) or a pull request or issue number (`#123`). Leo 2026-12-05: "i feel like
//! we're not heuristic-ing the github links and previews well enough sometimes?", then of linking
//! nothing when the repository is unclear: "nah i tnink we can find better solulus".
//!
//! The page links an id at once to the repository its words point at (webviews `proseIds.ts`), and
//! asks the host op `ids.resolve` (acpmux `github_rest_op.rs`) which of a few candidate
//! repositories really have it. Each candidate is one small read, all at once, each with the same
//! login every other GitHub op uses (the cmux GitHub App minted for that one repository, else the
//! person's `gh`). This module is the pure part: the request, each probe as a [`Plan`], what an
//! answer means, the cache and the reply.
//!
//! Cost: at most [`MAX_REPOS`] reads per id, and none while the cache holds the answer: a found id
//! for [`FOUND_TTL`], a missing one for [`MISSING_TTL`] (the negative cache), and a read that got
//! no answer (a rate limit, no login) for [`UNKNOWN_TTL`], so a page that asks again and again
//! costs nothing more. The cache holds at most [`CACHE_MAX`] answers.

use crate::github_rest::{Author, Plan, Scope, valid_repo};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::time::{Duration, Instant};

/// The most repositories one id is looked for in.
pub const MAX_REPOS: usize = 6;
/// How long a found id is kept: an id never moves, only its title or state can change.
pub const FOUND_TTL: Duration = Duration::from_secs(60 * 60);
/// How long "not in this repository" is kept (the negative cache).
pub const MISSING_TTL: Duration = Duration::from_secs(10 * 60);
/// How long a read that got no answer waits before it is tried again.
pub const UNKNOWN_TTL: Duration = Duration::from_secs(60);
/// The most answers kept.
pub const CACHE_MAX: usize = 4096;

/// A bare id.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Id {
    /// An Actions run id.
    Run(u64),
    /// A commit, 7 to 40 lowercase hex characters.
    Commit(String),
    /// A pull request or issue number.
    Number(u64),
}

impl Id {
    fn key(&self) -> String {
        match self {
            Self::Run(run) => format!("run:{run}"),
            Self::Commit(sha) => format!("commit:{sha}"),
            Self::Number(number) => format!("number:{number}"),
        }
    }
}

/// One `ids.resolve` request: the id, and the repositories to look in, likeliest first.
#[derive(Debug, Clone, PartialEq)]
pub struct Request {
    pub id: Id,
    pub repos: Vec<String>,
}

/// `{kind: "run"|"commit"|"number", id, repos}` as a [`Request`], or why not. Repositories past
/// [`MAX_REPOS`], and a second spelling of one already listed, are dropped.
pub fn parse(params: &Value) -> Result<Request, String> {
    let raw = match params.get("id") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => return Err("id must be text".to_owned()),
    };
    let digits = |s: &str, min: usize, max: usize| {
        (min..=max).contains(&s.len())
            && s.bytes().all(|b| b.is_ascii_digit())
            && !s.starts_with('0')
    };
    let id = match params.get("kind").and_then(Value::as_str) {
        Some("run") if digits(&raw, 6, 14) => Id::Run(raw.parse().map_err(|_| "bad run")?),
        Some("number") if digits(&raw, 1, 10) => Id::Number(raw.parse().map_err(|_| "bad number")?),
        Some("commit")
            if (7..=40).contains(&raw.len()) && raw.bytes().all(|b| b.is_ascii_hexdigit()) =>
        {
            Id::Commit(raw.to_ascii_lowercase())
        }
        Some("run" | "number" | "commit") => return Err("id does not fit its kind".to_owned()),
        _ => return Err("kind must be run, commit or number".to_owned()),
    };
    let mut repos: Vec<String> = Vec::new();
    for repo in params.get("repos").and_then(Value::as_array).into_iter().flatten() {
        let Some(repo) = repo.as_str().filter(|r| valid_repo(r)) else {
            return Err("repos must be owner/name".to_owned());
        };
        if repos.len() < MAX_REPOS && !repos.iter().any(|kept| kept.eq_ignore_ascii_case(repo)) {
            repos.push(repo.to_owned());
        }
    }
    if repos.is_empty() {
        return Err("repos must name at least one repository".to_owned());
    }
    Ok(Request { id, repos })
}

const COMMIT_QUERY: &str = "query($owner: String!, $name: String!, $sha: String!) { repository(owner: $owner, name: $name) { object(expression: $sha) { ... on Commit { oid url messageHeadline } } } }";
const NUMBER_QUERY: &str = "query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) { issueOrPullRequest(number: $number) { __typename ... on PullRequest { url title state } ... on Issue { url title state } } } }";

/// The one read that says whether `repo` has `id`, as small as GitHub has: a run's own record, a
/// commit's headline, a number's title.
pub fn probe(repo: &str, id: &Id) -> Plan {
    let (owner, name) = repo.split_once('/').unwrap_or((repo, ""));
    let graphql = |scope, query: &str, variables: Value| Plan {
        op: "ids.resolve",
        repo: repo.to_owned(),
        scope,
        method: "POST",
        path: "graphql".to_owned(),
        body: Some(json!({"query": query, "variables": variables})),
        tail: None,
        author: Author::Any,
    };
    match id {
        Id::Run(run) => Plan {
            op: "ids.resolve",
            repo: repo.to_owned(),
            scope: Scope::Checks,
            method: "GET",
            path: format!("repos/{repo}/actions/runs/{run}?exclude_pull_requests=true"),
            body: None,
            tail: None,
            author: Author::Any,
        },
        Id::Commit(sha) => {
            graphql(Scope::Commits, COMMIT_QUERY, json!({"owner": owner, "name": name, "sha": sha}))
        }
        Id::Number(number) => graphql(
            Scope::Pulls,
            NUMBER_QUERY,
            json!({"owner": owner, "name": name, "number": number}),
        ),
    }
}

/// What one repository said about the id.
#[derive(Debug, Clone, PartialEq)]
pub enum Probe {
    Found(Found),
    Missing,
    /// No answer to go by (a rate limit, no login, GitHub away).
    Unknown,
}

/// The id's page in a repository that has it, and what to call it there.
#[derive(Debug, Clone, PartialEq)]
pub struct Found {
    pub url: String,
    pub title: Option<String>,
    /// `open`, `merged`, `success`, `failure`, `in_progress`...: the run's conclusion or status, the
    /// pull request's or issue's state, lowercase; none for a commit.
    pub state: Option<String>,
}

fn words(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(200).collect())
}

/// What GitHub's answer to [`probe`] (`ok`, `status`, `body`) says. A run GitHub says is not there
/// (404), and a commit or number the repository has no object for, are [`Probe::Missing`]; a
/// repository GitHub will not name to this login is missing too (GitHub says 404 for a private
/// one, and the person cannot open the link anyway).
pub fn classify(id: &Id, repo: &str, ok: bool, status: Option<u16>, body: &str) -> Probe {
    if !ok {
        // `gh api` says 404 for a repository or run it cannot see; GraphQL's NOT_FOUND has no data.
        let not_found = status == Some(404)
            || (status.is_none_or(|s| s == 200)
                && serde_json::from_str::<Value>(body).ok().is_some_and(|v| {
                    v.pointer("/errors/0/type").and_then(Value::as_str) == Some("NOT_FOUND")
                }));
        return if not_found { Probe::Missing } else { Probe::Unknown };
    }
    let Ok(value) = serde_json::from_str::<Value>(body) else { return Probe::Unknown };
    match id {
        Id::Run(run) => {
            if value.get("id").and_then(Value::as_u64) != Some(*run) {
                return Probe::Unknown;
            }
            let state = words(&value, "conclusion").or_else(|| words(&value, "status"));
            Probe::Found(Found {
                url: words(&value, "html_url")
                    .filter(|u| u.starts_with("https://github.com/"))
                    .unwrap_or_else(|| format!("https://github.com/{repo}/actions/runs/{run}")),
                title: words(&value, "display_title").or_else(|| words(&value, "name")),
                state: state.map(|s| s.to_ascii_lowercase()),
            })
        }
        Id::Commit(sha) => match value.pointer("/data/repository/object") {
            Some(object) if object.get("oid").is_some() => Probe::Found(Found {
                url: format!(
                    "https://github.com/{repo}/commit/{}",
                    object.get("oid").and_then(Value::as_str).unwrap_or(sha)
                ),
                title: words(object, "messageHeadline"),
                state: None,
            }),
            // A tree or a blob with that prefix is not a commit.
            Some(_) => Probe::Missing,
            None if value.pointer("/data/repository").is_some() => Probe::Missing,
            None => Probe::Unknown,
        },
        Id::Number(number) => match value.pointer("/data/repository/issueOrPullRequest") {
            Some(item) if item.is_object() => Probe::Found(Found {
                url: words(item, "url")
                    .filter(|u| u.starts_with("https://github.com/"))
                    .unwrap_or_else(|| format!("https://github.com/{repo}/issues/{number}")),
                title: words(item, "title"),
                state: words(item, "state").map(|s| s.to_ascii_lowercase()),
            }),
            Some(_) => Probe::Missing,
            None if value.pointer("/data/repository").is_some() => Probe::Missing,
            None => Probe::Unknown,
        },
    }
}

/// Answers by repository and id, each until its time-to-live runs out.
#[derive(Debug, Default)]
pub struct Cache {
    entries: HashMap<(String, String), (Probe, Instant)>,
}

impl Cache {
    fn key(repo: &str, id: &Id) -> (String, String) {
        (repo.to_ascii_lowercase(), id.key())
    }

    /// The kept answer for `repo` and `id`, while it is fresh at `now`.
    pub fn get(&self, repo: &str, id: &Id, now: Instant) -> Option<Probe> {
        let (probe, until) = self.entries.get(&Self::key(repo, id))?;
        (now < *until).then(|| probe.clone())
    }

    /// Keeps `probe` from `now` for its kind's time-to-live; past [`CACHE_MAX`] the stale answers
    /// go first, then the ones that end soonest.
    pub fn put(&mut self, repo: &str, id: &Id, probe: Probe, now: Instant) {
        let ttl = match probe {
            Probe::Found(_) => FOUND_TTL,
            Probe::Missing => MISSING_TTL,
            Probe::Unknown => UNKNOWN_TTL,
        };
        if self.entries.len() >= CACHE_MAX {
            self.entries.retain(|_, (_, until)| *until > now);
        }
        if self.entries.len() >= CACHE_MAX {
            let mut ends: Vec<Instant> = self.entries.values().map(|(_, until)| *until).collect();
            ends.sort_unstable();
            let cut = ends[ends.len() / 4];
            self.entries.retain(|_, (_, until)| *until > cut);
        }
        self.entries.insert(Self::key(repo, id), (probe, now + ttl));
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// The page's answer: every repository that has the id, in the order asked (`candidates`), and the
/// ones that could not say (`unknown`), so the page keeps its own link for those.
pub fn reply(repos: &[String], probes: &[Probe]) -> Value {
    let mut candidates = Vec::new();
    let mut unknown = Vec::new();
    for (repo, probe) in repos.iter().zip(probes) {
        match probe {
            Probe::Found(found) => candidates.push(json!({"repo": repo, "url": found.url,
                "title": found.title, "state": found.state})),
            Probe::Missing => {}
            Probe::Unknown => unknown.push(json!(repo)),
        }
    }
    json!({"candidates": candidates, "unknown": unknown})
}

#[cfg(test)]
#[path = "github_ids_tests.rs"]
mod tests;
