//! Bring Back's second look at this Mac's files: a Mac edit is never silently overwritten or
//! deleted, even when size and modification time match the listing (tools that restore mtime,
//! whole-second filesystems, coarse kernel timestamps, or clock steps).
//!
//! 1. The stat Bring Back already takes of each path the machine changed also reads `ctime`,
//!    which no user tool sets back: later than the listing's start (with slack for coarse kernel
//!    clocks and whole-second disks) means the file was touched here since ([`touched_since`]).
//!    Untouched files stay O(1) stat-only.
//! 2. Touched files whose size and mtime still match the listing are settled by content hash:
//!    this Mac's SHA-256 against the listing's hash (if recorded) or the machine's cached base
//!    digest (`projection.bases`, one dial per 4096 paths). Equal: not changed here. Different,
//!    or no base digest available (the machine overwrote/deleted before reading, or predates
//!    `projection.bases`): fail closed and keep `touched = true` so the plan names a conflict
//!    and keeps the Mac's version intact.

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
/// A change time with no sub-second fraction is read as a disk that keeps whole seconds (HFS+,
/// exFAT): a file changed in the listing's own second or the one before counts as touched.
const WHOLE_SECONDS_SLACK_NS: i64 = 2_000_000_000;
/// Kernel inode `ctime` often reads from a coarse timer tick (`CLOCK_REALTIME_COARSE`) that can
/// lag `SystemTime::now()` by a few milliseconds; 100 ms slack prevents missing an immediate edit
/// right after listing starts while keeping older files untouched.
const COARSE_CLOCK_SLACK_NS: i64 = 100_000_000;

static LISTING_STARTED: OnceLock<i64> = OnceLock::new();

fn now_ns() -> Option<i64> {
    let since = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    i64::try_from(since.as_nanos()).ok()
}

/// Called by the folder's server before it lists the folder: the time every record it keeps
/// ([`project_back::record`]) is listed at.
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
/// kept) the manifest file's modification time. None (every file gets the second look) when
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
    let slack = if nanoseconds == 0 { WHOLE_SECONDS_SLACK_NS } else { COARSE_CLOCK_SLACK_NS };
    changed.saturating_add(slack) > listed_at
}

/// What [`recheck`] looked at.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Rechecked {
    /// Files touched here since the listing whose size and time still match the listing's.
    pub files: u64,
    /// Their bytes, hashed here.
    pub bytes: u64,
    /// Of them, files whose bytes could not be proven equal to the base (kept as conflicts).
    pub changed: u64,
    /// Of those, files with no starting digest on either side.
    pub no_base: u64,
    pub ms: u64,
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Settles each [`MacStat::touched`] of `mac` (module docs): cleared on every path where it does
/// not matter (not in manifest, size/mtime already differ, or empty) and on every file whose
/// bytes equal the listing's hash or the machine's cached base digest; left set on the rest.
/// Also returns any known base SHA-256 digests (hex) for reuse by `diff_stage`.
pub(super) fn recheck(
    socket: &Path,
    name: &str,
    root: &Path,
    manifest: &Manifest,
    mac: &mut BTreeMap<String, MacStat>,
) -> anyhow::Result<(Rechecked, BTreeMap<String, String>)> {
    let started = Instant::now();
    let mut suspects = Vec::new();
    let mut known_bases: BTreeMap<String, String> = BTreeMap::new();
    for (path, now) in mac.iter_mut().filter(|(_, now)| now.touched) {
        let index = manifest.resolve(path);
        let listed = index.and_then(|idx| manifest.entry(idx));
        let same = listed.is_some_and(|entry| {
            entry.kind == Kind::File
                && now.kind == Kind::File
                && entry.size == now.size
                && entry.mtime_ns == now.mtime_ns
        });
        // An empty file has no bytes to differ.
        if same && now.size > 0 {
            if let Some(hash) = index.and_then(|idx| manifest.hash(idx)) {
                known_bases.insert(path.clone(), hex(hash));
            }
            suspects.push(path.clone());
        } else {
            now.touched = false;
        }
    }
    let mut out = Rechecked { files: suspects.len() as u64, ..Rechecked::default() };
    if suspects.is_empty() {
        return Ok((out, known_bases));
    }
    let to_query: Vec<String> =
        suspects.iter().filter(|path| !known_bases.contains_key(*path)).cloned().collect();
    for batch in to_query.chunks(BATCH) {
        if let Some(bases) = bases_of(socket, name, batch) {
            for (path, digest) in batch.iter().zip(bases) {
                if let Some(digest) = digest {
                    known_bases.insert(path.clone(), digest);
                }
            }
        }
    }
    let dir = Dir::open(root)?;
    for path in &suspects {
        let Some(now) = mac.get_mut(path) else { continue };
        out.bytes = out.bytes.saturating_add(now.size);
        let base = known_bases.get(path);
        let here = project_back::expected_here(&dir, path).ok().map(|expected| expected.sha256);
        match (base, here) {
            (Some(base), Some(here)) if *base == here => now.touched = false,
            (base, _) => {
                out.changed = out.changed.saturating_add(1);
                out.no_base = out.no_base.saturating_add(u64::from(base.is_none()));
            }
        }
    }
    out.ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
    Ok((out, known_bases))
}

/// The machine's answer to `projection.bases` for `paths`: the SHA-256 (hex) of the lower/cached
/// bytes it holds of each, None for one it holds none of. None when it does not answer (a machine
/// from before `projection.bases`): fail closed.
pub(super) fn bases_of(socket: &Path, name: &str, paths: &[String]) -> Option<Vec<Option<String>>> {
    if paths.is_empty() {
        return Some(Vec::new());
    }
    let list = paths.join("\n").into_bytes();
    let line = json!({"cmd": cmux_tui_core::projection::BASES, "name": name,
                      "paths_bytes": list.len()});
    let (_, mut reader) = project_back::dial(socket, &line, &list).ok()?;
    let mut out = Vec::with_capacity(paths.len());
    for _ in paths {
        let mut one = [0u8; 33];
        reader.read_exact(&mut one).ok()?;
        let (held, digest) = one.split_first()?;
        out.push((*held == 1).then(|| hex(digest)));
    }
    Some(out)
}

#[cfg(test)]
#[path = "project_base_tests.rs"]
mod tests;
