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

use cmux_tui_util::sort::SliceSortErased as _;
#[cfg(test)]
use std::collections::HashMap;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::Path;

#[cfg(test)]
use super::super::left_note;
use super::super::local;
#[cfg(test)]
use super::super::local::{LocalFile, Source as Origin};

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
    /// The manifest bytes leaving each folder saved, by its path ([`super::fit_hint`]).
    pub saved: BTreeMap<String, u64>,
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
#[cfg(test)]
fn folders_above(path: &str) -> impl Iterator<Item = &str> {
    path.match_indices('/').filter_map(move |(at, _)| path.get(..at))
}

/// Whether [`fit`] may leave `folder`'s contents on the Mac: not a head's (a harness folder,
/// repository state at the top).
pub(super) fn may_leave(folder: &str) -> bool {
    let top = folder.split('/').next().unwrap_or_default();
    !local::harness(folder) && top != ".git"
}

/// Every folder's estimated manifest bytes (its own entry and everything below it) in `set` with
/// `dirs`, and the whole listing's.
#[cfg(test)]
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
#[cfg(test)]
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
    folders.sort_by_erased(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let left = Left { folders, saved: BTreeMap::new(), before, after: total };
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

#[inline]
fn is_inside(path: &str, folder: &str) -> bool {
    let pb = path.as_bytes();
    let fb = folder.as_bytes();
    pb.len() > fb.len() && pb.starts_with(fb) && pb.get(fb.len()) == Some(&b'/')
}

struct TapeFolder {
    path: String,
    saved: u64,
    leaves: u64,
}

/// Streaming variant of [`fit`]: selects the exact same folders to leave on this Mac from the
/// Pass 1 directory-cost tape (`len: u32, subtree_bytes: u64, leaf_count: u64, path: [u8; len]`)
/// without keeping the file listing in memory.
pub(super) fn select_left_from_tape(
    _folder: &Path,
    tape: &mut std::fs::File,
    before: u64,
    budget: u64,
) -> anyhow::Result<Left> {
    use std::cmp::Ordering;
    use std::io::{BufReader, Read as _, Seek as _, SeekFrom};

    tape.seek(SeekFrom::Start(0))?;
    let mut reader = BufReader::with_capacity(64 * 1024, tape);
    let mut entries: Vec<TapeFolder> = Vec::new();
    let mut header = [0u8; 20];
    let mut path_buf = Vec::new();
    let mut strictly_sorted = true;
    loop {
        let mut got = 0usize;
        while got < header.len() {
            let Some(rest) = header.get_mut(got..) else {
                break;
            };
            match reader.read(rest) {
                Ok(0) if got == 0 => {
                    got = 0;
                    break;
                }
                Ok(0) => anyhow::bail!("truncated folder cost tape"),
                Ok(n) => got = got.saturating_add(n),
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error.into()),
            }
        }
        if got == 0 {
            break;
        }
        let len = u32::from_le_bytes(
            header
                .get(0..4)
                .and_then(|s| s.try_into().ok())
                .ok_or_else(|| anyhow::anyhow!("corrupt folder cost tape"))?,
        ) as usize;
        let subtree_bytes = u64::from_le_bytes(
            header
                .get(4..12)
                .and_then(|s| s.try_into().ok())
                .ok_or_else(|| anyhow::anyhow!("corrupt folder cost tape"))?,
        );
        let leaf_count = u64::from_le_bytes(
            header
                .get(12..20)
                .and_then(|s| s.try_into().ok())
                .ok_or_else(|| anyhow::anyhow!("corrupt folder cost tape"))?,
        );
        path_buf.resize(len, 0);
        reader.read_exact(&mut path_buf)?;
        let path_str = std::str::from_utf8(&path_buf)?;
        if !may_leave(path_str) {
            continue;
        }
        let saved = subtree_bytes.saturating_sub(entry_cost(path_str));
        if saved == 0 {
            continue;
        }
        if strictly_sorted
            && let Some(prev) = entries.last()
            && prev.path.as_str() >= path_str
        {
            strictly_sorted = false;
        }
        entries.push(TapeFolder { path: path_str.to_owned(), saved, leaves: leaf_count });
    }

    if !strictly_sorted {
        // Stable sort preserves last-writer-wins on duplicate paths when coalesced below.
        entries.sort_by(|a, b| a.path.cmp(&b.path));
        let mut write = 0usize;
        for read in 0..entries.len() {
            if let Some(next_path) = entries.get(read.saturating_add(1)).map(|e| e.path.as_str())
                && entries.get(read).is_some_and(|e| e.path.as_str() == next_path)
            {
                continue;
            }
            if write != read {
                entries.swap(write, read);
            }
            write = write.saturating_add(1);
        }
        entries.truncate(write);
    }

    // Fast path for the common 0- or 1-folder case: scan `entries` once without building the
    // `BTreeSet` index. If one folder already covers `before - budget`, return immediately.
    if before <= budget {
        return Ok(Left { folders: Vec::new(), saved: BTreeMap::new(), before, after: before });
    }
    let initial_excess = before.saturating_sub(budget);
    let mut first_enough: Option<(u64, usize)> = None;
    for (idx, entry) in entries.iter().enumerate() {
        if entry.saved >= initial_excess
            && first_enough.is_none_or(|(best_saved, _)| entry.saved < best_saved)
        {
            // `entries` is strictly sorted by `path`, so earlier `idx` wins ties automatically.
            first_enough = Some((entry.saved, idx));
        }
    }
    if let Some((saved, picked_idx)) = first_enough
        && let Some(entry) = entries.get(picked_idx)
    {
        let picked = entry.path.clone();
        let mut saved_by = BTreeMap::new();
        saved_by.insert(picked.clone(), saved);
        return Ok(Left {
            folders: vec![(picked, entry.leaves)],
            saved: saved_by,
            before,
            after: before.saturating_sub(saved),
        });
    }

    // Multi-folder path: index live entries by `(saved, idx)` (since `entries` is sorted by `path`,
    // `idx` order matches lexicographical path order) and track pruned descendant spans via
    // `skip_to` so each picked folder locates `enough`/`largest`, updates ancestors, and prunes
    // descendants in O(log F) amortized time.
    let mut by_saved: BTreeSet<(u64, usize)> =
        entries.iter().enumerate().map(|(i, e)| (e.saved, i)).collect();
    let mut alive: Vec<bool> = vec![true; entries.len()];
    let mut skip_to: Vec<usize> = vec![0; entries.len()];

    let mut total = before;
    // Keyed by index into sorted `entries` so previously picked descendants of `picked` form a
    // contiguous range `first_desc..desc_end` and are absorbed in O(log P + removed) time.
    let mut picked_by_idx: BTreeMap<usize, u64> = BTreeMap::new();
    let mut inner_picked: Vec<usize> = Vec::new();
    while total > budget {
        let excess = total.saturating_sub(budget);
        let choice = by_saved.range((excess, 0)..).next().copied().or_else(|| {
            let &(max_saved, _) = by_saved.last()?;
            by_saved.range((max_saved, 0)..=(max_saved, usize::MAX)).next().copied()
        });
        let Some((saved, picked_idx)) = choice else {
            anyhow::bail!(
                "the folder's listing is {before} bytes, more than the {budget} a Cloud machine \
                 takes, even with every folder it may leave on this Mac left"
            );
        };
        let Some(picked_entry) = entries.get_mut(picked_idx) else {
            break;
        };
        // Keep `picked_entry.path` intact so `entries` remains strictly sorted for binary search.
        let picked = picked_entry.path.clone();
        picked_entry.saved = 0;
        by_saved.remove(&(saved, picked_idx));
        if let Some(flag) = alive.get_mut(picked_idx) {
            *flag = false;
        }

        total = total.saturating_sub(saved);
        for (at, _) in picked.match_indices('/') {
            if let Some(above) = picked.get(..at)
                && let Ok(a_idx) = entries.binary_search_by(|e| e.path.as_str().cmp(above))
                && alive.get(a_idx).copied().unwrap_or(false)
                && let Some(ancestor) = entries.get_mut(a_idx)
            {
                let old_saved = ancestor.saved;
                if old_saved > 0 {
                    by_saved.remove(&(old_saved, a_idx));
                }
                let new_saved = old_saved.saturating_sub(saved);
                ancestor.saved = new_saved;
                if new_saved > 0 {
                    by_saved.insert((new_saved, a_idx));
                }
            }
        }

        // All descendants `"{picked}/..."` form a contiguous slice starting at `first_desc`.
        let pb = picked.as_bytes();
        let first_desc = entries.partition_point(|e| {
            let eb = e.path.as_bytes();
            match eb.get(..pb.len()) {
                Some(prefix) => match prefix.cmp(pb) {
                    Ordering::Less => true,
                    Ordering::Greater => false,
                    Ordering::Equal => eb.get(pb.len()).is_none_or(|&b| b < b'/'),
                },
                None => eb < pb,
            }
        });
        let mut j = first_desc;
        while j < entries.len() {
            let jump = skip_to.get(j).copied().unwrap_or(0);
            if jump > j {
                j = jump;
                continue;
            }
            let Some(cand) = entries.get_mut(j) else {
                break;
            };
            if !is_inside(&cand.path, &picked) {
                break;
            }
            if let Some(flag) = alive.get_mut(j)
                && *flag
            {
                *flag = false;
                if cand.saved > 0 {
                    by_saved.remove(&(cand.saved, j));
                    cand.saved = 0;
                }
            }
            j = j.saturating_add(1);
        }
        if j > first_desc
            && let Some(slot) = skip_to.get_mut(first_desc)
        {
            *slot = (*slot).max(j);
        }

        // A folder left before inside this one: its bytes were taken off this one's, so they
        // count again in what leaving this one saved.
        let mut whole = saved;
        inner_picked.clear();
        for (&inner_idx, &bytes) in picked_by_idx.range(first_desc..j) {
            if entries.get(inner_idx).is_some_and(|e| is_inside(&e.path, &picked)) {
                whole = whole.saturating_add(bytes);
                inner_picked.push(inner_idx);
            }
        }
        for inner_idx in inner_picked.drain(..) {
            picked_by_idx.remove(&inner_idx);
        }
        picked_by_idx.insert(picked_idx, whole);
    }
    let mut left: Vec<(String, u64)> = Vec::with_capacity(picked_by_idx.len());
    let mut saved_by: BTreeMap<String, u64> = BTreeMap::new();
    for (idx, whole) in picked_by_idx {
        if let Some(entry) = entries.get(idx) {
            left.push((entry.path.clone(), entry.leaves));
            saved_by.insert(entry.path.clone(), whole);
        }
    }
    left.sort_by_erased(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    Ok(Left { folders: left, saved: saved_by, before, after: total })
}

/// The note at the listing's top: which folders show empty here and how to get a file of them.
pub(super) fn note(folder: &Path, left: &Left) -> String {
    let folder = folder.display();
    let mut out = String::with_capacity(
        512usize.saturating_add(left.folders.len().min(NOTE_FOLDERS).saturating_mul(48)),
    );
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
