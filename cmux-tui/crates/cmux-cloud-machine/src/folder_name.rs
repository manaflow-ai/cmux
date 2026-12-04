//! A new Cloud machine's default name from the chat it is made for: the chat's repo, else its
//! folder's name ("cmux", "leo-workspace"), so a move chip or card says what the machine holds.
//! Leo, 2026-12-03, on a move chip that said "Cloud Machine 7": "why is it called cloud machine
//! 7 anyways". The numbered name ([`crate::rules::default_name`]) stays only for a machine made
//! with no folder. The one module of this crate that reads the disk: it looks for `.git` above the
//! folder and, in a linked worktree, reads its `gitdir:` and `commondir` (never runs git).

use std::path::{Component, Path, PathBuf};

/// The name `folder`'s machine is called after: its repo's name (a linked worktree's main repo,
/// so `~/.wt/checkouts/cmux/lane--x` is "cmux"), else the folder's own name. None for a relative
/// path, the root, or `home` (a chat in the home folder names nothing).
pub fn base(folder: &str, home: Option<&str>) -> Option<String> {
    let folder = normalized(Path::new(folder.trim()))?;
    if home.and_then(|home| normalized(Path::new(home))).as_deref() == Some(folder.as_path()) {
        return None;
    }
    repo_name(&folder).or_else(|| file_name(&folder))
}

/// [`base`] with this process's `HOME`.
pub fn read(folder: &str) -> Option<String> {
    let home = std::env::var("HOME").ok();
    base(folder, home.as_deref())
}

/// The nearest `.git` above `folder`: a repo's top names it, a linked worktree's main repo
/// (`commondir`) names it, a submodule (a `gitdir:` with no `commondir`) is named by its top.
fn repo_name(folder: &Path) -> Option<String> {
    let dot_git =
        folder.ancestors().map(|dir| dir.join(".git")).find(|dot_git| dot_git.exists())?;
    let top = dot_git.parent()?;
    if dot_git.is_dir() {
        return file_name(top);
    }
    let main = std::fs::read_to_string(&dot_git).ok().and_then(|link| {
        let gitdir = top.join(link.lines().find_map(|line| line.strip_prefix("gitdir:"))?.trim());
        let common = std::fs::read_to_string(gitdir.join("commondir")).ok()?;
        common_name(&normalized(&gitdir.join(common.trim()))?)
    });
    main.or_else(|| file_name(top))
}

/// A git common dir's repo: `…/cmux/.git` is "cmux", a bare `…/cmux.git` is "cmux".
fn common_name(common: &Path) -> Option<String> {
    let name = file_name(common)?;
    if name == ".git" {
        return file_name(common.parent()?);
    }
    let name = name.strip_suffix(".git").unwrap_or(&name).trim();
    (!name.is_empty()).then(|| name.to_owned())
}

fn file_name(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?.trim();
    (!name.is_empty()).then(|| name.to_owned())
}

/// `path` absolute with its `.` and `..` resolved from its words alone; None when relative or
/// climbing above the root.
fn normalized(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() {
        return None;
    }
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::ParentDir => {
                if !out.pop() {
                    return None;
                }
            }
            Component::CurDir => {}
            other => out.push(other),
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests;
