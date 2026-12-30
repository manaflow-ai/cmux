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

use std::borrow::Cow;
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::Read as _;

use serde::{Deserialize, Serialize};

use crate::manifest::{
    Entry, Kind, MAX_ENTRIES, MAX_REASON_BYTES, Manifest, ROOT, check_name, fold_cow,
    has_upper_or_non_ascii,
};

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
                        i = i.saturating_add(1);
                    }
                    Ordering::Greater => {
                        let new_idx =
                            new_first.saturating_add(u32::try_from(j).unwrap_or(u32::MAX));
                        emit_put_subtree(newer, new_idx, ne, &prefix, &mut puts);
                        j = j.saturating_add(1);
                    }
                    Ordering::Equal => {
                        let old_idx =
                            old_first.saturating_add(u32::try_from(i).unwrap_or(u32::MAX));
                        let new_idx =
                            new_first.saturating_add(u32::try_from(j).unwrap_or(u32::MAX));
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
                                    emit_put_children(newer, new_idx, child_path, &mut puts);
                                }
                                _ => {}
                            }
                        }
                        i = i.saturating_add(1);
                        j = j.saturating_add(1);
                    }
                }
            }
            for oe in old_children.get(i..).unwrap_or(&[]) {
                removes.push(Change::Remove { path: join_path(&prefix, &oe.name) });
            }
            for (offset, ne) in new_children.get(j..).unwrap_or(&[]).iter().enumerate() {
                let new_idx = new_first
                    .saturating_add(u32::try_from(j.saturating_add(offset)).unwrap_or(u32::MAX));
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

    /// Fast path for patches that only update existing entries in place without changing any
    /// entry's kind or tree structure: clones the flat entry vector once and updates each touched
    /// entry in O(P log N) instead of rebuilding the entire manifest.
    fn try_patched_in_place(&self, patch: &Patch) -> Option<anyhow::Result<Manifest>> {
        if self.is_empty() {
            return None;
        }
        let mut targets: Vec<(u32, usize)> = Vec::with_capacity(patch.changes.len());
        for (ci, change) in patch.changes.iter().enumerate() {
            let Change::Put { path, kind, kept, .. } = change else {
                return None;
            };
            if path.is_empty() {
                return None;
            }
            for comp in path.split('/') {
                if check_name(comp).is_err() {
                    return None;
                }
            }
            let idx = self.resolve(path)?;
            let existing = self.entry(idx)?;
            if existing.kind != *kind {
                return None;
            }
            if *kind == Kind::File
                && let Some(why) = kept
                && (why.is_empty() || why.len() > MAX_REASON_BYTES)
            {
                return None;
            }
            targets.push((idx, ci));
        }
        let mut next = self.clone();
        for (idx, ci) in targets {
            let Some(Change::Put { kind, mode, size, mtime_ns, link, hash, kept, .. }) =
                patch.changes.get(ci)
            else {
                continue;
            };
            if let Some(entry) = next.entry_mut(idx) {
                entry.mode = mode & 0o7777;
                entry.size = match kind {
                    Kind::File => *size,
                    Kind::Dir => 0,
                    Kind::Link => link.as_ref().map_or(0, |text| text.len() as u64),
                };
                entry.mtime_ns = *mtime_ns;
                entry.link = if *kind == Kind::Link { link.clone() } else { None };
            }
            if *kind == Kind::File {
                match hash {
                    Some(h) => {
                        if let Err(err) = next.set_hash(idx, *h) {
                            return Some(Err(err));
                        }
                    }
                    None => next.remove_hash(idx),
                }
                match kept {
                    Some(why) => {
                        if let Err(err) = next.keep_home(idx, why) {
                            return Some(Err(err));
                        }
                    }
                    None => next.remove_kept(idx),
                }
            } else {
                next.remove_hash(idx);
                next.remove_kept(idx);
            }
        }
        Some(Ok(next))
    }

    /// The listing with `patch` applied. Refuses a bad path, and a put below a file.
    pub fn patched(&self, patch: &Patch) -> anyhow::Result<Manifest> {
        if let Some(res) = self.try_patched_in_place(patch) {
            return res;
        }
        let root_mtime_ns = self.entry(ROOT).map_or(0, |root| root.mtime_ns);
        let has_old_root = !self.is_empty();
        let mut nodes: Vec<PatchNode> =
            Vec::with_capacity(patch.changes.len().saturating_mul(2).saturating_add(1));
        nodes.push(PatchNode {
            old_idx: has_old_root.then_some(ROOT),
            override_meta: None,
            removed: false,
            implicit_dir: false,
            children: HashMap::new(),
        });

        for change in &patch.changes {
            match change {
                Change::Remove { path } => {
                    if path.is_empty() {
                        continue;
                    }
                    let mut cur = 0usize;
                    let mut found = true;
                    for comp in path.split('/') {
                        if comp.is_empty() {
                            found = false;
                            break;
                        }
                        let existing_patch =
                            nodes.get(cur).and_then(|n| n.children.get(comp).copied());
                        if let Some(child_idx) = existing_patch {
                            if nodes.get(child_idx).is_none_or(|n| n.removed) {
                                found = false;
                                break;
                            }
                            cur = child_idx;
                        } else {
                            let old_child = nodes
                                .get(cur)
                                .and_then(|n| n.old_idx)
                                .and_then(|old_dir| self.lookup(old_dir, comp));
                            let Some(old_child) = old_child else {
                                found = false;
                                break;
                            };
                            let child_idx = nodes.len();
                            nodes.push(PatchNode {
                                old_idx: Some(old_child),
                                override_meta: None,
                                removed: false,
                                implicit_dir: false,
                                children: HashMap::new(),
                            });
                            if let Some(parent) = nodes.get_mut(cur) {
                                parent.children.insert(comp.to_owned(), child_idx);
                            }
                            cur = child_idx;
                        }
                    }
                    if found && let Some(target) = nodes.get_mut(cur) {
                        target.removed = true;
                        target.old_idx = None;
                        target.override_meta = None;
                        target.implicit_dir = false;
                        target.children.clear();
                    }
                }
                Change::Put { path, kind, mode, size, mtime_ns, link, hash, kept: why } => {
                    let (above, last) = match path.rsplit_once('/') {
                        Some((above, last)) => (Some(above), last),
                        None => (None, path.as_str()),
                    };
                    check_name(last).map_err(|error| anyhow::anyhow!("{path}: {error}"))?;
                    let mut cur = 0usize;
                    if let Some(above) = above {
                        for comp in above.split('/') {
                            check_name(comp).map_err(|error| anyhow::anyhow!("{path}: {error}"))?;

                            let existing_patch =
                                nodes.get(cur).and_then(|n| n.children.get(comp).copied());
                            cur = if let Some(child_idx) = existing_patch {
                                if let Some(child) = nodes.get_mut(child_idx)
                                    && child.removed
                                {
                                    child.removed = false;
                                    child.implicit_dir = true;
                                    child.override_meta =
                                        Some(PutMeta::synthetic_dir(root_mtime_ns));
                                }
                                child_idx
                            } else {
                                let old_child = nodes
                                    .get(cur)
                                    .and_then(|n| n.old_idx)
                                    .and_then(|old_dir| self.lookup(old_dir, comp));
                                let child_idx = nodes.len();
                                let node = match old_child {
                                    Some(old_idx) => PatchNode {
                                        old_idx: Some(old_idx),
                                        override_meta: None,
                                        removed: false,
                                        implicit_dir: false,
                                        children: HashMap::new(),
                                    },
                                    None => PatchNode {
                                        old_idx: None,
                                        override_meta: Some(PutMeta::synthetic_dir(root_mtime_ns)),
                                        removed: false,
                                        implicit_dir: true,
                                        children: HashMap::new(),
                                    },
                                };
                                nodes.push(node);
                                if let Some(parent) = nodes.get_mut(cur) {
                                    parent.children.insert(comp.to_owned(), child_idx);
                                }
                                child_idx
                            };
                        }
                    }

                    let existing_patch = nodes.get(cur).and_then(|n| n.children.get(last).copied());
                    let target_idx = if let Some(child_idx) = existing_patch {
                        child_idx
                    } else {
                        let old_child = nodes
                            .get(cur)
                            .and_then(|n| n.old_idx)
                            .and_then(|old_dir| self.lookup(old_dir, last));
                        let child_idx = nodes.len();
                        nodes.push(PatchNode {
                            old_idx: old_child,
                            override_meta: None,
                            removed: false,
                            implicit_dir: false,
                            children: HashMap::new(),
                        });
                        if let Some(parent) = nodes.get_mut(cur) {
                            parent.children.insert(last.to_owned(), child_idx);
                        }
                        child_idx
                    };
                    if let Some(target) = nodes.get_mut(target_idx) {
                        if *kind != Kind::Dir {
                            target.old_idx = None;
                            target.children.clear();
                        } else if target.removed
                            || target
                                .old_idx
                                .and_then(|oi| self.entry(oi))
                                .is_some_and(|e| e.kind != Kind::Dir)
                        {
                            target.old_idx = None;
                        }
                        target.removed = false;
                        target.implicit_dir = false;
                        target.override_meta = Some(PutMeta {
                            kind: *kind,
                            mode: mode & 0o7777,
                            size: match kind {
                                Kind::File => *size,
                                Kind::Dir => 0,
                                Kind::Link => link.as_ref().map_or(0, |t| t.len() as u64),
                            },
                            mtime_ns: *mtime_ns,
                            link: if *kind == Kind::Link { link.clone() } else { None },
                            hash: *hash,
                            kept: why.clone(),
                        });
                    }
                }
            }
        }

        // Prune any synthesized implicit parent directories that ended up with zero live children
        // (e.g. a Put followed by a Remove of every descendant under a brand-new folder).
        for idx in (1..nodes.len()).rev() {
            let is_empty_implicit = nodes.get(idx).is_some_and(|n| {
                !n.removed
                    && n.implicit_dir
                    && n.old_idx.is_none()
                    && n.children.values().all(|&c| nodes.get(c).is_none_or(|cn| cn.removed))
            });
            if is_empty_implicit && let Some(n) = nodes.get_mut(idx) {
                n.removed = true;
                n.override_meta = None;
                n.children.clear();
            }
        }

        // Validate final tree: no live non-directory may have live children (matches Manifest::build
        // while allowing child-first journal patches such as `[Put("a/b", File), Put("a", Dir)]`).
        for idx in 1..nodes.len() {
            let has_live_children = nodes.get(idx).is_some_and(|n| {
                !n.removed
                    && n.children.values().any(|&c| nodes.get(c).is_some_and(|cn| !cn.removed))
            });
            if has_live_children {
                let kind = node_kind(self, &nodes, idx);
                anyhow::ensure!(matches!(kind, None | Some(Kind::Dir)), "a path is below a file");
            }
        }

        let has_hashes = self.hashed_count() > 0;
        let has_kept = self.kept_count() > 0;
        let old_hashes = self.hashes_map();
        let old_kept = self.kept_map();

        let mut entries: Vec<Entry> = Vec::with_capacity(self.len());
        let mut new_hashes: BTreeMap<u32, [u8; 32]> = BTreeMap::new();
        let mut new_kept: BTreeMap<u32, String> = BTreeMap::new();
        entries.push(Entry {
            name: String::new(),
            parent: ROOT,
            kind: Kind::Dir,
            mode: 0o755,
            size: 0,
            mtime_ns: root_mtime_ns,
            first_child: 0,
            children: 0,
            link: None,
        });

        enum EmitNode {
            Untouched(u32),
            Patched(usize),
        }

        let mut queue: VecDeque<(u32, EmitNode)> = VecDeque::new();
        queue.push_back((ROOT, EmitNode::Patched(0)));
        let mut merged_buf: Vec<(&str, EmitNode)> = Vec::new();

        while let Some((dir_new_idx, emit)) = queue.pop_front() {
            match emit {
                EmitNode::Untouched(old_dir) => {
                    let (old_first, old_children) = self.children(old_dir);
                    let first = u32::try_from(entries.len())?;
                    let count = u32::try_from(old_children.len())?;
                    if let Some(folder) = entries.get_mut(dir_new_idx as usize) {
                        folder.first_child = first;
                        folder.children = count;
                    }
                    for (offset, child) in old_children.iter().enumerate() {
                        let new_idx = u32::try_from(entries.len())?;
                        let old_child_idx = old_first.saturating_add(u32::try_from(offset)?);
                        entries.push(Entry {
                            name: child.name.clone(),
                            parent: dir_new_idx,
                            kind: child.kind,
                            mode: child.mode,
                            size: child.size,
                            mtime_ns: child.mtime_ns,
                            first_child: 0,
                            children: 0,
                            link: child.link.clone(),
                        });
                        if child.kind == Kind::File {
                            if has_hashes && let Some(&h) = old_hashes.get(&old_child_idx) {
                                new_hashes.insert(new_idx, h);
                            }
                            if has_kept && let Some(w) = old_kept.get(&old_child_idx) {
                                new_kept.insert(new_idx, w.clone());
                            }
                        } else if child.kind == Kind::Dir {
                            queue.push_back((new_idx, EmitNode::Untouched(old_child_idx)));
                        }
                    }
                    anyhow::ensure!(entries.len() <= MAX_ENTRIES, "more than {MAX_ENTRIES} paths");
                }
                EmitNode::Patched(p_idx) => {
                    let Some(pnode) = nodes.get(p_idx) else { continue };
                    merged_buf.clear();
                    if let Some(old_dir) = pnode.old_idx {
                        let (old_first, old_children) = self.children(old_dir);
                        for (offset, child) in old_children.iter().enumerate() {
                            if !pnode.children.contains_key(child.name.as_str()) {
                                let old_child_idx =
                                    old_first.saturating_add(u32::try_from(offset)?);
                                merged_buf.push((
                                    child.name.as_str(),
                                    EmitNode::Untouched(old_child_idx),
                                ));
                            }
                        }
                    }
                    for (name, &child_p_idx) in &pnode.children {
                        if nodes.get(child_p_idx).is_some_and(|cn| !cn.removed) {
                            merged_buf.push((name.as_str(), EmitNode::Patched(child_p_idx)));
                        }
                    }
                    merged_buf.sort_unstable_by(|a, b| a.0.cmp(b.0));
                    if merged_buf.len() > 1
                        && merged_buf.iter().any(|(name, _)| has_upper_or_non_ascii(name))
                    {
                        let mut folded: HashSet<Cow<'_, str>> =
                            HashSet::with_capacity(merged_buf.len());
                        for (name, _) in &merged_buf {
                            anyhow::ensure!(
                                folded.insert(fold_cow(name)),
                                "{name} collides by case with another path"
                            );
                        }
                    }
                    let first = u32::try_from(entries.len())?;
                    let count = u32::try_from(merged_buf.len())?;
                    if let Some(folder) = entries.get_mut(dir_new_idx as usize) {
                        folder.first_child = first;
                        folder.children = count;
                    }
                    for (name, child_emit) in merged_buf.drain(..) {
                        let new_idx = u32::try_from(entries.len())?;
                        match child_emit {
                            EmitNode::Untouched(old_child_idx) => {
                                let Some(child) = self.entry(old_child_idx) else { continue };
                                entries.push(Entry {
                                    name: child.name.clone(),
                                    parent: dir_new_idx,
                                    kind: child.kind,
                                    mode: child.mode,
                                    size: child.size,
                                    mtime_ns: child.mtime_ns,
                                    first_child: 0,
                                    children: 0,
                                    link: child.link.clone(),
                                });
                                if child.kind == Kind::File {
                                    if has_hashes && let Some(&h) = old_hashes.get(&old_child_idx) {
                                        new_hashes.insert(new_idx, h);
                                    }
                                    if has_kept && let Some(w) = old_kept.get(&old_child_idx) {
                                        new_kept.insert(new_idx, w.clone());
                                    }
                                } else if child.kind == Kind::Dir {
                                    queue.push_back((new_idx, EmitNode::Untouched(old_child_idx)));
                                }
                            }
                            EmitNode::Patched(child_p_idx) => {
                                let Some(cn) = nodes.get(child_p_idx) else { continue };
                                if let Some(meta) = &cn.override_meta {
                                    entries.push(Entry {
                                        name: name.to_owned(),
                                        parent: dir_new_idx,
                                        kind: meta.kind,
                                        mode: meta.mode,
                                        size: meta.size,
                                        mtime_ns: meta.mtime_ns,
                                        first_child: 0,
                                        children: 0,
                                        link: meta.link.clone(),
                                    });
                                    if meta.kind == Kind::File {
                                        if let Some(h) = meta.hash {
                                            new_hashes.insert(new_idx, h);
                                        }
                                        if let Some(why) = &meta.kept {
                                            anyhow::ensure!(
                                                !why.is_empty() && why.len() <= MAX_REASON_BYTES,
                                                "empty or overlong reason"
                                            );
                                            new_kept.insert(new_idx, why.clone());
                                        }
                                    } else if meta.kind == Kind::Dir {
                                        queue.push_back((new_idx, EmitNode::Patched(child_p_idx)));
                                    }
                                } else if let Some(old_child_idx) = cn.old_idx
                                    && let Some(child) = self.entry(old_child_idx)
                                {
                                    entries.push(Entry {
                                        name: child.name.clone(),
                                        parent: dir_new_idx,
                                        kind: child.kind,
                                        mode: child.mode,
                                        size: child.size,
                                        mtime_ns: child.mtime_ns,
                                        first_child: 0,
                                        children: 0,
                                        link: child.link.clone(),
                                    });
                                    if child.kind == Kind::File {
                                        if has_hashes
                                            && let Some(&h) = old_hashes.get(&old_child_idx)
                                        {
                                            new_hashes.insert(new_idx, h);
                                        }
                                        if has_kept && let Some(w) = old_kept.get(&old_child_idx) {
                                            new_kept.insert(new_idx, w.clone());
                                        }
                                    } else if child.kind == Kind::Dir {
                                        queue.push_back((new_idx, EmitNode::Patched(child_p_idx)));
                                    }
                                }
                            }
                        }
                    }
                    anyhow::ensure!(entries.len() <= MAX_ENTRIES, "more than {MAX_ENTRIES} paths");
                }
            }
        }
        Ok(Manifest::from_parts(entries, new_kept, new_hashes))
    }
}

struct PutMeta {
    kind: Kind,
    mode: u32,
    size: u64,
    mtime_ns: i64,
    link: Option<String>,
    hash: Option<[u8; 32]>,
    kept: Option<String>,
}

impl PutMeta {
    fn synthetic_dir(mtime_ns: i64) -> Self {
        Self { kind: Kind::Dir, mode: 0o755, size: 0, mtime_ns, link: None, hash: None, kept: None }
    }
}

struct PatchNode {
    old_idx: Option<u32>,
    override_meta: Option<PutMeta>,
    removed: bool,
    implicit_dir: bool,
    children: HashMap<String, usize>,
}

fn node_kind(manifest: &Manifest, nodes: &[PatchNode], idx: usize) -> Option<Kind> {
    let n = nodes.get(idx)?;
    if n.removed {
        return None;
    }
    if let Some(meta) = &n.override_meta {
        return Some(meta.kind);
    }
    n.old_idx.and_then(|oi| manifest.entry(oi)).map(|e| e.kind)
}

#[inline]
fn join_path(prefix: &str, name: &str) -> String {
    if prefix.is_empty() {
        name.to_owned()
    } else {
        let mut out =
            String::with_capacity(prefix.len().saturating_add(1).saturating_add(name.len()));
        out.push_str(prefix);
        out.push('/');
        out.push_str(name);
        out
    }
}

fn put_entry(listing: &Manifest, path: String, index: u32, entry: &Entry) -> Change {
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
    entry: &Entry,
    prefix: &str,
    out: &mut Vec<Change>,
) {
    let path = join_path(prefix, &entry.name);
    if entry.kind == Kind::Dir {
        out.push(put_entry(listing, path.clone(), index, entry));
        emit_put_children(listing, index, path, out);
    } else {
        out.push(put_entry(listing, path, index, entry));
    }
}

fn emit_put_children(listing: &Manifest, dir: u32, dir_path: String, out: &mut Vec<Change>) {
    let mut stack = vec![(dir, dir_path)];
    while let Some((cur, prefix)) = stack.pop() {
        let (first, children) = listing.children(cur);
        for (offset, child) in children.iter().enumerate() {
            let idx = first.saturating_add(u32::try_from(offset).unwrap_or(u32::MAX));
            let path = join_path(&prefix, &child.name);
            if child.kind == Kind::Dir {
                out.push(put_entry(listing, path.clone(), idx, child));
                stack.push((idx, path));
            } else {
                out.push(put_entry(listing, path, idx, child));
            }
        }
    }
}

#[cfg(test)]
#[path = "listing_patch_tests.rs"]
mod tests;
