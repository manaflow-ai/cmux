//! What a move cost, written for every move (and every dry run): one JSON object.

use std::path::PathBuf;

use crate::copy::CopyStats;
use crate::plan::Plan;
use crate::swap::Outcome;

pub const SCHEMA: &str = "cmux-move/receipt/v1";

#[derive(Clone, Debug, PartialEq, serde::Serialize)]
pub struct Receipt {
    pub schema: &'static str,
    /// The path taken: `live_swap` (the only one built so far).
    pub path: &'static str,
    pub dry_run: bool,
    pub mount: PathBuf,
    pub new: PathBuf,
    pub old_source: String,
    pub new_source: String,
    /// Mounts on the volume carried to the new filesystem, and mounts nested in them that rode along.
    pub mounts_planned: usize,
    pub mounts_carried: usize,
    pub mounts_riding: usize,
    pub mountpoints_created: usize,
    /// Carried mounts that keep files on the old volume (overlays with their upper dir there): they
    /// keep working, and the detached old volume stays alive until they unmount.
    pub pinned_old_fs_mounts: usize,
    pub pinned: Vec<PathBuf>,
    /// Mounts stacked under the live one at `mount`, left in place under the new filesystem.
    pub stacked_under: usize,
    /// Mounts hidden under a stacked-under mount, left in place.
    pub shadowed: usize,
    /// The pre-copy (pass 1) and the catch-up delta just before the swap; zero when not asked for.
    pub copy: CopyStats,
    pub delta: CopyStats,
    /// Bytes written by both copy passes (reflinked bytes count as cloned, not copied).
    pub bytes_copied: u64,
    pub bytes_cloned: u64,
    /// From making the volume private to restoring its propagation.
    pub pause_ms: f64,
    pub seconds_total: f64,
    pub rolled_back: bool,
    pub ok: bool,
    pub refusals: Vec<String>,
    pub error: Option<String>,
}

impl Receipt {
    pub fn new(
        plan: &Plan,
        dry_run: bool,
        copy: CopyStats,
        delta: CopyStats,
        outcome: &Outcome,
        seconds_total: f64,
    ) -> Self {
        Receipt {
            schema: SCHEMA,
            path: "live_swap",
            dry_run,
            mount: plan.mount.clone(),
            new: plan.new.clone(),
            old_source: plan.old_source.clone(),
            new_source: plan.new_source.clone(),
            mounts_planned: plan.carry.len(),
            mounts_carried: outcome.carried,
            mounts_riding: plan.riders(),
            mountpoints_created: if dry_run || !plan.ok() { 0 } else { plan.missing.len() },
            pinned_old_fs_mounts: plan.pinned.len(),
            pinned: plan.pinned.clone(),
            stacked_under: plan.stacked_under,
            shadowed: plan.shadowed.len(),
            bytes_copied: copy.bytes_copied + delta.bytes_copied,
            bytes_cloned: copy.bytes_cloned + delta.bytes_cloned,
            copy,
            delta,
            pause_ms: outcome.pause_ms,
            seconds_total,
            rolled_back: outcome.rolled_back,
            ok: plan.ok() && outcome.error.is_none(),
            refusals: plan.refusals.clone(),
            error: outcome.error.clone(),
        }
    }
}
