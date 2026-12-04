//! Keeps the Mac's discovery/index working set separate from the wire's manifest limit.
//! The walk, sorted manifest, and serving index each hold metadata for the same entries;
//! charge before retaining a name, including directories and skips from parallel workers.

use std::io;
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};

use super::place::Dir;

// A conservative index allowance, not a measurement of allocator RSS. The fixed charge
// covers records and container overhead; the path charge covers the working copies of names.
const ALLOWANCE: u64 = 64 * 1024 * 1024;
const ENTRY_OVERHEAD: u64 = 512;
const PATH_COPIES: u64 = 8;

#[derive(Clone, Default)]
pub(in super::super) struct Budget(Arc<AtomicU64>);

#[derive(Debug)]
pub(in super::super) struct Exhausted;

impl std::fmt::Display for Exhausted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(crate::localization::projection_listing_limit())
    }
}

impl std::error::Error for Exhausted {}

impl Budget {
    pub(in super::super) fn exhausted(error: &anyhow::Error) -> bool {
        error.chain().any(|cause| {
            cause.is::<Exhausted>()
                || cause
                    .downcast_ref::<io::Error>()
                    .and_then(io::Error::get_ref)
                    .is_some_and(|inner| inner.is::<Exhausted>())
        })
    }

    fn charge(&self, cost: u64) -> io::Result<()> {
        self.0
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |used| {
                used.checked_add(cost).filter(|total| *total <= ALLOWANCE)
            })
            .map(|_| ())
            .map_err(|_| io::Error::other(Exhausted))
    }

    pub(in super::super) fn charge_entry(&self, path_bytes: usize) -> io::Result<()> {
        self.charge(ENTRY_OVERHEAD.saturating_add((path_bytes as u64).saturating_mul(PATH_COPIES)))
    }

    pub(in super::super) fn charge_bytes(&self, bytes: usize) -> io::Result<()> {
        self.charge((bytes as u64).saturating_mul(2))
    }

    pub(in super::super) fn names(
        budget: Option<&Self>,
        dir: &Dir,
        prefix_bytes: usize,
    ) -> io::Result<Vec<std::ffi::OsString>> {
        match budget {
            Some(budget) => dir.names_checked(|len| {
                budget.charge_entry(prefix_bytes.saturating_add(1).saturating_add(len))
            }),
            None => dir.names(),
        }
    }
}
