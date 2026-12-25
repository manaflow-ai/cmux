//! Whether cmux made a worktree. A pass nobody asked for acts only on those
//! (`pass::Options::made`): a worktree someone made by hand, with a script or
//! with another program looks just as finished, and is theirs to remove
//! (cmux#85944). The evidence is what the makers leave:
//!
//! - its place, `~/.cmux/worktrees/<project>/<name>`: cmux's own folder;
//! - in one of the other places cmux puts them
//!   (`<repo>/.claude/worktrees/<name>`, which Claude Code uses too, and
//!   `<worktrees.location>/<project>/<name>`, which can be any folder of the
//!   person's): the record cmux leaves in the private git folder of each
//!   worktree it makes ([`cmux_git::worktree_made`]), and its branch's
//!   `cmuxBase` in the repository's config on a branch that ends in the
//!   folder's name;
//! - the owner record of the session that made it, in its private git folder
//!   ([`crate::owner`]).
//!
//! The branch and its `cmuxBase` outlive the worktree, so they alone say
//! nothing about one made again by hand on that branch. The private git
//! folder goes with the worktree. One made before cmux left the record is
//! kept in those other places.
//!
//! A session that ran in a worktree is no evidence: a chat can be opened in
//! any folder. Whatever cannot be read is no evidence either.

use std::path::{Path, PathBuf};

use crate::git;
use crate::inventory::{Repo, Worktree};

/// The folders cmux makes worktrees in on this machine.
#[derive(Debug, Clone, Default)]
pub struct MadeIn {
    /// cmux's own folder (`~/.cmux/worktrees`).
    pub own: PathBuf,
    /// The folder the `worktrees.location` setting names, if any.
    pub location: Option<PathBuf>,
}

impl MadeIn {
    /// Whether cmux made `worktree` of `repo`, by the evidence above.
    pub(crate) fn made(&self, repo: &Repo, worktree: &Worktree) -> bool {
        if worktree.facts.as_ref().is_ok_and(|facts| facts.owner.is_some()) {
            return true;
        }
        let Ok(path) = std::fs::canonicalize(&worktree.path) else { return false };
        let project = path.parent();
        if project.and_then(Path::parent).is_some_and(|root| is(root, &self.own)) {
            return true;
        }
        let in_project = repo
            .main_root
            .as_ref()
            .zip(project)
            .is_some_and(|(main, folder)| is(folder, &main.join(".claude/worktrees")));
        let in_location = self
            .location
            .as_ref()
            .zip(project.and_then(Path::parent))
            .is_some_and(|(location, root)| is(root, location));
        (in_project || in_location)
            && worktree
                .facts
                .as_ref()
                .is_ok_and(|facts| cmux_git::worktree_made::recorded(&facts.git_dir))
            && on_its_branch(repo, worktree)
    }
}

/// Whether the canonical `folder` is `named`, through any link.
fn is(folder: &Path, named: &Path) -> bool {
    std::fs::canonicalize(named).is_ok_and(|named| named == folder)
}

/// Whether `worktree` is still on a branch cmux made (the repository records
/// its base) and named for this folder.
fn on_its_branch(repo: &Repo, worktree: &Worktree) -> bool {
    let (Some(branch), Some(name)) =
        (&worktree.branch, worktree.path.file_name().and_then(|n| n.to_str()))
    else {
        return false;
    };
    let key = format!("branch.{branch}.cmuxBase");
    branch.ends_with(name)
        && git::try_line(&repo.common_dir, &repo.overrides, &["config", "--local", "--get", &key])
            .is_some()
}
