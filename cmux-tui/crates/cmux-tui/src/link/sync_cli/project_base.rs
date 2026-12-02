//! Bring Back's second look at this Mac's files (Leo, 2026-12-01: a Mac edit is never lost,
//! worst case it is a conflict copy). The plan ([`cmux_projection::way_back`]) takes a file for
//! unchanged here when its size and modification time are the listing's. An edit can keep both
//! (a tool that restores times, a disk that keeps whole seconds, a clock set back), and the
//! machine's version then replaced it unseen. So:
//!
//! 1. the stat Bring Back already takes of each path the machine changed also reads the change
//!    time, which no tool sets: later than the listing's start means the file was touched here
//!    since ([`touched_since`]). No read, no hash: the cost is the stat it had, per edited path,
//!    whatever the folder holds;
//! 2. the touched ones (a rewrite, but also a `chmod`, a rename, an attribute Finder writes when
//!    a file is opened) are settled by their bytes: this Mac's SHA-256 against the SHA-256 of
//!    the bytes the machine started from (`projection.bases`, one dial per 4096 paths). Equal:
//!    not changed here. Different, or the machine holds no such bytes (it overwrote the file
//!    before it ever read it, or it is from before `projection.bases`): changed here, so the
//!    plan names a conflict and writes the machine's version beside this Mac's.

use std::collections::BTreeMap;
use std::io::Read as _;
use std::path::Path;
use std::sync::OnceLock;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use cmux_projection::manifest::{Kind, Manifest};
use cmux_projection::way_back::MacStat;
use serde_json::json;

use super::place::Dir;
use super::project_back::{self, Recorded};

/// The most paths one `projection.bases` dial asks about.
const BATCH: usize = 4096;
/// A change time with no fraction of a second is read as a disk that keeps whole seconds (HFS+,
/// exFAT): a file changed in the listing's own second or the one before counts as touched.
const WHOLE_SECONDS_SLACK_NS: i64 = 2_000_000_000;

static LISTING_STARTED: OnceLock<i64> = OnceLock::new();

fn now_ns() -> Option<i64> {
    let since = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    i64::try_from(since.as_nanos()).ok()
}

/// Called by the folder's server before it lists the folder: the time every record it keeps
/// ([`project_back::record`]) is listed at. The first call counts (a listing taken again later
/// in the same server is newer than it, which only makes more files get the second look).
pub(super) fn listing_starts() {
    if let Some(now) = now_ns() {
        let _ = LISTING_STARTED.set(now);
    }
}

/// When this process began listing the folder, once [`listing_starts`] ran.
pub(super) fn listing_started() -> Option<i64> {
    LISTING_STARTED.get().copied()
}

/// When the folder of `found` was listed: its record's time, else (a record from before that was
/// kept) the time its manifest was written here, which is after the listing: a file touched in
/// between is missed, as every one was before. None (every file gets the second look) when
/// neither is known or this Mac's clock is now behind it.
pub(super) fn listed_at(found: &Recorded, records: &Path) -> Option<i64> {
    let at = found.listed_at_ns.or_else(|| {
        let written = std::fs::metadata(records.join(format!("{}.manifest", found.name)))
            .and_then(|meta| meta.modified())
            .ok()?;
        i64::try_from(written.duration_since(UNIX_EPOCH).ok()?.as_nanos()).ok()
    })?;
    (now_ns()? >= at).then_some(at)
}

/// Whether a file whose change time is `seconds` and `nanoseconds` was touched since the listing
/// began at `listed_at` (None: not known, so yes).
pub(super) fn touched_since(listed_at: Option<i64>, seconds: i64, nanoseconds: i64) -> bool {
    let Some(listed_at) = listed_at else { return true };
    let changed = seconds.saturating_mul(1_000_000_000).saturating_add(nanoseconds);
    let slack = if nanoseconds == 0 { WHOLE_SECONDS_SLACK_NS } else { 0 };
    changed.saturating_add(slack) > listed_at
}

/// What [`recheck`] looked at.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Rechecked {
    /// Files touched here since the listing whose size and time are still the listing's.
    pub files: u64,
    /// Their bytes, hashed here.
    pub bytes: u64,
    /// Of them, files whose bytes are not the ones the machine started from.
    pub changed: u64,
    /// Of those, files the machine held no starting bytes of.
    pub no_base: u64,
    pub ms: u64,
}

/// Settles each [`MacStat::touched`] of `mac` (module docs): cleared on every path where it does
/// not matter (the listing has no such file, or its size or time differ anyway) and on every file
/// whose bytes are the ones the machine started from; left set on the rest.
pub(super) fn recheck(
    socket: &Path,
    name: &str,
    root: &Path,
    manifest: &Manifest,
    mac: &mut BTreeMap<String, MacStat>,
) -> anyhow::Result<Rechecked> {
    let started = Instant::now();
    let mut suspects = Vec::new();
    for (path, now) in mac.iter_mut().filter(|(_, now)| now.touched) {
        let listed = manifest.resolve(path).and_then(|index| manifest.entry(index));
        let same = listed.is_some_and(|entry| {
            entry.kind == Kind::File
                && now.kind == Kind::File
                && entry.size == now.size
                && entry.mtime_ns == now.mtime_ns
        });
        // An empty file has no bytes to differ.
        if same && now.size > 0 {
            suspects.push(path.clone());
        } else {
            now.touched = false;
        }
    }
    let mut out = Rechecked { files: suspects.len() as u64, ..Rechecked::default() };
    if suspects.is_empty() {
        return Ok(out);
    }
    let dir = Dir::open(root)?;
    for batch in suspects.chunks(BATCH) {
        let bases = bases_of(socket, name, batch);
        for (index, path) in batch.iter().enumerate() {
            let Some(now) = mac.get_mut(path) else { continue };
            out.bytes = out.bytes.saturating_add(now.size);
            let base = bases.as_ref().and_then(|bases| bases.get(index)).and_then(Option::as_ref);
            // Gone or unreadable by now: the plan's own check at apply time says so.
            let here = project_back::expected_here(&dir, path).ok().map(|expected| expected.sha256);
            match (base, here) {
                (Some(base), Some(here)) if *base == here => now.touched = false,
                (base, _) => {
                    out.changed = out.changed.saturating_add(1);
                    out.no_base = out.no_base.saturating_add(u64::from(base.is_none()));
                }
            }
        }
    }
    out.ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
    Ok(out)
}

/// The machine's answer to `projection.bases` for `paths`: the SHA-256 (hex) of the bytes it
/// holds of each, None for one it holds none of. None when it does not answer (a machine from
/// before `projection.bases`): no file is then known to be unchanged.
fn bases_of(socket: &Path, name: &str, paths: &[String]) -> Option<Vec<Option<String>>> {
    let list = paths.join("\n").into_bytes();
    let line = json!({"cmd": cmux_tui_core::projection::BASES, "name": name,
                      "paths_bytes": list.len()});
    let (_, mut reader) = project_back::dial(socket, &line, &list).ok()?;
    let mut out = Vec::with_capacity(paths.len());
    for _ in paths {
        let mut one = [0u8; 33];
        reader.read_exact(&mut one).ok()?;
        let (held, digest) = one.split_first()?;
        out.push((*held == 1).then(|| digest.iter().map(|byte| format!("{byte:02x}")).collect()));
    }
    Some(out)
}

#[cfg(test)]
#[path = "project_base_tests.rs"]
mod tests;
