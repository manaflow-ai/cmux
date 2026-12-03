//! Whether this Mac's file is still the one Move to Cloud listed (Bring Back's base), by its
//! bytes, not by its size and modification time alone (Leo: "what else do we need for moving to
//! cloud and back to work?"). An edit can keep both (a tool that restores times, `cp -p`, a disk
//! that keeps whole seconds), and Bring Back then took the file for unchanged here and wrote the
//! machine's version over the edit. So:
//!
//! 1. the stat Bring Back takes of each path the machine changed or deleted also reads the change
//!    time, which no tool sets: no later than the listing's start, the file is the listed one
//!    (the fast path: no read). Later, it was touched here since ([`touched_since`]);
//! 2. a touched file whose size and modification time are still the listing's is settled by its
//!    bytes ([`recheck`]): its SHA-256 here against the listing's SHA-256 of it, when the listing
//!    hashed it ([`Manifest::hash`]). Equal: unchanged here. Different or not known: changed here,
//!    so [`cmux_projection::way_back::plan`] makes it a conflict and the machine's version goes
//!    beside this Mac's (`NAME.cmux-sync-conflict`), never over it. In a repository whose base
//!    commit is known, the conflict still merges three-way against that commit's blob first
//!    (`diff_stage`), so a clean merge comes back as a write.
//!
//! The cost is a stat per path the machine changed, whatever the folder holds, and a read only of
//! the touched files among them.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::OnceLock;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use cmux_projection::manifest::{Kind, Manifest};
use cmux_projection::way_back::MacStat;

use super::place::Dir;
use super::project_back::{self, Recorded};

/// A change time with no fraction of a second is read as a disk that keeps whole seconds (HFS+,
/// exFAT): a file changed in the listing's own second or the one before counts as touched.
const WHOLE_SECONDS_SLACK_NS: i64 = 2_000_000_000;

static LISTING_STARTED: OnceLock<i64> = OnceLock::new();

/// Now, in nanoseconds since the epoch on this Mac's clock.
pub(super) fn now_ns() -> Option<i64> {
    let since = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    i64::try_from(since.as_nanos()).ok()
}

/// Called by the folder's server before it lists the folder: the time the record it keeps
/// ([`project_back::record`]) and the base's stand-ins ([`super::project::stand_in`]) are listed
/// at. The first call counts (a listing taken again later in the same server is newer, which only
/// gives more files the second look).
pub(super) fn listing_starts() {
    if let Some(now) = now_ns() {
        let _ = LISTING_STARTED.set(now);
    }
}

/// When this process began listing the folder, once [`listing_starts`] ran.
pub(super) fn listing_started() -> Option<i64> {
    LISTING_STARTED.get().copied()
}

/// When the folder of `found` was listed: its record's time, else (a record kept before that time
/// was) the time its manifest was written here, which is after the listing. None (every file
/// gets the second look) when neither is known or this Mac's clock is now behind it.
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

/// What [`recheck`] looked at, for Bring Back's summary.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Rechecked {
    /// Files touched here since the listing whose size and time are still the listing's.
    pub files: u64,
    /// Their bytes, hashed here.
    pub bytes: u64,
    /// Of them, files whose bytes are not the listed ones, or not known to be.
    pub changed: u64,
    /// Of those, files the listing holds no SHA-256 of.
    pub no_base: u64,
    pub ms: u64,
}

/// Settles each [`MacStat::touched`] of `mac` (module docs): cleared where it does not matter
/// (the listing has no such file, or its size or time differ anyway, or it is empty) and on every
/// file whose bytes hash to the listing's; left set on the rest.
pub(super) fn recheck(
    root: &Path,
    manifest: &Manifest,
    mac: &mut BTreeMap<String, MacStat>,
) -> anyhow::Result<Rechecked> {
    let started = Instant::now();
    let mut out = Rechecked::default();
    let mut dir: Option<Dir> = None;
    for (path, now) in mac.iter_mut().filter(|(_, now)| now.touched) {
        let index = manifest.resolve(path);
        let listed = index.and_then(|index| manifest.entry(index));
        let same_stat = listed.is_some_and(|entry| {
            entry.kind == Kind::File
                && now.kind == Kind::File
                && entry.size == now.size
                && entry.mtime_ns == now.mtime_ns
        });
        // An empty file has no bytes to differ.
        if !same_stat || now.size == 0 {
            now.touched = false;
            continue;
        }
        out.files = out.files.saturating_add(1);
        out.bytes = out.bytes.saturating_add(now.size);
        let base = index.and_then(|index| manifest.hash(index)).map(|hash| hex(&hash[..]));
        let dir = match &mut dir {
            Some(dir) => dir,
            None => dir.insert(Dir::open(root)?),
        };
        // Gone or unreadable by now: the plan's own check at apply time says so.
        let here = project_back::expected_here(dir, path).ok().map(|expected| expected.sha256);
        match (base, here) {
            (Some(base), Some(here)) if base == here => now.touched = false,
            (base, _) => {
                out.changed = out.changed.saturating_add(1);
                out.no_base = out.no_base.saturating_add(u64::from(base.is_none()));
            }
        }
    }
    out.ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
    Ok(out)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
#[path = "project_base_tests.rs"]
mod tests;
