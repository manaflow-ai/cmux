//! That cmux made one particular worktree, recorded in the worktree's own git
//! folder (`<repo>/.git/worktrees/<name>`). git deletes that folder with the
//! worktree (`git worktree remove`, `prune`, an `add --force` over a missing
//! one), so a worktree someone later makes by hand at the same place on the
//! same branch has no record. `branch.<branch>.cmuxBase` outlives the
//! worktree and says only that cmux made the branch.
//!
//! Automatic cleanup (cmux-worktree-care) needs this record outside cmux's
//! own folder, and takes its absence as "not ours". A worktree made before
//! the record existed therefore stays until someone asks for a clean.

use std::io;
use std::path::Path;

/// The record's file in the worktree's git folder.
const MADE_FILE: &str = "cmux-made";

/// Records that cmux made the linked worktree whose own git folder is
/// `git_dir`. Only the run that just added the worktree may call this.
/// Refused for a folder that is not a linked worktree's, such as a main
/// checkout's `.git`.
pub fn record(git_dir: &Path) -> io::Result<()> {
    if !is_file(&git_dir.join("gitdir")) {
        return Err(io::Error::other("not a linked worktree's git folder"));
    }
    // A new file only: never written through a link already there.
    std::fs::File::create_new(git_dir.join(MADE_FILE)).map(drop)
}

/// Whether [`record`] was called for the worktree whose own git folder is
/// `git_dir`. A record that cannot be read is none.
pub fn recorded(git_dir: &Path) -> bool {
    is_file(&git_dir.join(MADE_FILE))
}

fn is_file(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file())
}
