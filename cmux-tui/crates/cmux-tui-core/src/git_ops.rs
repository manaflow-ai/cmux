//! `git.diff`, `git.fingerprint`, `git.status`, `git.branches`, `git.files.search` and `git.files.list`: read-only
//! git reads of the repository a path or a terminal's working directory is in. The session host answers them
//! without store state; a connection's request runs git on the daemon's git lane
//! (`server/git_lane.rs`), never on the connection's reader thread,
//! bounded by a deadline and output limits. `git.status` reads the refs only
//! (`cmux_git::head`), not the work tree. `git.fingerprint` says if a diff is
//! still current without making it (`fingerprint`). `git.checkpoint.*` captures
//! immutable checkpoints through a separate write runner (`checkpoint`).
//! `git.commit` and `git.push` are the user's own actions and run git in the
//! user's environment (`user_run`), keyed in the mutation ledger
//! (`mutation`), and so do `git.worktree.create`, a chat's own worktree
//! (`worktree`), and `git.worktree.apply`, which brings its work back to the
//! main checkout (`worktree_apply`), and `git.worktree.remove`, its cleanup
//! (`worktree_remove`). `git.worktree.setup` reads a repository's worktree
//! recipe and a worktree's setup run (`worktree_setup`). `project.actions.list`
//! reads a project's `.cmux/actions.json` with the global actions (`project_actions`). `diff.comments.*`
//! keeps the diff page's review comments per worktree root until they are
//! sent (`diff_comments`). `git.review.*` reviews a GitHub pull request
//! from its link in a worktree of its own, with those comments as its
//! drafts (`pr_review`). The pure git pieces (bounded runs, the repository
//! handle, parsers, diff scopes and branch refs) live in the `cmux-git`
//! crate, which the diff sidecar links too.


mod checkpoint;
mod commit;
pub(self) use cmux_tui_git::git_ops::commit_args;
pub(self) use cmux_tui_git::git_ops::diff;
mod diff_comments;
pub(self) use cmux_tui_git::git_ops::diff_pages;
pub(self) use cmux_tui_git::git_ops::files;
pub(self) use cmux_tui_git::git_ops::fingerprint;
mod journal;
pub(self) use cmux_tui_git::git_ops::list;
mod mutation;
mod pr_review;
mod project_actions;
mod push;
pub(self) use cmux_tui_git::git_ops::read_cache;
mod target;
pub(self) use cmux_tui_git::git_ops::user_run;
pub(self) use cmux_tui_git::git_ops::work_tree_entry;
mod worktree;
mod worktree_apply;
pub(self) use cmux_tui_git::git_ops::worktree_include;
mod worktree_recipe;
mod worktree_remove;
mod worktree_setup;

pub(crate) use pr_review::POST as REVIEW_POST_OPERATION;

use std::path::Path;
use std::sync::Arc;

use cmux_git::run::GitFailure;
use cmux_git::{OpenError, Repository, run, write_run};
use serde_json::Value;

use crate::Mux;
use crate::resource::{ResourceError, ResourceOperation};
use crate::resource_router::ParsedResourceRequest;

const MAX_SMALL_OUTPUT_BYTES: usize = cmux_git::MAX_SMALL_OUTPUT_BYTES;
const MAX_STATUS_BYTES: usize = 256 * 1024;
/// Branches `git.branches` returns without a `limit`.

/// Advertised in identify: the session host owns `git.checkpoint.create`,
/// `get`, `list`, `pin` and `unpin`.
pub(crate) const CHECKPOINTS_CAPABILITY: &str = "git-checkpoints-v1";

/// Advertised in identify: the session host answers `git.files.search`.
pub(crate) const FILES_SEARCH_CAPABILITY: &str = "git-files-search-v1";

/// Advertised in identify: the session host answers `git.files.list`.
pub(crate) const FILES_LIST_CAPABILITY: &str = "git-files-list-v1";

/// Advertised in identify: the session host answers `git.fingerprint`.
pub(crate) const FINGERPRINT_CAPABILITY: &str = "git-fingerprint-v1";

/// Advertised in identify: the session host owns `diff.comments.list`,
/// `save` and `delete`.
pub(crate) const DIFF_COMMENTS_CAPABILITY: &str = diff_comments::CAPABILITY;

/// Advertised in identify: the session host owns `git.review.start`,
/// `comment` and `post`.
pub(crate) const REVIEW_CAPABILITY: &str = pr_review::CAPABILITY;

/// Advertised in identify: the session host answers `diff.comments.send`.
pub(crate) const DIFF_COMMENTS_SEND_CAPABILITY: &str = diff_comments::SEND_CAPABILITY;

/// Advertised in identify: the session host keeps review threads.
pub(crate) const DIFF_COMMENTS_THREADS_CAPABILITY: &str = diff_comments::THREADS_CAPABILITY;

/// Advertised in identify: the session host answers `git.branches`.
pub(crate) const BRANCHES_CAPABILITY: &str = "git-branches-v1";

/// Advertised in identify: the session host owns `git.commit`.
pub(crate) const COMMIT_CAPABILITY: &str = "git-commit-v1";

/// Advertised in identify: the session host owns `git.push`.
pub(crate) const PUSH_CAPABILITY: &str = "git-push-v1";

/// Advertised in identify: the session host owns `git.worktree.create`.
pub(crate) const WORKTREE_CAPABILITY: &str = "git-worktree-v1";

/// Advertised in identify: the session host owns `git.worktree.apply`.
pub(crate) const WORKTREE_APPLY_CAPABILITY: &str = "git-worktree-apply-v1";

/// Advertised in identify: the session host owns `git.worktree.remove`.
pub(crate) const WORKTREE_REMOVE_CAPABILITY: &str = "git-worktree-remove-v1";

/// Advertised in identify: a new worktree is set up from the project's
/// recipe, and the session host answers `git.worktree.setup`.
pub(crate) const WORKTREE_SETUP_CAPABILITY: &str = "git-worktree-setup-v1";

/// Advertised in identify: a repository recipe's setup waits for the
/// person's approval, and the session host answers `git.worktree.setup.run`.
pub(crate) const WORKTREE_SETUP_RUN_CAPABILITY: &str = "git-worktree-setup-run-v1";

pub(crate) fn handles(operation: ResourceOperation) -> bool {
    matches!(
        operation,
        ResourceOperation::GitDiff
            | ResourceOperation::GitStatus
            | ResourceOperation::GitBranches
            | ResourceOperation::GitFilesSearch
            | ResourceOperation::GitFilesList
            | ResourceOperation::GitFingerprint
            | ResourceOperation::GitCommit
            | ResourceOperation::GitPush
            | ResourceOperation::GitWorktreeCreate
            | ResourceOperation::GitWorktreeApply
            | ResourceOperation::GitWorktreeRemove
            | ResourceOperation::GitWorktreeSetup
            | ResourceOperation::GitWorktreeSetupRun
            | ResourceOperation::ProjectActionsList
    ) || checkpoint::handles(operation)
        || diff_comments::handles(operation)
        || pr_review::handles(operation)
}

pub(crate) fn dispatch(
    mux: &Arc<Mux>,
    request: ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    debug_assert!(handles(request.envelope.operation));
    if checkpoint::handles(request.envelope.operation) {
        return checkpoint::dispatch(mux, request);
    }
    if diff_comments::handles(request.envelope.operation) {
        return diff_comments::dispatch(mux, &request);
    }
    let changed = match request.envelope.operation {
        // A review's start fetches and makes a worktree: it moves refs too.
        operation if pr_review::handles(operation) => Some(pr_review::dispatch(mux, &request)),
        ResourceOperation::GitCommit => Some(commit::dispatch(mux, &request)),
        ResourceOperation::GitPush => Some(push::dispatch(mux, &request)),
        ResourceOperation::GitWorktreeCreate => Some(worktree::dispatch(mux, &request)),
        ResourceOperation::GitWorktreeApply => Some(worktree_apply::dispatch(mux, &request)),
        ResourceOperation::GitWorktreeRemove => Some(worktree_remove::dispatch(mux, &request)),
        ResourceOperation::GitWorktreeSetup => return worktree_setup::dispatch(mux, &request),
        ResourceOperation::GitWorktreeSetupRun => {
            return worktree_setup::dispatch_run(mux, &request);
        }
        ResourceOperation::ProjectActionsList => return project_actions::dispatch(mux, &request),
        _ => None,
    };
    if let Some(result) = changed {
        // The daemon moved a repository itself (also when the run failed
        // part way): every cached read is read again before its next answer.
        read_cache::invalidate_all();
        return result;
    }
    let operation = match request.envelope.operation {
        ResourceOperation::GitDiff => "git.diff",
        ResourceOperation::GitStatus => "git.status",
        ResourceOperation::GitBranches => "git.branches",
        ResourceOperation::GitFilesSearch => "git.files.search",
        ResourceOperation::GitFilesList => "git.files.list",
        ResourceOperation::GitFingerprint => "git.fingerprint",
        other => unreachable!("git_ops does not handle {other:?}"),
    };
    let directory = target::directory(mux, &request, operation)?;
    if operation == "git.status" {
        let github = request.fields.get("github").and_then(Value::as_bool).unwrap_or(false);
        return cmux_tui_git::git_ops::status_reply(&directory, github).map_err(ResourceError::from);
    }
    if operation == "git.fingerprint" {
        return fingerprint::read(&directory, &request.fields).map_err(ResourceError::from);
    }
    if operation == "git.branches" {
        return cmux_tui_git::git_ops::branches_reply(&directory, &request.fields).map_err(ResourceError::from);
    }
    if operation == "git.files.list" {
        // A folder in no repository still lists, from the disk: git only adds to a file tree.
        return match Repository::open(&directory) {
            // The home folder's repository holds every folder of the home
            // folder: its listing would walk all of them (`cmux_git::home`).
            Ok(repository) if !repository.lists_untracked() => {
                list::list_folder(&directory, &request.fields).map_err(ResourceError::from)
            }
            Ok(repository) => list::list(&repository, &directory, &request.fields).map_err(ResourceError::from),
            Err(OpenError::NotARepository) => list::list_folder(&directory, &request.fields).map_err(ResourceError::from),
            Err(error) => Err(open_failed(operation, &directory, error)),
        };
    }
    let repository = open_repository(&directory, operation)?;
    match operation {
        "git.diff" => diff::read(&repository, &request.fields).map_err(ResourceError::from),
        _ => files::search(&repository, &directory, &request.fields).map_err(ResourceError::from),
    }
}

/// The repository `directory` is in, as `operation`'s errors.
fn open_repository(directory: &Path, operation: &'static str) -> Result<Repository, ResourceError> {
    Repository::open(directory).map_err(|error| open_failed(operation, directory, error))
}

fn open_failed(operation: &'static str, directory: &Path, error: OpenError) -> ResourceError {
    match error {
        OpenError::NotARepository => not_a_repository(operation, directory),
        OpenError::Git(failure) => git_failed(operation, &failure),
    }
}


fn not_a_repository(operation: &'static str, directory: &Path) -> ResourceError {
    cmux_tui_git::git_ops::not_a_repository(operation, directory).into()
}

fn git_failed(operation: &'static str, failure: &GitFailure) -> ResourceError {
    cmux_tui_git::git_ops::git_failed(operation, failure).into()
}

impl From<cmux_tui_git::git_ops::GitOpError> for ResourceError {
    fn from(error: cmux_tui_git::git_ops::GitOpError) -> Self {
        match error {
            cmux_tui_git::git_ops::GitOpError::OperationFailed { operation, reason, extra } => {
                ResourceError::operation_failed(operation, reason, extra)
            }
            cmux_tui_git::git_ops::GitOpError::ValidationInvalid { field, message } => {
                ResourceError::validation_invalid(field.as_deref(), message)
            }
            cmux_tui_git::git_ops::GitOpError::NotFound { kind, id } => {
                ResourceError::not_found(&kind, &id)
            }
        }
    }
}
