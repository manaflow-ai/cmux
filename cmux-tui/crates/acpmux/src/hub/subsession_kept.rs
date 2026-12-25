//! Rollback guard for a sub-session's new git worktree until the start settles (`hub/subsessions.rs`).

use std::path::PathBuf;
use std::sync::Arc;

/// A sub-session's new worktree (and the folder it was made from) until its
/// start succeeds: dropped before [`KeptWorktree::keep`] (a later refusal,
/// failure, or the parent closing meanwhile), it is removed, off the async
/// runtime.
pub(super) struct KeptWorktree {
    pub(super) folder: PathBuf,
    /// `folder` as its start checked it, held open (unix): removed from that very folder.
    pub(super) held: Option<Arc<std::fs::File>>,
    pub(super) made: crate::subsession_worktree::Worktree,
    pub(super) kept: bool,
    /// A decision trusts `folder` (a person's, an agent's own, or cmux's for a folder it made),
    /// not an auto-trust rule alone (`ensure_folder_trusted`): the worktree is recorded as
    /// trusted too.
    pub(super) source_decided: bool,
}

impl KeptWorktree {
    /// The start succeeded: the worktree stays.
    pub(super) fn keep(mut self) {
        self.kept = true;
    }
}

impl Drop for KeptWorktree {
    fn drop(&mut self) {
        if !self.kept {
            let (folder, held, made) = (self.folder.clone(), self.held.clone(), self.made.clone());
            let remove = move || {
                let at = crate::subsession_worktree::Dir::held(&folder, held.as_deref());
                crate::subsession_worktree::remove_worktree(at, &made);
            };
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                handle.spawn_blocking(remove);
            } else {
                remove();
            }
        }
    }
}
