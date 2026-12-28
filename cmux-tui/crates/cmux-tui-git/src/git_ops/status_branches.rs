//! `git.status` and `git.branches` read-only replies.

use std::path::Path;

use cmux_git::head::Checkout;
use cmux_git::{Repository, refs};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::{GitOpError, clamp, git_failed, open_failed, open_repository, read_cache};
#[cfg(any(test, feature = "test-support"))]
use super::read_probe;

pub const MAX_SMALL_OUTPUT_BYTES: usize = cmux_git::MAX_SMALL_OUTPUT_BYTES;
pub const MAX_STATUS_BYTES: usize = 256 * 1024;
/// Branches `git.branches` returns without a `limit`.
pub const DEFAULT_BRANCH_LIMIT: u64 = 200;

/// `git.status` of `directory`, from the cache while HEAD, the refs and the
/// config are as they were (`read_cache`).
pub fn status_reply(directory: &Path, github: bool) -> Result<Value, GitOpError> {
    let at = directory.to_path_buf();
    read_cache::status(directory, github, move || status(&at, github))
}

/// `git.branches` of the repository `directory` is in.
pub fn branches_reply(
    directory: &Path,
    fields: &serde_json::Map<String, Value>,
) -> Result<Value, GitOpError> {
    let limit = fields.get("limit").and_then(Value::as_u64);
    let (at, fields) = (directory.to_path_buf(), fields.clone());
    read_cache::branches(directory, limit, move || {
        let repository = open_repository(&at, "git.branches")?;
        let root = repository.root.clone();
        let git_dir = repository.git_dir().to_path_buf();
        // Taken before the reads, so a ref that moves during them leaves the
        // answer stale.
        let stamp = read_cache::refs_stamp(&root, &git_dir);
        let value = branches(&at, &repository, &fields)?;
        Ok(read_cache::RefsRead { value, root, git_dir, stamp })
    })
}

/// What HEAD of the checkout `directory` is in is on. A view that shows a
/// branch asks this often and a person waits for it, so it comes from the
/// refs (`cmux_git::head`): no run looks at the work tree's files, whose
/// count would set the cost. `github` adds `github_repo`, the `owner/name`
/// of the upstream's remote (else `origin`) on github.com: one more git run,
/// so only a caller that asks pays it.
pub fn status(directory: &Path, github: bool) -> Result<read_cache::RefsRead, GitOpError> {
    const OPERATION: &str = "git.status";
    #[cfg(any(test, feature = "test-support"))]
    read_probe::ran(read_probe::Read::Status, directory);
    let repository =
        Checkout::open(directory).map_err(|error| open_failed(OPERATION, directory, error))?;
    let root = repository.root().to_path_buf();
    let git_dir = repository.git_dir().to_path_buf();
    // Taken before the reads, so a ref that moves during them leaves the
    // answer stale.
    let stamp = read_cache::refs_stamp(&root, &git_dir);
    let headers = repository.head().map_err(|failure| git_failed(OPERATION, &failure))?;
    let mut value = json!({
        "root":repository.root().to_string_lossy(),
        "detached":headers.branch.is_none(),
        "ahead":clamp(headers.ahead),
        "behind":clamp(headers.behind),
    });
    if let Some(branch) = headers.branch {
        value.set("branch", json!(branch));
    }
    if let Some(head) = headers.head {
        value.set("head", json!(head));
    }
    if github {
        let remote = headers
            .upstream
            .as_deref()
            .and_then(|upstream| upstream.split_once('/'))
            .map_or("origin", |(remote, _)| remote);
        if let Some(repo) = repository.github_repo(remote) {
            value.set("github_repo", json!(repo));
        }
    }
    if let Some(upstream) = headers.upstream {
        value.set("upstream", json!(upstream));
    }
    if let Some((_, base)) = repository.base_branch() {
        value.set("base", json!(base));
    }
    let layout = repository.layout();
    if let Some(main) = layout.main_checkout {
        value.set("worktree", json!({"main_root": main.to_string_lossy()}));
    }
    // A view offers no Commit (git.commit refuses merge_in_progress) and no
    // Apply (git.worktree.apply refuses unmerged) while this is set.
    if let Some(state) = layout.in_progress {
        value.set("in_progress", json!(state));
    }
    Ok(read_cache::RefsRead { value, root, git_dir, stamp })
}

/// Local, then remote branches, with HEAD's branch and the bases a branch
/// diff may compare with (`cmux_git::refs`).
pub fn branches(
    directory: &Path,
    repository: &Repository,
    fields: &serde_json::Map<String, Value>,
) -> Result<Value, GitOpError> {
    #[cfg(any(test, feature = "test-support"))]
    read_probe::ran(read_probe::Read::Branches, directory);
    #[cfg(not(test))]
    let _ = directory;
    let limit = fields.get("limit").and_then(Value::as_u64).unwrap_or(DEFAULT_BRANCH_LIMIT);
    let limit = usize::try_from(limit).unwrap_or(usize::MAX);
    let listing = refs::branches(repository, limit)
        .map_err(|failure| git_failed("git.branches", &failure))?;
    let branches = listing.branches.iter().map(branch_json).collect::<Vec<_>>();
    let suggested = refs::suggested_base(repository)
        .into_iter()
        .map(|base| json!({"name":base.name,"ref":base.reference,"reason":base.reason.as_str()}))
        .collect::<Vec<_>>();
    let mut value = json!({
        "root":repository.root.to_string_lossy(),
        "detached":listing.current.is_none(),
        "branches":branches,
        "truncated":listing.truncated,
        "suggested_bases":suggested,
    });
    if let Some(current) = listing.current {
        value.set("current", json!(current));
    }
    Ok(value)
}

fn branch_json(branch: &refs::BranchRef) -> Value {
    let mut value = json!({
        "name":branch.name,
        "ref":branch.reference,
        "kind":branch.kind.as_str(),
        "commit":branch.commit,
        "current":branch.current,
    });
    if let Some(upstream) = &branch.upstream {
        value.set("upstream", json!(upstream));
    }
    if branch.upstream_gone {
        value.set("upstream_gone", json!(true));
    }
    if let Some(ahead) = branch.ahead {
        value.set("ahead", json!(ahead));
    }
    if let Some(behind) = branch.behind {
        value.set("behind", json!(behind));
    }
    if let Some(committed_at) = branch.committed_at.and_then(|seconds| u32::try_from(seconds).ok())
    {
        value.set("committed_at", json!(committed_at));
    }
    value
}

