//! The git reads: bounded and confined by `cmux-git` (no hook, filter,
//! fsmonitor or transport from the repository runs). Nothing is written.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

use cmux_git::run::{Override, run_git_within};

const READ: Duration = Duration::from_secs(20);
const MAX_OUTPUT: usize = 8 << 20;

/// One entry of `git worktree list --porcelain -z`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct ListEntry {
    pub path: PathBuf,
    pub branch: Option<String>,
    pub prunable: bool,
}

pub(crate) fn overrides(dir: &Path) -> Result<Vec<Override>, String> {
    cmux_git::filter_overrides(dir).map_err(|f| f.reason())
}

fn read_with(dir: &Path, overrides: &[Override], args: &[&str]) -> Result<Vec<u8>, String> {
    let output = run_git_within(dir, overrides, args, MAX_OUTPUT, READ).map_err(|f| f.reason())?;
    if output.truncated {
        return Err(format!("git {} printed more than {MAX_OUTPUT} bytes", args.join(" ")));
    }
    Ok(output.stdout)
}

fn read(dir: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let ov = overrides(dir)?;
    read_with(dir, &ov, args)
}

/// The repository's worktrees, the main one first.
pub(crate) fn worktrees(root: &Path) -> Result<Vec<ListEntry>, String> {
    Ok(parse_worktree_list(&read(root, &["worktree", "list", "--porcelain", "-z"])?))
}

pub(crate) fn worktrees_with(root: &Path, ov: &[Override]) -> Result<Vec<ListEntry>, String> {
    Ok(parse_worktree_list(&read_with(root, ov, &["worktree", "list", "--porcelain", "-z"])?))
}

/// All local branch names (without `refs/heads/`) in a single `git` call.
/// Returns `None` if the listing fails or exceeds `MAX_OUTPUT`, so callers can fall back.
pub(crate) fn local_branches(root: &Path, ov: &[Override]) -> Option<HashSet<String>> {
    let stdout =
        read_with(root, ov, &["for-each-ref", "--format=%(refname:strip=2)", "refs/heads"]).ok()?;
    let text = String::from_utf8_lossy(&stdout);
    let mut out = HashSet::new();
    for line in text.lines() {
        if !line.is_empty() {
            out.insert(line.to_string());
        }
    }
    Some(out)
}

/// Resolves which commits in `commits` exist as commits in `root`, batching
/// full-length hex OIDs via `git rev-list --no-walk=unsorted --ignore-missing`.
pub(crate) fn existing_commits(root: &Path, ov: &[Override], commits: &[&str]) -> HashSet<String> {
    let mut found = HashSet::new();
    let mut batch: Vec<&str> = Vec::new();
    let mut seen: HashSet<&str> = HashSet::with_capacity(commits.len());
    let mut fallback: Vec<&str> = Vec::new();
    for &commit in commits {
        if commit.is_empty() || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
            continue;
        }
        if !seen.insert(commit) {
            continue;
        }
        if commit.len() == 40 || commit.len() == 64 {
            batch.push(commit);
        } else {
            fallback.push(commit);
        }
    }
    for chunk in batch.chunks(128) {
        let mut args = Vec::with_capacity(chunk.len() + 3);
        args.push("rev-list");
        args.push("--no-walk=unsorted");
        args.push("--ignore-missing");
        args.extend_from_slice(chunk);
        match read_with(root, ov, &args) {
            Ok(stdout) => {
                for line in String::from_utf8_lossy(&stdout).lines() {
                    let oid = line.trim();
                    if !oid.is_empty() {
                        found.insert(oid.to_ascii_lowercase());
                    }
                }
            }
            Err(_) => {
                fallback.extend_from_slice(chunk);
            }
        }
    }
    for commit in fallback {
        if has_commit_with(root, ov, commit) {
            found.insert(commit.to_ascii_lowercase());
        }
    }
    found
}

fn has_commit_with(root: &Path, ov: &[Override], commit: &str) -> bool {
    if commit.is_empty() || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
        return false;
    }
    let spec = format!("{commit}^{{commit}}");
    read_with(root, ov, &["cat-file", "-e", &spec]).is_ok()
}

pub(crate) fn has_branch_with(root: &Path, ov: &[Override], branch: &str) -> bool {
    let reference = format!("refs/heads/{branch}");
    read_with(root, ov, &["show-ref", "--verify", "--quiet", &reference]).is_ok()
}

pub(crate) fn parse_worktree_list(bytes: &[u8]) -> Vec<ListEntry> {
    let mut entries = Vec::new();
    let mut current: Option<ListEntry> = None;
    for record in bytes.split(|b| *b == 0) {
        let text = String::from_utf8_lossy(record);
        if text.is_empty() {
            entries.extend(current.take());
            continue;
        }
        let (key, value) = text.split_once(' ').unwrap_or((&text, ""));
        if key == "worktree" {
            entries.extend(current.take());
            current = Some(ListEntry { path: PathBuf::from(value), ..ListEntry::default() });
            continue;
        }
        let Some(entry) = current.as_mut() else { continue };
        match key {
            "branch" => entry.branch = value.strip_prefix("refs/heads/").map(str::to_string),
            "prunable" => entry.prunable = true,
            _ => {}
        }
    }
    entries.extend(current);
    entries
}

#[cfg(test)]
#[path = "git_tests.rs"]
mod tests;
