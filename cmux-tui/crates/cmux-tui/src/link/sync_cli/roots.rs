//! The GC root of a folder pair in the content-addressed store
//! ([`super::store`]). The store's collector deletes a person's blobs no
//! live root names once they are a day old, as soon as that person has one
//! root. So after every push with a store configured, this Mac registers
//! the pair's root (`POST /v1/sync/roots {pair, tree}`): `tree` is a blob,
//! uploaded like any other, of the line [`TREE_HEADER`] and then one
//! lowercase SHA-256 per line, every blob the pair's record ([`Manifest`])
//! and kept history ([`super::history`]) name. A file cut into pieces
//! ([`super::store::chunks`]) is named by its pieces, as this Mac recorded
//! them when it uploaded them (`<state>/link-sync/<key>.chunks.json`, kept
//! next to the base record and trimmed to what the tree still names); a
//! file whose pieces this Mac never recorded is named by its own hash.
//!
//! The pair is [`super::base::key`], the SHA-256 of the local folder and the
//! machine folder: a hash, never a path. A root not registered again for 90
//! days expires; every push registers it again. A failure never fails the
//! push: it is named once on stderr and the next push tries again.
//!
//! A pair whose source on this Mac is gone never pushes again, so its root
//! would expire with the only copy of the work in it. While its folder is a
//! promotion candidate or promoted (RFD 0206 option 3), [`keep_alive`]
//! registers the same tree again from what this Mac kept, with no push: the
//! coordinator, 12-06, "Yes to keeping data past 90 days, but only while a
//! promoted or candidate folder points at it. Count it in per-person
//! storage, and free it when the folder is deleted." It is the same root
//! under the same person, so the store counts it as it counts every root.
//! Nothing deletes it early: once no candidate or promoted folder points at
//! the pair (the folder deleted, `--undo`, or brought back whole), nothing
//! registers it again and it expires on the usual 90-day clock.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

use anyhow::Context as _;

use super::history::{Held, Snapshot};
use super::{Manifest, base, store};

/// A tree blob's first line.
pub(super) const TREE_HEADER: &str = "cmux-sync-tree 1";

/// The pieces of each file cut into pieces, by the file's SHA-256.
pub(super) type Chunks = BTreeMap<String, Vec<String>>;

/// The folder pair's id in the store.
pub(super) fn pair(local: &Path, remote_root: &str) -> String {
    base::key(local, remote_root)
}

/// Whether `sha` is a lowercase SHA-256, the only kind a tree names.
fn is_sha(sha: &str) -> bool {
    sha.len() == 64 && sha.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

/// Every file hash `manifest` and `history` name.
pub(super) fn files_named(manifest: &Manifest, history: &[Snapshot]) -> BTreeSet<String> {
    let held =
        history.iter().flat_map(|snapshot| snapshot.paths.values()).filter_map(|held| match held {
            Held::File { sha256, .. } => Some(sha256),
            Held::Link { .. } => None,
        });
    manifest
        .files
        .values()
        .map(|pushed| &pushed.sha256)
        .chain(held)
        .filter(|sha| is_sha(sha))
        .cloned()
        .collect()
}

/// The blobs `files` need: each file's pieces when `chunks` has them, else
/// the file's own hash.
pub(super) fn blobs_needed(files: &BTreeSet<String>, chunks: &Chunks) -> BTreeSet<String> {
    let mut blobs = BTreeSet::new();
    for file in files {
        match chunks.get(file) {
            Some(pieces) => blobs.extend(pieces.iter().filter(|sha| is_sha(sha)).cloned()),
            None => {
                blobs.insert(file.clone());
            }
        }
    }
    blobs
}

/// A tree blob's bytes: [`TREE_HEADER`], then each of `blobs` on its own
/// line, sorted, each line ending in a newline.
pub(super) fn tree(blobs: &BTreeSet<String>) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(TREE_HEADER.len() + 1 + blobs.len() * 65);
    bytes.extend_from_slice(TREE_HEADER.as_bytes());
    bytes.push(b'\n');
    for sha in blobs {
        bytes.extend_from_slice(sha.as_bytes());
        bytes.push(b'\n');
    }
    bytes
}

/// The pieces kept for `files`: what this Mac recorded before (`kept`) and
/// what this push cut (`sent`), of the files the tree still names.
pub(super) fn chunks_kept(kept: Chunks, sent: &Chunks, files: &BTreeSet<String>) -> Chunks {
    let mut chunks: Chunks = kept.into_iter().filter(|(file, _)| files.contains(file)).collect();
    for (file, pieces) in sent {
        if files.contains(file) {
            chunks.insert(file.clone(), pieces.clone());
        }
    }
    chunks
}

fn chunks_path(local: &Path, remote_root: &str) -> anyhow::Result<PathBuf> {
    Ok(base::packs_dir(local, remote_root)?.with_extension("chunks.json"))
}

fn read_chunks(path: &Path) -> Chunks {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn save_chunks(path: &Path, chunks: &Chunks) -> anyhow::Result<()> {
    let dir = path.parent().context("no state folder")?;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let part = path.with_extension(format!("{}.part", std::process::id()));
    let _ = std::fs::remove_file(&part);
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&part)
        .with_context(|| format!("cannot write {}", part.display()))?;
    file.write_all(&serde_json::to_vec(chunks)?)?;
    std::fs::rename(&part, path).with_context(|| format!("cannot write {}", path.display()))
}

/// Registers the root of `local` synced to `remote_root` after a push that
/// left `next` and cut `sent` into pieces. Nothing without a store, nor for
/// a pair no push has sent through it (`used`, this push, or the pieces
/// record an earlier one left): its blobs are not in the store, and a
/// machine that cannot fetch from it costs the store nothing. A failure is
/// named once on stderr and never fails the push.
pub(super) fn register_after_push(
    local: &Path,
    remote_root: &str,
    next: &Manifest,
    sent: &Chunks,
    used: bool,
) {
    if !store::is_configured() {
        return;
    }
    if !used && !chunks_path(local, remote_root).is_ok_and(|path| path.exists()) {
        return;
    }
    if let Err(error) = register(local, remote_root, next, sent) {
        eprintln!(
            "{}",
            serde_json::json!({"store_root": {"registered": false, "error": format!("{error:#}")}})
        );
    }
}

/// How often [`keep_alive`] asks the store again for one pair: once a day is
/// far inside the 90 days, and a caller that runs often (every refused push)
/// costs one round trip a day.
pub(super) const KEEP_ALIVE_EVERY: u64 = 24 * 60 * 60;

/// What [`keep_alive`] did with a pair's root.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::link) enum KeptAlive {
    /// Registered again: its 90 days start over.
    Registered,
    /// Registered less than [`KEEP_ALIVE_EVERY`] ago; not asked again.
    Fresh,
    /// No store is configured.
    NoStore,
    /// No push sent the pair through the store (or no base is kept for it),
    /// so the store holds nothing of it.
    NotInStore,
    /// The store did not take it (named once on stderr); the next call tries again.
    Failed,
}

impl KeptAlive {
    /// The word the CLI's line names it by.
    pub(in crate::link) fn name(self) -> &'static str {
        match self {
            Self::Registered => "registered",
            Self::Fresh => "fresh",
            Self::NoStore => "no_store",
            Self::NotInStore => "not_in_store",
            Self::Failed => "failed",
        }
    }
}

/// [`keep_alive`]'s rule, on what it read: whether a store is configured,
/// whether a push sent the pair through it, whether a base is kept, and when
/// (seconds since 1970) it last registered the pair. None: register now.
pub(super) fn keep_alive_plan(
    configured: bool,
    used: bool,
    has_base: bool,
    last: Option<u64>,
    now: u64,
) -> Option<KeptAlive> {
    if !configured {
        return Some(KeptAlive::NoStore);
    }
    if !used || !has_base {
        return Some(KeptAlive::NotInStore);
    }
    // A stamp from the future (a clock that went back) is not fresh.
    if last.is_some_and(|at| at <= now && now - at < KEEP_ALIVE_EVERY) {
        return Some(KeptAlive::Fresh);
    }
    None
}

/// Registers the root of `local` synced to `remote_root` again from what
/// this Mac kept for it (its base, kept history and pieces record), with no
/// push (module docs). Only callers that found the folder a promotion
/// candidate or promoted call it. At most once per [`KEEP_ALIVE_EVERY`];
/// `now` is seconds since 1970. Never fails its caller.
pub(in crate::link) fn keep_alive(local: &Path, remote_root: &str, now: u64) -> KeptAlive {
    let configured = store::is_configured();
    let used = chunks_path(local, remote_root).is_ok_and(|path| path.exists());
    let kept =
        if configured && used { base::load(local, remote_root).ok().flatten() } else { None };
    let stamp = stamp_path(local, remote_root).ok();
    let last = stamp
        .as_ref()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .and_then(|text| text.trim().parse().ok());
    if let Some(skipped) = keep_alive_plan(configured, used, kept.is_some(), last, now) {
        return skipped;
    }
    let Some(kept) = kept else { return KeptAlive::NotInStore };
    match register(local, remote_root, &kept, &Chunks::new()) {
        Ok(()) => {
            if let Some(stamp) = stamp {
                let _ = std::fs::write(stamp, format!("{now}\n"));
            }
            KeptAlive::Registered
        }
        Err(error) => {
            eprintln!(
                "{}",
                serde_json::json!({"store_root": {"kept_alive": false, "error": format!("{error:#}")}})
            );
            KeptAlive::Failed
        }
    }
}

/// When [`keep_alive`] last registered the pair: next to the pieces record.
fn stamp_path(local: &Path, remote_root: &str) -> anyhow::Result<PathBuf> {
    Ok(base::packs_dir(local, remote_root)?.with_extension("root-kept"))
}

fn register(local: &Path, remote_root: &str, next: &Manifest, sent: &Chunks) -> anyhow::Result<()> {
    let history = super::history::list(local, remote_root).unwrap_or_default();
    let files = files_named(next, &history);
    let path = chunks_path(local, remote_root)?;
    let chunks = chunks_kept(read_chunks(&path), sent, &files);
    // Kept before the root is asked for: pieces this push cut are named by
    // the next push's tree even if this root fails.
    save_chunks(&path, &chunks).context("cannot keep the pieces of the pushed files")?;
    let tree = tree(&blobs_needed(&files, &chunks));
    store::register_root(&pair(local, remote_root), &tree)
        .context("cannot register the folder's root in the store")
}

#[cfg(test)]
#[path = "roots_tests.rs"]
mod tests;
