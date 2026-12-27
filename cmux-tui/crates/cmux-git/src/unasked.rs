//! A git read of a folder that nobody asked for: at a turn's end, before a sleep, in a clean-up
//! pass. The folder's repository may be anyone's, and its settings name programs that a plain
//! `git status` or `git diff` starts.

use std::path::Path;
use std::time::{Duration, Instant};

use crate::repository::{OpenError, Repository, remaining};
use crate::run::{GitFailure, GitOutput, run_git_within};

/// Runs `git <arguments>` in `directory`, which is inside a work tree, for at most `bound`,
/// keeping at most `max_stdout` bytes. No program that the repository or a checked-out submodule
/// names runs: [`crate::run::confine_read`], every filter driver blanked at any depth, and no
/// external diff or textconv. The person's own filters are off too, so a Git LFS file whose times
/// changed can show as modified.
pub fn read(
    directory: &Path,
    arguments: &[&str],
    max_stdout: usize,
    bound: Duration,
) -> Result<GitOutput, GitFailure> {
    let deadline = Instant::now() + bound;
    let repository = Repository::open_within(directory, deadline)
        .and_then(|repository| repository.with_submodule_filters().map_err(OpenError::Git))
        .map_err(|error| match error {
            OpenError::NotARepository => GitFailure::Exit(error.to_string()),
            OpenError::Git(failure) => failure,
        })?;
    let mut confined = arguments.to_vec();
    if confined.first() == Some(&"diff") {
        confined.splice(1..1, ["--no-ext-diff", "--no-textconv"]);
    }
    let left = remaining(Some(deadline));
    run_git_within(directory, &repository.overrides, &confined, max_stdout, left)
}

/// [`read`]'s whole output, `None` when it failed or is longer than 16 MiB.
pub fn read_all(directory: &Path, arguments: &[&str], bound: Duration) -> Option<Vec<u8>> {
    let output = read(directory, arguments, 16 * 1024 * 1024, bound).ok()?;
    (!output.truncated).then_some(output.stdout)
}
