//! Discovers a directory's git repository and reads its HEAD without spawning `git`.

#[cfg(test)]
use super::git_head_probe;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct GitHead {
    pub(super) name: String,
    pub(super) detached: bool,
}

const GIT_METADATA_MAX_BYTES: u64 = 4096;

fn read_small_file(path: &Path) -> Option<String> {
    let metadata = std::fs::metadata(path).ok()?;
    if !metadata.is_file() || metadata.len() > GIT_METADATA_MAX_BYTES {
        return None;
    }
    std::fs::read_to_string(path).ok()
}

fn read_git_head_file(git_dir: &Path) -> Option<GitHead> {
    let head = read_small_file(&git_dir.join("HEAD"))?;
    let head = head.trim();
    if let Some(reference) = head.strip_prefix("ref:") {
        let reference = reference.trim();
        let name = reference.strip_prefix("refs/heads/").unwrap_or(reference);
        return (!name.is_empty()).then(|| GitHead { name: name.to_string(), detached: false });
    }
    (head.len() >= 7 && head.bytes().all(|byte| byte.is_ascii_hexdigit()))
        .then(|| GitHead { name: head[..7].to_string(), detached: true })
}

/// Find the repository containing `directory` and read its HEAD without
/// running git. A `.git` file (worktrees, submodules) names the git dir.
#[cfg(test)]
pub(super) fn read_git_head(directory: &Path) -> Option<GitHead> {
    read_git_head_at(directory).0
}

/// [`read_git_head`], with the directory whose change can change the answer: the git dir that
/// holds the HEAD file, else the directory where a new `.git` would make a repository (the one
/// whose `.git` file could not be read, else `directory` itself). A `.git` directory without a
/// valid `HEAD` file is skipped during the upward walk (matching git's `is_git_directory`
/// discovery so a stray empty `.git` directory in an ancestor such as `/tmp/.git` does not shadow
/// outer repositories or hijack the watched directory). The HEAD cache watches it (git_heads.rs).
/// The directory is its real path: a file watch names a changed file below the real path
/// (FSEvents resolves `/var` to `/private/var` and each link), and the cache finds the directory
/// by it.
pub(super) fn read_git_head_at(directory: &Path) -> (Option<GitHead>, PathBuf) {
    #[cfg(test)]
    git_head_probe::on_read(directory);
    let (head, at) = find_and_read_git_head(directory);
    let at = std::fs::canonicalize(&at).unwrap_or(at);
    (head, at)
}

fn find_and_read_git_head(directory: &Path) -> (Option<GitHead>, PathBuf) {
    let mut current = Some(directory);
    while let Some(candidate) = current {
        let dot_git = candidate.join(".git");
        match std::fs::metadata(&dot_git) {
            Ok(metadata) if metadata.is_dir() => {
                if let Some(head) = read_git_head_file(&dot_git) {
                    return (Some(head), dot_git);
                }
                current = candidate.parent();
            }
            Ok(metadata) if metadata.is_file() => {
                let git_dir = read_small_file(&dot_git).and_then(|pointer| {
                    let git_dir = pointer.lines().find_map(|line| line.strip_prefix("gitdir:"))?;
                    let git_dir = Path::new(git_dir.trim());
                    Some(if git_dir.is_absolute() {
                        git_dir.to_path_buf()
                    } else {
                        candidate.join(git_dir)
                    })
                });
                return match git_dir {
                    Some(git_dir) => (read_git_head_file(&git_dir), git_dir),
                    None => (None, candidate.to_path_buf()),
                };
            }
            _ => current = candidate.parent(),
        }
    }
    (None, directory.to_path_buf())
}
