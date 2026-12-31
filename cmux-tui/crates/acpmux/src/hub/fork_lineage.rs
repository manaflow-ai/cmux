//! A Claude Code transcript's fork lineage, so a chat's scrollback goes on into the sessions it
//! was forked from (Leo, 2026-12-12: "but i want a stitched one i want to see it all here").
//!
//! A launcher that resumes a large transcript as a fork (Claude Code's `--fork-session`) links
//! the forks beside the transcripts:
//! `<child>.forked-from` names the parent; `<parent>.forks` has one JSON line per child
//! (`{"id", "copied", ...}`: `copied` is how many of the parent's messages the fork starts with);
//! `<parent>.forked-to` names the child a resume goes on in. A fork keeps its parent's messages
//! with their uuids, from the parent's last compaction to its end, then goes on with its own.
//!
//! The chain a transcript pages back through, newest first:
//! - the transcript itself, from its own work back to its floor (past what it copied);
//! - its parent's other forks that began before it, newest first, each to its floor (earlier
//!   branches of the same conversation: each resume of a large parent forked it);
//! - the parent, whole: it holds the copied messages, so they show once, there;
//! - then the parent's own lineage the same way.
//!
//! A fork no launcher linked (some launchers record only `.forked-to`, older forks nothing) is
//! linked from its transcript: `fork_infer.rs` (Leo, 2026-12-12: "like we need to be able to
//! restore the other things so we see all the linked up histories and stitch it together").
//!
//! Trust: a transcript is never read on the word of another transcript. A link counts only when
//! both sides agree (the child's `.forked-from` names the parent and the parent's `.forks` lists
//! the child), every file is a regular file (no symlink) in the seed transcript's own directory,
//! owned by the seed's owner, and every id is a plain session id. At most
//! [`super::native_history_chain::MAX_DEPTH`] transcripts; a loop ends the walk.

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const FROM: &str = ".forked-from";
const FORKS: &str = ".forks";
/// A link file is one id; a `.forks` file a line per fork.
const LINK_MAX: u64 = 4096;
const FORKS_MAX: u64 = 1 << 20;

/// One transcript of a chain: its session id, its file and where its own work starts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Link {
    pub id: String,
    pub file: PathBuf,
    /// The first byte of its own work: 0 for a transcript that copied nothing.
    pub floor: u64,
}

#[derive(Debug, Clone)]
struct Fork {
    id: String,
    copied: u64,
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

/// A file of `dir` that is a regular file owned by `uid`, at most `max` bytes, as text.
fn read_small(dir: &Path, name: &str, uid: u32, max: u64) -> Option<String> {
    let path = dir.join(name);
    let meta = std::fs::symlink_metadata(&path).ok()?;
    if !meta.file_type().is_file() || owner(&meta) != uid || meta.len() > max {
        return None;
    }
    std::fs::read_to_string(path).ok()
}

/// A transcript of `dir` by id: a regular file owned by `uid`.
fn transcript(dir: &Path, id: &str, uid: u32) -> Option<PathBuf> {
    let path = dir.join(format!("{id}.jsonl"));
    let meta = std::fs::symlink_metadata(&path).ok()?;
    (meta.file_type().is_file() && owner(&meta) == uid).then_some(path)
}

fn plain(id: &str) -> bool {
    super::subagent_transcript::plain_id(id)
}

fn parent_of(dir: &Path, id: &str, uid: u32) -> Option<String> {
    let text = read_small(dir, &format!("{id}{FROM}"), uid, LINK_MAX)?;
    let parent = text.trim();
    (plain(parent) && parent != id).then(|| parent.to_owned())
}

fn forks_of(dir: &Path, id: &str, uid: u32) -> Vec<Fork> {
    let Some(text) = read_small(dir, &format!("{id}{FORKS}"), uid, FORKS_MAX) else {
        return Vec::new();
    };
    text.lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter_map(|v| {
            let id = v.get("id")?.as_str()?.to_owned();
            plain(&id)
                .then(|| Fork { id, copied: v.get("copied").and_then(|c| c.as_u64()).unwrap_or(0) })
        })
        .collect()
}

/// The parent `id` (its transcript `file`) was forked from and how many of the parent's messages
/// it copied. Its link files decide when it has a `.forked-from` (both sides must agree);
/// otherwise its transcript does (`fork_infer.rs`), for the forks no launcher linked.
fn agreed(dir: &Path, id: &str, file: &Path, uid: u32) -> Option<(String, u64)> {
    if super::fork_infer::linked(dir, id) {
        let parent = parent_of(dir, id, uid)?;
        let copied = forks_of(dir, &parent, uid).into_iter().find(|f| f.id == id)?.copied;
        return Some((parent, copied));
    }
    let found = super::fork_infer::parent(dir, id, file, uid)?;
    (plain(&found.parent) && found.parent != id).then_some((found.parent, found.copied))
}

/// Where the own work of `file` starts: just past the line of its `copied`th distinct main-chain
/// message (as the launcher counts them). 0 when it copied nothing or the file is shorter.
fn floor_of(file: &Path, copied: u64) -> u64 {
    if copied == 0 {
        return 0;
    }
    const MAX_FLOOR_CACHE: usize = 4096;
    static CACHE: Mutex<Option<(HashMap<(PathBuf, u64), (u64, u64)>, u64)>> = Mutex::new(None);
    let key = (file.to_path_buf(), copied);
    if let Some(hit) = CACHE.lock().ok().and_then(|mut c| {
        let (map, tick) = c.as_mut()?;
        let (val, t) = map.get_mut(&key)?;
        *tick = tick.wrapping_add(1);
        *t = *tick;
        Some(*val)
    }) {
        return hit;
    }
    let found = (|| {
        let mut reader = BufReader::new(std::fs::File::open(file).ok()?);
        let mut seen = std::collections::HashSet::new();
        let mut at = 0u64;
        let mut line = Vec::new();
        loop {
            line.clear();
            let n = reader.read_until(b'\n', &mut line).ok()?;
            if n == 0 {
                return None;
            }
            at += n as u64;
            #[derive(serde::Deserialize)]
            struct Rec {
                uuid: Option<String>,
                #[serde(rename = "isSidechain", default)]
                sidechain: bool,
            }
            if let Ok(Rec { uuid: Some(uuid), sidechain: false }) = serde_json::from_slice(&line)
                && seen.insert(uuid)
                && seen.len() as u64 == copied
            {
                return Some(at);
            }
        }
    })()
    .unwrap_or(0);
    if let Ok(mut cache) = CACHE.lock() {
        let (map, tick) = cache.get_or_insert_with(|| (HashMap::new(), 0));
        *tick = tick.wrapping_add(1);
        let now = *tick;
        if !map.contains_key(&key) && map.len() >= MAX_FLOOR_CACHE {
            let mut order: Vec<u64> = map.values().map(|(_, t)| *t).collect();
            let cut = order.len() / 4;
            let (_, &mut cutoff, _) = order.select_nth_unstable(cut);
            map.retain(|_, (_, t)| *t > cutoff);
        }
        map.insert(key, (found, now));
    }
    found
}

/// When a fork's own work began: the time of its first record past `floor`. Forks without one
/// sort last.
fn began(file: &Path, floor: u64) -> String {
    use std::io::{Seek, SeekFrom};
    let Ok(mut f) = std::fs::File::open(file) else { return String::new() };
    if f.seek(SeekFrom::Start(floor)).is_err() {
        return String::new();
    }
    let reader = BufReader::new(f);
    for line in reader.split(b'\n').take(4096).map_while(Result::ok) {
        #[derive(serde::Deserialize)]
        struct Rec {
            timestamp: Option<String>,
        }
        if let Ok(Rec { timestamp: Some(ts) }) = serde_json::from_slice(&line) {
            return ts;
        }
    }
    String::new()
}

/// Where the own work of `file` starts, when it is a fork (0 otherwise).
pub(super) fn own_floor(file: &Path) -> u64 {
    lineage(file, 1).0
}

/// The seed transcript's own floor and the chain before it, newest first ([`Link`]s), read from
/// the link files beside `seed`. Empty when it has no agreed parent.
pub(super) fn lineage(seed: &Path, max: usize) -> (u64, Vec<Link>) {
    let (Some(dir), Some(stem)) = (seed.parent(), seed.file_stem().and_then(|s| s.to_str())) else {
        return (0, Vec::new());
    };
    let Ok(meta) = std::fs::symlink_metadata(seed) else { return (0, Vec::new()) };
    let uid = owner(&meta);
    if !plain(stem) {
        return (0, Vec::new());
    }
    let mut out: Vec<Link> = Vec::new();
    let mut seen = std::collections::HashSet::from([stem.to_owned()]);
    let mut seed_floor = 0;
    let mut child = stem.to_owned();
    let mut child_file = seed.to_path_buf();
    let mut first = true;
    while out.len() < max {
        let Some((parent, copied)) = agreed(dir, &child, &child_file, uid) else { break };
        if seen.contains(&parent) {
            break;
        }
        let Some(parent_file) = transcript(dir, &parent, uid) else { break };
        let my_floor = floor_of(&child_file, copied);
        if first {
            seed_floor = my_floor;
            first = false;
        } else if let Some(last) = out.last_mut().filter(|l| l.id == child) {
            last.floor = my_floor;
        }
        let mine = began(&child_file, my_floor);
        // Earlier forks of the same parent, newest first: those its `.forks` lists, and the
        // unlinked ones that start where this fork does (`fork_infer.rs`).
        let mut forks = forks_of(dir, &parent, uid);
        if let Some(start) = super::fork_infer::fork_start(&child_file) {
            for (id, copied) in super::fork_infer::siblings(dir, &parent, &start, uid) {
                if !forks.iter().any(|f| f.id == id) {
                    forks.push(Fork { id, copied });
                }
            }
        }
        let mut siblings: Vec<(String, Link)> = forks
            .iter()
            .filter(|f| f.id != child && !seen.contains(&f.id))
            .filter_map(|f| {
                let file = transcript(dir, &f.id, uid)?;
                let (of, copied) = agreed(dir, &f.id, &file, uid)?;
                if of != parent {
                    return None;
                }
                let floor = floor_of(&file, copied);
                let at = began(&file, floor);
                (!at.is_empty() && (mine.is_empty() || at < mine))
                    .then(|| (at, Link { id: f.id.clone(), file, floor }))
            })
            .collect();
        siblings.sort_by_erased(|a, b| b.0.cmp(&a.0));
        for (_, link) in siblings {
            if out.len() >= max {
                break;
            }
            seen.insert(link.id.clone());
            out.push(link);
        }
        if out.len() >= max {
            break;
        }
        seen.insert(parent.clone());
        out.push(Link { id: parent.clone(), file: parent_file.clone(), floor: 0 });
        child = parent;
        child_file = parent_file;
    }
    (seed_floor, out)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_lineage_tests.rs"]
mod tests;
