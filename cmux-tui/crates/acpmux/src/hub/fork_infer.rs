//! Fork links read from the transcripts themselves, for forks no launcher linked (Leo, 2026-12-12:
//! "like we need to be able to restore the other things so we see all the linked up histories
//! and stitch it together").
//!
//! A launcher may resume a large Claude Code transcript (64 MB or more) as a fork
//! (`--fork-session`), or restart a live one as a fork when it grows too large. Such forks may
//! carry ids nothing recorded, or only `<parent>.forked-to`, never the `.forked-from` and
//! `.forks` that [`super::fork_lineage`] reads. So one conversation sits in a parent and several
//! forks with no agreed link, and its scrollback showed only the newest.
//!
//! A fork keeps its parent's messages with their uuids, from the parent's last compaction to its
//! end. So a transcript is a fork of `P` when:
//! - its first main-chain record is a compaction (Claude Code's `compact_boundary` or its
//!   summary), as every fork of a compacted parent starts;
//! - it holds `P`'s last main-chain message (a random v4 uuid), `copied` messages in: everything
//!   it copied ends there;
//! - `P` is at least [`FORK_BOUND`] (the size a launcher forks at), or `P`'s `.forked-to` names it.
//!   A fork made on purpose from a small chat is not a continuation and is never stitched;
//! - `P` was created no later than it (when the file system says), so a fresh fork of it is not
//!   taken for its parent.
//!
//! Of several such `P` the one it copied most from is its parent (a grandparent's end is copied
//! too, earlier). Its siblings are the other forks that start at the same compaction.
//!
//! Same trust as the link files: only regular files of the seed's own directory, owned by the
//! seed's owner, under plain ids. A link file that exists (`<child>.forked-from`, even one that
//! does not agree) always wins: nothing is inferred over it.
//!
//! Cost: a file's facts (first and last main-chain uuid: a head and a 256 KiB tail read) are
//! kept per file while its length stays. A fork is scanned once, at most [`SCAN_MAX`], to find
//! its parent; a parent found is kept for the daemon's life (a fork's parent never changes), and
//! "none" until the directory gains or loses a transcript.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

/// The transcript size a launcher forks a resume at (64 MB). Small in tests.
pub(super) const FORK_BOUND: u64 = if cfg!(test) { 8 << 10 } else { 64 << 20 };
/// How far into a fork its parent's end is looked for.
const SCAN_MAX: u64 = 64 << 20;
/// Lines read for a transcript's first main-chain record.
const HEAD_LINES: usize = 512;
/// Bytes read from a transcript's end for its last main-chain record.
const TAIL_BYTES: u64 = 256 << 10;
/// Transcripts of one directory looked at, at most.
const DIR_MAX: usize = 50_000;

#[derive(Debug, Clone)]
struct Facts {
    len: u64,
    modified: Option<SystemTime>,
    created: Option<SystemTime>,
    /// Its first main-chain record is a compaction.
    forkish: bool,
    first: Option<String>,
    last: Option<String>,
}

/// A fork's parent, read from the transcripts: its id and how many messages the fork copied.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Inferred {
    pub parent: String,
    pub copied: u64,
}

static FACTS: Mutex<Option<HashMap<PathBuf, Facts>>> = Mutex::new(None);
/// A fork's parent, with the directory's transcript count when "none" was found.
static PARENTS: Mutex<Option<HashMap<PathBuf, (usize, Option<Inferred>)>>> = Mutex::new(None);

#[derive(serde::Deserialize)]
struct Rec {
    uuid: Option<String>,
    #[serde(rename = "isSidechain", default)]
    sidechain: bool,
    subtype: Option<String>,
    #[serde(rename = "isCompactSummary", default)]
    compact_summary: bool,
}

/// A main-chain record's uuid and whether it is a compaction (counted as `fork_lineage::floor_of`
/// counts: a record with a uuid that is not a sidechain's).
fn main_record(line: &[u8]) -> Option<(String, bool)> {
    let rec: Rec = serde_json::from_slice(line).ok()?;
    let uuid = rec.uuid.filter(|_| !rec.sidechain)?;
    Some((uuid, rec.compact_summary || rec.subtype.as_deref() == Some("compact_boundary")))
}

fn head(file: &Path) -> (bool, Option<String>) {
    let Ok(f) = std::fs::File::open(file) else { return (false, None) };
    for line in BufReader::new(f).split(b'\n').take(HEAD_LINES).map_while(Result::ok) {
        if let Some((uuid, compaction)) = main_record(&line) {
            return (compaction, Some(uuid));
        }
    }
    (false, None)
}

fn tail(file: &Path, len: u64) -> Option<String> {
    let mut f = std::fs::File::open(file).ok()?;
    let start = len.saturating_sub(TAIL_BYTES);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::new();
    f.take(len - start).read_to_end(&mut buf).ok()?;
    let mut lines: Vec<&[u8]> = buf.split(|b| *b == b'\n').collect();
    if start > 0 && !lines.is_empty() {
        lines.remove(0); // a partial line
    }
    lines.into_iter().rev().find_map(|l| main_record(l).map(|(uuid, _)| uuid))
}

fn facts(file: &Path, meta: &std::fs::Metadata) -> Facts {
    let len = meta.len();
    let modified = meta.modified().ok();
    let cached = FACTS.lock().ok().and_then(|c| c.as_ref()?.get(file).cloned());
    if let Some(hit) = &cached
        && hit.len == len
        && hit.modified == modified
    {
        return hit.clone();
    }
    // The head of a transcript never changes once written: only its end is read again.
    let (forkish, first) = match cached.filter(|c| c.first.is_some() && c.len <= len) {
        Some(c) => (c.forkish, c.first),
        None => head(file),
    };
    let out = Facts {
        len,
        modified,
        created: meta.created().ok(),
        forkish,
        first,
        last: tail(file, len),
    };
    if let Ok(mut cache) = FACTS.lock() {
        cache.get_or_insert_with(HashMap::new).insert(file.to_path_buf(), out.clone());
    }
    out
}

fn owner(meta: &std::fs::Metadata) -> u32 {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        meta.uid()
    }
    #[cfg(not(unix))]
    {
        let _ = meta;
        0
    }
}

/// The directory's transcripts: plain ids of regular `.jsonl` files owned by `uid`.
fn transcripts(dir: &Path, uid: u32) -> Vec<(String, PathBuf, std::fs::Metadata)> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    entries
        .filter_map(Result::ok)
        .take(DIR_MAX)
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let id = name.strip_suffix(".jsonl")?.to_owned();
            if !super::subagent_transcript::plain_id(&id) {
                return None;
            }
            let path = e.path();
            let meta = std::fs::symlink_metadata(&path).ok()?;
            (meta.file_type().is_file() && owner(&meta) == uid).then_some((id, path, meta))
        })
        .collect()
}

/// `<id>.forked-to`'s fork id, when it is a regular file owned by `uid`.
fn forked_to(dir: &Path, id: &str, uid: u32) -> Option<String> {
    let path = dir.join(format!("{id}.forked-to"));
    let meta = std::fs::symlink_metadata(&path).ok()?;
    if !meta.file_type().is_file() || owner(&meta) != uid || meta.len() > 4096 {
        return None;
    }
    Some(std::fs::read_to_string(path).ok()?.trim().to_owned())
}

/// Whether `<id>.forked-from` exists at all: then the link files decide, never the transcripts.
pub(super) fn linked(dir: &Path, id: &str) -> bool {
    std::fs::symlink_metadata(dir.join(format!("{id}.forked-from"))).is_ok()
}

/// The first main-chain uuid of `file` when it starts at a compaction, as a fork does.
pub(super) fn fork_start(file: &Path) -> Option<String> {
    let meta = std::fs::symlink_metadata(file).ok()?;
    let f = facts(file, &meta);
    f.forkish.then_some(f.first).flatten()
}

/// The parent of the fork `child` (its transcript `file`), read from the transcripts of `dir`.
pub(super) fn parent(dir: &Path, child: &str, file: &Path, uid: u32) -> Option<Inferred> {
    if linked(dir, child) {
        return None;
    }
    let meta = std::fs::symlink_metadata(file).ok()?;
    let me = facts(file, &meta);
    if !me.forkish {
        return None;
    }
    let all = transcripts(dir, uid);
    if let Some((count, hit)) = PARENTS.lock().ok().and_then(|c| c.as_ref()?.get(file).cloned())
        && (hit.is_some() || count == all.len())
    {
        return hit;
    }
    // Every transcript that could be its parent, by its last message.
    let mut by_last: HashMap<String, Vec<(String, Option<SystemTime>)>> = HashMap::new();
    for (id, path, meta) in &all {
        if id == child {
            continue;
        }
        let f = facts(path, meta);
        let Some(last) = f.last else { continue };
        if f.len < FORK_BOUND && forked_to(dir, id, uid).as_deref() != Some(child) {
            continue;
        }
        if let (Some(p), Some(c)) = (f.created, me.created)
            && p > c
        {
            continue;
        }
        by_last.entry(last).or_default().push((id.clone(), f.created));
    }
    let found = (|| {
        if by_last.is_empty() {
            return None;
        }
        let reader = BufReader::new(std::fs::File::open(file).ok()?.take(SCAN_MAX));
        let mut seen = std::collections::HashSet::new();
        let mut best: Option<(u64, Option<SystemTime>, String)> = None;
        for line in reader.split(b'\n').map_while(Result::ok) {
            let Some((uuid, _)) = main_record(&line) else { continue };
            let Some(parents) = by_last.get(&uuid) else {
                seen.insert(uuid);
                continue;
            };
            if !seen.insert(uuid) {
                continue;
            }
            let k = seen.len() as u64;
            for (id, created) in parents {
                // The most copied wins; of equals, the oldest.
                let better = match &best {
                    None => true,
                    Some((bk, bc, _)) => k > *bk || (k == *bk && created < bc),
                };
                if better {
                    best = Some((k, *created, id.clone()));
                }
            }
        }
        best.map(|(copied, _, parent)| Inferred { parent, copied })
    })();
    if let Ok(mut cache) = PARENTS.lock() {
        cache
            .get_or_insert_with(HashMap::new)
            .insert(file.to_path_buf(), (all.len(), found.clone()));
    }
    found
}

/// The other unlinked forks of `parent` that start at the same compaction `start`, with how many
/// messages each copied.
pub(super) fn siblings(dir: &Path, parent_id: &str, start: &str, uid: u32) -> Vec<(String, u64)> {
    transcripts(dir, uid)
        .into_iter()
        .filter(|(id, path, meta)| {
            id != parent_id && {
                let f = facts(path, meta);
                f.forkish && f.first.as_deref() == Some(start)
            }
        })
        .filter_map(|(id, path, _)| {
            let found = parent(dir, &id, &path, uid)?;
            (found.parent == parent_id).then_some((id, found.copied))
        })
        .collect()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_infer_tests.rs"]
mod tests;
