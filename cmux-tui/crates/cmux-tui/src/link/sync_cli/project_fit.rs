//! A whole-folder listing the machine takes. A machine decodes at most
//! [`cmux_projection::manifest::MAX_DECODED_BYTES`] of manifest (about 2.5 million entries), and
//! refused more as "the manifest is too large" after the head had mounted: the Mac gave up, the
//! folder's sync barrier stayed at its head for good, and every tool in the chat waited 30 s and
//! was refused "Repository sync is not ready" (a Cloud chat at a folder holding 130 checkouts,
//! 2026-12-02).
//!
//! Past [`budget`], [`fit`] leaves the fewest folders' contents on this Mac that bring the listing
//! under it: the smallest one folder whose contents alone are enough, else the largest, and again.
//! Each stays as an empty folder (a head's folders must stay, and a path into one still resolves),
//! never one with the head's files (the root's own, the harness folders, `.git`), and the listing
//! gets a note at its top ([`super::super::left_note::NAME`]) naming them and how to get a file of
//! them, so the agent takes them for on the Mac, not missing.

use std::collections::HashMap;
use std::fmt::Write as _;
use std::path::Path;

use super::super::left_note;
use super::super::local::{self, LocalFile, Source as Origin};

/// Bincode bytes of one entry besides its name (cmux-projection `Entry`: the name's length,
/// parent, kind, mode, size, mtime, first child, children, and a link's `Option` tag).
const ENTRY_BYTES: u64 = 8 + 4 + 4 + 4 + 8 + 8 + 4 + 4 + 1;

/// The most folders the note names; the rest are summed in one line.
const NOTE_FOLDERS: usize = 60;

/// The manifest bytes a listing aims under: nine tenths of what a machine decodes, for the kept
/// files and hashes [`fit`] does not count.
pub(super) fn budget() -> u64 {
    cmux_projection::manifest::MAX_DECODED_BYTES / 10 * 9
}

/// What [`fit`] left on this Mac: each folder, by path from the top, and its files and links.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Left {
    pub folders: Vec<(String, u64)>,
    /// The listing's estimated manifest bytes before and after.
    pub before: u64,
    pub after: u64,
}

fn base(path: &str) -> &str {
    path.rsplit_once('/').map_or(path, |(_, name)| name)
}

fn entry_cost(path: &str) -> u64 {
    ENTRY_BYTES + base(path).len() as u64
}

/// Each folder above `path`, nearest the top first (none for a path at the top).
fn folders_above(path: &str) -> impl Iterator<Item = &str> {
    path.match_indices('/').filter_map(move |(at, _)| path.get(..at))
}

/// Whether [`fit`] may leave `folder`'s contents on the Mac: not a head's (a harness folder,
/// repository state at the top).
fn may_leave(folder: &str) -> bool {
    let top = folder.split('/').next().unwrap_or_default();
    !local::harness(folder) && top != ".git"
}

/// Every folder's estimated manifest bytes (its own entry and everything below it) in `set` with
/// `dirs`, and the whole listing's.
fn measure<'a>(set: &'a local::LocalSet, dirs: &'a [String]) -> (HashMap<&'a str, u64>, u64) {
    let leaves =
        set.files.keys().map(|path| (path.as_str(), entry_cost(path))).chain(set.links.iter().map(
            |(path, linked)| (path.as_str(), entry_cost(path) + 8 + linked.target.len() as u64),
        ));
    let mut below: HashMap<&str, u64> = HashMap::new();
    let mut total = ENTRY_BYTES;
    for (path, cost) in leaves {
        total += cost;
        for above in folders_above(path) {
            *below.entry(above).or_default() += cost;
        }
    }
    for folder in dirs.iter() {
        below.entry(folder.as_str()).or_default();
    }
    let folders: Vec<&str> = below.keys().copied().collect();
    for folder in folders {
        let own = entry_cost(folder);
        total += own;
        *below.entry(folder).or_default() += own;
        for above in folders_above(folder) {
            *below.entry(above).or_default() += own;
        }
    }
    (below, total)
}

/// The estimated manifest bytes of `set` with `dirs` ([`measure`]).
#[cfg(test)]
fn estimate(set: &local::LocalSet, dirs: &[String]) -> u64 {
    measure(set, dirs).1
}

/// Leaves folders of `set` on this Mac until its manifest is under `budget` (module docs), each
/// kept in `dirs` as an empty folder, and adds the note. None when it already fits. An error when
/// even leaving every folder it may leave is not enough (a top with millions of its own files).
pub(super) fn fit(
    folder: &Path,
    set: &mut local::LocalSet,
    dirs: &mut Vec<String>,
    budget: u64,
) -> anyhow::Result<Option<Left>> {
    let (mut below, mut total) = measure(set, dirs);
    if total <= budget {
        return Ok(None);
    }
    let before = total;
    let mut left: Vec<String> = Vec::new();
    while total > budget {
        let excess = total - budget;
        // What leaving a folder saves: all below it, not its own (empty) entry.
        let saves = |folder: &str, bytes: u64| bytes.saturating_sub(entry_cost(folder));
        let candidates = below
            .iter()
            .filter(|(folder, bytes)| may_leave(folder) && saves(folder, **bytes) > 0)
            .map(|(folder, bytes)| (*folder, saves(folder, *bytes)));
        let enough = candidates
            .clone()
            .filter(|(_, saved)| *saved >= excess)
            .min_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(b.0)));
        let largest = || candidates.clone().max_by(|a, b| a.1.cmp(&b.1).then_with(|| b.0.cmp(a.0)));
        let Some((picked, saved)) = enough.or_else(largest) else {
            anyhow::bail!(
                "the folder's listing is {before} bytes, more than the {budget} a Cloud machine \
                 takes, even with every folder it may leave on this Mac left"
            );
        };
        let picked = picked.to_owned();
        total -= saved;
        for above in folders_above(&picked) {
            if let Some(bytes) = below.get_mut(above) {
                *bytes -= saved;
            }
        }
        let inside = format!("{picked}/");
        below.retain(|folder, _| !folder.starts_with(&inside));
        // Its own (empty) entry stays.
        if let Some(bytes) = below.get_mut(picked.as_str()) {
            *bytes = entry_cost(&picked);
        }
        left.retain(|earlier| !earlier.starts_with(&inside));
        left.push(picked);
    }
    drop(below);
    let mut folders = Vec::with_capacity(left.len());
    for picked in left {
        let inside = format!("{picked}/");
        let (files, links) = (set.files.len(), set.links.len());
        set.files.retain(|path, _| !path.starts_with(&inside));
        set.links.retain(|path, _| !path.starts_with(&inside));
        let gone = (files - set.files.len() + links - set.links.len()) as u64;
        if !dirs.contains(&picked) {
            dirs.push(picked.clone());
        }
        folders.push((picked, gone));
    }
    folders.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let left = Left { folders, before, after: total };
    set.links.remove(left_note::NAME);
    set.files.insert(
        left_note::NAME.to_owned(),
        LocalFile {
            source: Origin::Bytes(note(folder, &left).into_bytes()),
            permissions: 0o644,
            id: None,
        },
    );
    Ok(Some(left))
}

/// The note at the listing's top: which folders show empty here and how to get a file of them.
pub(super) fn note(folder: &Path, left: &Left) -> String {
    let folder = folder.display();
    let mut out = String::new();
    let _ = writeln!(out, "# What stayed on the Mac\n");
    let _ = writeln!(
        out,
        "This folder is `{folder}` on the person's Mac, read live from it. Its whole listing is \
         more than a Cloud machine takes, so the folders below show here empty. Their files are on \
         the Mac; they are not missing.\n"
    );
    let _ = writeln!(
        out,
        "To work in one, ask the person to start a Cloud chat in that folder itself. To get one \
         file, run `cmux link access request {folder}/PATH`, or ask the person. Do not search this \
         machine for them.\n"
    );
    let _ = writeln!(out, "## Folders left on the Mac, most files first\n");
    for (path, files) in left.folders.iter().take(NOTE_FOLDERS) {
        let _ = writeln!(out, "- `{path}/`: {files} files and links");
    }
    if let Some(rest) = left.folders.get(NOTE_FOLDERS..).filter(|rest| !rest.is_empty()) {
        let files: u64 = rest.iter().map(|(_, files)| files).sum();
        let _ = writeln!(out, "- and {} more folders: {files} files and links", rest.len());
    }
    out
}

#[cfg(test)]
#[path = "project_fit_tests.rs"]
mod tests;
