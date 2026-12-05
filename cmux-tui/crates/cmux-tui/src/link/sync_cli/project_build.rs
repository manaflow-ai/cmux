//! Two-pass streaming projection builder: sorted discovery runs -> wire zstd [`Snapshot`] +
//! flat disk-backed [`Catalog`] + optional streaming Bring Back [`BaseStage`].
//!
//! Pass 1 merges sorted runs in `nul_key` order (`/` replaced by `\0`), deduplicates by
//! precedence, synthesizes implicit parent folders with an `O(depth)` stack, computes exact
//! subtree manifest sizes for `project_fit`, and demuxes records by depth. Because every fixed-depth
//! subsequence of a `nul_key`-sorted stream is already in exact BFS order, Pass 2 performs a single
//! sequential two-pointer merge-join across adjacent depths to assign `parent`, `first_child`, and
//! `children`, verify case-insensitive sibling uniqueness per directory, and stream entries directly
//! into `ManifestStreamWriter` and `CatalogWriter` without holding `Manifest` or `Served` in RAM.

use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, HashMap, HashSet};
use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

use anyhow::Context as _;
use cmux_projection::manifest::{
    Entry, Kind, MAX_DECODED_BYTES, MAX_ENTRIES, ManifestStreamWriter, ROOT,
};
use serde_json::json;

use super::super::{left_note, project_hot};
use super::base::{BaseStage, BaseStageWriter};
use super::catalog::{Catalog, CatalogWriter, ServeOrigin};
use super::snapshot::Snapshot;
use super::sort::{
    DepthBuckets, DepthBucketsWriter, MergeIter, ORIGIN_ALT, ORIGIN_MADE, ORIGIN_NONE, ORIGIN_ROOT,
    PRIO_EXPLICIT_DIR, PRIO_REAL, REC_DIR, REC_FILE, REC_KEPT_FILE, REC_LINK, SortedRuns,
    StagedRecord,
};
use super::stream;
use super::{CarryFiles, fit, fit_hint, mtime_ns};

/// Bincode bytes of one `Entry` besides its name (matches `project_fit::ENTRY_BYTES`).
const ENTRY_BYTES: u64 = 8 + 4 + 4 + 4 + 8 + 8 + 4 + 4 + 1;

pub(super) struct BuiltProjection {
    pub catalog: Catalog,
    pub snapshot: Snapshot,
    pub hot_newest: Vec<u32>,
    pub base_stage: Option<BaseStage>,
    pub dirs: Vec<String>,
    pub entries: usize,
    pub kept_count: usize,
}

/// Discovers `folder` and builds its wire snapshot and disk-backed serving catalog in bounded RAM.
/// A whole listing walks none of the folders the last one left on this Mac ([`fit_hint`]).
pub(super) fn build(
    folder: &Path,
    head_only: bool,
    extra_dirs: &[String],
    carry: Option<&CarryFiles>,
    want_base: bool,
) -> anyhow::Result<BuiltProjection> {
    let hints = if head_only { None } else { fit_hint::Store::user() };
    build_hinted(folder, head_only, extra_dirs, carry, want_base, fit::budget(), hints.as_ref())
}

#[cfg(test)]
pub(super) fn build_with_budget(
    folder: &Path,
    head_only: bool,
    extra_dirs: &[String],
    carry: Option<&CarryFiles>,
    want_base: bool,
    fit_budget: u64,
) -> anyhow::Result<BuiltProjection> {
    build_hinted(folder, head_only, extra_dirs, carry, want_base, fit_budget, None)
}

/// [`build`] under `fit_budget`. With `hints`, a whole listing walks none of the folders the last
/// one left on this Mac, and remembers what this one leaves.
pub(super) fn build_hinted(
    folder: &Path,
    head_only: bool,
    extra_dirs: &[String],
    carry: Option<&CarryFiles>,
    want_base: bool,
    fit_budget: u64,
    hints: Option<&fit_hint::Store>,
) -> anyhow::Result<BuiltProjection> {
    let root_mtime = std::fs::metadata(folder).map(|meta| mtime_ns(&meta)).unwrap_or(0);
    let allow_fit = !head_only;
    let hinted = match hints {
        Some(store) if allow_fit => store.load(folder, fit_budget),
        _ => Vec::new(),
    };
    let skip: HashSet<String> = hinted.iter().map(|left| left.path.clone()).collect();
    let mut discovered = stream::discover(folder, head_only, extra_dirs, carry, &skip)?;
    let dirs = discovered.dirs;
    let skipped: Vec<fit_hint::Folder> = hinted
        .into_iter()
        .filter(|left| discovered.skipped.binary_search(&left.path).is_ok())
        .collect();
    let hint = Hint { skipped: &skipped, store: hints };

    match try_build(
        folder,
        root_mtime,
        &mut discovered.runs,
        allow_fit,
        want_base,
        true,
        &dirs,
        fit_budget,
        &hint,
    ) {
        Ok(built) => Ok(built),
        Err(AttemptError::KeptConflict(error)) => {
            eprintln!("cmux link project: tracked files kept here are not listed: {error:#}");
            match try_build(
                folder,
                root_mtime,
                &mut discovered.runs,
                allow_fit,
                want_base,
                false,
                &dirs,
                fit_budget,
                &hint,
            ) {
                Ok(built) => Ok(built),
                Err(AttemptError::Fatal(err) | AttemptError::KeptConflict(err)) => Err(err),
            }
        }
        Err(AttemptError::Fatal(error)) => Err(error),
    }
}

/// The folders the last whole listing left on this Mac that this one met and left unwalked, and
/// where to remember what this one leaves.
struct Hint<'a> {
    skipped: &'a [fit_hint::Folder],
    store: Option<&'a fit_hint::Store>,
}

#[allow(clippy::too_many_arguments, reason = "retries pass 1 and pass 2 cleanly")]
fn try_build(
    folder: &Path,
    root_mtime: i64,
    runs: &mut SortedRuns,
    allow_fit: bool,
    want_base: bool,
    include_kept: bool,
    dirs: &[String],
    fit_budget: u64,
    hint: &Hint<'_>,
) -> Result<BuiltProjection, AttemptError> {
    let attempt = build_attempt(
        folder,
        root_mtime,
        runs,
        allow_fit,
        want_base,
        include_kept,
        fit_budget,
        hint,
    )?;
    let made_bytes = runs.clone_made_bytes().map_err(|e| AttemptError::Fatal(e.into()))?;
    let alt_roots = runs.alt_roots().to_vec();
    match run_pass2(folder, attempt.buckets, made_bytes, alt_roots) {
        Ok((catalog, snapshot, hot_newest)) => {
            let entries = catalog.len();
            let kept_count = catalog.kept_count();
            Ok(BuiltProjection {
                catalog,
                snapshot,
                hot_newest,
                base_stage: attempt.base_stage,
                dirs: dirs.to_vec(),
                entries,
                kept_count,
            })
        }
        Err(Pass2Error::CaseCollision { error, kept_involved }) => {
            if kept_involved && attempt.saw_kept && include_kept {
                Err(AttemptError::KeptConflict(error))
            } else {
                Err(AttemptError::Fatal(error))
            }
        }
        Err(Pass2Error::Fatal(error)) => Err(AttemptError::Fatal(error)),
    }
}

enum AttemptError {
    KeptConflict(anyhow::Error),
    Fatal(anyhow::Error),
}

struct Pass1Output {
    buckets: Option<DepthBuckets>,
    folder_costs: Option<File>,
    total_bincode_bytes: u64,
    saw_kept: bool,
    base_stage: Option<BaseStage>,
}

struct AttemptOutcome {
    buckets: DepthBuckets,
    base_stage: Option<BaseStage>,
    saw_kept: bool,
}

#[allow(clippy::too_many_arguments, reason = "one fit across both passes")]
fn build_attempt(
    folder: &Path,
    root_mtime: i64,
    runs: &mut SortedRuns,
    allow_fit: bool,
    want_base: bool,
    include_kept: bool,
    fit_budget: u64,
    hint: &Hint<'_>,
) -> Result<AttemptOutcome, AttemptError> {
    // Folders the walk left unwalked are already on this Mac: the first pass lists them empty,
    // with the note naming them, so a listing the hint brought under the budget takes one pass.
    let hinted = hinted_left(hint.skipped);
    let (first_prefixes, first_injected) = match &hinted {
        // A tracked file kept here below one (a repository above it) stays out, as in the fit's pass.
        Some(left) => (left_prefixes(left), left_records(folder, root_mtime, runs, left)?),
        None => (Vec::new(), Vec::new()),
    };
    // The note is not counted against the budget, as when the fit itself adds it below.
    let note_cost = match &hinted {
        Some(_) => ENTRY_BYTES.saturating_add(left_note::NAME.len() as u64),
        None => 0,
    };
    let abort_at = allow_fit.then_some(fit_budget.saturating_add(note_cost));
    let first = run_pass1(
        runs,
        root_mtime,
        allow_fit,
        abort_at,
        &first_prefixes,
        &first_injected,
        include_kept,
        want_base,
    )?;
    if let Some(left) = &hinted {
        eprintln!(
            "cmux link project: {} left on this Mac without a walk {}",
            folder.display(),
            json!({
                "folders": left.folders.len(),
                "entries": left.folders.iter().map(|(_, files)| files).sum::<u64>(),
                "bytes": left.saved.values().sum::<u64>(),
            })
        );
    }
    let total = first.total_bincode_bytes.saturating_sub(note_cost);
    if !allow_fit || total <= fit_budget {
        if let Some(store) = hint.store.filter(|_| allow_fit && !hint.skipped.is_empty()) {
            let unwalked: u64 = hint.skipped.iter().map(|left| left.bytes).sum();
            if total.saturating_add(unwalked) <= fit_budget {
                // It might all fit now (checkouts went away): the next listing walks it all.
                store.forget(folder);
            }
        }
        let Some(buckets) = first.buckets else {
            return Err(AttemptError::Fatal(anyhow::anyhow!("missing depth buckets after pass 1")));
        };
        return Ok(AttemptOutcome {
            buckets,
            base_stage: first.base_stage,
            saw_kept: first.saw_kept,
        });
    }
    let Some(mut costs_file) = first.folder_costs else {
        return Err(AttemptError::Fatal(anyhow::anyhow!("missing folder cost tape for fit")));
    };
    let more = fit::select_left_from_tape(folder, &mut costs_file, total, fit_budget)
        .map_err(AttemptError::Fatal)?;
    let left = match hinted {
        Some(hinted) => join_left(hinted, &more),
        None => more,
    };
    eprintln!(
        "cmux link project: {} is more than a Cloud machine lists; left on this Mac {}",
        folder.display(),
        json!({
            "folders": left.folders.len(),
            "entries": left.folders.iter().map(|(_, files)| files).sum::<u64>(),
            "bytes_before": left.before,
            "bytes_after": left.after,
        })
    );
    if let Some(store) = hint.store {
        store.save(folder, fit_budget, &hint_folders(&left));
    }
    let injected = left_records(folder, root_mtime, runs, &left)?;
    let prefixes = left_prefixes(&left);
    let pruned =
        run_pass1(runs, root_mtime, false, None, &prefixes, &injected, include_kept, want_base)?;
    let Some(buckets) = pruned.buckets else {
        return Err(AttemptError::Fatal(anyhow::anyhow!("missing depth buckets after prune pass")));
    };
    Ok(AttemptOutcome { buckets, base_stage: pruned.base_stage, saw_kept: pruned.saw_kept })
}

/// What the hint left unwalked, as a [`fit::Left`]; none for no hint.
fn hinted_left(skipped: &[fit_hint::Folder]) -> Option<fit::Left> {
    if skipped.is_empty() {
        return None;
    }
    let mut folders: Vec<(String, u64)> =
        skipped.iter().map(|left| (left.path.clone(), left.entries)).collect();
    folders.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let saved: BTreeMap<String, u64> =
        skipped.iter().map(|left| (left.path.clone(), left.bytes)).collect();
    Some(fit::Left { folders, saved, before: 0, after: 0 })
}

/// The hint's folders and the ones the fit left besides. A hinted folder lists empty, so the fit
/// never leaves one inside it; one inside a folder the fit left counts in that folder.
fn join_left(hinted: fit::Left, more: &fit::Left) -> fit::Left {
    let mut folders = more.folders.clone();
    let mut saved = more.saved.clone();
    for (path, files) in hinted.folders {
        let bytes = hinted.saved.get(&path).copied().unwrap_or(0);
        let outer = more.folders.iter().map(|(outer, _)| outer).find(|outer| {
            path.strip_prefix(outer.as_str()).is_some_and(|rest| rest.starts_with('/'))
        });
        match outer {
            Some(outer) => {
                if let Some(found) = folders.iter_mut().find(|(at, _)| at == outer) {
                    found.1 = found.1.saturating_add(files);
                }
                if let Some(total) = saved.get_mut(outer) {
                    *total = total.saturating_add(bytes);
                }
            }
            None => {
                folders.push((path.clone(), files));
                saved.insert(path, bytes);
            }
        }
    }
    folders.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let unwalked: u64 = hinted.saved.values().sum();
    fit::Left { folders, saved, before: more.before.saturating_add(unwalked), after: more.after }
}

/// Each folder of `left` as the sorted key prefix of what is below it.
fn left_prefixes(left: &fit::Left) -> Vec<Vec<u8>> {
    let mut prefixes: Vec<Vec<u8>> = left
        .folders
        .iter()
        .map(|(path, _)| {
            let mut key = StagedRecord::key_bytes(path);
            key.push(0);
            key
        })
        .collect();
    prefixes.sort();
    prefixes
}

fn hint_folders(left: &fit::Left) -> Vec<fit_hint::Folder> {
    left.folders
        .iter()
        .map(|(path, entries)| fit_hint::Folder {
            path: path.clone(),
            entries: *entries,
            bytes: left.saved.get(path).copied().unwrap_or(0),
        })
        .collect()
}

/// The note naming `left` and an empty folder for each, sorted to merge into a pass.
fn left_records(
    folder: &Path,
    root_mtime: i64,
    runs: &mut SortedRuns,
    left: &fit::Left,
) -> Result<Vec<StagedRecord>, AttemptError> {
    let note_bytes = fit::note(folder, left).into_bytes();
    let (note_off, note_len) = runs.append_made_bytes(&note_bytes).map_err(AttemptError::Fatal)?;
    let mut injected: Vec<StagedRecord> = Vec::with_capacity(left.folders.len().saturating_add(1));
    injected.push(StagedRecord {
        nul_key: StagedRecord::key_bytes(left_note::NAME),
        priority: PRIO_REAL,
        rec_kind: REC_FILE,
        origin_kind: ORIGIN_MADE,
        has_id: false,
        mode: 0o644,
        size: note_len,
        mtime_ns: 0,
        dev: 0,
        ino: 0,
        aux_a: note_off,
        aux_b: note_len,
        text_a: Vec::new(),
        text_b: Vec::new(),
    });
    for (path, _) in &left.folders {
        injected.push(StagedRecord {
            nul_key: StagedRecord::key_bytes(path),
            priority: PRIO_EXPLICIT_DIR,
            rec_kind: REC_DIR,
            origin_kind: ORIGIN_NONE,
            has_id: false,
            mode: 0o755,
            size: 0,
            mtime_ns: root_mtime,
            dev: 0,
            ino: 0,
            aux_a: 0,
            aux_b: 0,
            text_a: Vec::new(),
            text_b: Vec::new(),
        });
    }
    injected.sort_by(StagedRecord::cmp_order);
    Ok(injected)
}

struct ActiveDir {
    nul_key: Vec<u8>,
    subtree_bytes: u64,
    leaf_count: u64,
}

struct MergedWithInjected<'a> {
    base: MergeIter<'a>,
    base_peek: Option<StagedRecord>,
    injected: &'a [StagedRecord],
    inj_pos: usize,
}

impl<'a> MergedWithInjected<'a> {
    fn new(mut base: MergeIter<'a>, injected: &'a [StagedRecord]) -> anyhow::Result<Self> {
        let base_peek = base.next_record()?;
        Ok(Self { base, base_peek, injected, inj_pos: 0 })
    }

    fn next_record(&mut self) -> anyhow::Result<Option<StagedRecord>> {
        let inj = self.injected.get(self.inj_pos);
        match (&self.base_peek, inj) {
            (None, None) => Ok(None),
            (Some(_), None) => {
                let rec = self.base_peek.take();
                self.base_peek = self.base.next_record()?;
                Ok(rec)
            }
            (None, Some(rec)) => {
                self.inj_pos = self.inj_pos.saturating_add(1);
                Ok(Some(rec.clone()))
            }
            (Some(b), Some(i)) => {
                if i.cmp_order(b) != std::cmp::Ordering::Greater {
                    self.inj_pos = self.inj_pos.saturating_add(1);
                    Ok(Some(i.clone()))
                } else {
                    let rec = self.base_peek.take();
                    self.base_peek = self.base.next_record()?;
                    Ok(rec)
                }
            }
        }
    }
}

fn is_under_left(key: &[u8], left_prefixes: &[Vec<u8>], cursor: &mut usize) -> bool {
    if left_prefixes.is_empty() {
        return false;
    }
    while let Some(prefix) = left_prefixes.get(*cursor) {
        if key.starts_with(prefix.as_slice()) {
            return true;
        }
        if key > prefix.as_slice() {
            *cursor = cursor.saturating_add(1);
        } else {
            break;
        }
    }
    false
}

#[allow(clippy::too_many_arguments, reason = "pass 1 streaming state parameters")]
fn run_pass1(
    runs: &mut SortedRuns,
    root_mtime: i64,
    record_costs: bool,
    fit_budget_abort: Option<u64>,
    left_prefixes: &[Vec<u8>],
    injected: &[StagedRecord],
    include_kept: bool,
    want_base: bool,
) -> Result<Pass1Output, AttemptError> {
    let mut buckets = Some(DepthBucketsWriter::new().map_err(|e| AttemptError::Fatal(e.into()))?);
    let root_record = StagedRecord {
        nul_key: Vec::new(),
        priority: 0,
        rec_kind: REC_DIR,
        origin_kind: ORIGIN_NONE,
        has_id: false,
        mode: 0o755,
        size: 0,
        mtime_ns: root_mtime,
        dev: 0,
        ino: 0,
        aux_a: 0,
        aux_b: 0,
        text_a: Vec::new(),
        text_b: Vec::new(),
    };
    if let Some(writer) = buckets.as_mut() {
        writer.push(0, &root_record).map_err(|e| AttemptError::Fatal(e.into()))?;
    }

    let mut costs_writer = if record_costs {
        Some(BufWriter::with_capacity(
            64 * 1024,
            tempfile::tempfile().map_err(|e| AttemptError::Fatal(e.into()))?,
        ))
    } else {
        None
    };
    let mut base_writer = if want_base {
        Some(BaseStageWriter::new().map_err(|e| AttemptError::Fatal(e.into()))?)
    } else {
        None
    };

    let merge = runs.iter().map_err(AttemptError::Fatal)?;
    let mut stream = MergedWithInjected::new(merge, injected).map_err(AttemptError::Fatal)?;

    let left_note_key = StagedRecord::key_bytes(left_note::NAME);
    let replacing_left_note = !injected.is_empty();
    let mut left_cursor = 0usize;

    let mut dir_stack: Vec<ActiveDir> = Vec::new();
    let mut root_total: u64 = ENTRY_BYTES;
    let mut live_total: u64 = ENTRY_BYTES;
    let mut last_key: Option<Vec<u8>> = None;
    let mut last_kind: u8 = REC_DIR;
    let mut last_non_dir: Option<(Vec<u8>, bool)> = None;
    let mut saw_kept = false;

    while let Some(rec) = stream.next_record().map_err(AttemptError::Fatal)? {
        if rec.nul_key.is_empty() {
            continue;
        }
        if rec.rec_kind == REC_KEPT_FILE {
            saw_kept = true;
            if !include_kept {
                continue;
            }
        }
        if is_under_left(&rec.nul_key, left_prefixes, &mut left_cursor) {
            continue;
        }
        if replacing_left_note && rec.nul_key == left_note_key && rec.origin_kind != ORIGIN_MADE {
            continue;
        }

        // Validate path components.
        if let Err(err) = validate_nul_key(&rec.nul_key) {
            return Err(if rec.rec_kind == REC_KEPT_FILE {
                AttemptError::KeptConflict(err)
            } else {
                AttemptError::Fatal(err)
            });
        }

        // Deduplicate identical keys in priority order.
        if last_key.as_deref() == Some(rec.nul_key.as_slice()) {
            if rec.rec_kind == REC_KEPT_FILE && matches!(last_kind, REC_FILE | REC_LINK) {
                continue;
            }
            if last_kind == REC_DIR && rec.rec_kind == REC_DIR {
                continue;
            }
            if last_kind == REC_FILE && rec.rec_kind == REC_FILE {
                // Precedence override across git sources (`--cached` vs `--others`, `git.own` vs
                // `git.common` vs borrowed vs carry).
                continue;
            }
            if last_kind == REC_LINK && rec.rec_kind == REC_LINK {
                continue;
            }
            // `git ls-files --cached` names an unmerged path once per stage: one kept file,
            // listed up to three times. A real duplicate would drop every kept file.
            if last_kind == REC_KEPT_FILE && rec.rec_kind == REC_KEPT_FILE {
                continue;
            }
            let path = display_nul_key(&rec.nul_key);
            let err = anyhow::anyhow!("{path} is listed twice");
            return Err(if last_kind == REC_KEPT_FILE || rec.rec_kind == REC_KEPT_FILE {
                AttemptError::KeptConflict(err)
            } else {
                AttemptError::Fatal(err)
            });
        }

        // Check if this entry sits beneath a previous file or symlink.
        if let Some((non_dir_key, non_dir_is_kept)) = last_non_dir.as_ref()
            && is_strict_descendant(&rec.nul_key, non_dir_key)
        {
            let path = display_nul_key(&rec.nul_key);
            let err = anyhow::anyhow!("{path} is below a file");
            return Err(if *non_dir_is_kept || rec.rec_kind == REC_KEPT_FILE {
                AttemptError::KeptConflict(err)
            } else {
                AttemptError::Fatal(err)
            });
        }

        // Pop directories that are no longer strict ancestors of `rec`.
        while let Some(top) = dir_stack.last() {
            if is_strict_descendant(&rec.nul_key, &top.nul_key) {
                break;
            }
            if let Some(popped) = dir_stack.pop() {
                pop_active_dir(popped, &mut dir_stack, &mut root_total, costs_writer.as_mut())
                    .map_err(|e| AttemptError::Fatal(e.into()))?;
            }
        }

        // Synthesize any missing implicit ancestor directories.
        let mut depth = 1usize;
        let mut split_pos = 0usize;
        for (pos, &byte) in rec.nul_key.iter().enumerate() {
            if byte == 0 {
                let prefix = rec.nul_key.get(..pos).unwrap_or_default();
                let comp = rec.nul_key.get(split_pos..pos).unwrap_or_default();
                if dir_stack.len() < depth {
                    let dir_cost = ENTRY_BYTES.saturating_add(comp.len() as u64);
                    live_total = live_total.saturating_add(dir_cost);
                    if fit_budget_abort.is_some_and(|budget| live_total > budget) {
                        buckets = None;
                        base_writer = None;
                    }
                    if let Some(writer) = buckets.as_mut() {
                        let implicit = StagedRecord {
                            nul_key: prefix.to_vec(),
                            priority: PRIO_EXPLICIT_DIR,
                            rec_kind: REC_DIR,
                            origin_kind: ORIGIN_NONE,
                            has_id: false,
                            mode: 0o755,
                            size: 0,
                            mtime_ns: root_mtime,
                            dev: 0,
                            ino: 0,
                            aux_a: 0,
                            aux_b: 0,
                            text_a: Vec::new(),
                            text_b: Vec::new(),
                        };
                        writer.push(depth, &implicit).map_err(|e| AttemptError::Fatal(e.into()))?;
                    }
                    dir_stack.push(ActiveDir {
                        nul_key: prefix.to_vec(),
                        subtree_bytes: dir_cost,
                        leaf_count: 0,
                    });
                }
                depth = depth.saturating_add(1);
                split_pos = pos.saturating_add(1);
            }
        }

        let name_len = rec.nul_key.len().saturating_sub(split_pos) as u64;
        if rec.rec_kind == REC_DIR {
            let dir_cost = ENTRY_BYTES.saturating_add(name_len);
            live_total = live_total.saturating_add(dir_cost);
            if fit_budget_abort.is_some_and(|budget| live_total > budget) {
                buckets = None;
                base_writer = None;
            }
            if let Some(writer) = buckets.as_mut() {
                let mut dir_rec = rec.clone();
                dir_rec.mode = 0o755;
                dir_rec.size = 0;
                dir_rec.mtime_ns = root_mtime;
                writer.push(depth, &dir_rec).map_err(|e| AttemptError::Fatal(e.into()))?;
            }
            dir_stack.push(ActiveDir {
                nul_key: rec.nul_key.clone(),
                subtree_bytes: dir_cost,
                leaf_count: 0,
            });
        } else {
            if rec.rec_kind != REC_KEPT_FILE {
                let mut cost = ENTRY_BYTES.saturating_add(name_len);
                if rec.rec_kind == REC_LINK {
                    cost = cost.saturating_add(8).saturating_add(rec.text_a.len() as u64);
                }
                live_total = live_total.saturating_add(cost);
                if fit_budget_abort.is_some_and(|budget| live_total > budget) {
                    buckets = None;
                    base_writer = None;
                }
                if let Some(parent) = dir_stack.last_mut() {
                    parent.subtree_bytes = parent.subtree_bytes.saturating_add(cost);
                    parent.leaf_count = parent.leaf_count.saturating_add(1);
                } else {
                    root_total = root_total.saturating_add(cost);
                }
            }
            if let Some(writer) = buckets.as_mut() {
                writer.push(depth, &rec).map_err(|e| AttemptError::Fatal(e.into()))?;
            }
            if let Some(base) = base_writer.as_mut() {
                let path = display_nul_key(&rec.nul_key);
                match rec.rec_kind {
                    REC_FILE | REC_KEPT_FILE => {
                        base.push_file(&path, rec.mode & 0o7777, rec.size, rec.mtime_ns)
                            .map_err(|e| AttemptError::Fatal(e.into()))?;
                    }
                    REC_LINK => {
                        let target = String::from_utf8_lossy(&rec.text_a);
                        let here = if rec.text_b.is_empty() {
                            None
                        } else {
                            Some(String::from_utf8_lossy(&rec.text_b))
                        };
                        base.push_link(&path, &target, here.as_deref())
                            .map_err(|e| AttemptError::Fatal(e.into()))?;
                    }
                    _ => {}
                }
            }
            last_non_dir = Some((rec.nul_key.clone(), rec.rec_kind == REC_KEPT_FILE));
        }

        last_key = Some(rec.nul_key);
        last_kind = rec.rec_kind;
    }

    while let Some(popped) = dir_stack.pop() {
        pop_active_dir(popped, &mut dir_stack, &mut root_total, costs_writer.as_mut())
            .map_err(|e| AttemptError::Fatal(e.into()))?;
    }

    let folder_costs = match costs_writer {
        Some(mut writer) => {
            writer.flush().map_err(|e| AttemptError::Fatal(e.into()))?;
            let mut file =
                writer.into_inner().map_err(|e| AttemptError::Fatal(e.into_error().into()))?;
            file.seek(SeekFrom::Start(0)).map_err(|e| AttemptError::Fatal(e.into()))?;
            Some(file)
        }
        None => None,
    };
    let base_stage = match base_writer {
        Some(writer) => Some(writer.finish().map_err(|e| AttemptError::Fatal(e.into()))?),
        None => None,
    };
    let buckets = match buckets {
        Some(writer) => Some(writer.finish().map_err(|e| AttemptError::Fatal(e.into()))?),
        None => None,
    };

    Ok(Pass1Output { buckets, folder_costs, total_bincode_bytes: root_total, saw_kept, base_stage })
}

fn pop_active_dir(
    popped: ActiveDir,
    stack: &mut [ActiveDir],
    root_total: &mut u64,
    costs_writer: Option<&mut BufWriter<File>>,
) -> io::Result<()> {
    if let Some(parent) = stack.last_mut() {
        parent.subtree_bytes = parent.subtree_bytes.saturating_add(popped.subtree_bytes);
        parent.leaf_count = parent.leaf_count.saturating_add(popped.leaf_count);
    } else {
        *root_total = root_total.saturating_add(popped.subtree_bytes);
    }
    if let Some(writer) = costs_writer {
        let path = display_nul_key(&popped.nul_key);
        let bytes = path.as_bytes();
        let len = u32::try_from(bytes.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "dir path too long"))?;
        writer.write_all(&len.to_le_bytes())?;
        writer.write_all(&popped.subtree_bytes.to_le_bytes())?;
        writer.write_all(&popped.leaf_count.to_le_bytes())?;
        writer.write_all(bytes)?;
    }
    Ok(())
}

enum Pass2Error {
    CaseCollision { error: anyhow::Error, kept_involved: bool },
    Fatal(anyhow::Error),
}

fn run_pass2(
    folder: &Path,
    mut buckets: DepthBuckets,
    made_bytes: File,
    alt_roots: Vec<std::path::PathBuf>,
) -> Result<(Catalog, Snapshot, Vec<u32>), Pass2Error> {
    let total_entries = buckets.total_entries();
    if total_entries == 0 || total_entries > MAX_ENTRIES as u64 {
        return Err(Pass2Error::Fatal(anyhow::anyhow!(
            "manifest entry count {total_entries} is out of bounds"
        )));
    }
    let total_u32 =
        u32::try_from(total_entries).map_err(|e| Pass2Error::Fatal(anyhow::Error::from(e)))?;
    let max_depth = buckets.max_depth();

    let mut depth_starts = Vec::with_capacity(max_depth.saturating_add(1));
    let mut running = 0u32;
    for d in 0..=max_depth {
        depth_starts.push(running);
        let count = u32::try_from(buckets.count_at(d))
            .map_err(|e| Pass2Error::Fatal(anyhow::Error::from(e)))?;
        running = running
            .checked_add(count)
            .ok_or_else(|| Pass2Error::Fatal(anyhow::anyhow!("entry count overflow")))?;
    }

    let snapshot_file = tempfile::tempfile().map_err(|e| Pass2Error::Fatal(e.into()))?;
    let mut manifest_writer =
        ManifestStreamWriter::new(snapshot_file, total_entries).map_err(Pass2Error::Fatal)?;
    let mut catalog_writer =
        CatalogWriter::new(folder, made_bytes, alt_roots).map_err(Pass2Error::Fatal)?;

    let hot_keep = project_hot::MAX_FILES.saturating_mul(4);
    let mut hot_heap: BinaryHeap<Reverse<(i64, Reverse<u32>)>> =
        BinaryHeap::with_capacity(hot_keep.saturating_add(1));
    let mut kept_entries: Vec<(u32, String)> = Vec::new();
    let mut folded_names: HashMap<String, bool> = HashMap::new();

    let mut parent_ids_in: Option<BufReader<File>> = None;
    let mut cur_depth_file = buckets.take_depth_file(0).map_err(|e| Pass2Error::Fatal(e.into()))?;

    for d in 0..=max_depth {
        let Some(p_file) = cur_depth_file.take() else {
            break;
        };
        let next_depth_file = if d < max_depth {
            buckets.take_depth_file(d.saturating_add(1)).map_err(|e| Pass2Error::Fatal(e.into()))?
        } else {
            None
        };
        let mut p_reader = BufReader::with_capacity(64 * 1024, p_file);
        let mut c_reader = next_depth_file
            .as_ref()
            .map(|file| {
                // Clone fd to read next depth now while keeping original handle for next iteration.
                file.try_clone().map(|f| BufReader::with_capacity(64 * 1024, f))
            })
            .transpose()
            .map_err(|e| Pass2Error::Fatal(e.into()))?;
        let mut c_peek = match c_reader.as_mut() {
            Some(reader) => {
                StagedRecord::read_from(reader).map_err(|e| Pass2Error::Fatal(e.into()))?
            }
            None => None,
        };
        let mut parent_ids_out = if d < max_depth {
            Some(BufWriter::with_capacity(
                64 * 1024,
                tempfile::tempfile().map_err(|e| Pass2Error::Fatal(e.into()))?,
            ))
        } else {
            None
        };

        let mut p_idx = depth_starts.get(d).copied().unwrap_or(0);
        let mut c_idx = depth_starts.get(d.saturating_add(1)).copied().unwrap_or(total_u32);

        while let Some(p_rec) =
            StagedRecord::read_from(&mut p_reader).map_err(|e| Pass2Error::Fatal(e.into()))?
        {
            let parent = if d == 0 {
                ROOT
            } else {
                let mut buf = [0u8; 4];
                if let Some(reader) = parent_ids_in.as_mut() {
                    reader.read_exact(&mut buf).map_err(|e| Pass2Error::Fatal(e.into()))?;
                }
                u32::from_le_bytes(buf)
            };

            let (first_child, children) = if p_rec.rec_kind == REC_DIR {
                let first = c_idx;
                let mut count = 0u32;
                folded_names.clear();
                while let Some(child) = c_peek.as_ref() {
                    if parent_nul_key(&child.nul_key) != p_rec.nul_key.as_slice() {
                        break;
                    }
                    let child_name =
                        basename_str(&child.nul_key).map_err(|e| Pass2Error::Fatal(e.into()))?;
                    let child_kept = child.rec_kind == REC_KEPT_FILE;
                    if let Some(prev_kept) =
                        folded_names.insert(child_name.to_lowercase(), child_kept)
                    {
                        let path = display_nul_key(&child.nul_key);
                        return Err(Pass2Error::CaseCollision {
                            error: anyhow::anyhow!("{path} collides by case with another path"),
                            kept_involved: prev_kept || child_kept,
                        });
                    }
                    if let Some(out) = parent_ids_out.as_mut() {
                        out.write_all(&p_idx.to_le_bytes())
                            .map_err(|e| Pass2Error::Fatal(e.into()))?;
                    }
                    c_idx = c_idx.saturating_add(1);
                    count = count.saturating_add(1);
                    c_peek = match c_reader.as_mut() {
                        Some(reader) => StagedRecord::read_from(reader)
                            .map_err(|e| Pass2Error::Fatal(e.into()))?,
                        None => None,
                    };
                }
                (first, count)
            } else {
                (0, 0)
            };

            let name = if d == 0 {
                String::new()
            } else {
                basename_str(&p_rec.nul_key).map_err(|e| Pass2Error::Fatal(e.into()))?.to_owned()
            };
            let (kind, size, link) = match p_rec.rec_kind {
                REC_DIR => (Kind::Dir, 0, None),
                REC_LINK => {
                    let target = String::from_utf8(p_rec.text_a.clone())
                        .map_err(|e| Pass2Error::Fatal(e.into()))?;
                    let len = target.len() as u64;
                    (Kind::Link, len, Some(target))
                }
                _ => (Kind::File, p_rec.size, None),
            };
            let entry = Entry {
                name,
                parent,
                kind,
                mode: p_rec.mode & 0o7777,
                size,
                mtime_ns: p_rec.mtime_ns,
                first_child,
                children,
                link,
            };
            manifest_writer.write_entry(&entry).map_err(Pass2Error::Fatal)?;

            let is_kept = p_rec.rec_kind == REC_KEPT_FILE;
            if is_kept {
                let reason = String::from_utf8(p_rec.text_a.clone())
                    .map_err(|e| Pass2Error::Fatal(e.into()))?;
                kept_entries.push((p_idx, reason));
            } else if p_rec.rec_kind == REC_FILE && hot_keep > 0 {
                hot_heap.push(Reverse((entry.mtime_ns, Reverse(p_idx))));
                if hot_heap.len() > hot_keep {
                    hot_heap.pop();
                }
            }

            let sub_path_str;
            let origin = if is_kept || kind != Kind::File {
                ServeOrigin::None
            } else {
                match p_rec.origin_kind {
                    ORIGIN_ROOT => {
                        ServeOrigin::Root { dev: p_rec.dev, ino: p_rec.ino, has_id: p_rec.has_id }
                    }
                    ORIGIN_ALT => {
                        sub_path_str = String::from_utf8(p_rec.text_a.clone())
                            .map_err(|e| Pass2Error::Fatal(e.into()))?;
                        ServeOrigin::Alt {
                            root_id: u32::try_from(p_rec.aux_a)
                                .map_err(|e| Pass2Error::Fatal(e.into()))?,
                            sub_path: &sub_path_str,
                            dev: p_rec.dev,
                            ino: p_rec.ino,
                            has_id: p_rec.has_id,
                        }
                    }
                    ORIGIN_MADE => ServeOrigin::MadeBytes { offset: p_rec.aux_a, len: p_rec.aux_b },
                    _ => ServeOrigin::None,
                }
            };
            catalog_writer.push(&entry, is_kept, origin).map_err(Pass2Error::Fatal)?;
            p_idx = p_idx.saturating_add(1);
        }

        drop(c_reader);
        drop(p_reader);
        cur_depth_file = match next_depth_file {
            Some(mut file) => {
                file.seek(SeekFrom::Start(0)).map_err(|e| Pass2Error::Fatal(e.into()))?;
                Some(file)
            }
            None => None,
        };
        parent_ids_in = match parent_ids_out {
            Some(mut writer) => {
                writer.flush().map_err(|e| Pass2Error::Fatal(e.into()))?;
                let mut file =
                    writer.into_inner().map_err(|e| Pass2Error::Fatal(e.into_error().into()))?;
                file.seek(SeekFrom::Start(0)).map_err(|e| Pass2Error::Fatal(e.into()))?;
                Some(BufReader::with_capacity(64 * 1024, file))
            }
            None => None,
        };
    }

    let kept_refs: Vec<(u32, &str)> =
        kept_entries.iter().map(|(idx, reason)| (*idx, reason.as_str())).collect();
    let (snapshot_file, raw_bytes) =
        manifest_writer.finish(&kept_refs, &[]).map_err(Pass2Error::Fatal)?;
    if raw_bytes > MAX_DECODED_BYTES {
        return Err(Pass2Error::Fatal(anyhow::anyhow!(
            "{}'s listing is {raw_bytes} bytes, more than the {MAX_DECODED_BYTES} a Cloud machine takes",
            folder.display()
        )));
    }
    let snapshot = Snapshot::from_file(snapshot_file).map_err(Pass2Error::Fatal)?;
    let catalog = catalog_writer.finish().map_err(Pass2Error::Fatal)?;
    let mut hot_pairs: Vec<(i64, u32)> =
        hot_heap.into_iter().map(|Reverse((mtime, Reverse(idx)))| (mtime, idx)).collect();
    hot_pairs.sort_by_key(|&(mtime, idx)| (Reverse(mtime), idx));
    let hot_newest = hot_pairs.into_iter().map(|(_, idx)| idx).collect();
    Ok((catalog, snapshot, hot_newest))
}

fn is_strict_descendant(key: &[u8], ancestor: &[u8]) -> bool {
    key.len() > ancestor.len() && key.starts_with(ancestor) && key.get(ancestor.len()) == Some(&0)
}

fn parent_nul_key(key: &[u8]) -> &[u8] {
    match key.iter().rposition(|&b| b == 0) {
        Some(pos) => key.get(..pos).unwrap_or_default(),
        None => &[],
    }
}

fn basename_str(key: &[u8]) -> io::Result<&str> {
    let slice = match key.iter().rposition(|&b| b == 0) {
        Some(pos) => key.get(pos.saturating_add(1)..).unwrap_or_default(),
        None => key,
    };
    std::str::from_utf8(slice)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "non-utf8 path component"))
}

fn display_nul_key(key: &[u8]) -> String {
    let bytes: Vec<u8> = key.iter().map(|&b| if b == 0 { b'/' } else { b }).collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

fn validate_nul_key(key: &[u8]) -> anyhow::Result<()> {
    for part in key.split(|&b| b == 0) {
        let name = std::str::from_utf8(part)
            .with_context(|| format!("non-utf8 path {}", display_nul_key(key)))?;
        anyhow::ensure!(
            !name.is_empty() && name != "." && name != ".." && !name.contains('/'),
            "{}: bad name {name:?}",
            display_nul_key(key)
        );
        anyhow::ensure!(name.len() <= 255, "{}: name longer than 255 bytes", display_nul_key(key));
    }
    Ok(())
}
