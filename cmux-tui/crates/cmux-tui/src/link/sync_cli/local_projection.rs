//! Root and harness folder discovery for two-stage projections.

use std::collections::HashSet;
use std::io::{Seek as _, Write as _};
use std::path::Path;

use anyhow::{Context as _, bail};

use super::{git_command, holdable, place, skips};

/// Whether `path` is in a harness folder (`.claude`, ...), which a head lists whole.
pub(in super::super) fn harness(path: &str) -> bool {
    matches!(
        path.split('/').next(),
        Some(".claude" | ".codex" | ".cursor" | ".gemini" | ".github" | ".vscode")
    )
}

/// Literal pathspecs for the head's working files and directory names for both passes.
/// Git supplies the tracked/untracked distinction and ignore rules under each harness.
pub(in super::super) fn worktree_root(folder: &Path) -> anyhow::Result<(Vec<String>, Vec<String>)> {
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
