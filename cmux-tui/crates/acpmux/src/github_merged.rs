//! The merge line for a `gh` merge that exited 0: `merged OWNER/REPO#N at <merge oid> (head <oid>)`.
//!
//! `gh pr merge` prints only "Squashed and merged pull request" (and nothing when stdout is not a
//! terminal), so a caller follows each merge with a `gh pr view N --json state,mergeCommit`. A
//! `gh` wrapper on PATH prints this one line on stderr instead (`acpmux gh-merged`,
//! `cli/gh_merged.rs`). A REST `PUT repos/O/R/pulls/N/merge` already answered the oid (`sha`):
//! no read is added there. Only `gh pr merge`, whose answer has no oid, costs one read of the pull
//! request, through the daemon's one poller per machine.
//!
//! [`plan`] is pure: it says which of the two a call is, or that there is no line (not a merge, a
//! help request, `--disable-auto`, a branch name or no number, an answer that is not a merge). A
//! GraphQL `mergePullRequest` sent as `gh api graphql` gets no line here.

use crate::github_content::{Call, parse};
use serde_json::Value;
use std::sync::LazyLock;

/// What a merge call needs for its line.
#[derive(Debug, PartialEq, Eq)]
pub enum Plan {
    /// Not a merge, or nothing can be told for sure: no line.
    Nothing,
    /// The line, from the call's own answer.
    Line(String),
    /// Read `repos/{repo}/pulls/{number}` and hand it to [`line_from_pull`].
    Read { repo: String, number: u64 },
}

/// A pattern that failed to compile matches nothing (no panic: the crash ratchet);
/// `every_pattern_compiles` keeps them all real.
fn re(pattern: &str) -> Option<regex::Regex> {
    regex::Regex::new(pattern).ok()
}

static REST_MERGE_PATH: LazyLock<Option<regex::Regex>> =
    LazyLock::new(|| re(r"^repos/([^/]+/[^/]+)/pulls/(\d+)/merge$"));
static PR_URL: LazyLock<Option<regex::Regex>> =
    LazyLock::new(|| re(r"^https://github\.com/([^/]+/[^/]+)/pull/(\d+)/?$"));
static ORIGIN_URL: LazyLock<Option<regex::Regex>> =
    LazyLock::new(|| re(r"github\.com[:/]([^/\s]+/[^/\s]+?)(\.git)?\s*$"));

#[cfg(test)]
pub(crate) fn patterns_compile() -> bool {
    [&*REST_MERGE_PATH, &*PR_URL, &*ORIGIN_URL].iter().all(|r| r.is_some())
}

/// `merged REPO#N at OID`, with ` (head HEAD)` when the head is known.
pub fn merge_line(repo: &str, number: &str, merge_oid: &str, head: Option<&str>) -> String {
    match head {
        Some(head) => format!("merged {repo}#{number} at {merge_oid} (head {head})"),
        None => format!("merged {repo}#{number} at {merge_oid}"),
    }
}

fn is_sha(v: &str) -> bool {
    v.len() == 40 && v.bytes().all(|b| b.is_ascii_hexdigit())
}

/// The head a merge call is pinned to: `--match-head-commit SHA` (or `=SHA`), or a REST PUT's
/// `sha=` in any form gh takes (`-f sha=X`, `-fsha=X`, `-f=sha=X`, `--field=sha=X`, -F and
/// --raw-field alike). Lowercase, and only a full 40-hex sha.
pub fn merge_pin(args: &[String]) -> Option<String> {
    let input = ["--field", "--raw-field", "-F", "-f"];
    for (i, a) in args.iter().enumerate() {
        let next = args.get(i + 1).map(String::as_str);
        let value = if a == "--match-head-commit" {
            next
        } else if let Some(v) = a.strip_prefix("--match-head-commit=") {
            Some(v)
        } else if input.contains(&a.as_str()) {
            next.and_then(|n| n.strip_prefix("sha="))
        } else if let Some(v) =
            a.strip_prefix("--field=sha=").or_else(|| a.strip_prefix("--raw-field=sha="))
        {
            Some(v)
        } else if !a.starts_with("--") && (a.starts_with("-f") || a.starts_with("-F")) {
            a.get(2..).map(|t| t.trim_start_matches('=')).and_then(|t| t.strip_prefix("sha="))
        } else {
            None
        };
        if let Some(value) = value {
            return is_sha(value).then(|| value.to_ascii_lowercase());
        }
    }
    None
}

fn wants_help(args: &[String]) -> bool {
    args.iter().any(|a| {
        a == "-h"
            || a == "--help"
            || a.to_ascii_lowercase().starts_with("--help=")
            || (a.starts_with('-') && !a.starts_with("--") && a.get(1..2) == Some("h"))
    })
}

fn repo_flag(call: &Call) -> Option<String> {
    call.flags
        .iter()
        .rev()
        .filter(|(f, _)| f == "-R" || f == "--repo")
        .find_map(|(_, v)| v.clone().filter(|v| !v.is_empty()))
}

/// OWNER/REPO from a `git remote get-url origin` answer.
pub fn repo_of_origin(url: &str) -> Option<String> {
    ORIGIN_URL.as_ref()?.captures(url).and_then(|c| c.get(1)).map(|m| m.as_str().to_owned())
}

/// What ARGS (a gh call that exited 0 with stdout OUT) needs for its merge line. `cwd_repo` is
/// the checkout's OWNER/REPO, asked only for a `gh pr merge N` with no `-R`.
pub fn plan(args: &[String], out: &str, cwd_repo: impl FnOnce() -> Option<String>) -> Plan {
    if wants_help(args) {
        return Plan::Nothing;
    }
    let call = parse(args, None);
    if call.words.first().map(String::as_str) == Some("api") && call.method == "PUT" {
        let Some(c) = REST_MERGE_PATH.as_ref().and_then(|r| r.captures(&call.path)) else {
            return Plan::Nothing;
        };
        let (Some(repo), Some(number)) = (c.get(1), c.get(2)) else { return Plan::Nothing };
        // A --jq or --silent answer is not JSON: the caller chose what it prints.
        let Ok(answer) = serde_json::from_str::<Value>(out) else { return Plan::Nothing };
        let merged = answer.get("merged").and_then(Value::as_bool).unwrap_or(false);
        let Some(sha) = answer.get("sha").and_then(Value::as_str) else { return Plan::Nothing };
        if !merged {
            return Plan::Nothing;
        }
        let pin = merge_pin(args);
        return Plan::Line(merge_line(repo.as_str(), number.as_str(), sha, pin.as_deref()));
    }
    let is_merge = call.words.first().map(String::as_str) == Some("pr")
        && call.words.get(1).map(String::as_str) == Some("merge");
    if !is_merge || args.iter().any(|a| a == "--disable-auto") {
        return Plan::Nothing;
    }
    let mut target = call.words.get(2).cloned().unwrap_or_default();
    let mut repo = repo_flag(&call);
    if let Some(c) = PR_URL.as_ref().and_then(|r| r.captures(&target)) {
        repo = c.get(1).map(|m| m.as_str().to_owned());
        target = c.get(2).map(|m| m.as_str().to_owned()).unwrap_or_default();
    }
    // No number (gh's current-branch PR) or a branch name: never guessed.
    if target.is_empty() || !target.bytes().all(|b| b.is_ascii_digit()) {
        return Plan::Nothing;
    }
    let Ok(number) = target.parse::<u64>() else { return Plan::Nothing };
    let Some(repo) = repo.or_else(cwd_repo) else { return Plan::Nothing };
    // -R HOST/OWNER/REPO too: the last two parts.
    let parts: Vec<&str> = repo.split('/').collect();
    let [.., owner, name] = parts.as_slice() else { return Plan::Nothing };
    if owner.is_empty() || name.is_empty() {
        return Plan::Nothing;
    }
    Plan::Read { repo: format!("{owner}/{name}"), number }
}

/// The line from a REST pull request: none unless it is merged with a merge commit (an `--auto`
/// that only queued, or a read that lagged: no line rather than a wrong one).
pub fn line_from_pull(repo: &str, number: u64, pull: &Value) -> Option<String> {
    if !pull.get("merged").and_then(Value::as_bool).unwrap_or(false) {
        return None;
    }
    let oid = pull.get("merge_commit_sha").and_then(Value::as_str).filter(|s| !s.is_empty())?;
    let head = pull.get("head").and_then(|h| h.get("sha")).and_then(Value::as_str);
    Some(merge_line(repo, &number.to_string(), oid, head))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "github_merged_tests.rs"]
mod tests;
