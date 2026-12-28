//! The ended sub-agent worktrees a paused disk's auto-clean may take (RFD 0144 piece 10:
//! "worktrees of ended sub-agents"). Off unless [`Options::ended_worktrees`] is set.
//!
//! On a paused disk nothing runs, so an owner's process says nothing; what keeps a worktree is
//! what it holds. A linked worktree of the checkout's repository (never the checkout itself) is
//! planned only when nothing lives only there and it has gone unused:
//! - it is not locked, no git operation is under way, and its facts read;
//! - no tracked change, no untracked file, no ignored data an archive would need (build output
//!   is fine: a build makes it again), no populated submodule, nothing unarchivable;
//! - its work is on a base branch (`finished`), or every commit is on a remote;
//! - no sign of use for [`Options::worktree_idle_ms`] (a week by default).
//!
//! [`recheck`] reads it again right before removal, and [`remove`] removes it with
//! `git worktree remove` (no `--force`), so git itself refuses a worktree that changed.

use std::path::Path;
use std::process::{Command, Stdio};

use crate::inventory::{self, Worktree};
use crate::paused_clean::{Item, Options, Why};

/// Why `worktree` must stay, or `None` when it may go.
fn keeps(worktree: &Worktree, root: &Path, options: &Options) -> Option<String> {
    if inventory::same_path(&worktree.path, root) || root.starts_with(&worktree.path) {
        return Some("the checkout".into());
    }
    if worktree.locked {
        return Some("locked".into());
    }
    let facts = match &worktree.facts {
        Ok(facts) => facts,
        Err(e) => return Some(format!("unreadable: {e}")),
    };
    if let Some(op) = &facts.operation {
        return Some(format!("a {op} is under way"));
    }
    if facts.changed > 0 || !facts.untracked.is_empty() || !facts.ignored_data.is_empty() {
        return Some("holds work that is only here".into());
    }
    if !facts.submodules.is_empty() || facts.unarchivable.is_some() {
        return Some("holds submodules or work no archive keeps".into());
    }
    if facts.finished.is_none() && !(facts.unpushed == 0 && facts.has_remotes) {
        return Some("has commits no remote holds".into());
    }
    if options.now_ms.saturating_sub(facts.last_activity_ms) < options.worktree_idle_ms {
        return Some("used within the idle wait".into());
    }
    None
}

/// The ended worktrees of `root`'s repository, sized by `measure`.
pub(crate) fn ended(
    root: &Path,
    options: &Options,
    mut measure: impl FnMut(&Path) -> u64,
) -> Vec<Item> {
    let Some(common) = inventory::common_dir(root) else { return Vec::new() };
    let Ok(repo) = inventory::scan(&common, &[]) else { return Vec::new() };
    repo.worktrees
        .iter()
        .filter(|w| keeps(w, root, options).is_none())
        .map(|w| Item { path: w.path.clone(), bytes: measure(&w.path), why: Why::EndedWorktree })
        .collect()
}

/// Reads `path` again right before removal: `Err` says why it stays now.
pub(crate) fn recheck(root: &Path, options: &Options, path: &Path) -> Result<(), String> {
    let common = inventory::common_dir(root).ok_or("not in a repository")?;
    let repo = inventory::scan(&common, &[])?;
    let worktree = inventory::rescan(&repo, path)?;
    keeps(&worktree, root, options).map_or(Ok(()), Err)
}

/// `git worktree remove` without `--force`: git refuses one with changes or untracked files.
pub(crate) fn remove(root: &Path, path: &Path) -> std::io::Result<()> {
    // git looks for changes first, with a `git status` in the worktree: the filters its repository
    // names stay off.
    let mut filters = cmux_git::filter_overrides(path)
        .map_err(|failure| std::io::Error::other(failure.reason()))?;
    // `root` can be the bare repository of the worktree.
    filters.push(cmux_git::run::in_git_dir());
    let mut command = Command::new("git");
    cmux_git::run::confine_read(&mut command, &filters);
    let out = command
        .arg("-C")
        .arg(root)
        .args(["worktree", "remove"])
        .arg(path)
        .stdin(Stdio::null())
        .output()?;
    if out.status.success() {
        Ok(())
    } else {
        Err(std::io::Error::other(String::from_utf8_lossy(&out.stderr).trim().to_owned()))
    }
}

#[cfg(all(test, unix))]
#[path = "paused_clean_worktrees_tests.rs"]
mod tests;
