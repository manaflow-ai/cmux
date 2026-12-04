//! The copy's listing for a two-stage projection. Both passes include explicit
//! directory entries for the root. The first pass only descends into harness folders.

use std::collections::HashSet;
use std::io::{Seek as _, Write as _};
use std::path::Path;

use anyhow::{Context as _, bail};

use super::{
    GitDirs, LocalFile, LocalSet, Rules, Skips, Source, add_git_state, add_worktree, git_command,
    git_state_path, holdable, list_into, note_ignored, place, plain_ignores, skips, walk_plain_in,
};

/// [`super::listed`] of `folder` by the copy's rules, uncapped, as a projection lists it: each
/// file at its own path below `folder` is kept as [`Source::Here`] ([`LocalSet::lean`]). A big
/// folder's listing held a second, absolute copy of every path beside its relative one, 1 GB of
/// its 5 GB peak at 10 million files (cmux#74045). A copy's and a share's keep [`Source::File`].
pub(in super::super) fn listed_lean(folder: &Path) -> anyhow::Result<LocalSet> {
    let mut set = LocalSet::new(Skips::new(folder));
    set.lean = Some(folder.to_path_buf());
    list_into(&mut set, folder, Rules::Copy, &|_| true)?;
    Ok(set)
}

/// `file`, added at `relative` of a lean listing of `top`: [`Source::Here`] when it is the file
/// at that path, with no path of its own.
pub(super) fn lean(top: Option<&Path>, relative: &str, file: LocalFile) -> LocalFile {
    match (top, &file.source) {
        (Some(top), Source::File(path))
            if path.strip_prefix(top).is_ok_and(|rest| rest == Path::new(relative)) =>
        {
            LocalFile { source: Source::Here, ..file }
        }
        _ => file,
    }
}

/// Whether `relative` is a repository's own state (`.git` or inside one, at any depth).
pub(in super::super) fn in_history(relative: &str) -> bool {
    relative == ".git"
        || relative.starts_with(".git/")
        || relative.ends_with("/.git")
        || relative.contains("/.git/")
}

/// Whether `path` is in a harness folder (`.claude`, ...), which a head lists whole.
pub(in super::super) fn harness(path: &str) -> bool {
    matches!(
        path.split('/').next(),
        Some(".claude" | ".codex" | ".cursor" | ".gemini" | ".github" | ".vscode")
    )
}

pub(in super::super) fn listed_projection(
    folder: &Path,
    head_only: bool,
) -> anyhow::Result<(LocalSet, Vec<String>)> {
    let mut set = LocalSet::new(Skips::new(folder));
    let dirs;
    if let Some(git) = GitDirs::of(folder)? {
        set.git = true;
        let (paths, root_dirs) = worktree_root(folder)?;
        dirs = root_dirs;
        if head_only {
            // Limit argv size even for a very wide root. An empty pathspec means
            // everything to git, so an empty chunk must never reach add_worktree.
            for paths in paths.chunks(256) {
                let paths: Vec<_> = paths.iter().map(String::as_str).collect();
                add_worktree(&mut set, folder, Rules::Copy, &paths)?;
            }
        } else {
            add_worktree(&mut set, folder, Rules::Copy, &[])?;
            note_ignored(&mut set, folder);
        }
        add_git_state(&mut set, &git, &git_state_path)?;
    } else {
        let seen = std::sync::Mutex::new(Vec::new());
        walk_plain_in(
            &mut set,
            Rules::Copy,
            &|path| {
                let in_harness = harness(path);
                if (in_harness || !path.contains('/')) && holdable(path) {
                    seen.lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .push(path.to_owned());
                }
                !head_only || in_harness
            },
            folder,
            folder,
            place::Dir::open(folder)?,
            plain_ignores(folder, folder),
        )?;
        // Folders are listed on several threads: the names in one order whatever their timing.
        let mut seen = seen.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner);
        seen.sort();
        dirs = seen;
    }
    Ok((set, dirs))
}

/// Literal pathspecs for the head's working files and directory names for both passes.
/// Git supplies the tracked/untracked distinction and ignore rules under each harness.
fn worktree_root(folder: &Path) -> anyhow::Result<(Vec<String>, Vec<String>)> {
    let root = place::Dir::open(folder)?;
    let mut paths = Vec::new();
    let mut dirs = Vec::new();
    for name in root.names()? {
        let Some(name) = name.to_str().filter(|name| *name != ".git" && holdable(name)) else {
            continue;
        };
        match root.entry(name)? {
            place::Entry::Dir => {
                if skips::credential(name, true).is_none() && !skips::heavy(folder, name) {
                    dirs.push(name.to_owned());
                }
                if harness(name) {
                    paths.push(name.to_owned());
                }
            }
            place::Entry::File { .. } | place::Entry::Link => paths.push(name.to_owned()),
            _ => {}
        }
    }
    if !dirs.is_empty() {
        // With a NUL-delimited file on stdin neither quoting nor argv limits depend on
        // the names. An ignored directory may still have tracked files: those are listed
        // by git and their parent directories are implicit in the full manifest.
        let mut input = tempfile::tempfile()?;
        for dir in &dirs {
            input.write_all(b"./")?;
            input.write_all(dir.as_bytes())?;
            input.write_all(&[0])?;
        }
        input.rewind()?;
        let output = git_command(folder, &["check-ignore", "--stdin", "-z"])
            .stdin(input)
            .output()
            .context("cannot check ignored root directories")?;
        if !matches!(output.status.code(), Some(0 | 1)) {
            bail!("git check-ignore: {}", String::from_utf8_lossy(&output.stderr).trim());
        }
        let ignored: HashSet<_> = output
            .stdout
            .split(|b| *b == 0)
            .map(|path| path.strip_prefix(b"./").unwrap_or(path))
            .collect();
        dirs.retain(|dir| !ignored.contains(dir.as_bytes()));
    }
    Ok((paths, dirs))
}
