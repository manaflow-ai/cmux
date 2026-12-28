//! The last check before worktree care deletes anything: the path must lie
//! inside the folder the cleanup owns, must not be a link, and must never be
//! inside Claude Code's or Codex's transcript folders. Agent transcripts are
//! other programs' data: only the transcript family, after its own opt-in and
//! archive verification, may remove one.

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
        (pair[0] == ".claude" && pair[1] == "projects")
            || (pair[0] == ".codex" && pair[1] == "sessions")
    })
}

fn resolve(path: &Path) -> Result<PathBuf, String> {
    std::fs::canonicalize(path).map_err(|e| format!("{}: {e}", path.display()))
}

/// Refuses `path` unless it lies inside `managed_root`. A link is refused,
/// and so is any path inside an agent transcript folder unless
/// `allow_agent_transcripts` is set by the transcript family itself.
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
    if !allow_agent_transcripts
        && (is_agent_transcript_path(path) || is_agent_transcript_path(&target))
    {
        return Err(format!("refusing to delete agent transcript path {}", target.display()));
    }
    Ok(())
}

/// Refuses a worktree folder unless it is a real folder and is not inside an
/// agent transcript folder.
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
    Ok(())
}

#[cfg(test)]
#[path = "delete_guard_tests.rs"]
mod tests;
