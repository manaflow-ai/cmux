//! Pure daemon git, worktree, diff, fingerprint, listing, read-cache,
//! checkpoint, and setup engine extracted from `cmux-tui-core`.

pub mod checkpoint;
pub mod commit_args;
pub mod diff;
pub mod diff_pages;
pub mod error;
pub mod files;
#[cfg(all(test, unix))]
mod files_stress_tests;
pub mod fingerprint;
pub mod list;
pub mod pr_review_github;
pub mod read_cache;
#[cfg(all(test, unix))]
mod read_cache_tests;
#[cfg(any(test, feature = "test-support"))]
pub mod read_probe;
pub mod status_branches;
pub mod user_run;
pub mod work_tree_entry;
pub mod worktree_include;
pub mod worktree_setup;

pub use cmux_git::{OpenError, Repository, parse, refs, run, write_run};
pub use error::{GitOpError, clamp, git_failed, not_a_repository, open_failed, open_repository};
pub use status_branches::{
    DEFAULT_BRANCH_LIMIT, MAX_SMALL_OUTPUT_BYTES, MAX_STATUS_BYTES, branches, branches_reply,
    status, status_reply,
};
