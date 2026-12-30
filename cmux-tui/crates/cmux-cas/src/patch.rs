//! Per-file `zstd --patch-from` over `cas/1` (RFD 0166, row W1): the layer above chunks for a
//! file that changed a little but everywhere, as a rebuilt minified bundle does. Chunks alone
//! move 24.9% of a web update at p50; a patch from the file the client already holds moves
//! 3.37% (W1 replay).
//!
//! The publisher, holding the last few published trees, writes for each changed file one patch
//! per base it can pair the file with:
//!
//! - `d/<to>.from-<from>.zst`: a zstd frame of the new file (`to`, its BLAKE3) with the base
//!   file (`from`, its BLAKE3) as the reference prefix;
//! - `d/<manifest id>.json`: the [`List`] of those patches with their lengths, so a client asks
//!   only for patches that exist.
//!
//! Patch names are content ids, so every patch is write-once. The list is named by its manifest,
//! not its bytes: its patches depend on the bases a run held, so a later run of the same tree can
//! write another list. The first one stays (the publish workflow keeps it on a write-once
//! conflict); it names only patches its run wrote, so it stays a true hint. A patch is never trusted: the client
//! decodes it against the base file it holds and keeps the result only when it hashes to `to`;
//! the list is a hint that can waste a request but never changes a byte. Pairing (same path,
//! else the same path with its build hash taken out) is the publisher's alone, so it can change
//! without a client change: the client finds a base by its hash.

use crate::{Id, Result};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::ops::Bound;

/// The list schema this crate writes and reads.
pub const SCHEMA: u64 = 1;
/// The zstd level patches are written at, as `zstd -19` in the W1 replay.
pub const LEVEL: i32 = 19;
/// Files smaller than this go by chunks alone: a patch would save less than its request costs.
pub const MIN_FILE: u64 = 16 << 10;
/// The largest window a patch may need (base plus file), 128 MiB, as `--long=27`. Larger pairs
/// go by chunks.
pub const MAX_WINDOW_LOG: u32 = 27;
/// A list is about 150 bytes a patch.
pub const MAX_LIST: usize = 4 << 20;

/// One patch the publisher wrote.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    /// The new file's BLAKE3.
    pub to: Id,
    /// The base file's BLAKE3.
    pub from: Id,
    /// The patch's bytes.
    pub len: u64,
}

/// The patches published for one manifest.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct List {
    /// [`SCHEMA`].
    pub schema: u64,
    /// Sorted by `to`, then `from`.
    pub patches: Vec<Entry>,
}

impl List {
    /// The list `bytes` hold.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let list: Self = serde_json::from_slice(bytes)?;
        if list.schema != SCHEMA {
            return Err(format!("unknown patch list schema {}", list.schema).into());
        }
        Ok(list)
    }
}

/// The object path of a patch.
pub fn patch_path(to: &Id, from: &Id) -> String {
    format!("d/{to}.from-{from}.zst")
}

/// The object path of the patch list of a manifest.
pub fn list_path(manifest: &Id) -> String {
    format!("d/{manifest}.json")
}

fn window_log(base: usize, file: usize) -> Option<u32> {
    let need = base.checked_add(file)?.max(1 << 10);
    let log = usize::BITS.saturating_sub(need.saturating_sub(1).leading_zeros());
    (log <= MAX_WINDOW_LOG).then_some(log)
}

/// `file` as a zstd frame with `base` as its reference prefix, or `None` when the pair needs a
/// window over [`MAX_WINDOW_LOG`].
pub fn make(base: &[u8], file: &[u8]) -> Result<Option<Vec<u8>>> {
    use std::io::Write as _;
    use zstd::stream::raw::CParameter;
    let Some(log) = window_log(base.len(), file.len()) else {
        return Ok(None);
    };
    let mut enc = zstd::stream::write::Encoder::with_ref_prefix(Vec::new(), LEVEL, base)?;
    enc.set_parameter(CParameter::WindowLog(log))?;
    enc.set_parameter(CParameter::EnableLongDistanceMatching(true))?;
    enc.set_pledged_src_size(Some(file.len() as u64))?;
    enc.include_checksum(false)?;
    enc.write_all(file)?;
    Ok(Some(enc.finish()?))
}

/// The file `patch` rebuilds from `base`, refused unless it is `size` bytes hashing to `to`.
pub fn apply(base: &[u8], patch: &[u8], to: &Id, size: u64) -> Result<Vec<u8>> {
    use std::io::Read as _;
    use zstd::stream::raw::DParameter;
    let mut dec = zstd::stream::read::Decoder::with_ref_prefix(patch, base)?;
    dec.set_parameter(DParameter::WindowLogMax(MAX_WINDOW_LOG))?;
    let mut out = Vec::new();
    // One byte past `size` tells a too-long frame from an exact one.
    dec.take(size.saturating_add(1)).read_to_end(&mut out)?;
    if out.len() as u64 != size || Id::of(&out) != *to {
        return Err(format!("patch to {to} does not rebuild the file").into());
    }
    Ok(out)
}

/// A path with its build hash taken out, so `chunks/FactsCard-5IPAB2BO.js` (esbuild) pairs with
/// `chunks/FactsCard-5H6R3SI3.js`, and `assets/index-Bx3k9aQz.js` (Vite) with its next build: the
/// last `-` or `.` separated part of the file name, after its first, that is 8 characters of
/// `[A-Za-z0-9_]` holding a digit or a capital becomes `*`. A false match costs only a patch
/// that is not written (too large) or a pairing that is not made (not unique).
#[inline]
fn is_hashy_8(bytes: &[u8]) -> bool {
    if bytes.len() != 8 {
        return false;
    }
    let mut has_digit_or_upper = false;
    for &b in bytes {
        if !(b.is_ascii_alphanumeric() || b == b'_') {
            return false;
        }
        if b.is_ascii_digit() || b.is_ascii_uppercase() {
            has_digit_or_upper = true;
        }
    }
    has_digit_or_upper
}

/// Borrows `(dir, head, rest)` for [`stem`] without allocating.
fn stem_parts(path: &str) -> Option<(&str, &str, &str)> {
    let (dir, name) = path.rsplit_once('/').map_or(("", path), |(d, n)| (d, n));
    let bytes = name.as_bytes();
    for i in (1..bytes.len()).rev() {
        let Some(&sep) = bytes.get(i) else { continue };
        if sep != b'-' && sep != b'.' {
            continue;
        }
        let after = bytes.get(i.saturating_add(1)..)?;
        let part_len = after.iter().position(|&b| b == b'-' || b == b'.').unwrap_or(after.len());
        if part_len == 8 && after.get(..8).is_some_and(is_hashy_8) {
            let head = name.get(..i)?;
            let rest = name.get(i.saturating_add(9)..).unwrap_or("");
            return Some((dir, head, rest));
        }
    }
    None
}

pub fn stem(path: &str) -> Option<String> {
    let (dir, head, rest) = stem_parts(path)?;
    let slash_len = usize::from(!dir.is_empty());
    let mut out = String::with_capacity(
        dir.len()
            .saturating_add(slash_len)
            .saturating_add(head.len())
            .saturating_add(2)
            .saturating_add(rest.len()),
    );
    if !dir.is_empty() {
        out.push_str(dir);
        out.push('/');
    }
    out.push_str(head);
    out.push_str("-*");
    out.push_str(rest);
    Some(out)
}

/// How many same-stem files of one base tree a file is tried against when its stem is not
/// unique (esbuild names every shared chunk `chunk-<hash>.js`).
pub const STEM_TRIES: usize = 2;

/// The base files a new file at `path` (of `len` bytes) pairs with in each base tree: the same
/// path, else the files with the same [`stem`], the [`STEM_TRIES`] nearest in size.
pub fn pair<'a>(path: &str, len: usize, bases: &'a [BTreeMap<String, Vec<u8>>]) -> Vec<&'a [u8]> {
    let want_parts = stem_parts(path);
    let prefix = want_parts.map(|(dir, head, _)| {
        if dir.is_empty() {
            head.to_owned()
        } else {
            let mut p =
                String::with_capacity(dir.len().saturating_add(1).saturating_add(head.len()));
            p.push_str(dir);
            p.push('/');
            p.push_str(head);
            p
        }
    });
    let mut out = Vec::new();
    for tree in bases {
        if let Some(b) = tree.get(path) {
            out.push(b.as_slice());
            continue;
        }
        let (Some(want), Some(prefix)) = (want_parts, prefix.as_deref()) else { continue };
        let mut hits: Vec<&[u8]> = tree
            .range::<str, _>((Bound::Included(prefix), Bound::Unbounded))
            .take_while(|(p, _)| p.starts_with(prefix))
            .filter(|(p, _)| {
                matches!(p.as_bytes().get(prefix.len()), Some(b'-' | b'.'))
                    && stem_parts(p) == Some(want)
            })
            .map(|(_, b)| b.as_slice())
            .collect();
        hits.sort_unstable_by_key(|b| b.len().abs_diff(len));
        out.extend(hits.into_iter().take(STEM_TRIES));
    }
    out
}

/// Write under `out` a patch for every file of `tree` (path to bytes) that differs from the
/// file it pairs with in each of `bases`, when the patch is smaller than half the file, and
/// return the list (not yet written: [`write_list`]). Patches are made on every core: level 19
/// over a large window is about 30 s for a 7.7 MB bundle.
pub fn publish(
    tree: &BTreeMap<String, Vec<u8>>,
    bases: &[BTreeMap<String, Vec<u8>>],
    out: &std::path::Path,
) -> Result<List> {
    type BaseEntry<'a> = (usize, &'a [u8]);
    type StemIndex<'a> = HashMap<String, Vec<BaseEntry<'a>>>;
    let base_indexes: Vec<StemIndex<'_>> = bases
        .iter()
        .map(|base_tree| {
            let mut by_stem: StemIndex<'_> = HashMap::new();
            for (idx, (p, b)) in base_tree.iter().enumerate() {
                if let Some(s) = stem(p) {
                    by_stem.entry(s).or_default().push((idx, b.as_slice()));
                }
            }
            by_stem
        })
        .collect();
    let base_pos: Vec<HashMap<&str, BaseEntry<'_>>> = bases
        .iter()
        .map(|base_tree| {
            base_tree
                .iter()
                .enumerate()
                .map(|(idx, (p, b))| (p.as_str(), (idx, b.as_slice())))
                .collect()
        })
        .collect();
    let mut base_ids: HashMap<(usize, usize), Id> = HashMap::new();
    let mut jobs: Vec<(Id, Id, &[u8], &[u8])> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut hits: Vec<BaseEntry<'_>> = Vec::new();
    for (path, bytes) in tree {
        if (bytes.len() as u64) < MIN_FILE {
            continue;
        }
        let to = Id::of(bytes);
        let want_stem = stem(path);
        for (tree_idx, (by_path, by_stem)) in base_pos.iter().zip(&base_indexes).enumerate() {
            if let Some(&(file_idx, base)) = by_path.get(path.as_str()) {
                let from = *base_ids.entry((tree_idx, file_idx)).or_insert_with(|| Id::of(base));
                if from != to && seen.insert((to, from)) {
                    jobs.push((to, from, base, bytes));
                }
                continue;
            }
            let Some(want) = want_stem.as_deref() else { continue };
            let Some(candidates) = by_stem.get(want) else { continue };
            hits.clear();
            hits.extend_from_slice(candidates);
            hits.sort_unstable_by_key(|&(_, b)| b.len().abs_diff(bytes.len()));
            for &(file_idx, base) in hits.iter().take(STEM_TRIES) {
                let from = *base_ids.entry((tree_idx, file_idx)).or_insert_with(|| Id::of(base));
                if from != to && seen.insert((to, from)) {
                    jobs.push((to, from, base, bytes));
                }
            }
        }
    }
    // Largest first, so the long ones start at once.
    jobs.sort_by_key(|j| std::cmp::Reverse(j.3.len()));
    std::fs::create_dir_all(out.join("d"))?;
    let next = std::sync::atomic::AtomicUsize::new(0);
    let workers =
        std::thread::available_parallelism().map_or(1, |n| n.get()).min(jobs.len().max(1));
    let made: Vec<Result<Vec<Entry>>> = std::thread::scope(|s| {
        let handles: Vec<_> = (0..workers)
            .map(|_| {
                s.spawn(|| -> Result<Vec<Entry>> {
                    let mut done = Vec::new();
                    loop {
                        let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        let Some(&(to, from, base, bytes)) = jobs.get(i) else { return Ok(done) };
                        let Some(patch) = make(base, bytes)? else { continue };
                        if patch.len() >= bytes.len() / 2 {
                            continue;
                        }
                        crate::store::write_atomic(out, &out.join(patch_path(&to, &from)), &patch)?;
                        done.push(Entry { to, from, len: patch.len() as u64 });
                    }
                })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.join().unwrap_or_else(|_| Err("a patch worker panicked".into())))
            .collect()
    });
    let mut patches = Vec::new();
    for m in made {
        patches.extend(m?);
    }
    patches.sort_unstable_by_key(|p| (p.to, p.from));
    Ok(List { schema: SCHEMA, patches })
}

/// Write `list` as the patch list of `manifest` under `out`.
pub fn write_list(list: &List, manifest: &Id, out: &std::path::Path) -> Result<()> {
    std::fs::create_dir_all(out.join("d"))?;
    crate::store::write_atomic(out, &out.join(list_path(manifest)), &serde_json::to_vec(list)?)
}

#[cfg(test)]
#[path = "patch_tests.rs"]
mod tests;
