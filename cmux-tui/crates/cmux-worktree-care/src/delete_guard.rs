//! The last check before worktree care deletes anything: the path must lie
//! inside the folder the cleanup owns, must not be a link, and must never be
//! inside Claude Code's or Codex's transcript folders. Agent transcripts are
//! other programs' data: only the transcript family, after its own opt-in and
//! archive verification, may remove one.

use std::io;
use std::path::{Component, Path, PathBuf};

/// Whether `path` lies inside a Claude Code projects folder or a Codex
/// sessions folder (`~/.claude/projects`, `~/.codex/sessions`, or any
/// configured directory with the same shape).
pub(crate) fn is_agent_transcript_path(path: &Path) -> bool {
    let parts: Vec<&std::ffi::OsStr> = path
        .components()
        .filter_map(|component| match component {
            Component::Normal(part) => Some(part),
            _ => None,
        })
        .collect();
    parts.windows(2).any(|pair| {
        // `windows(2)` always yields two parts; destructure instead of indexing
        // so the panic ratchet sees no `indexing_slicing` hit.
        let [folder, child] = pair else { return false };
        (*folder == ".claude" && *child == "projects")
            || (*folder == ".codex" && *child == "sessions")
    })
}

/// Whether a recursive removal of `root` would also remove an agent transcript
/// folder or file anywhere below it.
///
/// [`is_agent_transcript_path`] only sees the target's own path, which misses a
/// transcript folder nested inside an otherwise ordinary parent (a stale
/// `/tmp/agent-home` holding `.claude/projects/<session>.jsonl` several levels
/// down). The walk descends real folders only: each entry's file type is read
/// without following links, so a linked folder outside the tree is never walked.
///
/// A folder or entry that disappears while the walk runs (`NotFound`) is a
/// harmless race and is skipped. Any other IO error means the tree could not be
/// read whole; it is returned as an error so the caller fails closed and keeps
/// the target rather than deleting a tree it could not fully inspect.
fn tree_holds_agent_transcript(root: &Path) -> Result<bool, String> {
    let mut folders = vec![root.to_path_buf()];
    while let Some(folder) = folders.pop() {
        let entries = match std::fs::read_dir(&folder) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => {
                return Err(format!(
                    "cannot read {} while looking for nested agent transcripts: {error}",
                    folder.display()
                ));
            }
        };
        for entry in entries {
            let entry = match entry {
                Ok(entry) => entry,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => {
                    return Err(format!(
                        "cannot list an entry under {} while looking for nested agent \
                         transcripts: {error}",
                        folder.display()
                    ));
                }
            };
            let child = entry.path();
            if is_agent_transcript_path(&child) {
                return Ok(true);
            }
            let file_type = match entry.file_type() {
                Ok(file_type) => file_type,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => {
                    return Err(format!(
                        "cannot inspect {} while looking for nested agent transcripts: {error}",
                        child.display()
                    ));
                }
            };
            if file_type.is_dir() {
                folders.push(child);
            }
        }
    }
    Ok(false)
}

fn resolve(path: &Path) -> Result<PathBuf, String> {
    std::fs::canonicalize(path).map_err(|e| format!("{}: {e}", path.display()))
}

/// Refuses `path` unless it lies inside `managed_root`. A link is refused, and
/// so is any path inside an agent transcript folder (or with one nested below
/// a folder being removed recursively) unless `allow_agent_transcripts` is set
/// by the transcript family itself. A tree that cannot be scanned is kept.
pub(crate) fn check_delete(
    path: &Path,
    managed_root: &Path,
    allow_agent_transcripts: bool,
) -> Result<(), String> {
    let meta = std::fs::symlink_metadata(path)
        .map_err(|e| format!("refusing to delete {}: {e}", path.display()))?;
    if meta.file_type().is_symlink() {
        return Err(format!("refusing to delete link {}", path.display()));
    }
    let root = resolve(managed_root).map_err(|e| format!("cannot resolve managed folder: {e}"))?;
    let target = resolve(path).map_err(|e| format!("cannot resolve delete path: {e}"))?;
    if !target.starts_with(&root) {
        return Err(format!(
            "refusing to delete {} outside managed folder {}",
            target.display(),
            root.display()
        ));
    }
    if !allow_agent_transcripts {
        if is_agent_transcript_path(path) || is_agent_transcript_path(&target) {
            return Err(format!("refusing to delete agent transcript path {}", target.display()));
        }
        // The target's own path can be clean while a transcript folder is nested
        // below it; a recursive removal takes that tree too. Only folders have
        // descendants, and an unreadable tree keeps the target (fail closed).
        if meta.is_dir() {
            let nested = tree_holds_agent_transcript(&target)
                .map_err(|why| format!("refusing to delete {}: {why}", target.display()))?;
            if nested {
                return Err(format!(
                    "refusing to delete {}: an agent transcript folder is nested inside it",
                    target.display()
                ));
            }
        }
    }
    Ok(())
}

/// Refuses a worktree folder unless it is a real folder and neither it nor any
/// folder nested below it is an agent transcript folder.
pub(crate) fn check_worktree(path: &Path) -> Result<(), String> {
    let meta = std::fs::symlink_metadata(path)
        .map_err(|e| format!("refusing to delete worktree {}: {e}", path.display()))?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(format!("refusing to delete worktree {}: not a real folder", path.display()));
    }
    let target = resolve(path).map_err(|e| format!("cannot resolve worktree: {e}"))?;
    if is_agent_transcript_path(path) || is_agent_transcript_path(&target) {
        return Err(format!("refusing to delete agent transcript path {}", target.display()));
    }
    // A worktree is removed recursively, so a transcript folder nested inside it
    // is protected just like one at its root; an unreadable tree keeps it.
    let nested = tree_holds_agent_transcript(&target)
        .map_err(|why| format!("refusing to delete worktree {}: {why}", target.display()))?;
    if nested {
        return Err(format!(
            "refusing to delete worktree {}: an agent transcript folder is nested inside it",
            target.display()
        ));
    }
    Ok(())
}

#[cfg(test)]
#[path = "delete_guard_tests.rs"]
mod tests;
