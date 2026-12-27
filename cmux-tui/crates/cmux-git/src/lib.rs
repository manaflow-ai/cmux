//! The git code cmux runs, shared by the session host's `git.*` operations
//! (cmux-tui-core) and the diff sidecar (Native/DiffSidecar).
//!
//! Every function is synchronous and runs git as a child process: `run` for
//! bounded reads, `write_run` for checkpoint writes. A [`Repository`] is a
//! repository's top level plus the config overrides every read carries.
//! `parse` reads git's machine output, `diff` turns a scope into the
//! revisions to compare, `refs` lists branches and suggests a base, and
//! `head` reads what HEAD is on without a look at the work tree, and `home`
//! keeps every read of the home folder's own repository to its tracked files.
//!
//! The crate has no terminal, store or protocol types. Errors are its own
//! enums; callers map them to their wire errors.

pub mod diff;
#[cfg(unix)]
pub mod harness_head;
pub mod head;
pub mod home;
pub mod index;
#[cfg(unix)]
pub mod native_hook;
mod own_work_tree;
pub mod parse;
#[cfg(test)]
#[path = "parse_differential_tests.rs"]
mod parse_differential_tests;
/// The parsers `parse` replaced, kept as its differential oracle (tests and the fuzz crate).
#[cfg(any(test, feature = "reference"))]
#[doc(hidden)]
pub mod parse_reference;
pub mod refs;
mod repository;
pub mod run;
#[cfg(unix)]
pub mod secrets;
#[cfg(unix)]
pub mod sync_barrier;
pub mod unasked;
pub mod worktree_made;
pub mod worktree_root;
pub mod write_run;

pub use own_work_tree::two_folders;
pub use repository::{
    OpenError, Repository, filter_overrides, in_progress, main_checkout_of, main_root,
    overrides_in_git_dir, overrides_of_checkout,
};

/// The output limit for a run whose result is a line or a few names.
pub const MAX_SMALL_OUTPUT_BYTES: usize = 64 * 1024;
