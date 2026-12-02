//! Folders with nothing in them, in a git folder. Git lists files, so a folder that holds none
//! was in no listing and a projected folder lacked it on the machine (a build that writes into
//! `out/` found no `out/`). One more listing names them: `git ls-files --others --directory`
//! prints an untracked folder once, as the folder, and an empty one too. Each folder it prints is
//! walked for the folders in it that hold nothing, at most [`MOST`] entries in all: past that the
//! rest are left as before (not carried), said on stderr.

use std::path::Path;

use super::{LocalSet, git_listing, heavy_folder, holdable, skips};

/// The most directory entries the walks below git's untracked folders read in all.
const MOST: usize = 20_000;

/// Adds the folders of the git folder `folder` that hold nothing to `set.empty_dirs`. Nothing
/// for a folder outside git (its walk names them itself). Best effort: a listing git cannot give
/// adds none.
pub(in super::super) fn note(set: &mut LocalSet, folder: &Path) {
    if !set.git {
        return;
    }
    let mut untracked: Vec<String> = Vec::new();
    let listed = git_listing(
        folder,
        &["ls-files", "-z", "--others", "--exclude-standard", "--directory"],
        &mut |path| {
            if let Ok(path) = String::from_utf8(path)
                && let Some(dir) = path.strip_suffix('/')
            {
                untracked.push(dir.to_owned());
            }
            Ok(())
        },
    );
    if listed.is_err() {
        return;
    }
    let mut read = 0usize;
    for dir in untracked {
        if dir == ".git"
            || dir.starts_with(".git/")
            || !holdable(&dir)
            || skips::credential(&dir, true).is_some()
            || heavy_folder(folder, &format!("{dir}/x")).is_some()
        {
            continue;
        }
        let mut stack = vec![dir];
        while let Some(dir) = stack.pop() {
            let Ok(entries) = std::fs::read_dir(folder.join(&dir)) else { continue };
            let mut any = false;
            let mut below = Vec::new();
            // A repository inside this one is left whole on this Mac (the listing says so).
            let mut repository = false;
            for entry in entries.flatten() {
                any = true;
                read = read.saturating_add(1);
                if read > MOST {
                    eprintln!(
                        "cmux link project: more than {MOST} entries under untracked folders: \
                         the empty folders past them are not carried"
                    );
                    return;
                }
                let Some(name) = entry.file_name().to_str().map(str::to_owned) else { continue };
                if name == ".git" {
                    repository = true;
                    break;
                }
                let path = format!("{dir}/{name}");
                if entry.file_type().is_ok_and(|kind| kind.is_dir()) && holdable(&path) {
                    below.push(path);
                }
            }
            if !repository {
                stack.append(&mut below);
            }
            if !any {
                set.empty_dirs.push(dir);
            }
        }
    }
}

#[cfg(test)]
#[path = "local_empty_tests.rs"]
mod tests;
