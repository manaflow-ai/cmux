//! A kept listing brought up to date by a patch instead of sent again (RFD 0065, piece 7).
//!
//! The Mac keeps a change journal of the paths that changed under the folder (an FSEvents
//! watcher), numbered by a sequence. A machine that holds the listing at sequence `from` asks
//! for what changed since ([`crate::wire::Ask::Listing`]); the Mac answers with a [`Patch`] to
//! the sequence it is at now, or says it cannot (the journal no longer reaches back that far, or
//! it never kept one), and the machine takes the whole listing as before. A patch names paths,
//! not entry numbers, so it applies to a listing laid out any way: [`Manifest::patched`] makes
//! the new listing, and [`Patch::paths`] names what a mount must drop from the kernel's cache.
//! One day of commits in cmux is a 244 KB patch against a 1.98 MB listing (RFD 0065).

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::io::Read as _;

use serde::{Deserialize, Serialize};

use crate::manifest::{Item, Kind, Manifest, ROOT};

/// The most changes a patch decodes to (a decode refuses more); a Mac past it sends the listing.
pub const MAX_CHANGES: usize = 4_000_000;
const MAX_DECODED_BYTES: u64 = 1024 * 1024 * 1024;

/// One path's new state.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Change {
    /// The path now has this stat (a new path, or a changed one); a folder's own children are
    /// their own changes.
    Put {
        path: String,
        kind: Kind,
        mode: u32,
        size: u64,
        mtime_ns: i64,
        link: Option<String>,
        /// SHA-256 of a file's bytes, when the Mac has hashed it.
        hash: Option<[u8; 32]>,
        /// Why a file is kept on the Mac ([`Manifest::keep_home`]).
        kept: Option<String>,
    },
    /// The path is gone, with everything below it.
    Remove { path: String },
}

impl Change {
    #[must_use]
    pub fn path(&self) -> &str {
        match self {
            Self::Put { path, .. } | Self::Remove { path } => path,
        }
    }
}

/// What changed in a folder's listing between two points of the Mac's journal.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Patch {
    /// The journal sequence the listing it applies to is at.
    pub from: u64,
    /// The sequence the patched listing is at.
    pub to: u64,
    pub changes: Vec<Change>,
}

impl Patch {
    /// The paths the patch touches.
    pub fn paths(&self) -> impl Iterator<Item = &str> {
        self.changes.iter().map(Change::path)
    }

    /// The patch as the wire carries it (bincode, then zstd).
    pub fn encode(&self) -> anyhow::Result<Vec<u8>> {
        Ok(zstd::encode_all(bincode::serialize(self)?.as_slice(), 3)?)
    }

    /// A patch from [`Patch::encode`]'s bytes, checked.
    pub fn decode(bytes: &[u8]) -> anyhow::Result<Self> {
        let mut raw = Vec::new();
        zstd::Decoder::new(bytes)?.take(MAX_DECODED_BYTES + 1).read_to_end(&mut raw)?;
        anyhow::ensure!(raw.len() as u64 <= MAX_DECODED_BYTES, "the patch is too large");
        let patch: Self = bincode::deserialize(&raw)?;
        anyhow::ensure!(patch.changes.len() <= MAX_CHANGES, "more than {MAX_CHANGES} changes");
        anyhow::ensure!(patch.to >= patch.from, "the patch goes back");
        Ok(patch)
    }
}

impl Manifest {
    /// The patch that takes the listing `self` (at journal sequence `from`) to the one `newer`
    /// (at `to`) is, by comparing them: a path in `newer` that `self` lacks or lists differently
    /// is a put, and a path only `self` has is a remove (of the topmost one gone). The Mac's
    /// journal gives [`Manifest::patch_for`] the paths instead, with no comparison.
    #[must_use]
    pub fn diff(&self, newer: &Manifest, from: u64, to: u64) -> Patch {
        let mut puts = Vec::new();
        let mut removes = Vec::new();
        let check_hashes = self.hashed_count() > 0 || newer.hashed_count() > 0;
        let check_kept = self.kept_count() > 0 || newer.kept_count() > 0;
        let mut stack: Vec<(u32, u32, String)> = vec![(ROOT, ROOT, String::new())];
        while let Some((old_dir, new_dir, prefix)) = stack.pop() {
            let (old_first, old_children) = self.children(old_dir);
            let (new_first, new_children) = newer.children(new_dir);
            let mut i = 0usize;
            let mut j = 0usize;
            while let (Some(oe), Some(ne)) = (old_children.get(i), new_children.get(j)) {
                match oe.name.as_str().cmp(ne.name.as_str()) {
                    Ordering::Less => {
                        removes.push(Change::Remove { path: join_path(&prefix, &oe.name) });
                        i += 1;
                    }
                    Ordering::Greater => {
                        let new_idx = new_first + j as u32;
                        emit_put_subtree(newer, new_idx, ne, &prefix, &mut puts);
                        j += 1;
                    }
                    Ordering::Equal => {
                        let old_idx = old_first + i as u32;
                        let new_idx = new_first + j as u32;
                        let same = oe.kind == ne.kind
                            && oe.mode == ne.mode
                            && oe.size == ne.size
                            && oe.mtime_ns == ne.mtime_ns
                            && oe.link == ne.link
                            && (!check_hashes || self.hash(old_idx) == newer.hash(new_idx))
                            && (!check_kept || self.kept(old_idx) == newer.kept(new_idx));
                        if !same || oe.kind == Kind::Dir || ne.kind == Kind::Dir {
                            let child_path = join_path(&prefix, &ne.name);
                            if !same {
                                puts.push(put_entry(newer, child_path.clone(), new_idx, ne));
                            }
                            match (oe.kind, ne.kind) {
                                (Kind::Dir, Kind::Dir) => {
                                    stack.push((old_idx, new_idx, child_path));
                                }
                                (Kind::Dir, _) => {
                                    let (_, old_sub) = self.children(old_idx);
                                    for sub in old_sub {
                                        removes.push(Change::Remove {
                                            path: join_path(&child_path, &sub.name),
                                        });
                                    }
                                }
                                (_, Kind::Dir) => {
                                    emit_put_children(newer, new_idx, &child_path, &mut puts);
                                }
                                _ => {}
                            }
                        }
                        i += 1;
                        j += 1;
                    }
                }
            }
            for oe in old_children.get(i..).unwrap_or(&[]) {
                removes.push(Change::Remove { path: join_path(&prefix, &oe.name) });
            }
            for (offset, ne) in new_children.get(j..).unwrap_or(&[]).iter().enumerate() {
                let new_idx = new_first + (j + offset) as u32;
                emit_put_subtree(newer, new_idx, ne, &prefix, &mut puts);
            }
        }
        puts.sort_unstable_by(|a, b| a.path().cmp(b.path()));
        removes.sort_unstable_by(|a, b| a.path().cmp(b.path()));
        puts.extend(removes);
        Patch { from, to, changes: puts }
    }

    /// The patch for the journal's `paths`, from this (current) listing: a path it lists is a
    /// put, one it does not is a remove.
    #[must_use]
    pub fn patch_for(&self, paths: &[String], from: u64, to: u64) -> Patch {
        let changes = paths
            .iter()
            .filter(|path| !path.is_empty())
            .map(|path| match self.resolve(path) {
                Some(index) => match self.entry(index) {
                    Some(entry) => put_entry(self, path.clone(), index, entry),
                    None => Change::Remove { path: path.clone() },
                },
                None => Change::Remove { path: path.clone() },
            })
            .collect();
        Patch { from, to, changes }
    }

    /// The listing with `patch` applied. Refuses a bad path, and a put below a file.
    pub fn patched(&self, patch: &Patch) -> anyhow::Result<Manifest> {
        let entries = self.entries();
        let mut paths = Vec::with_capacity(entries.len());
        if !entries.is_empty() {
            paths.push(String::new());
        }
        let mut items: BTreeMap<String, Item> = BTreeMap::new();
        for entry in entries.iter().skip(1) {
            let parent_path = paths.get(entry.parent as usize).map_or("", String::as_str);
            let path = join_path(parent_path, &entry.name);
            items.insert(
                path.clone(),
                Item {
                    path: path.clone(),
                    kind: entry.kind,
                    mode: entry.mode,
                    size: entry.size,
                    mtime_ns: entry.mtime_ns,
                    link: entry.link.clone(),
                },
            );
            paths.push(path);
        }
        let mut hashes: BTreeMap<String, [u8; 32]> = BTreeMap::new();
        for (&index, &hash) in self.hashes_map() {
            if let Some(path) = paths.get(index as usize) {
                hashes.insert(path.clone(), hash);
            }
        }
        let mut kept: BTreeMap<String, String> = BTreeMap::new();
        for (&index, why) in self.kept_map() {
            if let Some(path) = paths.get(index as usize) {
                kept.insert(path.clone(), why.clone());
            }
        }
        drop(paths);
        for change in &patch.changes {
            match change {
                Change::Remove { path } => remove_tree(&mut items, path),
                Change::Put { path, kind, mode, size, mtime_ns, link, hash, kept: why } => {
                    if *kind != Kind::Dir {
                        remove_below(&mut items, path);
                    }
                    items.insert(
                        path.clone(),
                        Item {
                            path: path.clone(),
                            kind: *kind,
                            mode: *mode,
                            size: *size,
                            mtime_ns: *mtime_ns,
                            link: link.clone(),
                        },
                    );
                    match hash {
                        Some(hash) => hashes.insert(path.clone(), *hash),
                        None => hashes.remove(path),
                    };
                    match why {
                        Some(why) => kept.insert(path.clone(), why.clone()),
                        None => kept.remove(path),
                    };
                }
            }
        }
        let root = self.entry(ROOT).map_or(0, |root| root.mtime_ns);
        let mut next = Manifest::build(root, items.into_values().collect())?;
        for (path, hash) in hashes {
            if let Some(index) = next
                .resolve(&path)
                .filter(|index| next.entry(*index).is_some_and(|entry| entry.kind == Kind::File))
            {
                next.set_hash(index, hash)?;
            }
        }
        for (path, why) in kept {
            if let Some(index) = next
                .resolve(&path)
                .filter(|index| next.entry(*index).is_some_and(|entry| entry.kind == Kind::File))
            {
                next.keep_home(index, &why)?;
            }
        }
        Ok(next)
    }
}

#[inline]
fn join_path(prefix: &str, name: &str) -> String {
    if prefix.is_empty() {
        name.to_owned()
    } else {
        let mut out = String::with_capacity(prefix.len() + 1 + name.len());
        out.push_str(prefix);
        out.push('/');
        out.push_str(name);
        out
    }
}

fn put_entry(
    listing: &Manifest,
    path: String,
    index: u32,
    entry: &crate::manifest::Entry,
) -> Change {
    Change::Put {
        path,
        kind: entry.kind,
        mode: entry.mode,
        size: entry.size,
        mtime_ns: entry.mtime_ns,
        link: entry.link.clone(),
        hash: listing.hash(index).copied(),
        kept: listing.kept(index).map(str::to_owned),
    }
}

fn emit_put_subtree(
    listing: &Manifest,
    index: u32,
    entry: &crate::manifest::Entry,
    prefix: &str,
    out: &mut Vec<Change>,
) {
    let path = join_path(prefix, &entry.name);
    out.push(put_entry(listing, path.clone(), index, entry));
    if entry.kind == Kind::Dir {
        emit_put_children(listing, index, &path, out);
    }
}

fn emit_put_children(listing: &Manifest, dir: u32, dir_path: &str, out: &mut Vec<Change>) {
    let mut stack = vec![(dir, dir_path.to_owned())];
    while let Some((cur, prefix)) = stack.pop() {
        let (first, children) = listing.children(cur);
        for (offset, child) in children.iter().enumerate() {
            let idx = first + offset as u32;
            let path = join_path(&prefix, &child.name);
            out.push(put_entry(listing, path.clone(), idx, child));
            if child.kind == Kind::Dir {
                stack.push((idx, path));
            }
        }
    }
}

fn remove_below(items: &mut BTreeMap<String, Item>, path: &str) {
    let mut prefix = String::with_capacity(path.len() + 1);
    prefix.push_str(path);
    prefix.push('/');
    let stale: Vec<String> = items
        .range::<str, _>((std::ops::Bound::Included(prefix.as_str()), std::ops::Bound::Unbounded))
        .map(|(key, _)| key)
        .take_while(|key| key.starts_with(&prefix))
        .cloned()
        .collect();
    for key in stale {
        items.remove(&key);
    }
}

fn remove_tree(items: &mut BTreeMap<String, Item>, path: &str) {
    items.remove(path);
    remove_below(items, path);
}

#[cfg(test)]
#[path = "listing_patch_tests.rs"]
mod tests;
