//! A parent's ignored output can contain an independent checkout. A .git
//! file (linked worktree or submodule) protects it just like a .git folder.

use std::fs;
use std::io;
use std::path::Path;
use std::time::Instant;

use crate::inventory::BUILD_OUTPUT;

/// Whether an ignored path (relative to `root`) is build output: it, or a
/// folder it is in, has a build output name and one of its marker files
/// beside it.
pub fn is_build_output_at(root: &Path, path: &str) -> bool {
    let parts: Vec<&str> = path.trim_end_matches('/').split('/').collect();
    parts.iter().enumerate().any(|(index, part)| {
        // Git's --directory listing ends a directory with a slash.
        // A regular file named .build or target is still personal data.
        if !path.ends_with('/') && index == parts.len().saturating_sub(1) {
            return false;
        }
        let Some((_, markers)) = BUILD_OUTPUT.iter().find(|(name, _)| name == part) else {
            return false;
        };
        let parent = parts
            .get(..index)
            .unwrap_or_default()
            .iter()
            .fold(root.to_path_buf(), |dir, part| dir.join(part));
        markers.is_empty() || markers.iter().any(|marker| parent.join(marker).exists())
    })
}

/// Check the ancestors below the owning root as well as the candidate itself.
/// Walk directories without following links. An incomplete inspection keeps the item.
pub(crate) fn check(root: &Path, path: &Path, deadline: Instant) -> Result<(), String> {
    if Instant::now() >= deadline {
        return Err("output inspection limit reached".into());
    }
    let relative = path.strip_prefix(root).map_err(|e| e.to_string())?;
    let mut current = root.to_path_buf();
    for part in relative.components() {
        if !matches!(part, std::path::Component::Normal(_)) {
            return Err("unexpected output path".into());
        }
        current.push(part);
        let meta = fs::symlink_metadata(&current).map_err(|e| e.to_string())?;
        if !meta.is_dir() {
            if current == path && !meta.is_symlink() {
                return Ok(());
            }
            return Err("output path changed or crossed a link".into());
        }
        match fs::symlink_metadata(current.join(".git")) {
            Ok(_) => return Err(format!("nested repository {}", current.display())),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.to_string()),
        }
    }
    if current == root {
        return Err("the checkout".into());
    }
    inspect(path, deadline).map_err(|e| format!("cannot discard {} ({e})", path.display()))
}

/// Walks everything below the folder `path`. An error means it holds a
/// repository, or that the walk could not finish: something unreadable, past
/// `deadline`, or nested too deep.
pub(crate) fn inspect(path: &Path, deadline: Instant) -> io::Result<()> {
    let mut stack = vec![fs::read_dir(path)?];
    while let Some(entries) = stack.last_mut() {
        let Some(entry) = entries.next() else {
            stack.pop();
            continue;
        };
        let entry = entry?;
        if Instant::now() >= deadline || stack.len() > 64 {
            return Err(io::Error::other("output inspection limit reached"));
        }
        if entry.file_name().as_encoded_bytes().eq_ignore_ascii_case(b".git") {
            return Err(io::Error::other(format!("nested repository {}", entry.path().display())));
        }
        if entry.file_type()?.is_dir() {
            stack.push(fs::read_dir(entry.path())?);
        }
    }
    Ok(())
}
